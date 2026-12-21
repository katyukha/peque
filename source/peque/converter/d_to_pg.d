module peque.converter.d_to_pg;

private import std.array;
private import std.conv;
private import std.format;
private import std.datetime;
private import std.algorithm;
private import std.json: JSONValue;
private import std.uuid: UUID;
private import std.traits:
    isSomeString, isScalarType, isIntegral, isBoolean, isFloatingPoint, isArray,
    Unqual;
private import std.range: ElementType;
private import std.typecons: Nullable;

private import peque.converter.pg_to_d: _isBuiltinPGStruct;

private import peque.pg_type;
private import peque.pg_format;
private import peque.exception: ConversionError;

/** Struct that represents value to be passed to PQexecParams.
  *
  * A text value ends with a NUL terminator, because libpq reads text
  * parameters as C strings. A binary value is its bytes and nothing else:
  * libpq sends `length` bytes of it.
  **/
@safe pure const struct PGValue {
    PGType type;
    PGFormat format = PGFormat.TEXT;
    char[] value;
    bool isNull = false;

    this(PGType type, PGFormat format, in char[] value, in bool is_null=false) @safe pure {
        assert(
            is_null || format != PGFormat.TEXT ||
                (value.length > 0 && value[$ - 1] == '\0'),
             "A text PGValue must be null-terminated!");
        // Data-driven (huge user value), so a runtime enforce rather than an
        // assert: length() casts to int for the libpq call.
        if (!(is_null || value.length < int.max))
            throw new ConversionError(
                "Too large value length for PGValue!",
                "char[]", type.pgTypeName, "");
        this.type = type;
        this.format = format;
        this.value = value;
        this.isNull = is_null;
    }

    /** Build a text PGValue, appending the NUL terminator the constructor
      * requires. Use it from a `toPGValue` hook, with `PGType.GUESS` unless
      * the oid is known. A NUL inside the text throws `ConversionError`:
      * libpq would cut the value there.
      **/
    static PGValue fromText(PGType type, scope const(char)[] text) @safe pure {
        _enforceNoNul(text, "text", type.pgTypeName);
        return PGValue(type, PGFormat.TEXT, text ~ '\0');
    }

    /// Length of `value` in bytes, a text value's terminator included. libpq
    /// reads it for binary values only.
    int length() { return cast(int)value.length; }

    /// The pointer libpq reads a non-NULL value from. Never null: libpq takes a
    /// null pointer for SQL NULL, which an empty binary value must not become.
    const(char)* ptr() { return value.length ? &value[0] : &"\0"[0]; }

    string toString() const {
        import std.conv: text;
        // Not std.format: formatting the PGType enum instantiates a formatter
        // over all of its members, at a noticeable compile-time cost.
        return text("type=", type.pgTypeName,
                    ", format=", format == PGFormat.TEXT ? "TEXT" : "BINARY",
                    ", length=", value.length,
                    ", value=", value);
    }
}


// libpq takes text-format params as C strings, so an embedded NUL would
// silently truncate the value. A runtime check, not a contract/assert: the
// guard has to survive -release builds.
//
// std.string.indexOf, not countUntil: it scans code units without decoding,
// so it is cheaper on this hot path (every string parameter passes through
// here), reports an index consistent with text.length, and keeps the NUL
// check independent of whether the string is valid UTF.
//
// The value itself is never attached to the error — only where the NUL is.
// Parameters are caller data, so echoing one would put passwords and other
// secrets into an exception that usually reaches a log.
private void _enforceNoNul(S)(scope const S text, string sourceType, string targetType)
@safe pure {
    import std.string: indexOf;
    immutable nulAt = text.indexOf('\0');
    if (nulAt >= 0)
        throw new ConversionError(
            format!("String value cannot contain null (\\0) characters " ~
                    "(found at index %d of %d)")(nulAt, text.length),
            sourceType, targetType);
}

/** Convert provided D value to PGValue
  **/
