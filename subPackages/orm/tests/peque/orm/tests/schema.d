/** Tests for peque:orm schema SQL generation (schemaSQL / modelDDL).
  *
  * Covers:
  *  - Default type mapping for all supported D types
  *  - @primaryKey → SERIAL / BIGSERIAL
  *  - NOT NULL for non-Nullable fields, absent for Nullable!T fields
  *  - @pgType override (verbatim type, no SERIAL substitution)
  *  - @many2one → REFERENCES target_table(pk_col)
  *  - Nullable @many2one → no NOT NULL before REFERENCES
  *  - @many2one with OnDelete → ON DELETE CASCADE / RESTRICT / SET NULL / SET DEFAULT
  *  - @unique → UNIQUE on column
  *  - @check → CHECK (expr) on column
  *  - @pgDefault → DEFAULT expr on column
  *  - @pgNotNull → NOT NULL on Nullable field
  *  - @uniqueTogether → table-level UNIQUE (col1, col2)
  *  - @checkConstraint → table-level CONSTRAINT name CHECK (expr)
  *  - @index / @index(where:) → CREATE INDEX, partial index
  *  - @uniqueIndex / @uniqueIndex(where:) → CREATE UNIQUE INDEX, partial
  *  - @ginIndex / @gistIndex / @hashIndex → USING gin/gist/hash
  *  - @indexTogether / @uniqueIndexTogether → multi-column indexes
  *  - @pgType may not contradict the D type about time zones
  *  - custom type with pgType → exactly that catalog type
  *  - schemaSQL!Reg — all models concatenated
  *  - End-to-end: execute generated SQL, insert via ORM, verify round-trip
  **/
module peque.orm.tests.schema;

private import std.conv: to;
private import std.datetime: DateTime, SysTime, Date;
private import std.json: JSONValue;
private import std.process: environment;
private import std.string: indexOf;
private import std.typecons: Nullable;
private import std.uuid: UUID;

private import peque.connection: Connection;
private import peque.pg_type: PGType;
private import peque.model:
    model, field, primaryKey, many2one, related, pgType, OnDelete,
    unique, check, pgDefault, pgNotNull,
    uniqueTogether, checkConstraint,
    index, uniqueIndex, ginIndex, gistIndex, hashIndex,
    indexTogether, uniqueIndexTogether;
private import peque.orm;


// ---------------------------------------------------------------------------
// Test models — basic type mapping
// ---------------------------------------------------------------------------

@model("schema_authors")
struct Author {
    @primaryKey               int    id;
    @field                    string name;
    @field                    bool   active;
    @field                    long   views;
    @field  Nullable!string   bio;
}

@model("schema_articles")
struct Article {
    @primaryKey                    int     id;
    @field                         string  title;
    @field                         double  rating;
    @field                         int     wordCount;
    @many2one!(Author)             int     authorId;
    @many2one!(Author) Nullable!int editorId;
    @field @pgType("VARCHAR(10)")  string  status;
}

alias SchemaReg = Registry!(
    Bind!(Author,  ModelRepo!Author),
    Bind!(Article, ModelRepo!Article),
);


// ---------------------------------------------------------------------------
// Test models — constraints and indexes
// ---------------------------------------------------------------------------

@model("schema_categories")
struct Category {
    @primaryKey int    id;
    @field      string name;
}

@model("schema_products")
@uniqueTogether!("name", "sku")
@checkConstraint("chk_price_positive", "price > 0")
@indexTogether!("categoryId", "active")
struct Product {
    @primaryKey                                                 int          id;
    @field @unique @index                                       string       sku;
    @field                                                      string       name;
    @field @pgDefault("true")                                   bool         active;
    @field @check("price > 0")                                  double       price;
    @field @pgDefault("0")                                      int          stock;
    @field @pgDefault("0") @pgNotNull                           Nullable!int reserved;
    @many2one!(Category, OnDelete.cascade)                      int          categoryId;
    @many2one!(Category, OnDelete.setNull)          Nullable!int altCategoryId;
    @field @uniqueIndex                                         string       slug;
}

alias ConstraintReg = Registry!(
    Bind!(Category, ModelRepo!Category),
    Bind!(Product,  ModelRepo!Product),
);


// ---------------------------------------------------------------------------
// Helpers
// ---------------------------------------------------------------------------

private Connection makeConn() {
    return Connection(
        dbname:   environment.get("POSTGRES_DB",       "peque-test"),
        user:     environment.get("POSTGRES_USER",     "peque"),
        password: environment.get("POSTGRES_PASSWORD", "peque"),
        host:     environment.get("POSTGRES_HOST",     "localhost"),
        port:     environment.get("POSTGRES_PORT",     "5432"),
    );
}

