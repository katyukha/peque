/** `Bytea` model fields: the table schemaSQL creates, and a round trip through
  * it, NULL included.
  **/
module peque.orm.tests.bytea;

private import std.process: environment;
private import std.typecons: Nullable;

private import peque;
private import peque.orm;


@model("bt_files")
struct BtFile {
    @primaryKey int            id;
    @field      Bytea          data;
    @field      Nullable!Bytea thumb;
}

alias BtReg = Registry!(Bind!(BtFile, ModelRepo!BtFile));

private Connection makeConn() {
    return Connection(
        dbname:   environment.get("POSTGRES_DB",       "peque-test"),
        user:     environment.get("POSTGRES_USER",     "peque"),
        password: environment.get("POSTGRES_PASSWORD", "peque"),
        host:     environment.get("POSTGRES_HOST",     "localhost"),
        port:     environment.get("POSTGRES_PORT",     "5432"),
    );
}

unittest {
    auto c = makeConn();
    c.exec("DROP TABLE IF EXISTS bt_files;");
    c.exec(schemaSQL!BtReg());
    assert(c.exec("SELECT data_type FROM information_schema.columns " ~
                  "WHERE table_name = 'bt_files' AND column_name = 'data'")
            .ensureQueryOk[0][0].get!string == "bytea");

    auto repo = Repository!(BtFile, Connection)(&c);
    auto f = BtFile(0, Bytea(cast(immutable(ubyte)[]) [0x00, 0x5c, 0xff]));
    f = repo.insert(f);

    auto got = repo.findById(f.id).get;
    assert(got.data == f.data);
    assert(got.thumb.isNull);

    got.thumb = Bytea(cast(immutable(ubyte)[]) [0x01]);
    repo.update(got);
    assert(repo.findById(f.id).get.thumb.get.bytes == cast(immutable(ubyte)[]) [0x01]);
}