PGValue convertToPG(T) (in T value)
@safe pure if (isSomeString!T) {
    _enforceNoNul(value, T.stringof, "text");

    // Transcoding validates UTF, so a wstring/dstring holding a lone surrogate
    // raises std.utf's UnicodeException. Translate it: everything peque throws
    // must derive from PequeException.
    //
    // A narrow string needs no transcoding and so is not validated here — that
    // would cost a full UTF-8 scan of every string parameter. PostgreSQL
    // rejects invalid bytes itself with SQLSTATE 22021.
    try
        return PGValue(PGType.TEXT, PGFormat.TEXT, value.to!(char[]) ~ "\0");
    catch (Exception e)
        throw new ConversionError(
            "String value is not valid UTF: " ~ e.msg, T.stringof, "text", "", e);
}


/// ditto
PGValue convertToPG(T) (in T value)
@safe pure if (isIntegral!T) {
    // The declared OID must be the native integer type covering T's range:
    // a NUMERIC-typed parameter compared to an integer column makes the
    // server cast the COLUMN to numeric, which defeats btree indexes
    // (e.g. `WHERE id = $1` degrades to a seq scan).
    // Range checks rather than exact type matches, so unsigned types (which
    // have no PG counterpart) map across automatically: ubyte → INT2,
    // ushort → INT4, uint → INT8.
    static if (T.min >= short.min && T.max <= short.max)
        enum PGType oid = PGType.INT2;
    else static if (T.min >= int.min && T.max <= int.max)
        enum PGType oid = PGType.INT4;
    else static if (T.min >= long.min && T.max <= long.max)
        enum PGType oid = PGType.INT8;
    else
        enum PGType oid = PGType.NUMERIC;  // ulong: exceeds INT8 range
    return PGValue(
        oid,
        PGFormat.TEXT,
        (value.to!(char[]) ~ '\0'),
    );
}

/// ditto
PGValue convertToPG(T) (in T value)
@safe pure if (isFloatingPoint!T) {
    import std.math: isNaN, isInfinity;
    // Significant digits needed for an exact round-trip of T's mantissa
    // (9 for float, 17 for double, 21 for 80-bit real, 36 for binary128).
    // Fixed-point formatting must not be used here: it zeroes magnitudes
    // below the fraction width instead of switching to scientific notation.
    enum int fpDigits = 2 + cast(int)(T.mant_dig * 30103L / 100000L);
    enum fpFormat = "%." ~ fpDigits.to!string ~ "g";
    // Same index-friendliness rule as for integrals: declare the matching
    // native float type. FLOAT4/FLOAT8 also accept Infinity on every server
    // version, while NUMERIC does so only since PostgreSQL 14. `real` keeps
    // NUMERIC: FLOAT8 would silently round its extra mantissa bits.
    static if (T.mant_dig <= float.mant_dig)
        enum PGType oid = PGType.FLOAT4;
    else static if (T.mant_dig <= double.mant_dig)
        enum PGType oid = PGType.FLOAT8;
    else
        enum PGType oid = PGType.NUMERIC;
    string v;
    if (value.isNaN)           v = "NaN";
    else if (value.isInfinity) v = value > 0 ? "Infinity" : "-Infinity";
    else static if (T.mant_dig <= double.mant_dig) {
        v = format(fpFormat, value);
    } else {
        // Reals wider than double: Phobos formats binary128 at double
        // precision only, so use the exact engine.
        import peque.converter.decimal: formatExact;
        v = formatExact(value, fpDigits);
    }
    return PGValue(
        oid,
        PGFormat.TEXT,
        (v.to!(char[]) ~ '\0'),
    );
}

/// ditto
PGValue convertToPG(T) (in T value)
@safe pure if (isBoolean!T) {
    return PGValue(
        PGType.BOOL,
        PGFormat.TEXT,
        value ? "t" ~ '\0' : "f" ~ '\0',
    );
}

/** PostgreSQL's spelling of a D ISO-extended date/timestamp.
  *
  * Only the year is rewritten; the rest of D's output parses as-is. The two
  * disagree at both ends of the range:
  *
  *  - D numbers years astronomically and writes `-0001-06-15`; PostgreSQL has
  *    no negative years — it counts BC from 1 and wants `0002-06-15 BC`.
  *  - Past 9999 D writes a leading `+`, which PostgreSQL reads as the start of
  *    a UTC offset ("time zone displacement out of range").
  **/