// Quote-insensitive substring check. Every identifier peque emits is now
// double-quoted unconditionally; these tests are about type mapping and
// constraint generation, so they match against the DDL with quotes stripped.
// The quoting rule itself is pinned by _sqlIdent's unit tests and end-to-end by
// peque.orm.tests.reserved_words.
private bool contains(string haystack, string needle) {
    string bare;
    foreach (char c; haystack) if (c != '"') bare ~= c;
    return bare.indexOf(needle) >= 0;
}


// ---------------------------------------------------------------------------
// Basic type mapping
// ---------------------------------------------------------------------------

unittest {
    enum ddl = modelDDL!Author();

    assert(ddl.contains("CREATE TABLE IF NOT EXISTS schema_authors"));
    assert(ddl.contains("id SERIAL PRIMARY KEY"));
    assert(ddl.contains("name TEXT NOT NULL"));
    assert(ddl.contains("active BOOLEAN NOT NULL"));
    assert(ddl.contains("views BIGINT NOT NULL"));
    assert(ddl.contains("bio TEXT"));
    assert(!ddl.contains("bio TEXT NOT NULL"));
}


// ---------------------------------------------------------------------------
// BIGSERIAL primary key (long field)
// ---------------------------------------------------------------------------

@model("schema_counters")
struct Counter {
    @primaryKey long   id;
    @field      string label;
}

unittest {
    enum ddl = modelDDL!Counter();
    assert(ddl.contains("id BIGSERIAL PRIMARY KEY"));
    assert(ddl.contains("label TEXT NOT NULL"));
}

unittest {
    enum ddl = modelDDL!Article();

    assert(ddl.contains("CREATE TABLE IF NOT EXISTS schema_articles"));
    assert(ddl.contains("id SERIAL PRIMARY KEY"));
    assert(ddl.contains("rating DOUBLE PRECISION NOT NULL"));
    assert(ddl.contains("word_count INTEGER NOT NULL"));
    assert(ddl.contains("author_id INTEGER NOT NULL REFERENCES schema_authors(id)"));
    assert(ddl.contains("editor_id INTEGER REFERENCES schema_authors(id)"));
    assert(!ddl.contains("editor_id INTEGER NOT NULL"));
    assert(ddl.contains("status VARCHAR(10) NOT NULL"));
}


// ---------------------------------------------------------------------------
// @many2one OnDelete
// ---------------------------------------------------------------------------

unittest {
    enum ddl = modelDDL!Product();

    // cascade
    assert(ddl.contains(
        "category_id INTEGER NOT NULL REFERENCES schema_categories(id) ON DELETE CASCADE"));

    // setNull — no NOT NULL, with ON DELETE SET NULL
    assert(ddl.contains(
        "alt_category_id INTEGER REFERENCES schema_categories(id) ON DELETE SET NULL"));
    assert(!ddl.contains("alt_category_id INTEGER NOT NULL"));
}

// setNull on non-Nullable field must be a compile-time error — tested via
// static assert in _buildColDef; not repeated here since it would break compilation.


// ---------------------------------------------------------------------------
// Column constraints: @unique, @check, @pgDefault, @pgNotNull
// ---------------------------------------------------------------------------

unittest {
    enum ddl = modelDDL!Product();

    // @unique → UNIQUE
    assert(ddl.contains("sku TEXT NOT NULL UNIQUE"));

    // @check → CHECK (price > 0) inline
    assert(ddl.contains("CHECK (price > 0)"));

    // @pgDefault on non-nullable bool
    assert(ddl.contains("active BOOLEAN NOT NULL DEFAULT true"));

    // @pgDefault on non-nullable int
    assert(ddl.contains("stock INTEGER NOT NULL DEFAULT 0"));

    // @pgDefault + @pgNotNull on Nullable!int — NOT NULL comes before DEFAULT
    assert(ddl.contains("reserved INTEGER NOT NULL DEFAULT 0"));
}


// ---------------------------------------------------------------------------
// Table constraints: @uniqueTogether, @checkConstraint
// ---------------------------------------------------------------------------

unittest {
    enum ddl = modelDDL!Product();

    // @uniqueTogether!("name", "sku")
    assert(ddl.contains("UNIQUE (name, sku)"));

    // @checkConstraint("chk_price_positive", "price > 0")
    assert(ddl.contains("CONSTRAINT chk_price_positive CHECK (price > 0)"));
}


