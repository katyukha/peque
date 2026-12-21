/** Custom types (`fromPGText` / `toPGValue`), as a consumer sees them.
  *
  * Named outside the `peque` package so that package-level access cannot make
  * the hooks look usable when they are not, as `external_consumer.d` does for
  * the ORM.
  **/
module external_type;

private import std.process: environment;
private import std.typecons: Nullable, nullable;
private import std.conv: to;
private import std.algorithm.searching: canFind;

private import peque;
private import peque.converter: PGValue, hasPGTextReader, hasPGValueWriter, convertTextTypeToD, convertToPG,
                               hasPGTextWriter, hasPGBinaryWriter, hasPGType;
private import peque.pg_type: PGType;
private import peque.pg_format: PGFormat;


// ---------------------------------------------------------------------------
// The custom types
// ---------------------------------------------------------------------------

/** A value type that parses its text rather than passing it through.
  *
  * toPGValue asserts on `Money.init`: peque must not call the writer on
  * `T.init` to find an oid for a SQL NULL or an empty array.
  **/
struct Money {
    private long cents;
    private bool _constructed;

    this(long cents) { this.cents = cents; this._constructed = true; }

    long asCents() const { return cents; }

    static Money fromPGText(scope const(char)[] text, PGType oid) {
        return Money(text.to!long);
    }

    PGValue toPGValue() const {
        assert(_constructed, "peque called toPGValue on Money.init");
        return PGValue.fromText(PGType.GUESS, cents.to!string);
    }
}

/// A text-shaped custom type, for array elements with comma, quote, backslash
/// and braces. It keeps its text, so it takes the `string` form and stores the
/// copy peque hands it as is.
struct Label {
    string text;

    static Label fromPGText(string t, PGType oid) {
        return Label(t);
    }

    PGValue toPGValue() const {
        return PGValue.fromText(PGType.GUESS, text);
    }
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


// ---------------------------------------------------------------------------
// The predicates recognise a custom type, and still reject peque's own
// ---------------------------------------------------------------------------

unittest {
    import std.datetime: Date, SysTime;
    import std.json: JSONValue;
    import std.uuid: UUID;

    static assert(hasPGTextReader!Money && hasPGValueWriter!Money);
    static assert(hasPGTextReader!Label && hasPGValueWriter!Label);

    // A plain struct with no hooks is not swept in.
    static struct Plain { int x; }
    static assert(!hasPGTextReader!Plain && !hasPGValueWriter!Plain);

    // Near-miss signatures do not qualify, so the catch-all overloads report
    // the expected signature instead of failing inside peque.
    static struct NoOid    { int v; static NoOid    fromPGText(scope const(char)[] t) { return NoOid(0); } }
    static struct NotStatic{ int v;        NotStatic fromPGText(scope const(char)[] t, PGType o) { return NotStatic(0); } }
    static struct MutText  { int v; static MutText  fromPGText(char[] t, PGType o) { return MutText(0); } }
    static struct BadRet   { int v; string toPGValue() const { return "0"; } }
    static struct NonConst { int v; PGValue toPGValue() { return PGValue.fromText(PGType.GUESS, "0"); } }
    static assert(!hasPGTextReader!NoOid,     "a reader missing the oid parameter must not qualify");
    static assert(!hasPGTextReader!NotStatic, "a non-static reader must not qualify");
    static assert(!hasPGTextReader!MutText,   "a reader of mutable char[] must not qualify");
    static assert(!hasPGValueWriter!BadRet,   "a writer not returning PGValue must not qualify");
    static assert(!hasPGValueWriter!NonConst, "a non-const writer must not qualify");

    // peque's own struct types never match, or the call would be ambiguous.
    static assert(!hasPGTextReader!Date && !hasPGValueWriter!Date);
    static assert(!hasPGTextReader!SysTime && !hasPGValueWriter!SysTime);
    static assert(!hasPGTextReader!UUID && !hasPGValueWriter!UUID);
    static assert(!hasPGTextReader!JSONValue && !hasPGValueWriter!JSONValue);
    static assert(!hasPGTextReader!(Nullable!int) && !hasPGValueWriter!(Nullable!int));
}


// ---------------------------------------------------------------------------
// Round-trip through execParams — the parameter and the result
// ---------------------------------------------------------------------------

unittest {
    auto c = makeConn();
    auto res = c.execParams("SELECT $1::bigint", Money(1234)).ensureQueryOk;
    assert(res.getValue!Money(0, 0).asCents == 1234);

    assert(c.execParams("SELECT $1::bigint", Money(-99)).ensureQueryOk
            .getValue!Money(0, 0).asCents == -99);
}


// ---------------------------------------------------------------------------
// A binary parameter is sent as exactly its bytes
// ---------------------------------------------------------------------------

/// Raw bytes as a binary bytea parameter, with no terminator.
private struct RawBytes {
    immutable(ubyte)[] bytes;

