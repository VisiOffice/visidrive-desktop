package api

import "core:crypto/hash"
import "core:encoding/base64"
import "core:encoding/json"
import "core:fmt"
import "core:io"
import "core:os"
import "core:strings"
import "visidrive:engine"
import "visidrive:httpclient"

url_encode_component :: proc(s: string, allocator := context.allocator) -> string {
	b := strings.builder_make(allocator)
	for i := 0; i < len(s); i += 1 {
		ch := s[i]
		if (ch >= 'A' && ch <= 'Z') ||
		   (ch >= 'a' && ch <= 'z') ||
		   (ch >= '0' && ch <= '9') ||
		   ch == '-' || ch == '_' || ch == '.' || ch == '~' {
			strings.write_byte(&b, ch)
		} else {
			fmt.sbprintf(&b, "%%%02X", ch)
		}
	}
	return strings.to_string(b)
}

url_decode_component :: proc(s: string, allocator := context.allocator) -> string {
	b := strings.builder_make(allocator)
	for i := 0; i < len(s); i += 1 {
		ch := s[i]
		if ch == '+' {
			strings.write_byte(&b, ' ')
		} else if ch == '%' && i + 2 < len(s) {
			hi := hex_nibble(s[i + 1])
			lo := hex_nibble(s[i + 2])
			if hi >= 0 && lo >= 0 {
				strings.write_byte(&b, u8((hi << 4) | lo))
				i += 2
				continue
			}
			strings.write_byte(&b, ch)
		} else {
			strings.write_byte(&b, ch)
		}
	}
	return strings.to_string(b)
}

@(private = "file")
hex_nibble :: proc(ch: u8) -> int {
	switch ch {
	case '0' ..= '9':
		return int(ch - '0')
	case 'a' ..= 'f':
		return int(ch - 'a') + 10
	case 'A' ..= 'F':
		return int(ch - 'A') + 10
	}
	return -1
}

@(private = "file")
auth_header :: proc(c: ^Client) -> string {
	return fmt.tprintf("Authorization: Bearer %s", c.token)
}

@(private = "file")
api_url :: proc(c: ^Client, suffix: string) -> string {
	return fmt.tprintf("%s%s", strings.trim_right(c.api_origin, "/"), suffix)
}

fetch_status :: proc(c: ^Client, allocator := context.allocator) -> (st: Status_JSON, err_msg: string) {
	headers := []string{auth_header(c)}
	res := httpclient.get(api_url(c, "/api/status"), headers, 15, context.temp_allocator)
	if res.err != "" {
		return {}, strings.clone(res.err, allocator)
	}
	if res.status != 200 {
		return {}, fmt.aprintf("status failed (%d): %s", res.status, strings.trim_space(res.body), allocator = allocator)
	}
	if uerr := json.unmarshal(transmute([]byte)res.body, &st, allocator = allocator); uerr != nil {
		return {}, fmt.aprintf("invalid status JSON: %v", uerr, allocator = allocator)
	}
	return st, ""
}

// fetch_snapshot pages GET /api/sync/snapshot with cursor-before-snapshot semantics.
fetch_snapshot :: proc(c: ^Client, allocator := context.allocator) -> engine.Snapshot_Result {
	out := engine.Snapshot_Result{
		entries = make([dynamic]engine.Remote_Entry, 0, 64, allocator),
	}
	page_token := ""
	headers := []string{auth_header(c)}

	for page_i := 0; page_i < 10000; page_i += 1 {
		suffix := "/api/sync/snapshot?limit=500&include_shared=1"
		if len(page_token) > 0 {
			suffix = fmt.tprintf("/api/sync/snapshot?limit=500&include_shared=1&page_token=%s", url_encode_component(page_token, context.temp_allocator))
		}
		res := httpclient.get(api_url(c, suffix), headers, 30, context.temp_allocator, 16 * 1024 * 1024)
		if res.err != "" {
			out.err = strings.clone(res.err, allocator)
			return out
		}
		if res.status != 200 {
			out.err = fmt.aprintf("snapshot failed (%d): %s", res.status, strings.trim_space(res.body), allocator = allocator)
			return out
		}
		page: Snapshot_Page_JSON
		if uerr := json.unmarshal(transmute([]byte)res.body, &page, allocator = context.temp_allocator); uerr != nil {
			out.err = fmt.aprintf("invalid snapshot JSON: %v", uerr, allocator = allocator)
			return out
		}
		if page_i == 0 {
			out.cursor = page.cursor
			out.root_id = strings.clone(page.root_id, allocator)
		}
		for item in page.items {
			append(&out.entries, engine.Remote_Entry{
				node_id        = strings.clone(item.node_id, allocator),
				parent_id      = strings.clone(item.parent_id, allocator),
				name           = strings.clone(item.name, allocator),
				is_folder      = item.folder,
				version_id     = strings.clone(item.version_id, allocator),
				sha256         = strings.clone(item.sha256, allocator),
				size           = item.size,
				modified       = strings.clone(item.modified, allocator),
				app            = strings.clone(item.app, allocator),
				locked         = item.locked,
				role           = strings.clone(item.role, allocator),
				shared         = item.shared,
				shared_root_id = strings.clone(item.shared_root_id, allocator),
				owner_email    = strings.clone(item.owner_email, allocator),
			})
		}
		if !page.has_more || len(page.next_page_token) == 0 {
			break
		}
		page_token = strings.clone(page.next_page_token, context.temp_allocator)
	}
	return out
}