// ---------------------------------------------------------------------------
// Index DDL: @index, @uniqueIndex, @indexTogether
// ---------------------------------------------------------------------------

unittest {
    enum ddl = modelDDL!Product();

    // @index on sku
    assert(ddl.contains("CREATE INDEX IF NOT EXISTS idx_schema_products_sku ON schema_products (sku);"));

    // @uniqueIndex on slug
    assert(ddl.contains("CREATE UNIQUE INDEX IF NOT EXISTS uniq_schema_products_slug ON schema_products (slug);"));

    // @indexTogether!("categoryId", "active") on model
    assert(ddl.contains("CREATE INDEX IF NOT EXISTS idx_schema_products_category_id_active ON schema_products (category_id, active);"));
}


// ---------------------------------------------------------------------------
// Test models — index enhancements
// ---------------------------------------------------------------------------

@model("schema_posts")
@uniqueIndexTogether!("authorId", "slug")
@(indexTogether!("authorId", "publishedAt")(where: "published = true"))
struct Post {
    @primaryKey                                      int             id;
    @field @index                                    int             authorId;
    @field @index(where: "published = true")         string          slug;
    @field @uniqueIndex                              string          externalId;
    @field @uniqueIndex(where: "deleted_at IS NULL") string          code;
    @field @ginIndex                                 JSONValue       metadata;
    @field @hashIndex                                string          sessionToken;
    @field                                           bool             published;
    @field                                           Nullable!DateTime publishedAt;
    @field                                           Nullable!string  deletedAt;
}


// ---------------------------------------------------------------------------
// Index enhancements: DDL checks
// ---------------------------------------------------------------------------

unittest {
    enum ddl = modelDDL!Post();

    // @index (plain) — btree, no USING clause
    assert(ddl.contains(
        "CREATE INDEX IF NOT EXISTS idx_schema_posts_author_id ON schema_posts (author_id);"));

    // @index(where:) — partial index
    assert(ddl.contains(
        "CREATE INDEX IF NOT EXISTS idx_schema_posts_slug ON schema_posts (slug) WHERE published = true;"));

    // @uniqueIndex (plain)
    assert(ddl.contains(
        "CREATE UNIQUE INDEX IF NOT EXISTS uniq_schema_posts_external_id ON schema_posts (external_id);"));

    // @uniqueIndex(where:) — partial unique index
    assert(ddl.contains(
        "CREATE UNIQUE INDEX IF NOT EXISTS uniq_schema_posts_code ON schema_posts (code) WHERE deleted_at IS NULL;"));

    // @ginIndex — USING gin, no UNIQUE (on JSONB metadata column)
    assert(ddl.contains(
        "CREATE INDEX IF NOT EXISTS gin_schema_posts_metadata ON schema_posts USING gin (metadata);"));

    // @hashIndex — USING hash
    assert(ddl.contains(
        "CREATE INDEX IF NOT EXISTS hash_schema_posts_session_token ON schema_posts USING hash (session_token);"));

    // @uniqueIndexTogether — CREATE UNIQUE INDEX, multi-column
    assert(ddl.contains(
        "CREATE UNIQUE INDEX IF NOT EXISTS uniq_schema_posts_author_id_slug ON schema_posts (author_id, slug);"));

    // @indexTogether(where:) — partial multi-column index
    assert(ddl.contains(
        "CREATE INDEX IF NOT EXISTS idx_schema_posts_author_id_published_at ON schema_posts (author_id, published_at) WHERE published = true;"));
}


// ---------------------------------------------------------------------------
// Index enhancements: end-to-end (PostgreSQL accepts generated SQL)
// ---------------------------------------------------------------------------

unittest {
    auto c = makeConn();
    c.exec("DROP TABLE IF EXISTS schema_posts;");
    enum sql = modelDDL!Post();
    c.exec(sql);   // must not throw

    auto repo = Repository!(Post, Connection)(&c);
    import std.json: parseJSON;
    auto p = Post(0, 1, "hello-world", "ext-001", "CODE-1",
                  parseJSON(`{}`), "tok-x", false,
                  Nullable!DateTime.init, Nullable!string.init);
    auto inserted = repo.insert(p);
    assert(inserted.id >= 1);
    assert(inserted.slug == "hello-world");
}


// ---------------------------------------------------------------------------
// Foreign-key columns are indexed unless an index already serves them
// ---------------------------------------------------------------------------

