package sqlite

import "core:c"
import "core:fmt"
import "core:strings"

when ODIN_OS == .Windows {
	foreign import libsqlite3 "system:sqlite3.lib"
} else {
	foreign import libsqlite3 "system:sqlite3"
}

DB :: struct {}
Stmt :: struct {}

OK :: 0
ERROR :: 1
BUSY :: 5
CONSTRAINT :: 19
ROW :: 100
DONE :: 101

NULL_TYPE :: 5

OPEN_READONLY :: 0x00000001
OPEN_READWRITE :: 0x00000002
OPEN_CREATE :: 0x00000004
OPEN_FULLMUTEX :: 0x00010000

// SQLITE_TRANSIENT tells SQLite to make its own copy of bound text immediately.
TRANSIENT :: rawptr(uintptr(max(uintptr)))

@(default_calling_convention = "c", link_prefix = "sqlite3_")
foreign libsqlite3 {
	open_v2 :: proc(filename: cstring, ppDb: ^^DB, flags: c.int, zVfs: cstring) -> c.int ---
	close_v2 :: proc(db: ^DB) -> c.int ---
	exec :: proc(db: ^DB, sql: cstring, callback: rawptr, arg: rawptr, errmsg: ^cstring) -> c.int ---
	free :: proc(ptr: rawptr) ---
	errmsg :: proc(db: ^DB) -> cstring ---
	busy_timeout :: proc(db: ^DB, ms: c.int) -> c.int ---
	changes :: proc(db: ^DB) -> c.int ---

	prepare_v2 :: proc(db: ^DB, zSql: cstring, nByte: c.int, ppStmt: ^^Stmt, pzTail: ^cstring) -> c.int ---
	finalize :: proc(stmt: ^Stmt) -> c.int ---
	reset :: proc(stmt: ^Stmt) -> c.int ---
	clear_bindings :: proc(stmt: ^Stmt) -> c.int ---
	step :: proc(stmt: ^Stmt) -> c.int ---

	bind_null :: proc(stmt: ^Stmt, idx: c.int) -> c.int ---
	bind_int64 :: proc(stmt: ^Stmt, idx: c.int, val: i64) -> c.int ---
	bind_text :: proc(stmt: ^Stmt, idx: c.int, val: [^]u8, n: c.int, destructor: rawptr) -> c.int ---

	column_type :: proc(stmt: ^Stmt, col: c.int) -> c.int ---
	column_int64 :: proc(stmt: ^Stmt, col: c.int) -> i64 ---
	column_text :: proc(stmt: ^Stmt, col: c.int) -> [^]u8 ---
	column_bytes :: proc(stmt: ^Stmt, col: c.int) -> c.int ---
}

open :: proc(path: string, allocator := context.temp_allocator) -> (db: ^DB, err: string) {
	cpath := strings.clone_to_cstring(path, context.temp_allocator)
	rc := open_v2(cpath, &db, OPEN_READWRITE | OPEN_CREATE | OPEN_FULLMUTEX, nil)
	if rc != OK || db == nil {
		msg := string(errmsg(db)) if db != nil else "sqlite3_open_v2 failed"
		if db != nil {
			close_v2(db)
		}
		return nil, strings.clone(msg, allocator)
	}
	busy_timeout(db, 5000)
	// Enable WAL + foreign keys for durability and safe concurrent readers.
	if e := exec_sql(db, "PRAGMA journal_mode=WAL; PRAGMA synchronous=NORMAL; PRAGMA foreign_keys=ON;", allocator); e != "" {
		close_v2(db)
		return nil, e
	}
	return db, ""
}

close :: proc(db: ^DB) {
	if db != nil {
		close_v2(db)
	}
}

exec_sql :: proc(db: ^DB, sql: string, allocator := context.temp_allocator) -> string {
	csql := strings.clone_to_cstring(sql, context.temp_allocator)
	raw_err: cstring = nil
	rc := exec(db, csql, nil, nil, &raw_err)
	if rc != OK {
		defer if raw_err != nil {
			free(rawptr(raw_err))
		}
		if raw_err != nil {
			return strings.clone(string(raw_err), allocator)
		}
		return fmt.aprintf("sqlite exec failed (rc=%d): %s", rc, string(errmsg(db)), allocator = allocator)
	}
	return ""
}

prepare :: proc(db: ^DB, sql: string, allocator := context.temp_allocator) -> (stmt: ^Stmt, err: string) {
	csql := strings.clone_to_cstring(sql, context.temp_allocator)
	rc := prepare_v2(db, csql, c.int(len(sql)), &stmt, nil)
	if rc != OK || stmt == nil {
		return nil, fmt.aprintf("sqlite prepare failed (rc=%d): %s", rc, string(errmsg(db)), allocator = allocator)
	}
	return stmt, ""
}

bind_str :: proc(stmt: ^Stmt, idx: int, val: string) -> c.int {
	if len(val) == 0 {
		empty: u8 = 0
		return bind_text(stmt, c.int(idx), &empty, 0, TRANSIENT)
	}
	return bind_text(stmt, c.int(idx), raw_data(val), c.int(len(val)), TRANSIENT)
}

bind_opt_str :: proc(stmt: ^Stmt, idx: int, val: string) -> c.int {
	if len(val) == 0 {
		return bind_null(stmt, c.int(idx))
	}
	return bind_str(stmt, idx, val)
}

bind_i64 :: proc(stmt: ^Stmt, idx: int, val: i64) -> c.int {
	return bind_int64(stmt, c.int(idx), val)
}

bind_bool :: proc(stmt: ^Stmt, idx: int, val: bool) -> c.int {
	return bind_int64(stmt, c.int(idx), 1 if val else 0)
}

col_str :: proc(stmt: ^Stmt, col: int, allocator := context.allocator) -> string {
	if column_type(stmt, c.int(col)) == NULL_TYPE {
		return ""
	}
	n := int(column_bytes(stmt, c.int(col)))
	if n <= 0 {
		return ""
	}
	ptr := column_text(stmt, c.int(col))
	if ptr == nil {
		return ""
	}
	return strings.clone(string(ptr[:n]), allocator)
}

col_i64 :: proc(stmt: ^Stmt, col: int) -> i64 {
	if column_type(stmt, c.int(col)) == NULL_TYPE {
		return 0
	}
	return column_int64(stmt, c.int(col))
}

col_bool :: proc(stmt: ^Stmt, col: int) -> bool {
	return col_i64(stmt, col) != 0
}