fetch_changes :: proc(c: ^Client, since: i64, allocator := context.allocator) -> engine.Changes_Result {
	out := engine.Changes_Result{
		cursor  = since,
		changes = make([dynamic]engine.Change_Event, 0, 16, allocator),
	}
	headers := []string{auth_header(c)}
	suffix := fmt.tprintf("/api/changes?since=%d", since)
	res := httpclient.get(api_url(c, suffix), headers, 30, context.temp_allocator, 16 * 1024 * 1024)
	if res.err != "" {
		out.err = strings.clone(res.err, allocator)
		return out
	}
	if res.status != 200 {
		out.err = fmt.aprintf("changes failed (%d): %s", res.status, strings.trim_space(res.body), allocator = allocator)
		return out
	}
	feed: Changes_Feed_JSON
	if uerr := json.unmarshal(transmute([]byte)res.body, &feed, allocator = context.temp_allocator); uerr != nil {
		out.err = fmt.aprintf("invalid changes JSON: %v", uerr, allocator = allocator)
		return out
	}
	out.cursor = feed.cursor
	out.reset = feed.reset
	for ch in feed.changes {
		append(&out.changes, engine.Change_Event{
			seq        = ch.seq,
			kind       = strings.clone(ch.kind, allocator),
			node_id    = strings.clone(ch.node_id, allocator),
			parent_id  = strings.clone(ch.parent_id, allocator),
			name       = strings.clone(ch.name, allocator),
			path       = strings.clone(ch.path, allocator),
			old_path   = strings.clone(ch.oldPath, allocator),
			folder     = ch.folder,
			version_id = strings.clone(ch.version_id, allocator),
			sha256     = strings.clone(ch.sha256, allocator),
			size       = ch.size,
			modified   = strings.clone(ch.modified, allocator),
			app        = strings.clone(ch.app, allocator),
		})
	}
	return out
}

// wait_changes blocks on GET /api/sync/wait?since=<cursor>&timeout=<secs>.
wait_changes :: proc(c: ^Client, since: i64, timeout_secs: int = 55) -> (resp: Wait_Response_JSON, err_msg: string) {
	headers := []string{auth_header(c)}
	suffix := fmt.tprintf("/api/sync/wait?since=%d&timeout=%d", since, timeout_secs)
	res := httpclient.get(api_url(c, suffix), headers, timeout_secs + 15, context.temp_allocator)
	if res.err != "" {
		return {}, res.err
	}
	if res.status != 200 {
		return {}, fmt.tprintf("sync wait failed (%d): %s", res.status, strings.trim_space(res.body))
	}
	if uerr := json.unmarshal(transmute([]byte)res.body, &resp, allocator = context.temp_allocator); uerr != nil {
		return {}, fmt.tprintf("invalid sync wait JSON: %v", uerr)
	}
	return resp, ""
}

