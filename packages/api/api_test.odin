package api

import "core:encoding/json"
import "core:testing"

@(test)
test_pkce_s256_rfc7636_vector :: proc(t: ^testing.T) {
	// RFC 7636 Appendix B test vector.
	verifier := "dBjftJeZ4CVP-mB92K27uhbUJU1p1r_wW1gFWFOEjXk"
	expected := "E9Melhoa2OwvFrEMTJguCHaoeK1t8URWbuGJSstw-cM"
	got := pkce_s256_challenge(verifier, context.temp_allocator)
	testing.expect_value(t, got, expected)
}

@(test)
test_device_authorize_url_and_callback_parsing :: proc(t: ^testing.T) {
	url := device_authorize_url("https://drive.visioffice.app/", 45123, "abc_123-XYZ", "st+1", context.temp_allocator)
	testing.expect_value(t, url, "https://drive.visioffice.app/auth/device?port=45123&challenge=abc_123-XYZ&state=st%2B1")

	code, state, ok := parse_loopback_callback("/?code=my-code-123&state=st%2B1", context.temp_allocator)
	testing.expect(t, ok)
	testing.expect_value(t, code, "my-code-123")
	testing.expect_value(t, state, "st+1")

	_, _, bad := parse_loopback_callback("/favicon.ico", context.temp_allocator)
	testing.expect(t, !bad)
}

@(test)
test_url_encode_decode_roundtrip :: proc(t: ^testing.T) {
	orig := "Work/Q4 Report (Final) 100%.pdf"
	enc := url_encode_component(orig, context.temp_allocator)
	dec := url_decode_component(enc, context.temp_allocator)
	testing.expect_value(t, dec, orig)
}

@(test)
test_snapshot_and_changes_json_unmarshal :: proc(t: ^testing.T) {
	snap_json := `{"cursor":42,"root_id":"r-1","items":[{"node_id":"n-1","parent_id":"r-1","name":"hello.txt","folder":false,"version_id":"v-1","sha256":"abcd","size":5,"modified":"2026-12-29T00:00:00Z"}],"next_page_token":"","has_more":false}`
	page: Snapshot_Page_JSON
	err := json.unmarshal(transmute([]byte)snap_json, &page, allocator = context.temp_allocator)
	testing.expect_value(t, err, nil)
	testing.expect_value(t, page.cursor, i64(42))
	testing.expect_value(t, page.root_id, "r-1")
	testing.expect_value(t, len(page.items), 1)
	testing.expect_value(t, page.items[0].name, "hello.txt")

	feed_json := `{"cursor":43,"reset":false,"changes":[{"seq":43,"kind":"rename","path":"new.txt","oldPath":"hello.txt","folder":false,"node_id":"n-1","parent_id":"r-1","name":"new.txt","version_id":"v-1","sha256":"abcd","size":5}]}`
	feed: Changes_Feed_JSON
	ferr := json.unmarshal(transmute([]byte)feed_json, &feed, allocator = context.temp_allocator)
	testing.expect_value(t, ferr, nil)
	testing.expect_value(t, feed.cursor, i64(43))
	testing.expect_value(t, len(feed.changes), 1)
	testing.expect_value(t, feed.changes[0].kind, "rename")
	testing.expect_value(t, feed.changes[0].oldPath, "hello.txt")
}