private char[] _pgCalendarText(scope const(char)[] iso, in int year) @safe pure {
    // The year runs to the first '-' that is not its own sign.
    size_t i = (iso.length > 0 && (iso[0] == '-' || iso[0] == '+')) ? 1 : 0;
    while (i < iso.length && iso[i] != '-') ++i;
    auto rest = iso[i .. $];        // "-MM-DD[T…]"

    if (year > 0)
        return (format!"%04d"(year) ~ rest).to!(char[]);
    return (format!"%04d"(1 - year) ~ rest ~ " BC").to!(char[]);
}


/// ditto
PGValue convertToPG(T) (in T value)
@safe pure if (is(Unqual!T == Date)) {
    return PGValue(PGType.DATE, PGFormat.TEXT,
                   _pgCalendarText(value.toISOExtString, value.year) ~ '\0');
}

/// ditto
PGValue convertToPG(T) (in T value)
@safe pure if (is(Unqual!T == DateTime)) {
    return PGValue(PGType.TIMESTAMP, PGFormat.TEXT,
                   _pgCalendarText(value.toISOExtString, value.year) ~ '\0');
}

/** ditto
  *
  * Normalised to UTC first, so the value means the same thing on every server.
  * Without it a `SysTime` in `LocalTime()` — what `Clock.currTime` returns —
  * renders with no UTC offset at all, and PostgreSQL reads the naked wall clock
  * in the session TimeZone. Nothing is lost by sending UTC: timestamptz stores
  * an instant and discards the input offset anyway.
  **/
PGValue convertToPG(T) (in T value)
@safe if (is(Unqual!T == SysTime)) {
    // The year must come from the UTC value: converting can cross a boundary.
    auto utc = value.toUTC;
    return PGValue(
        PGType.TIMESTAMPTZ,
        PGFormat.TEXT,
        _pgCalendarText(utc.toISOExtString, utc.year) ~ '\0',
    );
}

/// ditto
PGValue convertToPG(T)(in T value)
@safe if (is(Unqual!T == JSONValue)) {
    auto s = value.toString();
    return PGValue(
        PGType.JSONB,
        PGFormat.TEXT,
        (s.to!(char[]) ~ '\0'),
    );
}

// One element of an array literal: NULL, or the element's text form quoted.
private char[] _quotedArrayElement(E)(in E v) {
    alias U = Unqual!E;
    static if (is(U == Nullable!N, N)) {
        // Unquoted: a quoted NULL is the text "NULL".
        if (v.isNull)
            return "NULL".dup;
        return _quotedArrayElement!N(v.get);
    } else static if (_declaresWriterHook!U && !hasPGValueWriter!U) {
        // Not through convertToPG, which sends a type's binary form if it has one.
        _assertWriterHooks!U();
        static assert(hasPGTextWriter!U,
            U.stringof ~ " has no text form, so it cannot be an element of an " ~
            "array parameter, which is sent as text. Declare\n" ~
            "    const(char)[] toPGText() const");
        auto text = v.toPGText();
        _enforceNoNul(text, U.stringof, "array element");
        return _quoted(text);
    } else {
        auto ev = convertToPG(v);
        if (ev.isNull)
            return "NULL".dup;
        // The literal is text, and a binary element has no terminator to drop.
        if (ev.format != PGFormat.TEXT)
            throw new ConversionError(
                "An array parameter is sent as text, so its elements must " ~
                "be text, but " ~ U.stringof ~ " converts to binary.",
                U.stringof, "array element");
        return _quoted(ev.value[0 .. $-1]);
    }
}

// An array element's text in quotes, with quotes and backslashes escaped.
private char[] _quoted(scope const(char)[] text) @safe pure nothrow {
    char[] r = ['"'];
    r.reserve(text.length * 2 + 2);
    size_t start = 0;
    foreach (pos, c; text) {
        if (c == '"' || c == '\\') {
            r ~= text[start .. pos];
            r ~= '\\';
            r ~= c;
            start = pos + 1;
        }
    }
    r ~= text[start .. $];
    r ~= '"';
    return r;
}