// try_upload_by_hash attempts zero-byte deduplication via POST /api/uploads/by-hash (#56).
try_upload_by_hash :: proc(
	c: ^Client,
	rel_path: string,
	sha256: string,
	size: i64,
	if_none_match: bool,
	expected_version_id: string,
	allocator := context.temp_allocator,
) -> (result: engine.Write_Result, matched: bool) {
	if len(sha256) != 64 {
		return {}, false
	}
	Req :: struct {
		key:                 string `json:"key"`,
		size:                i64    `json:"size"`,
		sha256:              string `json:"sha256"`,
		if_none_match:       bool   `json:"if_none_match,omitempty"`,
		expected_version_id: string `json:"expected_version_id,omitempty"`,
	}
	body_bytes, merr := json.marshal(Req{
		key                 = rel_path,
		size                = size,
		sha256              = sha256,
		if_none_match       = if_none_match,
		expected_version_id = expected_version_id,
	}, allocator = context.temp_allocator)
	if merr != nil {
		return {}, false
	}
	headers := []string{auth_header(c), "Content-Type: application/json"}
	res := httpclient.post(api_url(c, "/api/uploads/by-hash"), string(body_bytes), headers, 30, context.temp_allocator)
	if res.err != "" || res.status == 404 {
		return {}, false
	}
	if res.status == 409 {
		return engine.Write_Result{conflict = true, err = strings.clone(res.body, allocator)}, true
	}
	if res.status == 413 {
		return engine.Write_Result{quota_full = true, err = strings.clone(res.body, allocator)}, true
	}
	if res.status == 201 {
		parsed: Upload_Commit_JSON
		if json.unmarshal(transmute([]byte)res.body, &parsed, allocator = context.temp_allocator) == nil {
			return engine.Write_Result{
				ok         = true,
				node_id    = strings.clone(parsed.node_id, allocator),
				version_id = strings.clone(parsed.version_id, allocator),
				sha256     = strings.clone(parsed.sha256, allocator),
				size       = parsed.size,
				modified   = strings.clone(parsed.modified, allocator),
			}, true
		}
	}
	return {}, false
}

// upload_file uploads a local file using:
//   1. Upload-by-hash fast path (#56)
//   2. Direct conditional PUT /api/file for files <= 8 MiB
//   3. Resumable multipart upload via /api/uploads (#55) for larger files
upload_file :: proc(
	c: ^Client,
	rel_path: string,
	local_file_path: string,
	sha256: string,
	size: i64,
	if_none_match: bool,
	expected_version_id: string,
	allocator := context.temp_allocator,
) -> engine.Write_Result {
	// 1. Try zero-byte dedup first.
	if dedup_res, matched := try_upload_by_hash(c, rel_path, sha256, size, if_none_match, expected_version_id, allocator); matched {
		return dedup_res
	}

	// 2. Small files (<= 8 MiB): conditional PUT /api/file.
	if size <= MULTIPART_THRESHOLD {
		return upload_small_put(c, rel_path, local_file_path, sha256, if_none_match, expected_version_id, allocator)
	}

	// 3. Large files (> 8 MiB): resumable multipart upload with per-part SHA-256.
	return upload_multipart(c, rel_path, local_file_path, sha256, size, if_none_match, expected_version_id, allocator)
}

@(private = "file")
upload_small_put :: proc(
	c: ^Client,
	rel_path: string,
	local_file_path: string,
	sha256: string,
	if_none_match: bool,
	expected_version_id: string,
	allocator := context.temp_allocator,
) -> engine.Write_Result {
	data, rerr := os.read_entire_file_from_path(local_file_path, context.temp_allocator)
	if rerr != nil {
		return engine.Write_Result{err = fmt.aprintf("read %s: %v", local_file_path, rerr, allocator = allocator)}
	}

	headers := make([dynamic]string, 0, 4, context.temp_allocator)
	append(&headers, auth_header(c))
	if if_none_match {
		append(&headers, "If-None-Match: *")
	} else if len(expected_version_id) > 0 {
		append(&headers, fmt.tprintf("If-Match: %s", expected_version_id))
	}

	url := api_url(c, fmt.tprintf("/api/file?key=%s", url_encode_component(rel_path, context.temp_allocator)))
	res := httpclient.put_bytes(url, data, headers[:], 180, context.temp_allocator)
	if res.err != "" {
		return engine.Write_Result{err = strings.clone(res.err, allocator)}
	}
	if res.status == 409 {
		return engine.Write_Result{conflict = true, err = strings.clone(res.body, allocator)}
	}
	if res.status == 413 {
		return engine.Write_Result{quota_full = true, err = strings.clone(res.body, allocator)}
	}
	if res.status == 422 {
		return engine.Write_Result{refused = true, err = strings.clone(res.body, allocator)}
	}
	if res.status != 201 && res.status != 200 {
		return engine.Write_Result{err = fmt.aprintf("PUT /api/file failed (%d): %s", res.status, strings.trim_space(res.body), allocator = allocator)}
	}
	ver := strings.trim(strings.trim_prefix(res.etag, "W/"), "\"")
	return engine.Write_Result{
		ok         = true,
		version_id = strings.clone(ver, allocator),
		sha256     = strings.clone(sha256, allocator),
		size       = i64(len(data)),
	}
}

