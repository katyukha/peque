/** `Bytea`: binary data for PostgreSQL `bytea` columns.
  *
  * A wrapper rather than plain `ubyte[]`, because `ubyte[]` already converts as
  * an array of `smallint`.
  **/
module peque.bytea;

private import peque.converter.d_to_pg: PGValue;
private import peque.pg_type: PGType, pgTypeName;
private import peque.pg_format: PGFormat;
private import peque.exception: ConversionError;


/** Binary data stored in a `bytea` column, held in `bytes`.
  *
  * It is sent as a binary parameter, the bytes as they are, and read from
  * bytea's hex text form, which the server sends when `bytea_output` is `hex`,
  * the default.
  *
  * Empty bytes are an empty bytea, not SQL NULL; use `Nullable!Bytea` for a
  * nullable column.
  **/
struct Bytea {
    immutable(ubyte)[] bytes;

    this(immutable(ubyte)[] bytes) @safe pure nothrow @nogc {
        this.bytes = bytes;
    }

    /// Copies mutable bytes, so the value cannot change after it is made.
    this(scope const(ubyte)[] bytes) @safe pure nothrow {
        this.bytes = bytes.idup;
    }

    PGValue toPGValue() const @safe pure {
        return PGValue(PGType.BYTEA, PGFormat.BINARY, cast(const(char)[]) bytes);
    }

    /// Reads the hex form. An array element arrives with oid GUESS: the array
    /// parser has no per-element type.
    static Bytea fromPGText(scope const(char)[] text, PGType oid) @safe pure {
        if (oid != PGType.BYTEA && oid != PGType.GUESS)
            throw new ConversionError(
                "Cannot read " ~ oid.pgTypeName ~ " as Bytea",
                oid.pgTypeName, "Bytea");
        if (text.length < 2 || text[0 .. 2] != `\x` || text.length % 2)
            throw new ConversionError(
                "A bytea value is not in hex form; Bytea reads only that form, " ~
                "which the server sends when bytea_output is 'hex' (the default)",
                "bytea", "Bytea");
        return Bytea(_fromHex(text[2 .. $]));
    }
}

// Strongly pure with a fresh result, so the caller may take it as immutable.
private ubyte[] _fromHex(scope const(char)[] hex) @safe pure {
    auto bytes = new ubyte[hex.length / 2];
    foreach (i, ref b; bytes)
        b = cast(ubyte)(_hexDigit(hex[2 * i]) << 4 | _hexDigit(hex[2 * i + 1]));
    return bytes;
}

// The server writes bytea's hex digits in lower case.
private ubyte _hexDigit(char c) @safe pure {
    if (c >= '0' && c <= '9') return cast(ubyte)(c - '0');
    if (c >= 'a' && c <= 'f') return cast(ubyte)(c - 'a' + 10);
    throw new ConversionError("Invalid hex digit in a bytea value", "bytea", "Bytea");
}