/// ditto
PGValue convertToPG(T) (in T value)
// Attributes inferred: safety depends on the element type, which may be a
// custom type whose writer is not @safe.
if (isArray!T && !isSomeString!T) {
    alias TI = ElementType!T;
    auto PGArrayType = getPgTypeInfo(_declaredPGType!TI()).array_type;
    if (value.length == 0)
        // If length of array is 0, than we could return empty array literal
        // without extra processing
        return PGValue(PGArrayType, PGFormat.TEXT, "{}\0");

    /*
     * Here, we have to build array literal in text format.
     *
     * We have to wrap in quotes (possibly) and we have to remove last \0 sign,
     * thus we take slice `value[0 ... $-1]`
     */
    char[] result = ['{'];
    static if ((isIntegral!TI || isFloatingPoint!TI || isBoolean!TI ||
                is(Unqual!TI == Date) || is(Unqual!TI == DateTime) ||
                is(Unqual!TI == SysTime)) ||
               (isArray!TI && !isSomeString!TI)) {
        // No quoting needed — numeric, boolean, date, or nested array types
        result ~= value.map!((v) => convertToPG(v).value[0 .. $-1]).join(",");
    } else {
        // Quoted, with quotes and backslashes escaped: strings, and every
        // other text the literal cannot take as is.
        result ~= value.map!((v) => _quotedArrayElement!TI(v)).join(",");
    }
    result ~= "}";
    return PGValue(PGArrayType, PGFormat.TEXT, result ~ "\0");
}


/// ditto
PGValue convertToPG(T)(in T value)
@safe pure if (is(Unqual!T == UUID)) {
    return PGValue(PGType.UUID, PGFormat.TEXT, value.toString().to!(char[]) ~ '\0');
}

/// ditto — Nullable: sends SQL NULL when empty, delegates to inner type when set
PGValue convertToPG(T)(in T value)
// Attributes inferred, for the same reason as the array overload above.
if (is(Unqual!T == Nullable!U, U)) {
    // Re-bind U inside the function body; the constraint's alias is not in scope here.
    static if (is(Unqual!T == Nullable!Inner, Inner)) {
        if (value.isNull)
            return PGValue(_declaredPGType!Inner(), PGFormat.TEXT, value: null, is_null: true);
        return convertToPG!Inner(value.get);
    } else {
        static assert(false, "Unreachable");
    }
}


// ---------------------------------------------------------------------------
// Custom types
// ---------------------------------------------------------------------------

/// fromText NUL-terminates, and length counts the terminator.
unittest {
    auto v = PGValue.fromText(PGType.INT4, "42");
    assert(v.value == "42\0");
    assert(v.length == 3);

    auto e = PGValue.fromText(PGType.GUESS, "");
    assert(e.value == "\0");
    assert(e.length == 1);

    // A NUL inside the text would cut the value short in libpq.
    import std.exception: assertThrown;
    PGValue.fromText(PGType.TEXT, "a\0b").assertThrown!ConversionError;
}


/** True when T writes itself to a parameter with full control:
  *
  *     PGValue toPGValue() const;
  *
  * Most types need less: see hasPGTextWriter and hasPGBinaryWriter, which
  * cannot be combined with toPGValue. It is for what they cannot express, such
  * as an oid known only at runtime.
  *
  * Build a text result with `PGValue.fromText`. A binary parameter is
  * `PGValue(type, PGFormat.BINARY, bytes)`, without a terminator. The server
  * decodes the bytes with the binary input of `type`, or of the type it infers
  * for `PGType.GUESS`, so they must be that type's binary representation.
  *
  * Built-in struct types are excluded, as for hasPGTextReader.
  **/
template hasPGValueWriter(T) {
    private alias U = Unqual!T;
    // Checked on a const value, because that is how convertToPG calls it.
    enum hasPGValueWriter =
        is(U == struct) && !_isBuiltinPGStruct!U &&
        __traits(compiles, { PGValue v = (const U).init.toPGValue(); });
}

/** True when T has a text form to send:
  *
  *     const(char)[] toPGText() const;   // string or char[] will do
  *
  * peque adds the terminator libpq needs, and refuses a NUL inside the text,
  * where libpq would cut the value. An element of an array parameter is always
  * written with it, because the array is sent as text.
  **/
template hasPGTextWriter(T) {
    private alias U = Unqual!T;
    enum hasPGTextWriter =
        is(U == struct) && !_isBuiltinPGStruct!U &&
        __traits(compiles, { const(char)[] t = (const U).init.toPGText(); });
}

