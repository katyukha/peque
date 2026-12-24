/** The README's ORM examples, compiled.
  *
  * Every example in this file is copied from README.md and must stay in sync
  * with it. The point is not to test ORM behaviour — the rest of the suite does
  * that — but to guarantee the documented code COMPILES and RUNS, because the
  * only reason six documented examples were broken at once is that nothing ever
  * compiled them.
  *
  * Deliberately mirrors the README's own imports: an example that needs an
  * import the README does not show is a broken example.
  **/
module peque.orm.tests.doc_examples;

import std.process: environment;
import std.typecons: Nullable, nullable;
import std.datetime: SysTime, DateTime, Clock, UTC;

import peque;
import peque.orm;


// --- README: "Model definition" ---------------------------------------------

@model("res_partner")
struct Partner {
    @primaryKey int    id;
    @field      string name;
    @field      string email;
    @field      bool   active;
}


// --- README: "Column constraints and indexes" -------------------------------

@model("products")
@uniqueTogether!("name", "tenantId")
@checkConstraint("chk_price", "price > 0")
@indexTogether!("categoryId", "active")
@uniqueIndexTogether!("tenantId", "slug")
struct Product {
    @primaryKey                                int    id;
    @field @unique @index                      string sku;
    @field @check("price > 0")                 double price;
    @field @pgDefault("true")                  bool   active;
    @field @pgDefault("0") @pgNotNull          Nullable!int stock;
    @field                                     string name;
    @field                                     int    tenantId;
    @field                                     int    categoryId;
    @field @uniqueIndex                        string slug;
}


// --- README: "Column defaults" ----------------------------------------------

@model("doc_partner_defaults")
struct PartnerWithDefaults {
    @primaryKey int     id;
    @field      string  name;
    @field      bool    active = true;      // sent on every insert
    @field      SysTime createdAt;

    void applyDefaults() {
        if (createdAt == SysTime.init) createdAt = Clock.currTime;
    }
}


// --- README: "select!DTO" ---------------------------------------------------

@autoHydrate
struct PartnerSummary { int id; string name; }


// ---------------------------------------------------------------------------

alias DocReg = Registry!(
    Bind!(Partner,             ModelRepo!Partner),
    Bind!(PartnerWithDefaults, ModelRepo!PartnerWithDefaults),
);


// --- README: "Registry and schema" (custom repository template) -------------

struct PartnerRepo(Ctx) {
    private Ctx* _ctx;
    this(Ctx* ctx) { _ctx = ctx; }
    mixin CRUDMixin!(Partner, Ctx);

    Partner[] findActive() { return query().where!"active"(true).all(); }
}


// --- README: "Getting a repository" -----------------------------------------

alias CrmReg = Registry!(Bind!(Partner, PartnerRepo));

struct AppEnv {
    Connection* conn;

    auto repo(M)() {
        // D cannot chain `!` instantiations, so RegistryRepoFor!(CrmReg, M)!Connection
        // does not parse. Resolve the lookup into an alias first.
        alias RepoTpl = RegistryRepoFor!(CrmReg, M);
        return RepoTpl!Connection(conn);
    }
}


// --- README: "Splitting a registry across modules" --------------------------

// Each "module" declares the bindings for the models it owns...
// (the README calls this one Invoice; Product stands in here because it has no
// foreign key, so schemaSQL!MergedReg can run without the other module's tables)
alias BillingReg = Registry!(Bind!(Product, ModelRepo!Product));
// ...and the application assembles the whole.
alias MergedReg  = MergeRegistries!(CrmReg, BillingReg);


// Worth it when M is a template parameter — a generic CRUD endpoint, an
// import routine, an admin view — not when you could have written the type.
void deleteAny(M)(ref AppEnv env, int id) { env.repo!M.deleteById(id); }


unittest {
    auto c = makeConn();
    c.exec(`DROP TABLE IF EXISTS products`);
    c.exec(`DROP TABLE IF EXISTS res_partner`);

    // One schema from bindings declared in two places.
    c.exec(schemaSQL!MergedReg());

    // The lookup resolves through the merge, at compile time.
    static assert(__traits(isSame, RegistryRepoFor!(MergedReg, Partner), PartnerRepo));
    static assert(__traits(isSame, RegistryRepoFor!(MergedReg, Product), ModelRepo!Product));

    // The ordinary path: name the repository directly.
    auto partners = PartnerRepo!Connection(&c);

    auto seed  = Partner(0, "Acme", "acme@example.com", true);
    auto saved = partners.insert(seed);
    assert(saved.id > 0);

    auto dormant  = Partner(0, "Dormant", "d@example.com", false);
    auto dormantS = partners.insert(dormant);

    auto active = partners.findActive();
    assert(active.length == 1);
    assert(active[0].name == "Acme");

    // The same repository against a different context.
    c.transaction((ref Transaction tx) {
        auto p = Partner(0, "InTx", "tx@example.com", true);
        PartnerRepo!Transaction(&tx).insert(p);
    });
    assert(partners.findAll().length == 3);

    // The registry path: only needed where M is a template parameter.
    auto env = AppEnv(&c);
    deleteAny!Partner(env, dormantS.id);
    assert(partners.findById(dormantS.id).isNull);

    c.exec(`DROP TABLE IF EXISTS products`);
    c.exec(`DROP TABLE IF EXISTS res_partner`);
}