@model("schema_fk_owner")
struct FkOwner {
    @primaryKey int id;
}

@model("schema_fk_cover")
@uniqueTogether!("pairLead", "pairTail")
@indexTogether!("groupLead", "other")
struct FkCover {
    @primaryKey                                       int          id;
    @many2one!FkOwner                                 int          plain;
    @many2one!FkOwner                                 Nullable!int nullablePlain;
    @many2one!FkOwner @unique                         int          uniqueFk;
    @many2one!FkOwner @index                          int          indexed;
    @many2one!FkOwner @uniqueIndex                    int          uniqIndexed;
    @many2one!FkOwner @index(name: "fk_cover_named")  int          named;
    @many2one!FkOwner                                 int          pairLead;
    @many2one!FkOwner                                 int          pairTail;
    @many2one!FkOwner                                 int          groupLead;
    @field                                            int          other;
    @many2one!FkOwner @hashIndex                      int          hashed;
    @many2one!FkOwner @uniqueIndex(where: "partial_uniq > 0") int  partialUniq;
}

// Occurrences of `needle` in the DDL, quotes stripped as in contains().
private size_t countOf(string haystack, string needle) {
    import std.algorithm.searching: count;
    string bare;
    foreach (char c; haystack) if (c != '"') bare ~= c;
    return bare.count(needle);
}

unittest {
    enum ddl = modelDDL!FkCover();
    enum t = "schema_fk_cover";

    // No index leads with the column: the default one is made, named as
    // @index would name it.
    foreach (col; ["plain", "nullable_plain", "pair_tail"])
        assert(ddl.contains("CREATE INDEX IF NOT EXISTS idx_" ~ t ~ "_" ~ col ~
                            " ON " ~ t ~ " (" ~ col ~ ");"), col ~ "\n" ~ ddl);

    // A UNIQUE constraint or a leading column of a non-partial btree index
    // already serves the lookup: no second index.
    foreach (col; ["unique_fk", "pair_lead"])
        assert(!ddl.contains("ON " ~ t ~ " (" ~ col ~ ")"), col ~ "\n" ~ ddl);
    assert(!ddl.contains("ON " ~ t ~ " (group_lead);"), ddl);
    foreach (col; ["indexed", "uniq_indexed", "named"])
        assert(ddl.countOf("ON " ~ t ~ " (" ~ col ~ ");") == 1, col ~ "\n" ~ ddl);
    assert(ddl.contains("fk_cover_named ON " ~ t ~ " (named);"), ddl);

    // A hash index and a partial index do not serve every FK lookup, so the
    // btree is made beside them.
    assert(ddl.contains("hash_" ~ t ~ "_hashed ON " ~ t ~ " USING hash (hashed);"), ddl);
    assert(ddl.contains("idx_" ~ t ~ "_hashed ON " ~ t ~ " (hashed);"), ddl);
    assert(ddl.contains("idx_" ~ t ~ "_partial_uniq ON " ~ t ~ " (partial_uniq);"), ddl);
}

// What PostgreSQL itself reports: after modelDDL, every foreign key's column
// leads a non-partial btree index on its table.
unittest {
    auto c = makeConn();
    // Every table that references schema_fk_owner goes first.
    c.exec("DROP TABLE IF EXISTS schema_fk_cover, schema_addcol, schema_fk_owner;");
    c.exec(modelDDL!FkOwner());
    c.exec(modelDDL!FkCover());
    auto unindexed = c.exec(`
        SELECT a.attname
          FROM pg_constraint k
          JOIN pg_attribute a ON a.attrelid = k.conrelid AND a.attnum = k.conkey[1]
         WHERE k.conrelid = 'schema_fk_cover'::regclass AND k.contype = 'f'
           AND NOT EXISTS (
                 SELECT 1
                   FROM pg_index i
                   JOIN pg_class ic ON ic.oid = i.indexrelid
                   JOIN pg_am am ON am.oid = ic.relam
                  WHERE i.indrelid = k.conrelid AND i.indkey[0] = k.conkey[1]
                    AND i.indpred IS NULL AND am.amname = 'btree')
         ORDER BY 1`);
    string[] cols;
    foreach (i; 0 .. unindexed.ntuples) cols ~= unindexed.getValue!string(i, 0);
    assert(cols.length == 0, "foreign keys without an index: " ~ cols.to!string);
}

// The default index is named like any other, so a name past PostgreSQL's
// 63-byte limit is refused; an explicit @index(name:) on the field covers the
// column and so replaces the default.
@model("schema_fk_long_table_name_for_the_identifier_limit")
struct FkLong {
    @primaryKey int id;
    @many2one!FkOwner int ownerOfThisRow;
}