/** True when T has a binary form to send:
  *
  *     const(ubyte)[] toPGBinary() const;   // immutable(ubyte)[] will do
  *
  * The bytes must be the binary representation of T's PostgreSQL type, which
  * T must declare (see hasPGType): the server decodes binary by the parameter's
  * type, and would otherwise infer one from the query. A parameter of such a
  * type is sent in binary; an array of them
  * still needs toPGText. Bytes returned immutable are sent as they are; others
  * are copied, since they may point into the value, which peque holds only
  * while converting it.
  **/
template hasPGBinaryWriter(T) {
    private alias U = Unqual!T;
    enum hasPGBinaryWriter =
        is(U == struct) && !_isBuiltinPGStruct!U &&
        __traits(compiles, { const(ubyte)[] b = (const U).init.toPGBinary(); });
}

/** True when T names its PostgreSQL type at compile time:
  *
  *     enum pgType = PGType.JSONB;
  *
  * It is the type of the values toPGText and toPGBinary produce, and of a NULL
  * `Nullable!T` and an empty `T[]`; peque:orm makes it the column type of a T
  * field. Required with toPGBinary. Without it, values go out as
  * `PGType.GUESS` and the server infers the type from the query, which an
  * extension type needs: its oid is assigned at CREATE EXTENSION time.
  *
  * Writing a T requires a built-in type: not GUESS, and not an oid outside
  * PGType, which would name a different type, or none, in another database.
  **/
template hasPGType(T) {
    private alias U = Unqual!T;
    enum hasPGType =
        is(U == struct) && !_isBuiltinPGStruct!U &&
        __traits(compiles, { enum PGType oid = U.pgType; });
}

// Declares a writer hook, well-formed or not: convertToPG writes such a struct,
// or says what is wrong with it.
private enum _declaresWriterHook(U) =
    is(U == struct) && !_isBuiltinPGStruct!U &&
    (__traits(hasMember, U, "toPGValue")  || __traits(hasMember, U, "toPGText") ||
     __traits(hasMember, U, "toPGBinary") || __traits(hasMember, U, "pgType"));

// Name the expected signature, instead of "none of the overloads are callable";
// see the reader counterpart in pg_to_d.d.
private void _assertWriterHooks(U)() {
    enum typed = __traits(hasMember, U, "toPGText") || __traits(hasMember, U, "toPGBinary");
    static if (__traits(hasMember, U, "toPGValue")) {
        static assert(hasPGValueWriter!U,
            U.stringof ~ " declares toPGValue, but not with the signature peque " ~
            "calls. It must be callable on a const value and return a PGValue:\n" ~
            "    PGValue toPGValue() const\n" ~
            "Build the result with PGValue.fromText(type, text), which appends the " ~
            "NUL terminator a text PGValue requires. Use PGType.GUESS unless you " ~
            "know the oid.");
        static assert(!typed,
            U.stringof ~ " declares toPGValue and toPGText or toPGBinary: two " ~
            "writers for one value. Keep the typed hooks, or toPGValue alone for " ~
            "full control.");
    }
    static if (__traits(hasMember, U, "toPGText"))
        static assert(hasPGTextWriter!U,
            U.stringof ~ " declares toPGText, but not with the signature peque " ~
            "calls. It must be callable on a const value and return text:\n" ~
            "    const(char)[] toPGText() const   // string or char[] will do");
    static if (__traits(hasMember, U, "toPGBinary"))
        static assert(hasPGBinaryWriter!U,
            U.stringof ~ " declares toPGBinary, but not with the signature peque " ~
            "calls. It must be callable on a const value and return bytes:\n" ~
            "    const(ubyte)[] toPGBinary() const   // immutable(ubyte)[] will do");
    static if (__traits(hasMember, U, "pgType"))
        static assert(hasPGType!U,
            U.stringof ~ " declares pgType, but not as a PGType known at compile " ~
            "time:\n    enum pgType = PGType.JSONB;");
    static if (hasPGType!U)
        static assert(getPgTypeInfo(U.pgType).sql_name.length,
            U.stringof ~ ".pgType names no built-in PostgreSQL type. Any other " ~
            "type's oid differs from database to database. To let the server " ~
            "infer the type, as an extension type such as geometry needs, leave " ~
            "pgType out.");
    static if (hasPGBinaryWriter!U)
        static assert(hasPGType!U,
            U.stringof ~ " declares toPGBinary but no pgType. Binary bytes are " ~
            "one type's representation, and untyped, the server would decode " ~
            "them as whatever type the query implies. Declare the type:\n" ~
            "    enum pgType = PGType.BYTEA;\n" ~
            "or write text alone, with toPGText.");
    static assert(hasPGValueWriter!U || hasPGTextWriter!U || hasPGBinaryWriter!U,
        U.stringof ~ " declares pgType but no writer: add toPGText, toPGBinary " ~
        "or both.");
}