@(private = "file")
upload_multipart :: proc(
	c: ^Client,
	rel_path: string,
	local_file_path: string,
	sha256: string,
	size: i64,
	if_none_match: bool,
	expected_version_id: string,
	allocator := context.temp_allocator,
) -> engine.Write_Result {
	Init_Req :: struct {
		key:                 string `json:"key"`,
		size:                i64    `json:"size"`,
		sha256:              string `json:"sha256,omitempty"`,
		if_none_match:       bool   `json:"if_none_match,omitempty"`,
		expected_version_id: string `json:"expected_version_id,omitempty"`,
	}
	init_body, merr := json.marshal(Init_Req{
		key                 = rel_path,
		size                = size,
		sha256              = sha256,
		if_none_match       = if_none_match,
		expected_version_id = expected_version_id,
	}, allocator = context.temp_allocator)
	if merr != nil {
		return engine.Write_Result{err = "marshal multipart init failed"}
	}
	headers := []string{auth_header(c), "Content-Type: application/json"}
	init_res := httpclient.post(api_url(c, "/api/uploads"), string(init_body), headers, 30, context.temp_allocator)
	if init_res.err != "" {
		return engine.Write_Result{err = strings.clone(init_res.err, allocator)}
	}
	if init_res.status == 409 {
		return engine.Write_Result{conflict = true, err = strings.clone(init_res.body, allocator)}
	}
	if init_res.status == 413 {
		return engine.Write_Result{quota_full = true, err = strings.clone(init_res.body, allocator)}
	}
	if init_res.status != 201 {
		return engine.Write_Result{err = fmt.aprintf("init upload failed (%d): %s", init_res.status, strings.trim_space(init_res.body), allocator = allocator)}
	}

	init_data: Init_Upload_JSON
	if uerr := json.unmarshal(transmute([]byte)init_res.body, &init_data, allocator = context.temp_allocator); uerr != nil {
		return engine.Write_Result{err = "invalid init upload JSON"}
	}
	// Server may have deduplicated directly in POST /api/uploads!
	if init_data.deduplicated {
		return engine.Write_Result{
			ok         = true,
			node_id    = strings.clone(init_data.node_id, allocator),
			version_id = strings.clone(init_data.version_id, allocator),
			sha256     = strings.clone(init_data.sha256, allocator),
			size       = init_data.size,
			modified   = strings.clone(init_data.modified, allocator),
		}
	}

	f, ferr := os.open(local_file_path, {.Read})
	if ferr != nil {
		return engine.Write_Result{err = fmt.aprintf("open %s: %v", local_file_path, ferr, allocator = allocator)}
	}
	defer os.close(f)

	Completed_Part :: struct {
		part_number:     int    `json:"part_number"`,
		etag:            string `json:"etag"`,
		checksum_sha256: string `json:"checksum_sha256"`,
	}
	completed := make([dynamic]Completed_Part, 0, init_data.part_count, context.temp_allocator)
	part_buf := make([]byte, int(init_data.part_size), context.temp_allocator)

	for pnum := 1; pnum <= init_data.part_count; pnum += 1 {
		offset := i64(pnum - 1) * init_data.part_size
		remaining := size - offset
		to_read := int(min(init_data.part_size, remaining))
		if to_read < 0 {
			to_read = 0
		}
		got := 0
		for got < to_read {
			n, rerr := os.read_at(f, part_buf[got:to_read], offset + i64(got))
			if n > 0 {
				got += int(n)
			}
			if rerr == io.Error.EOF {
				break
			}
			if rerr != nil {
				return engine.Write_Result{err = fmt.aprintf("read part %d failed: %v", pnum, rerr, allocator = allocator)}
			}
		}
		slice := part_buf[:got]

		digest: [32]byte
		hash.hash_bytes_to_buffer(.SHA256, slice, digest[:])
		b64_sum := base64.encode(digest[:], base64.ENC_TABLE, context.temp_allocator)

		// Mint a checksum-bound presigned URL for this part via POST /api/uploads/{id}/parts.
		Part_Req_Item :: struct {
			part_number:     int    `json:"part_number"`,
			checksum_sha256: string `json:"checksum_sha256"`,
		}
		Part_Req :: struct {
			parts: []Part_Req_Item `json:"parts"`,
		}
		preq_bytes, _ := json.marshal(Part_Req{parts = []Part_Req_Item{{part_number = pnum, checksum_sha256 = b64_sum}}}, allocator = context.temp_allocator)
		parts_url := api_url(c, fmt.tprintf("/api/uploads/%s/parts", init_data.id))
		pres := httpclient.post(parts_url, string(preq_bytes), headers, 30, context.temp_allocator)
		if pres.err != "" || pres.status != 200 {
			return engine.Write_Result{err = fmt.aprintf("presign part %d failed (%d)", pnum, pres.status, allocator = allocator)}
		}
		pdata: Refresh_Parts_JSON
		if json.unmarshal(transmute([]byte)pres.body, &pdata, allocator = context.temp_allocator) != nil || len(pdata.parts) != 1 {
			return engine.Write_Result{err = "invalid presign part response"}
		}

		put_headers := []string{fmt.tprintf("x-amz-checksum-sha256: %s", b64_sum)}
		up_res := httpclient.put_bytes(pdata.parts[0].url, slice, put_headers, 300, context.temp_allocator)
		if up_res.err != "" || up_res.status < 200 || up_res.status >= 300 {
			return engine.Write_Result{err = fmt.aprintf("upload part %d failed (%d): %s", pnum, up_res.status, up_res.err, allocator = allocator)}
		}
		append(&completed, Completed_Part{
			part_number     = pnum,
			etag            = up_res.etag,
			checksum_sha256 = b64_sum,
		})
	}

	Complete_Req :: struct {
		parts:  []Completed_Part `json:"parts"`,
		sha256: string           `json:"sha256,omitempty"`,
	}
	comp_bytes, _ := json.marshal(Complete_Req{parts = completed[:], sha256 = sha256}, allocator = context.temp_allocator)
	comp_url := api_url(c, fmt.tprintf("/api/uploads/%s/complete", init_data.id))
	comp_res := httpclient.post(comp_url, string(comp_bytes), headers, 180, context.temp_allocator)
	if comp_res.err != "" {
		return engine.Write_Result{err = strings.clone(comp_res.err, allocator)}
	}
	if comp_res.status == 409 {
		return engine.Write_Result{conflict = true, err = strings.clone(comp_res.body, allocator)}
	}
	if comp_res.status == 413 {
		return engine.Write_Result{quota_full = true, err = strings.clone(comp_res.body, allocator)}
	}
	if comp_res.status == 422 {
		return engine.Write_Result{refused = true, err = strings.clone(comp_res.body, allocator)}
	}
	if comp_res.status != 201 {
		return engine.Write_Result{err = fmt.aprintf("complete upload failed (%d): %s", comp_res.status, strings.trim_space(comp_res.body), allocator = allocator)}
	}
	parsed: Upload_Commit_JSON
	if json.unmarshal(transmute([]byte)comp_res.body, &parsed, allocator = context.temp_allocator) != nil {
		return engine.Write_Result{err = "invalid complete upload JSON"}
	}
	return engine.Write_Result{
		ok         = true,
		node_id    = strings.clone(parsed.node_id, allocator),
		version_id = strings.clone(parsed.version_id, allocator),
		sha256     = strings.clone(parsed.sha256, allocator),
		size       = parsed.size,
		modified   = strings.clone(parsed.modified, allocator),
	}
}