private Connection makeConn() {
    return Connection(
        dbname:   environment.get("POSTGRES_DB",       "peque-test"),
        user:     environment.get("POSTGRES_USER",     "peque"),
        password: environment.get("POSTGRES_PASSWORD", "peque"),
        host:     environment.get("POSTGRES_HOST",     "localhost"),
        port:     environment.get("POSTGRES_PORT",     "5432"),
    );
}

// The constraints example is DDL-only, but generating its SQL is not enough:
// @uniqueTogether/@indexTogether take column names as plain strings, so a name
// matching no column still produces a well-formed string. Executing it is what
// makes PostgreSQL check them.
unittest {
    auto c = makeConn();
    c.exec(`DROP TABLE IF EXISTS products`);
    c.exec(modelDDL!Product());
    c.exec(`DROP TABLE IF EXISTS products`);
}

unittest {
    auto c = makeConn();
    c.exec(`DROP TABLE IF EXISTS doc_partner_defaults`);
    c.exec(`DROP TABLE IF EXISTS res_partner`);
    c.exec(schemaSQL!DocReg());

    // --- README: "Registry and schema" (adding a column) ---
    c.exec(addColumnSQL!(Partner, "email")());
    c.exec(schemaSQL!DocReg());

    // --- README: "Repository CRUD" ---
    auto repo = Repository!(Partner, Connection)(&c);

    auto seed = Partner(0, "Acme", "acme@example.com", true);
    auto saved = repo.insert(seed);
    assert(saved.id > 0);

    auto found = repo.findById(saved.id);
    assert(!found.isNull);
    assert(repo.existsById(saved.id));
    assert(repo.findAll().length == 1);

    auto upd = found.get;
    upd.name = "Acme Ltd";
    repo.update(upd);

    // --- README: "QuerySet" ---
    auto active   = repo.query().where!"active"(true).all();
    auto ordered  = repo.query().orderBy!("name")().limit(10).all();
    auto count    = repo.query().where!"active"(true).count();
    auto anyLeft  = repo.query().exists();
    auto first    = repo.query().where!"name"("Acme Ltd").first();
    auto newest   = repo.query().distinctOn!"email".orderBy!("email", "-id").all();
    assert(active.length == 1 && ordered.length == 1 && newest.length == 1);
    assert(count == 1 && anyLeft && !first.isNull);

    // --- README: "select!DTO" ---
    PartnerSummary[] summaries = repo.query()
        .where!"active"(true)
        .select!PartnerSummary();
    assert(summaries.length == 1);
    assert(summaries[0].name == "Acme Ltd");

    // --- README: "Type-safe predicates" ---
    auto typed = repo.query()
        .where(F!(Partner, "active")(true) & F!(Partner, "name")("Acme Ltd"))
        .all();
    assert(typed.length == 1);

    // --- README: "Column defaults" ---
    auto defRepo = Repository!(PartnerWithDefaults, Connection)(&c);
    PartnerWithDefaults p;
    p.name = "Defaults";
    auto savedDef = defRepo.insert(p);
    assert(savedDef.active, "a D field initialiser is sent on every insert");
    assert(savedDef.createdAt.year >= 2020, "applyDefaults must run before insert");

    repo.deleteById(saved.id);
    c.exec(`DROP TABLE IF EXISTS doc_partner_defaults`);
    c.exec(`DROP TABLE IF EXISTS res_partner`);
}


// --- README: "Repository CRUD" (the conflict forms) ------------------------
//
// They need the unique email the README's comment asks for, which its Partner
// does not declare, so they run on a table of their own.

@model("doc_unique_partner")
struct UniquePartner {
    @primaryKey    int    id;
    @field         string name;
    @field @unique string email;
    @field         bool   active;
}

// The partial unique index example.
@model("doc_slug_doc")
struct SlugDoc {
    @primaryKey                               int    id;
    @field @uniqueIndex(where: "NOT deleted") string slug;
    @field                                    bool   deleted;
    @field                                    string title;
}