    PGValue toPGValue() const {
        return PGValue(PGType.BYTEA, PGFormat.BINARY, cast(const(char)[]) bytes);
    }
}

/// A NUL inside the data, a last byte that is not NUL, and an empty value,
/// which is still not NULL. Both send paths: execParams and a prepared statement.
unittest {
    enum sql = "SELECT encode($1, 'hex'), $1 IS NULL";
    auto c = makeConn();
    auto stmt = c.prepare("binary_bytea", sql);

    void check(Result res, string hex, string via) {
        immutable got = res.getValue!string(0, 0);
        assert(got == hex, via ~ " sent " ~ got ~ ", expected " ~ hex);
        assert(!res.getValue!bool(0, 1), via ~ " sent an empty binary value as NULL");
    }
    foreach (bytes, hex; [cast(immutable(ubyte)[]) [0x00, 0x7f, 0xff]: "007fff",
                          cast(immutable(ubyte)[]) []: ""]) {
        check(c.execParams(sql, RawBytes(bytes)).ensureQueryOk, hex, "execParams");
        check(stmt.exec(RawBytes(bytes)).ensureQueryOk, hex, "prepared statement");
    }
}

/// An array parameter is a text literal. A binary element of any type but
/// bytea, whose text form peque derives from the bytes, is refused rather than
/// spliced in.
unittest {
    import std.exception: assertThrown;
    static struct BinaryInt4 {
        PGValue toPGValue() const {
            return PGValue(PGType.INT4, PGFormat.BINARY, "\x00\x00\x00\x01");
        }
    }
    convertToPG([BinaryInt4()]).assertThrown!ConversionError;
}


// ---------------------------------------------------------------------------
// Typed writer hooks: toPGText, toPGBinary, pgType
// ---------------------------------------------------------------------------

/// A JSON document stored as jsonb, written through the typed hooks.
struct Doc {
    string json;
    enum pgType = PGType.JSONB;
    string toPGText() const { return json; }
    static Doc fromPGText(string text, PGType oid) { return Doc(text); }
}

unittest {
    static assert(hasPGTextWriter!Doc && !hasPGBinaryWriter!Doc && hasPGType!Doc);
    static assert(hasPGTextWriter!Bytea && hasPGBinaryWriter!Bytea && hasPGType!Bytea);
    static assert(!hasPGType!Money, "pgType is optional");

    // Near misses do not qualify, so convertToPG names the expected signature.
    static struct NonConstText { string toPGText() { return ""; } }
    static struct IntText      { int toPGText() const { return 0; } }
    static struct TextBinary   { string toPGBinary() const { return ""; } }
    static assert(!hasPGTextWriter!NonConstText && !hasPGTextWriter!IntText);
    static assert(!hasPGBinaryWriter!TextBinary);

    // A misdeclared pgType, or a second writer, is an error rather than ignored.
    static struct RuntimeOid {
        PGType pgType() const { return PGType.TEXT; }
        string toPGText() const { return ""; }
    }
    static struct TwoWriters {
        PGValue toPGValue() const { return PGValue.fromText(PGType.GUESS, "a"); }
        string toPGText() const { return "b"; }
    }
    static assert(!hasPGType!RuntimeOid);
    static assert(!__traits(compiles, convertToPG(RuntimeOid())));
    static assert(!__traits(compiles, convertToPG(TwoWriters())));

    // pgType names a built-in type. Any other oid differs between databases, so
    // in one of them it is another type; GUESS is said by leaving pgType out.
    static struct ForeignOid {
        enum pgType = cast(PGType) 999_999;
        string toPGText() const { return ""; }
    }
    static struct GuessOid {
        enum pgType = PGType.GUESS;
        string toPGText() const { return ""; }
    }
    static assert(!__traits(compiles, convertToPG(ForeignOid())));
    static assert(!__traits(compiles, convertToPG(GuessOid())));

    // Binary bytes are one type's representation. Untyped, the server would
    // decode them as whatever type the query implies: text, a bigint...
    static struct UntypedBinary { immutable(ubyte)[] toPGBinary() const { return null; } }
    static assert(!__traits(compiles, convertToPG(UntypedBinary())));

    // An array parameter is text: a type with only a binary form is refused at
    // compile time, not when the array is sent.
    static struct BinaryOnly {
        enum pgType = PGType.BYTEA;
        immutable(ubyte)[] toPGBinary() const { return null; }
    }
    static assert(__traits(compiles, convertToPG(BinaryOnly())));
    static assert(!__traits(compiles, convertToPG([BinaryOnly()])));
}

/// Typed by pgType, also when NULL and in an array, where the text is quoted;
/// a NUL inside the text is refused.
unittest {
    import std.exception: assertThrown;
    enum json = `{"q": "a\"b\\c"}`;
    auto c = makeConn();

    auto res = c.execParams("SELECT pg_typeof($1)::text, $1->>'q'", Doc(json)).ensureQueryOk;
    assert(res[0][0].get!string == "jsonb");
    assert(res[0][1].get!string == `a"b\c`);

    assert(c.execParams("SELECT pg_typeof($1)::text", Nullable!Doc.init)
            .ensureQueryOk[0][0].get!string == "jsonb",
        "a NULL Nullable!Doc must be typed by pgType");

    res = c.execParams("SELECT pg_typeof($1)::text, ($1)[1]->>'q', ($1)[2] IS NULL",
                       [Nullable!Doc(Doc(json)), Nullable!Doc.init]).ensureQueryOk;
    assert(res[0][0].get!string == "jsonb[]");
    assert(res[0][1].get!string == `a"b\c`);
    assert(res[0][2].get!bool);

    convertToPG(Doc("a\0b")).assertThrown!ConversionError;
    convertToPG([Doc("a\0b")]).assertThrown!ConversionError;
}


// ---------------------------------------------------------------------------
// Nullable!T — and the NULL path must not construct T.init
// ---------------------------------------------------------------------------

unittest {
    auto c = makeConn();

    auto set = Nullable!Money(Money(500));
    assert(c.execParams("SELECT $1::bigint", set).ensureQueryOk
            .getValue!(Nullable!Money)(0, 0).get.asCents == 500);

    // Must not call Money.init.toPGValue() to find an oid.
    Nullable!Money empty;
    auto r = c.execParams("SELECT $1::bigint", empty).ensureQueryOk;
    assert(r[0][0].isNull);
    assert(r.getValue!(Nullable!Money)(0, 0).isNull);
}


// ---------------------------------------------------------------------------
// T[] — composition, and the array literal must survive hostile text
// ---------------------------------------------------------------------------

unittest {
    auto c = makeConn();

    auto money = [Money(1), Money(22), Money(333)];
    auto back = c.execParams("SELECT $1::bigint[]", money).ensureQueryOk
                 .getValue!(Money[])(0, 0);
    assert(back.length == 3);
    assert(back[0].asCents == 1 && back[1].asCents == 22 && back[2].asCents == 333);

    auto hostile = [Label(`a,b`), Label(`he said "hi"`), Label(`back\slash`),
                    Label(`{braced}`), Label(``)];
    auto labels = c.execParams("SELECT $1::text[]", hostile).ensureQueryOk
                   .getValue!(Label[])(0, 0);
    assert(labels.length == 5, "got " ~ labels.length.to!string);
    assert(labels[0].text == `a,b`,          labels[0].text);
    assert(labels[1].text == `he said "hi"`, labels[1].text);
    assert(labels[2].text == `back\slash`,   labels[2].text);
    assert(labels[3].text == `{braced}`,     labels[3].text);

    // Must not call Money.init.toPGValue() either.
    Money[] none;
    assert(c.execParams("SELECT $1::bigint[]", none).ensureQueryOk
            .getValue!(Money[])(0, 0).length == 0);
}


// ---------------------------------------------------------------------------
// A custom type as a field of a hydrated struct
// ---------------------------------------------------------------------------

@model("ext_custom_type")
private struct Wallet {
    @primaryKey int     id;
    @field      string  owner;
    @field      Money   balance;
    @field      Nullable!Money overdraft;
}

unittest {
    auto c = makeConn();
    c.exec(`DROP TABLE IF EXISTS ext_custom_type`);
    c.exec(`CREATE TABLE ext_custom_type (
                id serial PRIMARY KEY, owner text, balance bigint, overdraft bigint)`);
    scope(exit) c.exec(`DROP TABLE IF EXISTS ext_custom_type`);

    c.execParams(
        `INSERT INTO ext_custom_type (owner, balance, overdraft) VALUES ($1, $2, $3)`,
        "ann", Money(7500), Nullable!Money(Money(-200)));
    c.execParams(
        `INSERT INTO ext_custom_type (owner, balance, overdraft) VALUES ($1, $2, $3)`,
        "bob", Money(0), Nullable!Money.init);

    auto rows = c.exec(
        `SELECT id, owner, balance, overdraft FROM ext_custom_type ORDER BY owner`)
        .as!(Wallet[]);

    assert(rows.length == 2);
    assert(rows[0].owner == "ann");
    assert(rows[0].balance.asCents == 7500);
    assert(!rows[0].overdraft.isNull && rows[0].overdraft.get.asCents == -200);
    assert(rows[1].owner == "bob");
    assert(rows[1].balance.asCents == 0);
    assert(rows[1].overdraft.isNull);
}


// ---------------------------------------------------------------------------
// @safe is earned, not asserted
// ---------------------------------------------------------------------------

/** A @system custom reader stays @system through the array and Nullable
  * overloads, and peque's own types stay @safe.
  **/
unittest {
    static struct SysReader {
        int v;
        static SysReader fromPGText(scope const(char)[] t, PGType o) {
            int* p; auto q = p + 1;    // pointer arithmetic: @system
            return SysReader(0);
        }
        PGValue toPGValue() const {
            int* p; auto q = p + 1;
            return PGValue.fromText(PGType.GUESS, "0");
        }
    }
    static struct SafeReader {
        int v;
        static SafeReader fromPGText(scope const(char)[] t, PGType o) @safe { return SafeReader(0); }
        PGValue toPGValue() const @safe { return PGValue.fromText(PGType.GUESS, "0"); }
    }

    // peque's own types keep @safe.
    static assert(__traits(compiles, () @safe {
        cast(void) convertTextTypeToD!(int[])(null, 0, PGType.GUESS); }),
        "int[] must stay @safe-callable");
    static assert(__traits(compiles, () @safe {
        cast(void) convertTextTypeToD!(Nullable!int)(null, 0, PGType.GUESS); }),
        "Nullable!int must stay @safe-callable");

    // A @safe custom reader composes and stays @safe.
    static assert(__traits(compiles, () @safe {
        cast(void) convertTextTypeToD!(SafeReader[])(null, 0, PGType.GUESS); }),
        "a @safe reader must compose through an array and stay @safe");

    // A @system one is refused — directly AND through every composition.
    static assert(!__traits(compiles, () @safe {
        cast(void) convertTextTypeToD!SysReader(null, 0, PGType.GUESS); }));
    static assert(!__traits(compiles, () @safe {
        cast(void) convertTextTypeToD!(SysReader[])(null, 0, PGType.GUESS); }),
        "an array must not launder a @system reader into @safe");
    static assert(!__traits(compiles, () @safe {
        cast(void) convertTextTypeToD!(Nullable!SysReader)(null, 0, PGType.GUESS); }),
        "Nullable must not launder a @system reader into @safe");

    // Same on the write side.
    static assert(!__traits(compiles, () @safe { cast(void) convertToPG(SysReader(1)); }));
    static assert(__traits(compiles,  () @safe { cast(void) convertToPG(SafeReader(1)); }));

    // And through the typed hooks, an array element included.
    static struct SafeText { string toPGText() const @safe { return ""; } }
    static struct SysText  { string toPGText() const { int* p; auto q = p + 1; return ""; } }
    static assert(__traits(compiles,  () @safe { cast(void) convertToPG(SafeText()); }));
    static assert(!__traits(compiles, () @safe { cast(void) convertToPG(SysText()); }));
    static assert(!__traits(compiles, () @safe { cast(void) convertToPG([SysText()]); }),
        "an array must not launder a @system text writer into @safe");
}
