package sqlite

import "core:testing"

@(test)
test_sqlite_roundtrip :: proc(t: ^testing.T) {
	db, err := open(":memory:")
	testing.expect_value(t, err, "")
	testing.expect(t, db != nil)
	defer close(db)

	err = exec_sql(db, "CREATE TABLE kv (k TEXT PRIMARY KEY, v TEXT, n INTEGER);")
	testing.expect_value(t, err, "")

	ins, perr := prepare(db, "INSERT INTO kv (k, v, n) VALUES (?, ?, ?);")
	testing.expect_value(t, perr, "")
	defer finalize(ins)

	bind_str(ins, 1, "hello")
	bind_str(ins, 2, "world")
	bind_i64(ins, 3, 42)
	testing.expect_value(t, int(step(ins)), DONE)

	sel, serr := prepare(db, "SELECT k, v, n FROM kv WHERE k = ?;")
	testing.expect_value(t, serr, "")
	defer finalize(sel)

	bind_str(sel, 1, "hello")
	testing.expect_value(t, int(step(sel)), ROW)

	k := col_str(sel, 0, context.temp_allocator)
	v := col_str(sel, 1, context.temp_allocator)
	n := col_i64(sel, 2)
	testing.expect_value(t, k, "hello")
	testing.expect_value(t, v, "world")
	testing.expect_value(t, n, i64(42))
	testing.expect_value(t, int(step(sel)), DONE)
}