unittest {
    auto c = makeConn();
    c.exec(`DROP TABLE IF EXISTS doc_unique_partner`);
    c.exec(modelDDL!UniquePartner());
    auto repo = Repository!(UniquePartner, Connection)(&c);
    auto acme = UniquePartner(0, "Acme Corp", "info@acme.com", true);
    auto p = repo.insert(acme);

    auto saved = repo.upsert(p);
    auto saved2 = repo.upsert!"email"(p);

    Nullable!UniquePartner ins = repo.insert!(OnConflict.doNothing)(p);
    Nullable!UniquePartner ins2 = repo.insert!(OnConflict.doNothing,
                                               Target.columns!("email"))(p);
    assert(ins.isNull && ins2.isNull, "empty means already there");

    UniquePartner up = repo.insert!(OnConflict.doUpdate, Target.columns!("email"))(p);

    GetOrCreateResult!UniquePartner got = repo.getOrCreate!(Target.columns!("email"))(p);
    assert(!got.created);
    c.exec(`DROP TABLE IF EXISTS doc_unique_partner`);

    // PostgreSQL refuses an ON CONFLICT target it cannot infer when planning
    // the statement, so one call shows the predicate is there.
    c.exec(`DROP TABLE IF EXISTS doc_slug_doc`);
    c.exec(modelDDL!SlugDoc());
    auto docs = Repository!(SlugDoc, Connection)(&c);
    auto doc = SlugDoc(0, "intro", false, "Introduction");
    docs.upsert!"slug"(doc);
    c.exec(`DROP TABLE IF EXISTS doc_slug_doc`);
}


// --- README: "Identifier quoting" -------------------------------------------

// Compile-time only: the reserved-words suite owns the "order" table at
// runtime, so this checks the documented shape without racing it.
@model("order")
struct DocOrder {
    @primaryKey int    id;
    @field      string check;
    @field      int    end;
}

unittest {
    import std.algorithm.searching: canFind;
    enum ddl = modelDDL!DocOrder();
    static assert(ddl.canFind(`CREATE TABLE IF NOT EXISTS "order"`), ddl);
    static assert(ddl.canFind(`"check" TEXT`), ddl);
    static assert(ddl.canFind(`"end" INTEGER`), ddl);
}


// --- README: "Relations" ----------------------------------------------------

@model("doc_tag")
struct Tag {
    @primaryKey int    id;
    @field      string name;
}

@model("doc_res_partner")
struct RelPartner {
    @primaryKey int       id;
    @field      string    name;
    @field      bool      active;

    @one2many!(RelInvoice, "partnerId") RelInvoice[] invoices;
    @many2many!(Tag, "doc_partner_tag_rel", "partner_id", "tag_id") Tag[] tags;
    @many2many!(DocGroup, DocPartnerGroup) DocGroup[] groups;
}

// The README's Nullable!(T[]) declaration, and Junction.external: this side
// reads a junction another declaration creates.
@model("doc_res_partner")
struct RelPartnerNullable {
    @primaryKey int id;
    @many2many!(Tag, "doc_partner_tag_rel", "partner_id", "tag_id", Junction.external)
    Nullable!(Tag[]) tags;
}

// The README's junction-model form: keys inferred from the two @many2one fields.
@model("doc_group")
struct DocGroup {
    @primaryKey int    id;
    @field      string name;
}

@model("doc_partner_group_rel")
@uniqueTogether!("partnerId", "groupId")
@indexTogether!("groupId", "partnerId")
struct DocPartnerGroup {
    @primaryKey                               int id;
    @many2one!(RelPartner, OnDelete.cascade)  int partnerId;
    @many2one!(DocGroup,   OnDelete.cascade)  int groupId;
}

@model("doc_account_invoice")
struct RelInvoice {
    @primaryKey           int                 id;
    @field                string              number;
    @many2one!(RelPartner) Nullable!int       partnerId;
    @related              Nullable!RelPartner partner;
}

// Two FKs to the same table: each @related must name its backing field.
@model("doc_shipment")
struct Shipment {
    @primaryKey                   int                 id;
    @field                        string              code;
    @many2one!(RelPartner)        Nullable!int        invoiceAddressId;
    @related("invoiceAddressId")  Nullable!RelPartner invoiceAddress;
    @many2one!(RelPartner)        Nullable!int        deliveryAddressId;
    @related("deliveryAddressId") Nullable!RelPartner deliveryAddress;
}

