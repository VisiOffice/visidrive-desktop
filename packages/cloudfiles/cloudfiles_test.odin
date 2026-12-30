package cloudfiles

import "core:testing"

@(test)
test_file_identity_roundtrip :: proc(t: ^testing.T) {
	orig := File_Identity{
		node_id    = "node-abc-123",
		version_id = "ver-987",
		sha256     = "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855",
	}
	blob := encode_file_identity(orig, context.temp_allocator)
	testing.expect(t, len(blob) > 0 && len(blob) < 4096)

	dec, ok := decode_file_identity(blob, context.temp_allocator)
	testing.expect(t, ok, "should decode encoded identity")
	testing.expect_value(t, dec.node_id, orig.node_id)
	testing.expect_value(t, dec.version_id, orig.version_id)
	testing.expect_value(t, dec.sha256, orig.sha256)

	_, bad := decode_file_identity(transmute([]u8)string("wrong\tformat"), context.temp_allocator)
	testing.expect(t, !bad, "should reject unknown identity format")
}

@(test)
test_rfc3339_to_windows_filetime :: proc(t: ^testing.T) {
	// Unix epoch 1970-01-01T00:00:00Z == 116444736000000000 FILETIME ticks.
	ft_epoch := rfc3339_to_windows_filetime("1970-01-01T00:00:00Z")
	testing.expect_value(t, ft_epoch, i64(116444736000000000))

	// 2026-12-30T09:15:30Z -> strictly greater than 2020-01-01.
	ft_2026 := rfc3339_to_windows_filetime("2026-12-30T09:15:30Z")
	ft_2020 := rfc3339_to_windows_filetime("2020-01-01T00:00:00Z")
	testing.expect(t, ft_2026 > ft_2020, "2026 filetime should be newer than 2020")
}

when ODIN_OS == .Windows {
	@(test)
	test_windows_cldapi_dynamic_load :: proc(t: ^testing.T) {
		cf, ok := cldapi_load()
		testing.expect(t, ok && cf != nil, "cldapi.dll should load on Windows 10/11/Server 2025")
	}
}