mkdir_remote :: proc(c: ^Client, rel_path: string, allocator := context.temp_allocator) -> engine.Write_Result {
	key := fmt.tprintf("%s/", strings.trim_right(rel_path, "/"))
	headers := []string{auth_header(c)}
	url := api_url(c, fmt.tprintf("/api/folder?key=%s", url_encode_component(key, context.temp_allocator)))
	res := httpclient.post(url, "", headers, 20, context.temp_allocator)
	if res.err != "" {
		return engine.Write_Result{err = strings.clone(res.err, allocator)}
	}
	if res.status == 409 {
		return engine.Write_Result{conflict = true, err = strings.clone(res.body, allocator)}
	}
	if res.status != 201 && res.status != 204 {
		return engine.Write_Result{err = fmt.aprintf("mkdir failed (%d): %s", res.status, strings.trim_space(res.body), allocator = allocator)}
	}
	return engine.Write_Result{ok = true}
}

move_node :: proc(
	c: ^Client,
	node_id: string,
	expected_parent_id: string,
	expected_name: string,
	target_parent_id: string,
	target_name: string,
	allocator := context.temp_allocator,
) -> engine.Write_Result {
	Req :: struct {
		node_id:            string `json:"node_id"`,
		expected_parent_id: string `json:"expected_parent_id,omitempty"`,
		expected_name:      string `json:"expected_name,omitempty"`,
		parent_id:          string `json:"parent_id,omitempty"`,
		name:               string `json:"name,omitempty"`,
	}
	body, _ := json.marshal(Req{
		node_id            = node_id,
		expected_parent_id = expected_parent_id,
		expected_name      = expected_name,
		parent_id          = target_parent_id,
		name               = target_name,
	}, allocator = context.temp_allocator)
	headers := []string{auth_header(c), "Content-Type: application/json"}
	res := httpclient.post(api_url(c, "/api/sync/move"), string(body), headers, 20, context.temp_allocator)
	if res.err != "" {
		return engine.Write_Result{err = strings.clone(res.err, allocator)}
	}
	if res.status == 409 {
		return engine.Write_Result{conflict = true, err = strings.clone(res.body, allocator)}
	}
	if res.status != 200 {
		return engine.Write_Result{err = fmt.aprintf("sync move failed (%d): %s", res.status, strings.trim_space(res.body), allocator = allocator)}
	}
	parsed: Sync_Move_Response_JSON
	_ = json.unmarshal(transmute([]byte)res.body, &parsed, allocator = context.temp_allocator)
	return engine.Write_Result{
		ok         = true,
		node_id    = strings.clone(parsed.node_id, allocator),
		parent_id  = strings.clone(parsed.parent_id, allocator),
		version_id = strings.clone(parsed.version_id, allocator),
		sha256     = strings.clone(parsed.sha256, allocator),
		size       = parsed.size,
		modified   = strings.clone(parsed.modified, allocator),
	}
}