alias RelReg = Registry!(
    Bind!(Tag,             ModelRepo!Tag),
    Bind!(DocGroup,        ModelRepo!DocGroup),
    Bind!(RelPartner,      ModelRepo!RelPartner),
    Bind!(DocPartnerGroup, ModelRepo!DocPartnerGroup),
    Bind!(RelInvoice,      ModelRepo!RelInvoice),
    Bind!(Shipment,        ModelRepo!Shipment),
);

unittest {
    auto c = makeConn();
    c.exec(`DROP TABLE IF EXISTS doc_partner_group_rel`);
    c.exec(`DROP TABLE IF EXISTS doc_group`);
    c.exec(`DROP TABLE IF EXISTS doc_partner_tag_rel`);
    c.exec(`DROP TABLE IF EXISTS doc_shipment`);
    c.exec(`DROP TABLE IF EXISTS doc_account_invoice`);
    c.exec(`DROP TABLE IF EXISTS doc_res_partner`);
    c.exec(`DROP TABLE IF EXISTS doc_tag`);
    c.exec(schemaSQL!RelReg());   // creates doc_partner_tag_rel too

    auto partnerRepo = Repository!(RelPartner, Connection)(&c);
    auto invoiceRepo = Repository!(RelInvoice, Connection)(&c);
    auto tagRepo     = Repository!(Tag, Connection)(&c);

    RelPartner acme; acme.name = "Acme"; acme.active = true;
    auto saved = partnerRepo.insert(acme);
    auto tagSeed = Tag(0, "vip");           // insert takes ref M, so an lvalue
    auto tag     = tagRepo.insert(tagSeed);
    c.execParams(`INSERT INTO doc_partner_tag_rel VALUES ($1, $2)`, saved.id, tag.id);

    RelInvoice inv; inv.number = "INV-001"; inv.partnerId = saved.id.nullable;
    invoiceRepo.insert(inv);
    RelInvoice orphan; orphan.number = "INV-ORPHAN";   // NULL FK
    invoiceRepo.insert(orphan);

    // load! — one query, LEFT JOIN
    auto invoices = invoiceRepo.query()
        .load!"partner"()
        .where!"number"("INV-001")
        .all();
    assert(invoices.length == 1);
    assert(!invoices[0].partner.isNull);
    assert(invoices[0].partner.get.name == "Acme");

    // LEFT JOIN, so a NULL FK still yields the row with a null relation.
    auto all = invoiceRepo.query().load!"partner"().all();
    assert(all.length == 2, "LEFT JOIN must keep the NULL-FK row");

    // Relation paths work with or without load!
    assert(invoiceRepo.query().where(F!"partner.name"("Acme")).all().length == 1);
    assert(invoiceRepo.query().orderBy(F!"partner.name".asc).all().length == 2);

    // prefetch! — a second query, no row multiplication
    auto partners = partnerRepo.query()
        .where!"active"(true)
        .prefetch!"invoices"()
        .prefetch!"tags"()
        .all();
    assert(partners.length == 1);
    assert(partners[0].invoices.length == 1);
    assert(partners[0].tags.length == 1);
    assert(partners[0].tags[0].name == "vip");

    // links! — writing a many-to-many
    auto l = partnerRepo.links!"tags"(saved.id);
    auto goldSeed = Tag(0, "gold");
    auto gold = tagRepo.insert(goldSeed);
    assert(l.add([gold.id]) == 1);
    assert(l.add([gold.id]) == 0, "a repeat inserts nothing");
    auto change = l.set([tag.id]);
    assert(change.removed == [gold.id] && change.added.length == 0 && change.changed);
    assert(!l.set([tag.id]).changed);

    auto golds = tagRepo.query().where!"name"("gold").asSubquery!"id"();
    assert(l.within(golds).set([]).removed.length == 0, "vip is outside the universe");
    assert(l.add(golds) == 1);
    assert(l.remove(golds) == 1);
    assert(l.clear() == 1);

    // Raw SQL ORDER BY: the escape hatch for an expression.
    assert(tagRepo.query().orderByRaw("lower(name), id DESC").all()[0].name == "gold");

    auto nullable_ = Repository!(RelPartnerNullable, Connection)(&c).query().all();
    assert(nullable_.length == 1 && nullable_[0].tags.isNull, "not prefetched: null");

    // The junction-model form: written and read through the model's own columns.
    auto groupRepo = Repository!(DocGroup, Connection)(&c);
    DocGroup staff; staff.name = "staff";
    auto g = groupRepo.insert(staff);
    assert(partnerRepo.links!"groups"(saved.id).add([g.id]) == 1);
    assert(partnerRepo.query().prefetch!"groups".all()[0].groups[0].name == "staff");

    // Affecting the whole table is spelled out.
    immutable nTags = tagRepo.query().count();
    assert(tagRepo.query().where(Predicate.all).delete_() == nTags);

    // Two FKs to one table, disambiguated by @related("field").
    auto shipRepo = Repository!(Shipment, Connection)(&c);
    Shipment sh; sh.code = "SH-1";
    sh.invoiceAddressId  = saved.id.nullable;
    sh.deliveryAddressId = saved.id.nullable;
    shipRepo.insert(sh);
    auto ships = shipRepo.query().load!"invoiceAddress"().all();
    assert(ships.length == 1 && !ships[0].invoiceAddress.isNull);

    c.exec(`DROP TABLE IF EXISTS doc_partner_group_rel`);
    c.exec(`DROP TABLE IF EXISTS doc_group`);
    c.exec(`DROP TABLE IF EXISTS doc_partner_tag_rel`);
    c.exec(`DROP TABLE IF EXISTS doc_shipment`);
    c.exec(`DROP TABLE IF EXISTS doc_account_invoice`);
    c.exec(`DROP TABLE IF EXISTS doc_res_partner`);
    c.exec(`DROP TABLE IF EXISTS doc_tag`);
}