@model("schema_fk_long_table_name_for_the_identifier_limit")
struct FkLongNamed {
    @primaryKey int id;
    @many2one!FkOwner @index(name: "idx_fk_long_owner") int ownerOfThisRow;
}

// A partial @index on the column does not cover it, and the default index
// would take the same derived name: the collision is refused, and naming the
// partial index resolves it.
@model("schema_fk_partial")
struct FkPartial {
    @primaryKey int id;
    @many2one!FkOwner @index(where: "owner_id > 0") int ownerId;
}

@model("schema_fk_partial")
struct FkPartialNamed {
    @primaryKey int id;
    @many2one!FkOwner @index(where: "owner_id > 0", name: "idx_fk_partial_positive") int ownerId;
}

unittest {
    static assert(!__traits(compiles, { enum d = modelDDL!FkLong(); }));
    enum named = modelDDL!FkLongNamed();
    assert(named.countOf("(owner_of_this_row);") == 1, named);

    static assert(!__traits(compiles, { enum d = modelDDL!FkPartial(); }));
    enum partial = modelDDL!FkPartialNamed();
    assert(partial.contains("idx_fk_partial_positive ON schema_fk_partial (owner_id) WHERE owner_id > 0;"), partial);
    assert(partial.contains("idx_schema_fk_partial_owner_id ON schema_fk_partial (owner_id);"), partial);
}


// ---------------------------------------------------------------------------
// addColumnSQL: one field's column, for a migration
// ---------------------------------------------------------------------------

@model("schema_addcol")
struct AddColV1 {
    @primaryKey int    id;
    @field      string name;
}

@model("schema_addcol")
struct AddColV2 {
    @primaryKey                                int              id;
    @field                                     string           name;
    @field                                     Nullable!string  note;
    @field @pgDefault("0") @check("hits >= 0") int              hits;
    @field("ext_code") @unique                 Nullable!string  externalCode;
    @many2one!(FkOwner, OnDelete.setNull)      Nullable!int     ownerId;
    @related("ownerId")                        Nullable!FkOwner owner;
    @field @index                              Nullable!int     rank;
}

unittest {
    assert(addColumnSQL!(AddColV2, "note")() ==
        `ALTER TABLE "schema_addcol" ADD COLUMN IF NOT EXISTS "note" TEXT;`);

    // A D field name that is a column. Not its column name, not a relation
    // field, not a name the model lacks.
    static assert( __traits(compiles, addColumnSQL!(AddColV2, "externalCode")()));
    static assert(!__traits(compiles, addColumnSQL!(AddColV2, "ext_code")()));
    static assert(!__traits(compiles, addColumnSQL!(AddColV2, "owner")()));
    static assert(!__traits(compiles, addColumnSQL!(AddColV2, "missing")()));

    // A name that is one field's D name and another field's column is refused.
    static assert( __traits(compiles, addColumnSQL!(AddColAmbiguous, "renamed")()));
    static assert(!__traits(compiles, addColumnSQL!(AddColAmbiguous, "label")()));
}

@model("schema_addcol_ambiguous")
struct AddColAmbiguous {
    @primaryKey       int    id;
    @field("label2")  string label;
    @field("label")   string renamed;
}

// A table upgraded with addColumnSQL, then modelDDL for its indexes, matches
// one created by modelDDL: columns, constraints with their names, indexes.
unittest {
    auto c = makeConn();

    string[] catalog() {
        string[] r;
        foreach (q; [
            `SELECT column_name || ' ' || data_type || ' ' || is_nullable || ' ' ||
                    coalesce(column_default, '')
               FROM information_schema.columns
              WHERE table_name = 'schema_addcol' ORDER BY 1`,
            `SELECT conname || ' ' || pg_get_constraintdef(oid) FROM pg_constraint
              WHERE conrelid = 'schema_addcol'::regclass ORDER BY 1`,
            `SELECT indexdef FROM pg_indexes WHERE tablename = 'schema_addcol' ORDER BY 1`]) {
            auto res = c.exec(q);
            foreach (i; 0 .. res.ntuples) r ~= res.getValue!string(i, 0);
        }
        return r;
    }

    c.exec("DROP TABLE IF EXISTS schema_addcol;");
    c.exec(modelDDL!FkOwner());
    c.exec(modelDDL!AddColV2());
    auto fresh = catalog();

    c.exec("DROP TABLE schema_addcol;");
    c.exec(modelDDL!AddColV1());
    c.exec("INSERT INTO schema_addcol (name) VALUES ('kept')");
    static foreach (f; ["note", "hits", "externalCode", "ownerId", "rank"])
        c.exec(addColumnSQL!(AddColV2, f)());
    c.exec(modelDDL!AddColV2());
    assert(catalog() == fresh, catalog().to!string ~ "\n" ~ fresh.to!string);

    // Running the migration again changes nothing.
    static foreach (f; ["note", "hits", "externalCode", "ownerId", "rank"])
        c.exec(addColumnSQL!(AddColV2, f)());
    assert(catalog() == fresh);

    // The row from before the upgrade reads back through the new model.
    auto rows = Repository!(AddColV2, Connection)(&c).findAll();
    assert(rows.length == 1 && rows[0].name == "kept" && rows[0].hits == 0 &&
           rows[0].note.isNull && rows[0].ownerId.isNull);
}