/// Write a custom type through its hooks.
PGValue convertToPG(T)(in T value)
if (_declaresWriterHook!(Unqual!T)) {
    // Attributes inferred: asserting @safe would require it of every custom type.
    alias U = Unqual!T;
    _assertWriterHooks!U();
    static if (hasPGValueWriter!U)
        return value.toPGValue();
    else static if (hasPGBinaryWriter!U) {
        static if (is(typeof(value.toPGBinary()) : immutable(ubyte)[]))
            const(ubyte)[] bytes = value.toPGBinary();
        else
            const(ubyte)[] bytes = value.toPGBinary().idup;
        return PGValue(_declaredPGType!U(), PGFormat.BINARY, cast(const(char)[]) bytes);
    } else {
        auto text = value.toPGText();
        _enforceNoNul(text, U.stringof, _declaredPGType!U().pgTypeName);
        return PGValue(_declaredPGType!U(), PGFormat.TEXT, text ~ '\0');
    }
}

/// Inference still deduces @safe through the array and Nullable overloads for
/// peque's own element types.
unittest {
    static assert(__traits(compiles, () @safe { cast(void) convertToPG([1, 2, 3]); }),
        "int[] must still convert in @safe code");
    static assert(__traits(compiles, () @safe { cast(void) convertToPG(["a", "b"]); }),
        "string[] must still convert in @safe code");
    static assert(__traits(compiles, () @safe { cast(void) convertToPG(Nullable!int(1)); }),
        "Nullable!int must still convert in @safe code");
}


/** The oid to declare for T when there is no value to ask (a SQL NULL, an
  * empty array). A custom type reports its pgType, or GUESS, rather than having
  * a writer called on T.init, which need not be a valid value.
  **/
package(peque) PGType _declaredPGType(T)() {
    alias U = Unqual!T;
    static if (hasPGType!U)
        return U.pgType;
    else static if (_declaresWriterHook!U)
        return PGType.GUESS;
    else
        return convertToPG!T(T.init).type;
}


// String parameters: embedded NUL, invalid UTF, and what the error may reveal.
unittest {
    import std.exception: assertThrown, collectException;
    import std.algorithm.searching: canFind;

    // An embedded NUL is rejected for every string width — libpq would
    // otherwise silently truncate the value at that byte.
    convertToPG("t1\0; H").assertThrown!ConversionError;
    convertToPG("t1\0; H"w).assertThrown!ConversionError;
    convertToPG("t1\0; H"d).assertThrown!ConversionError;

    // The reported index counts code units, so it lines up with .length rather
    // than with decoded characters (indexOf, not countUntil).
    enum multibyte = "héllo\0x";          // 'é' occupies two bytes
    auto nul = collectException!ConversionError(convertToPG(multibyte));
    assert(nul !is null);
    assert(nul.msg.canFind("index 6 of 8"), nul.msg);

    // The value never appears in the error: convertToPG runs on every string
    // parameter, so echoing it would leak secrets into logs.
    auto secret = collectException!ConversionError(convertToPG("hunter2\0pw"));
    assert(secret !is null);
    assert(secret.value == "");
    assert(!secret.msg.canFind("hunter2"), secret.msg);

    // A lone surrogate is invalid UTF; transcoding raises std.utf's
    // UnicodeException, which must not escape peque's hierarchy.
    wstring loneSurrogate = cast(wstring)[cast(wchar)0xD800, 'A'];
    auto utf = collectException!ConversionError(convertToPG(loneSurrogate));
    assert(utf !is null, "invalid UTF must raise ConversionError");
    assert(utf.msg.canFind("not valid UTF"), utf.msg);
    assert(utf.value == "", "an invalid parameter must not be echoed either");
    assert(utf.next !is null, "the original UnicodeException must be chained");

    // A dstring holding an invalid code point is rejected the same way.
    dstring badCodePoint = cast(dstring)[cast(dchar)0x110000];
    assertThrown!ConversionError(convertToPG(badCodePoint));

    // A narrow string is NOT validated here: string -> char[] needs no
    // transcoding, so checking it would mean a full UTF-8 scan of every string
    // parameter for something PostgreSQL already rejects precisely (SQLSTATE
    // 22021, "invalid byte sequence for encoding UTF8"). Only wstring/dstring,
    // which must be transcoded anyway, are validated client-side.
    string invalidUtf8 = cast(string)[cast(char)0xFF, cast(char)0xFE];
    assert(convertToPG(invalidUtf8).value.length == 3);   // passed through

    // Valid values of every width still convert.
    assert(convertToPG("ok").value == "ok\0");
    assert(convertToPG("ok"w).value == "ok\0");
    assert(convertToPG("ok"d).value == "ok\0");
    assert(convertToPG("héllo").value == "héllo\0");
}

