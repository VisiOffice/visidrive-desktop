package httpclient

import "base:runtime"
import c "core:c/libc"
import "core:encoding/base64"
import "core:fmt"
import "core:os"
import "core:strings"
import "vendor:curl"

Response :: struct {
	status:  int,
	body:    string,
	etag:    string,
	err:     string,
}

@(private)
Write_State :: struct {
	buf:       ^[dynamic]byte,
	ctx:       runtime.Context,
	max_bytes: int,
	truncated: bool,
}

@(private)
Header_State :: struct {
	etag:      string,
	allocator: runtime.Allocator,
	ctx:       runtime.Context,
}

@(private)
File_Write_State :: struct {
	file:    ^os.File,
	ctx:     runtime.Context,
	written: i64,
	failed:  bool,
}

@(private)
write_callback :: proc "c" (ptr: rawptr, size: c.size_t, nmemb: c.size_t, userdata: rawptr) -> c.size_t {
	total := int(size * nmemb)
	if total <= 0 || userdata == nil {
		return 0
	}
	st := cast(^Write_State)userdata
	context = st.ctx
	limit := st.max_bytes if st.max_bytes > 0 else 4 * 1024 * 1024
	remaining := limit - len(st.buf)
	if remaining <= 0 {
		st.truncated = true
		return 0
	}
	if total > remaining {
		src := ([^]byte)(ptr)[:remaining]
		append(st.buf, ..src)
		st.truncated = true
		return 0
	}
	src := ([^]byte)(ptr)[:total]
	append(st.buf, ..src)
	return size * nmemb
}

@(private)
header_callback :: proc "c" (ptr: rawptr, size: c.size_t, nmemb: c.size_t, userdata: rawptr) -> c.size_t {
	total := int(size * nmemb)
	if total <= 0 || userdata == nil {
		return size * nmemb
	}
	st := cast(^Header_State)userdata
	context = st.ctx
	line := strings.trim_space(string(([^]byte)(ptr)[:total]))
	colon := strings.index_byte(line, ':')
	if colon > 0 {
		key := strings.trim_space(line[:colon])
		if strings.equal_fold(key, "ETag") {
			val := strings.trim_space(line[colon + 1:])
			st.etag = strings.clone(val, st.allocator)
		}
	}
	return size * nmemb
}

@(private)
file_write_callback :: proc "c" (ptr: rawptr, size: c.size_t, nmemb: c.size_t, userdata: rawptr) -> c.size_t {
	total := int(size * nmemb)
	if total <= 0 || userdata == nil {
		return 0
	}
	st := cast(^File_Write_State)userdata
	context = st.ctx
	if st.failed || st.file == nil {
		return 0
	}
	src := ([^]byte)(ptr)[:total]
	n, err := os.write(st.file, src)
	if err != nil || n != total {
		st.failed = true
		return 0
	}
	st.written += i64(n)
	return size * nmemb
}

basic_auth_header :: proc(user, pass: string, allocator := context.temp_allocator) -> string {
	raw := strings.concatenate({user, ":", pass}, context.temp_allocator)
	encoded := base64.encode(transmute([]byte)raw, base64.ENC_TABLE, context.temp_allocator)
	return strings.concatenate({"Authorization: Basic ", encoded}, allocator)
}

@(private = "file")
@(thread_local)
tl_curl_handle: ^curl.CURL

@(private = "file")
acquire_thread_curl :: proc() -> ^curl.CURL {
	if tl_curl_handle == nil {
		tl_curl_handle = curl.easy_init()
	} else {
		curl.easy_reset(tl_curl_handle)
	}
	return tl_curl_handle
}

