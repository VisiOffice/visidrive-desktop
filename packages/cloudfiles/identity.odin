package cloudfiles

import "core:fmt"
import "core:strconv"
import "core:strings"
import "core:time"

// Compact, versioned FileIdentity stored in Windows Cloud Files NTFS reparse
// points (max 4096 bytes per cfapi.h). Format:
//   vd1\t<node_id>\t<version_id>\t<sha256>

IDENTITY_VERSION :: "vd1"

File_Identity :: struct {
	node_id:    string,
	version_id: string,
	sha256:     string,
}

encode_file_identity :: proc(id: File_Identity, allocator := context.temp_allocator) -> []u8 {
	s := fmt.aprintf("%s\t%s\t%s\t%s", IDENTITY_VERSION, id.node_id, id.version_id, id.sha256, allocator = allocator)
	return transmute([]u8)s
}

decode_file_identity :: proc(raw: []u8, allocator := context.temp_allocator) -> (id: File_Identity, ok: bool) {
	if len(raw) == 0 {
		return {}, false
	}
	s := string(raw)
	parts := strings.split(s, "\t", context.temp_allocator)
	if len(parts) < 4 || parts[0] != IDENTITY_VERSION || len(parts[1]) == 0 {
		return {}, false
	}
	return File_Identity{
		node_id    = strings.clone(parts[1], allocator),
		version_id = strings.clone(parts[2], allocator),
		sha256     = strings.clone(parts[3], allocator),
	}, true
}

// WINDOWS_EPOCH_DIFF_SECS is seconds between 1601-01-01T00:00:00Z and 1970-01-01T00:00:00Z.
WINDOWS_EPOCH_DIFF_SECS :: i64(11644473600)

unix_seconds_to_filetime :: proc(unix_secs: i64) -> i64 {
	return (unix_secs + WINDOWS_EPOCH_DIFF_SECS) * 10_000_000
}

// rfc3339_to_windows_filetime converts an RFC3339 UTC timestamp (e.g.
// "2026-12-30T09:15:30Z" or with fractional seconds) into Windows FILETIME
// ticks (100ns intervals since 1601-01-01). Falls back to current UTC time.
rfc3339_to_windows_filetime :: proc(raw: string) -> i64 {
	s := strings.trim_space(raw)
	if len(s) >= 19 && s[4] == '-' && s[7] == '-' && (s[10] == 'T' || s[10] == 't' || s[10] == ' ') && s[13] == ':' && s[16] == ':' {
		year, ok_y := strconv.parse_int(s[0:4])
		month, ok_m := strconv.parse_int(s[5:7])
		day, ok_d := strconv.parse_int(s[8:10])
		hour, ok_h := strconv.parse_int(s[11:13])
		min, ok_mi := strconv.parse_int(s[14:16])
		sec, ok_s := strconv.parse_int(s[17:19])
		if ok_y && ok_m && ok_d && ok_h && ok_mi && ok_s {
			if t, ok := time.components_to_time(year, month, day, hour, min, sec); ok {
				return unix_seconds_to_filetime(time.to_unix_seconds(t))
			}
		}
	}
	return unix_seconds_to_filetime(time.to_unix_seconds(time.now()))
}