// ---------------------------------------------------------------------------
// Custom type with pgType → exactly that catalog type
// ---------------------------------------------------------------------------

// The two oids whose names SQL's grammar reads as another type when unquoted:
// CHAR as character(1), BIT as bit(1).
struct InternalChar {
    string c;
    enum pgType = PGType.CHAR;
    string toPGText() const { return c; }
}

struct Bits {
    string bits;
    enum pgType = PGType.BIT;
    string toPGText() const { return bits; }
}

@model("schema_oid_cols")
struct OidCols {
    @primaryKey int          id;
    @field      InternalChar flag;
    @field      Bits         mask;
}

unittest {
    auto c = makeConn();
    c.exec("DROP TABLE IF EXISTS schema_oid_cols;");
    c.exec(modelDDL!OidCols());
    auto res = c.exec(
        "SELECT atttypid::int, atttypmod FROM pg_attribute " ~
        "WHERE attrelid = 'schema_oid_cols'::regclass " ~
        "AND attname IN ('flag', 'mask') ORDER BY attname").ensureQueryOk;
    // flag: "char", no length.
    assert(res[0][0].get!int == PGType.CHAR, res[0][0].get!string);
    assert(res[0][1].get!int == -1, res[0][1].get!string);
    // mask: bit of any length, not bit(1).
    assert(res[1][0].get!int == PGType.BIT, res[1][0].get!string);
    assert(res[1][1].get!int == -1, res[1][1].get!string);
}


// ---------------------------------------------------------------------------
// schemaSQL — all models present in output
// ---------------------------------------------------------------------------

unittest {
    enum sql = schemaSQL!SchemaReg();
    assert(sql.contains("CREATE TABLE IF NOT EXISTS schema_authors"));
    assert(sql.contains("CREATE TABLE IF NOT EXISTS schema_articles"));
    assert(sql.indexOf("schema_authors") < sql.indexOf("schema_articles"));
}

unittest {
    enum sql = schemaSQL!ConstraintReg();
    assert(sql.contains("CREATE TABLE IF NOT EXISTS schema_categories"));
    assert(sql.contains("CREATE TABLE IF NOT EXISTS schema_products"));
    // categories must appear before products (FK dependency)
    assert(sql.indexOf("schema_categories") < sql.indexOf("schema_products"));
}


// ---------------------------------------------------------------------------
// End-to-end: basic models
// ---------------------------------------------------------------------------

unittest {
    auto c = makeConn();
    c.exec("DROP TABLE IF EXISTS schema_articles; DROP TABLE IF EXISTS schema_authors;");

    enum sql = schemaSQL!SchemaReg();
    c.exec(sql);

    auto authorRepo  = Repository!(Author,  Connection)(&c);
    auto articleRepo = Repository!(Article, Connection)(&c);

    auto a = Author(0, "Ada", true, 100, Nullable!string.init);
    auto inserted = authorRepo.insert(a);
    assert(inserted.id >= 1);
    assert(inserted.name == "Ada");

    auto art = Article(0, "Hello", 4.5, 500, inserted.id,
                       Nullable!int.init, "draft");
    auto insertedArt = articleRepo.insert(art);
    assert(insertedArt.id >= 1);
    assert(insertedArt.authorId == inserted.id);
    assert(insertedArt.editorId.isNull);
    assert(insertedArt.status == "draft");

    auto found = authorRepo.findById(inserted.id).get;
    assert(found.name == "Ada");
    assert(found.active == true);
    assert(found.bio.isNull);
}