do_request :: proc(
	method: string,
	url: string,
	headers: []string = nil,
	body: string = "",
	timeout_secs: int = 30,
	allocator := context.temp_allocator,
	max_bytes: int = 4 * 1024 * 1024,
) -> Response {
	handle := acquire_thread_curl()
	if handle == nil {
		return Response{err = "curl_easy_init failed"}
	}

	buf := make([dynamic]byte, 0, 2048, allocator)
	state := Write_State{buf = &buf, ctx = context, max_bytes = max_bytes}
	hstate := Header_State{allocator = allocator, ctx = context}

	curl_url := strings.clone_to_cstring(url, context.temp_allocator)
	curl.easy_setopt(handle, .URL, curl_url)
	curl.easy_setopt(handle, .WRITEFUNCTION, write_callback)
	curl.easy_setopt(handle, .WRITEDATA, &state)
	curl.easy_setopt(handle, .HEADERFUNCTION, header_callback)
	curl.easy_setopt(handle, .HEADERDATA, &hstate)
	curl.easy_setopt(handle, .TIMEOUT, c.long(timeout_secs))
	curl.easy_setopt(handle, .FOLLOWLOCATION, c.long(0))
	curl.easy_setopt(handle, .NOSIGNAL, c.long(1))
	curl.easy_setopt(handle, .TCP_KEEPALIVE, c.long(1))

	if method != "GET" {
		cmethod := strings.clone_to_cstring(method, context.temp_allocator)
		curl.easy_setopt(handle, .CUSTOMREQUEST, cmethod)
	}
	if len(body) > 0 {
		curl.easy_setopt(handle, .POSTFIELDS, raw_data(body))
		curl.easy_setopt(handle, .POSTFIELDSIZE, c.long(len(body)))
	} else if method == "PUT" {
		empty_body := ""
		curl.easy_setopt(handle, .POSTFIELDS, raw_data(empty_body))
		curl.easy_setopt(handle, .POSTFIELDSIZE, c.long(0))
	}

	slist: ^curl.slist = nil
	for h in headers {
		ch := strings.clone_to_cstring(h, context.temp_allocator)
		slist = curl.slist_append(slist, ch)
	}
	if slist != nil {
		curl.easy_setopt(handle, .HTTPHEADER, slist)
	}
	defer if slist != nil {
		curl.slist_free_all(slist)
	}

	res := curl.easy_perform(handle)
	if res != .E_OK && !(res == .E_WRITE_ERROR && state.truncated) {
		return Response{err = fmt.aprintf("curl perform failed: %v", res, allocator = allocator)}
	}

	code: c.long = 0
	curl.easy_getinfo(handle, .RESPONSE_CODE, &code)
	return Response{status = int(code), body = string(buf[:]), etag = hstate.etag}
}

get :: proc(
	url: string,
	headers: []string = nil,
	timeout_secs: int = 30,
	allocator := context.temp_allocator,
	max_bytes: int = 4 * 1024 * 1024,
) -> Response {
	return do_request("GET", url, headers, "", timeout_secs, allocator, max_bytes)
}

post :: proc(
	url: string,
	body: string,
	headers: []string = nil,
	timeout_secs: int = 30,
	allocator := context.temp_allocator,
) -> Response {
	return do_request("POST", url, headers, body, timeout_secs, allocator)
}

del :: proc(
	url: string,
	headers: []string = nil,
	timeout_secs: int = 30,
	allocator := context.temp_allocator,
) -> Response {
	return do_request("DELETE", url, headers, "", timeout_secs, allocator)
}

put_bytes :: proc(
	url: string,
	data: []byte,
	headers: []string = nil,
	timeout_secs: int = 120,
	allocator := context.temp_allocator,
) -> Response {
	return do_request("PUT", url, headers, string(data), timeout_secs, allocator)
}

// download_to_file streams an HTTP GET response directly into dest_path without
// buffering the entire file in memory. Supports optional Range headers.
download_to_file :: proc(
	url: string,
	dest_path: string,
	headers: []string = nil,
	timeout_secs: int = 600,
	allocator := context.temp_allocator,
) -> (status: int, written: i64, err_msg: string) {
	handle := acquire_thread_curl()
	if handle == nil {
		return 0, 0, "curl_easy_init failed"
	}

	f, ferr := os.open(dest_path, {.Write, .Create, .Trunc}, os.perm_number(0o600))
	if ferr != nil {
		return 0, 0, fmt.aprintf("open %s: %v", dest_path, ferr, allocator = allocator)
	}
	defer os.close(f)

	state := File_Write_State{file = f, ctx = context}
	curl_url := strings.clone_to_cstring(url, context.temp_allocator)
	curl.easy_setopt(handle, .URL, curl_url)
	curl.easy_setopt(handle, .WRITEFUNCTION, file_write_callback)
	curl.easy_setopt(handle, .WRITEDATA, &state)
	curl.easy_setopt(handle, .TIMEOUT, c.long(timeout_secs))
	curl.easy_setopt(handle, .FOLLOWLOCATION, c.long(0))
	curl.easy_setopt(handle, .NOSIGNAL, c.long(1))
	curl.easy_setopt(handle, .TCP_KEEPALIVE, c.long(1))

	slist: ^curl.slist = nil
	for h in headers {
		ch := strings.clone_to_cstring(h, context.temp_allocator)
		slist = curl.slist_append(slist, ch)
	}
	if slist != nil {
		curl.easy_setopt(handle, .HTTPHEADER, slist)
	}
	defer if slist != nil {
		curl.slist_free_all(slist)
	}

	res := curl.easy_perform(handle)
	if res != .E_OK || state.failed {
		return 0, state.written, fmt.aprintf("download failed: %v", res, allocator = allocator)
	}

	code: c.long = 0
	curl.easy_getinfo(handle, .RESPONSE_CODE, &code)
	return int(code), state.written, ""
}
