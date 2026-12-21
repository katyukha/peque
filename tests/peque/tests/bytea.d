/** Integration tests for `Bytea`. The server encodes or decodes the bytes on
  * the other side of each check, so peque's writer and reader are tested
  * against PostgreSQL rather than against each other.
  **/
module peque.tests.bytea;

private import std.algorithm: map;
private import std.array: array, join;
private import std.exception: assertThrown;
private import std.format: format;
private import std.process: environment;
private import std.range: iota;
private import std.typecons: Nullable;

private import peque;


private Connection makeConn() {
    return Connection(
        dbname:   environment.get("POSTGRES_DB",       "peque-test"),
        user:     environment.get("POSTGRES_USER",     "peque"),
        password: environment.get("POSTGRES_PASSWORD", "peque"),
        host:     environment.get("POSTGRES_HOST",     "localhost"),
        port:     environment.get("POSTGRES_PORT",     "5432"),
    );
}

private immutable(ubyte)[] allBytes() {
    return iota(256).map!(i => cast(ubyte) i).array.idup;
}

private string allBytesHex() {
    return iota(256).map!(i => format("%02x", i)).join;
}


/// Every byte value, written and read; and the empty value.
unittest {
    auto c = makeConn();

    assert(c.execParams("SELECT encode($1, 'hex')", Bytea(allBytes()))
            .ensureQueryOk[0][0].get!string == allBytesHex(),
        "the server received other bytes than were written");
    assert(c.execParams("SELECT decode($1, 'hex')", allBytesHex())
            .ensureQueryOk[0][0].get!Bytea.bytes == allBytes(),
        "the bytes read differ from what the server sent");

    assert(c.exec(`SELECT ''::bytea`).ensureQueryOk[0][0].get!Bytea.bytes.length == 0);
}


/// A parameter goes out in binary, and a NULL one is still typed bytea.
unittest {
    import peque.converter: convertToPG;
    import peque.pg_format: PGFormat;
    assert(convertToPG(Bytea(allBytes())).format == PGFormat.BINARY);

    auto c = makeConn();
    assert(c.execParams("SELECT pg_typeof($1)::text", Nullable!Bytea.init)
            .ensureQueryOk[0][0].get!string == "bytea");
}


/// Arrays: written as hex text elements, read back with a NULL element.
unittest {
    auto c = makeConn();

    auto res = c.execParams(
        "SELECT encode(($1::bytea[])[1], 'hex'), octet_length(($1::bytea[])[2])",
        [Bytea(cast(immutable(ubyte)[]) [0x00, 0x22, 0x5c, 0xff]), Bytea(null)])
        .ensureQueryOk;
    assert(res[0][0].get!string == "00225cff");
    assert(res[0][1].get!int == 0, "an empty element must stay an empty bytea");

    auto arr = c.exec(`SELECT ARRAY['\x0102'::bytea, '\x'::bytea, NULL]`)
        .ensureQueryOk[0][0].get!(Nullable!Bytea[]);
    assert(arr.length == 3);
    assert(arr[0].get.bytes == cast(immutable(ubyte)[]) [1, 2]);
    assert(arr[1].get.bytes.length == 0 && arr[2].isNull);
}


/// What Bytea refuses to read: another type, and bytea not in hex form.
unittest {
    auto c = makeConn();

    // Text that happens to look like hex bytea is still text.
    c.exec(`SELECT '\x41'::text`).ensureQueryOk[0][0].get!Bytea
        .assertThrown!ConversionError;

    c.exec("SET bytea_output = 'escape'").ensureQueryOk;
    c.exec(`SELECT '\x6162'::bytea`).ensureQueryOk[0][0].get!Bytea
        .assertThrown!ConversionError;
}