// ---------------------------------------------------------------------------
// End-to-end: constraint and index models (OnDelete)
// ---------------------------------------------------------------------------

unittest {
    auto c = makeConn();
    c.exec(`
        DROP TABLE IF EXISTS schema_products;
        DROP TABLE IF EXISTS schema_categories;
    `);

    enum sql = schemaSQL!ConstraintReg();
    c.exec(sql);

    auto catRepo  = Repository!(Category, Connection)(&c);
    auto prodRepo = Repository!(Product,  Connection)(&c);

    auto catTpl = Category(0, "Electronics");
    auto cat = catRepo.insert(catTpl);
    assert(cat.id >= 1);

    // Insert product with all fields
    auto p = Product(0, "SKU-001", "Widget", true, 9.99, 50,
                     Nullable!int(0), cat.id, Nullable!int.init, "widget-slug");
    auto inserted = prodRepo.insert(p);
    assert(inserted.id >= 1);
    assert(inserted.sku == "SKU-001");
    assert(inserted.categoryId == cat.id);
    assert(inserted.altCategoryId.isNull);

    // ON DELETE CASCADE: deleting category must cascade to products
    catRepo.deleteById(cat.id);
    assert(prodRepo.findById(inserted.id).isNull);
}


// ---------------------------------------------------------------------------
// UUID primary key
// ---------------------------------------------------------------------------

@model("schema_tokens")
struct Token {
    @primaryKey UUID   id;
    @field      string name;
}

alias TokenReg = Registry!(Bind!(Token, ModelRepo!Token));

unittest {
    enum ddl = modelDDL!Token();

    assert(ddl.contains("CREATE TABLE IF NOT EXISTS schema_tokens"));
    assert(ddl.contains("id UUID PRIMARY KEY DEFAULT gen_random_uuid()"));
    assert(ddl.contains("name TEXT NOT NULL"));
}

unittest {
    auto c = makeConn();
    c.exec("DROP TABLE IF EXISTS schema_tokens;");
    enum sql = schemaSQL!TokenReg();
    c.exec(sql);

    auto repo = Repository!(Token, Connection)(&c);

    // Insert with zero UUID — DB assigns gen_random_uuid()
    auto t = Token(UUID.init, "session");
    auto inserted = repo.insert(t);
    assert(inserted.id != UUID.init);
    assert(inserted.name == "session");

    // findById with the returned UUID must work
    auto found = repo.findById(inserted.id).get;
    assert(found.name == "session");

    // upsert with explicit UUID — must honour caller-provided PK
    auto explicit = UUID("aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee");
    auto t2 = Token(explicit, "fixed");
    auto ups = repo.upsert(t2);
    assert(ups.id == explicit);
    assert(ups.name == "fixed");
}


// ===========================================================================
// Index-name collisions and misplaced index UDAs
// ===========================================================================
//
// Every CREATE INDEX carries IF NOT EXISTS, so two indexes deriving the same
// name meant the second was silently skipped — the schema "deployed" with an
// index missing. Both cases below must now fail the build instead.

@model("ixc_partial")
struct IxcPartial {
    @primaryKey int    id;
    // Two partial indexes on one column: both derive idx_ixc_partial_code.
    @field @index(where: "a = 1") @index(where: "b = 2") string code;
}

@model("ixc_together")
struct IxcTogether {
    @primaryKey int    id;
    @field      string a;
    @field      string bC;
    @field      string aB;
    @field      string c;
}
// Fields ("a", "bC") and ("aB", "c") resolve to columns a+b_c and a_b+c, which
// both join to idx_ixc_together2_a_b_c — the name is derived from the RESOLVED
// columns, so the collision is unchanged by the D-name spelling.
@indexTogether!("a", "bC")
@indexTogether!("aB", "c")
@model("ixc_together2")
struct IxcTogether2 {
    @primaryKey int    id;
    @field      string a;
    @field      string bC;
    @field      string aB;
    @field      string c;
}

@model("ixc_named")
struct IxcNamed {
    @primaryKey int    id;
    // Same two partial indexes, disambiguated by an explicit name:.
    @field @index(where: "a = 1")
           @index(where: "b = 2", name: "idx_ixc_named_code_b") string code;
}

@model("ixc_noncol")
struct IxcNonCol {
    @primaryKey int    id;
    @field      string code;
    @index      string notAColumn;   // no @field → never becomes a column
}