// Test that numeric params are declared with native OIDs — a NUMERIC-typed
// parameter compared to an integer column casts the column to numeric and
// defeats btree indexes.
unittest {
    assert(convertToPG(byte(1)).type    == PGType.INT2);
    assert(convertToPG(ubyte(1)).type   == PGType.INT2);
    assert(convertToPG(short(1)).type   == PGType.INT2);
    assert(convertToPG(ushort(1)).type  == PGType.INT4);
    assert(convertToPG(1).type          == PGType.INT4);
    assert(convertToPG(1u).type         == PGType.INT8);
    assert(convertToPG(1L).type         == PGType.INT8);
    assert(convertToPG(1uL).type        == PGType.NUMERIC);
    assert(convertToPG(1.0f).type       == PGType.FLOAT4);
    assert(convertToPG(1.0).type        == PGType.FLOAT8);
    assert(convertToPG([1, 2]).type     == PGType._INT4);
    assert(convertToPG([1.0, 2.0]).type == PGType._FLOAT8);
}

// Float serialization must be round-trip exact for tiny and precise
// magnitudes. Fixed-point formatting cannot do this: "%.20f" zeroes anything
// below ~5e-21.
unittest {
    import std.math: nextUp;

    static string pgText(T)(T v) {
        return convertToPG(v).value[0 .. $ - 1].idup;
    }

    // smallest subnormal double — spelled via nextUp(0.0) because ldc2's
    // lexer rejects the 4.9e-324 literal as "not representable"
    immutable minSub = nextUp(0.0);

    // Tiny magnitudes must switch to scientific notation rather than flush
    // to a row of zeros.
    assert(pgText(1.5e-25).canFind('e'));
    assert(pgText(-minSub).canFind('e'));

    assert(pgText(1.5f).to!float == 1.5f);
    assert(pgText(1.1754944e-38f).to!float == 1.1754944e-38f);  // near float.min_normal

    // Emission is exact and parseExactFloat is correctly rounded on every
    // platform, so the round-trip is the identity.
    import peque.converter.decimal: parseExactFloat;
    assert(parseExactFloat!double(pgText(1.5e-25)) == 1.5e-25);
    assert(parseExactFloat!double(pgText(-minSub)) == -minSub);
    assert(parseExactFloat!double(pgText(1.2345678901234567e-10))
        == 1.2345678901234567e-10);
    assert(parseExactFloat!double(pgText(double.max)) == double.max);
    assert(parseExactFloat!real(pgText(3.14L)) == 3.14L);
}

// Test that array element quoting/escaping in convertToPG works correctly
unittest {
    auto v = convertToPG!(string[])(["a\"b", "c\\d"]);
    auto s = v.value[0 .. $ - 1].idup; // skip terminating NUL
    assert(s == "{\"a\\\"b\",\"c\\\\d\"}");

    // Test if last symbol in element of array string escaped
    assert(convertToPG!(string[])(["a\"b", "c\\"]).value[0 .. $ - 1] == "{\"a\\\"b\",\"c\\\\\"}");

    assert(
        convertToPG!(string[][])(
            [
                ["a\"b", "c\\"],
                ["ag\"42", "mix\""],
            ]
        ).value[0 .. $ - 1] == "{{\"a\\\"b\",\"c\\\\\"},{\"ag\\\"42\",\"mix\\\"\"}}"
    );
}