trash_node :: proc(c: ^Client, node_id: string, expected_version_id: string, allocator := context.temp_allocator) -> engine.Write_Result {
	Req :: struct {
		node_id:             string `json:"node_id"`,
		expected_version_id: string `json:"expected_version_id,omitempty"`,
	}
	body, _ := json.marshal(Req{
		node_id             = node_id,
		expected_version_id = expected_version_id,
	}, allocator = context.temp_allocator)
	headers := []string{auth_header(c), "Content-Type: application/json"}
	res := httpclient.post(api_url(c, "/api/sync/trash"), string(body), headers, 20, context.temp_allocator)
	if res.err != "" {
		return engine.Write_Result{err = strings.clone(res.err, allocator)}
	}
	if res.status == 409 {
		return engine.Write_Result{conflict = true, err = strings.clone(res.body, allocator)}
	}
	if res.status != 200 {
		return engine.Write_Result{err = fmt.aprintf("sync trash failed (%d): %s", res.status, strings.trim_space(res.body), allocator = allocator)}
	}
	return engine.Write_Result{ok = true, node_id = strings.clone(node_id, allocator)}
}

// fetch_download_url obtains a presigned GET URL for node_id (supporting HTTP
// Range requests for on-demand Cloud Files hydration).
fetch_download_url :: proc(c: ^Client, node_id, rel_path, version_id: string, allocator := context.temp_allocator) -> (url: string, err_msg: string) {
	headers := []string{auth_header(c)}
	q: string
	if len(node_id) > 0 {
		q = fmt.tprintf("/api/download-url?node_id=%s", url_encode_component(node_id, context.temp_allocator))
	} else {
		q = fmt.tprintf("/api/download-url?key=%s", url_encode_component(rel_path, context.temp_allocator))
	}
	if len(version_id) > 0 {
		q = fmt.tprintf("%s&version=%s", q, url_encode_component(version_id, context.temp_allocator))
	}
	res := httpclient.get(api_url(c, q), headers, 20, context.temp_allocator)
	if res.err != "" {
		return "", strings.clone(res.err, allocator)
	}
	if res.status != 200 {
		return "", fmt.aprintf("download-url failed (%d): %s", res.status, strings.trim_space(res.body), allocator = allocator)
	}
	dl_info: Download_URL_JSON
	if uerr := json.unmarshal(transmute([]byte)res.body, &dl_info, allocator = context.temp_allocator); uerr != nil || len(dl_info.url) == 0 {
		return "", "invalid download-url response"
	}
	return strings.clone(dl_info.url, allocator), ""
}