unittest {
    // Colliding derived names are a compile-time error (CTFE forces evaluation).
    static assert(!__traits(compiles, { enum x = modelDDL!IxcPartial(); }),
        "two partial indexes deriving one name must be rejected");
    static assert(!__traits(compiles, { enum x = modelDDL!IxcTogether2(); }),
        "colliding @indexTogether names must be rejected");

    // An explicit name: resolves the collision.
    static assert(__traits(compiles, { enum x = modelDDL!IxcNamed(); }),
        "an explicit name: must make the two indexes coexist");
    enum namedDDL = modelDDL!IxcNamed();
    import std.algorithm.searching: canFind;
    static assert(namedDDL.canFind("idx_ixc_named_code "),  namedDDL);
    static assert(namedDDL.canFind("idx_ixc_named_code_b"), namedDDL);

    // An index UDA on a non-column field is rejected, not silently dropped.
    static assert(!__traits(compiles, modelDDL!IxcNonCol()),
        "@index on a field without @field must be rejected, not ignored");
}


// ===========================================================================
// The documented array + GIN form must actually compile
// ===========================================================================
//
// `@ginIndex string[] tags;` without `@field` is not the documented form: the
// "index UDA needs a column" assert rejects it, and it has no PostgreSQL type
// mapping either. This pins the form the docs show, so examples and code
// cannot drift apart.

@model("ixdoc_tagged")
struct IxDocTagged {
    @primaryKey                              int      id;
    @field @pgType("TEXT[]") @ginIndex       string[] tags;
}

unittest {
    enum ddl = modelDDL!IxDocTagged();
    assert(ddl.contains("tags TEXT[] NOT NULL"), ddl);
    assert(ddl.contains("CREATE INDEX IF NOT EXISTS gin_ixdoc_tagged_tags"), ddl);
    assert(ddl.contains("USING gin"), ddl);
}


// ---------------------------------------------------------------------------
// @pgType may not contradict the D type about time zones
// ---------------------------------------------------------------------------

// peque types a parameter from the D value alone and PostgreSQL casts it to the
// column's real type. When the two disagree about zones that cast runs in the
// SESSION TimeZone, so the stored instant differs per server. Reading already
// refuses such a pair; this keeps writing from staying silent.
@model("tz_match_ok")
struct TzMatchOk {
    @primaryKey                                int      id;
    @field                                     SysTime  happenedAt;   // -> TIMESTAMPTZ
    @field @pgType("TIMESTAMPTZ")              SysTime  explicitTz;
    @field @pgType("timestamp with time zone") SysTime  spelledOut;
    @field @pgType("TIMESTAMPTZ(3)")           SysTime  withPrecision;
    @field @pgType("TIMESTAMP")                DateTime wallClock;
    @field @pgType("DATE")                     Date     day;
    @field @pgType("TEXT")                     string   note;         // not temporal
    @field @pgType("TIMESTAMPTZ")              Nullable!SysTime maybe;
}

unittest {
    import std.algorithm.searching: canFind;

    // The compatible model above must still generate DDL.
    auto ddl = modelDDL!TzMatchOk();
    assert(ddl.canFind("TIMESTAMPTZ"), ddl);
    assert(ddl.canFind("TIMESTAMP"), ddl);

    // …and the contradictions must not compile. modelDDL is where @pgType is
    // consulted, so that is where the check fires.
    static assert(!__traits(compiles, modelDDL!TzMismatchA()));   // DateTime -> tz
    static assert(!__traits(compiles, modelDDL!TzMismatchB()));   // SysTime  -> naive
    static assert(!__traits(compiles, modelDDL!TzMismatchC()));   // Date     -> tz
    static assert(!__traits(compiles, modelDDL!TzMismatchD()));   // spelled-out form
    static assert(!__traits(compiles, modelDDL!TzMismatchE()));   // through Nullable
}

@model("tz_mismatch_a")
struct TzMismatchA {
    @primaryKey int id;
    @field @pgType("TIMESTAMPTZ") DateTime wallClock;
}

@model("tz_mismatch_b")
struct TzMismatchB {
    @primaryKey int id;
    @field @pgType("TIMESTAMP") SysTime happenedAt;
}

@model("tz_mismatch_c")
struct TzMismatchC {
    @primaryKey int id;
    @field @pgType("TIMESTAMPTZ") Date day;
}

@model("tz_mismatch_d")
struct TzMismatchD {
    @primaryKey int id;
    @field @pgType("timestamp without time zone") SysTime happenedAt;
}

@model("tz_mismatch_e")
struct TzMismatchE {
    @primaryKey int id;
    @field @pgType("TIMESTAMPTZ") Nullable!DateTime wallClock;
}