// --- README: expression assignments in the QuerySet section -----------------

@model("doc_expr_job")
struct DocExprJob {
    @primaryKey int    id;
    @field      string state;
    @field      int    attempts;
    @field      int    backoff;
}

unittest {
    auto c = makeConn();
    c.exec(`DROP TABLE IF EXISTS doc_expr_job`);
    c.exec(modelDDL!DocExprJob());

    auto repo = Repository!(DocExprJob, Connection)(&c);
    DocExprJob j; j.state = "queued"; j.attempts = 0; j.backoff = 100;
    repo.insert(j);

    repo.query().where!"state"("queued")
        .set!"attempts"(F!"attempts" + 1)
        .set!"backoff"((F!"backoff" + 10) * 2)
        .update();

    long claimed = repo.query().where!"state"("queued")
        .setRaw!"attempts"("attempts + 1")
        .setRaw!"backoff"("LEAST(backoff * $1, $2)", 4, 3600)
        .update();

    assert(claimed == 1);
    auto got = repo.query().all()[0];
    assert(got.attempts == 2);                 // +1 then +1
    assert(got.backoff == 880);                // (100+10)*2 = 220, then LEAST(880, 3600)

    c.exec(`DROP TABLE IF EXISTS doc_expr_job`);
}


// --- README: "Time zones" ---------------------------------------------------

@model("doc_tz_visit")
struct DocVisit {
    @primaryKey int     id;
    @field      int     userId;
    @field      SysTime createdAt;
}

@autoHydrate
struct DayCount { DateTime localDay; long n; }

unittest {
    auto c = makeConn();
    c.exec(`DROP TABLE IF EXISTS doc_tz_visit`);
    c.exec(modelDDL!DocVisit());

    auto repo = Repository!(DocVisit, Connection)(&c);

    // Two visits three hours apart around the Kyiv midnight boundary: 21:30 UTC
    // is already the next local day at +03, so a UTC-based grouping would put
    // both on the 26th and be wrong for this user.
    foreach (ts; [SysTime(DateTime(2026, 8, 26, 20, 30, 0), UTC()),
                  SysTime(DateTime(2026, 8, 26, 21, 30, 0), UTC())]) {
        DocVisit v; v.userId = 7; v.createdAt = ts;
        repo.insert(v);
    }

    // groupByRaw! puts the expression in both GROUP BY and the SELECT list.
    auto rows = repo.query()
        .where!"userId"(7)
        .groupByRaw!("localDay",
                     `date_trunc('day', _m.created_at AT TIME ZONE 'Europe/Kyiv')`)
        .annotate!("n", "COUNT(*)")
        .orderBy("local_day")
        .select!DayCount();

    assert(rows.length == 2);
    assert(rows[0].localDay == DateTime(2026, 8, 26, 0, 0, 0) && rows[0].n == 1);
    assert(rows[1].localDay == DateTime(2026, 8, 27, 0, 0, 0) && rows[1].n == 1);

    // The same question with the zone as a runtime value: bound, not spliced.
    auto viaParams = c.execParams(`
        SELECT date_trunc('day', created_at AT TIME ZONE $1) AS local_day,
               count(*)                                      AS n
          FROM doc_tz_visit
         WHERE user_id = $2
         GROUP BY 1 ORDER BY 1`, "Europe/Kyiv", 7).as!(DayCount[]);
    assert(viaParams == rows);

    c.exec(`DROP TABLE IF EXISTS doc_tz_visit`);
}