// download_range_bytes fetches [start_offset, start_offset + length - 1] from a
// presigned download URL via HTTP Range GET for Cloud Files chunk hydration.
download_range_bytes :: proc(
	presigned_url: string,
	start_offset: i64,
	length: i64,
	allocator := context.temp_allocator,
) -> (data: []byte, err_msg: string) {
	if length <= 0 {
		return nil, ""
	}
	end_offset := start_offset + length - 1
	headers := []string{fmt.tprintf("Range: bytes=%d-%d", start_offset, end_offset)}
	max_cap := max(int(length) + 4096, 64 * 1024)
	res := httpclient.get(presigned_url, headers, 120, allocator, max_cap)
	if res.err != "" {
		return nil, strings.clone(res.err, allocator)
	}
	if res.status != 206 && res.status != 200 {
		return nil, fmt.aprintf("range fetch failed (%d)", res.status, allocator = allocator)
	}
	raw := transmute([]byte)res.body
	if res.status == 200 {
		// Origin ignored Range and returned full body: slice the requested window.
		if int(start_offset) >= len(raw) {
			return nil, ""
		}
		hi := min(int(start_offset + length), len(raw))
		return raw[int(start_offset):hi], ""
	}
	return raw, ""
}

// download_file_to_path fetches a presigned GET URL via /api/download-url and
// streams the file directly to dest_path. Falls back to /api/file?confirm=1 if needed.
download_file_to_path :: proc(c: ^Client, node_id, rel_path, version_id, dest_path: string) -> engine.Download_Result {
	if dl_url, uerr := fetch_download_url(c, node_id, rel_path, version_id, context.temp_allocator); uerr == "" && len(dl_url) > 0 {
		st, _, derr := httpclient.download_to_file(dl_url, dest_path, nil, 600, context.temp_allocator)
		if derr == "" && (st == 200 || st == 206) {
			return engine.Download_Result{ok = true}
		}
		return engine.Download_Result{err = fmt.tprintf("presigned download failed (%d): %s", st, derr)}
	}

	// Fallback: direct /api/file?confirm=1 stream.
	headers := []string{auth_header(c)}
	fb := fmt.tprintf("/api/file?key=%s&confirm=1", url_encode_component(rel_path, context.temp_allocator))
	if len(version_id) > 0 {
		fb = fmt.tprintf("%s&version=%s", fb, url_encode_component(version_id, context.temp_allocator))
	}
	st, _, derr := httpclient.download_to_file(api_url(c, fb), dest_path, headers, 600, context.temp_allocator)
	if derr != "" || st != 200 {
		return engine.Download_Result{err = fmt.tprintf("download failed (%d): %s", st, derr)}
	}
	return engine.Download_Result{ok = true}
}

// open_linked_url asks Drive's POST /api/open?key=<key> for a direct signed-in
// editor URL (VisiGrid session-ticket /open, VisiWrite, or VisiDeck).
open_linked_url :: proc(c: ^Client, rel_path: string, allocator := context.allocator) -> (target_url: string, err_msg: string) {
	headers := []string{auth_header(c)}
	suffix := fmt.tprintf("/api/open?key=%s", url_encode_component(rel_path, context.temp_allocator))
	res := httpclient.post(api_url(c, suffix), "", headers, 20, context.temp_allocator)
	if res.err != "" {
		return "", strings.clone(res.err, allocator)
	}
	if res.status != 200 {
		return "", fmt.aprintf("open failed (%d): %s", res.status, strings.trim_space(res.body), allocator = allocator)
	}
	Resp :: struct {
		url: string `json:"url"`,
	}
	parsed: Resp
	if uerr := json.unmarshal(transmute([]byte)res.body, &parsed, allocator = context.temp_allocator); uerr != nil {
		return "", fmt.aprintf("invalid open JSON: %v", uerr, allocator = allocator)
	}
	if !strings.has_prefix(parsed.url, "https://") && !strings.has_prefix(parsed.url, "http://") {
		return "", "server returned an invalid editor URL"
	}
	return strings.clone(parsed.url, allocator), ""
}
