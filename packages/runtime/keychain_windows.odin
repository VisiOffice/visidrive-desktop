#+build windows
package syncruntime

import "core:mem"
import "core:strings"
import win "core:sys/windows"

// Windows Credential Manager storage for the VisiDrive device token.
// Stores the bearer token in a Generic Credential (CRED_PERSIST_LOCAL_MACHINE)
// so credentials.json on disk never needs to hold the raw secret on Windows.

@(private = "file") CRED_TYPE_GENERIC          :: u32(1)
@(private = "file") CRED_PERSIST_LOCAL_MACHINE :: u32(2)
@(private = "file") CRED_MAX_BLOB_SIZE         :: 5 * 512

@(private = "file")
WIN_CREDENTIAL_ATTRIBUTEW :: struct {
	Keyword:   win.LPWSTR,
	Flags:     u32,
	ValueSize: u32,
	Value:     ^u8,
}

@(private = "file")
WIN_CREDENTIALW :: struct {
	Flags:              u32,
	Type:               u32,
	TargetName:         win.LPCWSTR,
	Comment:            win.LPCWSTR,
	LastWritten:        win.FILETIME,
	CredentialBlobSize: u32,
	CredentialBlob:     ^u8,
	Persist:            u32,
	AttributeCount:     u32,
	Attributes:         ^WIN_CREDENTIAL_ATTRIBUTEW,
	TargetAlias:        win.LPCWSTR,
	UserName:           win.LPCWSTR,
}

foreign import advapi32_vd_cred "system:advapi32.lib"
@(default_calling_convention = "system")
foreign advapi32_vd_cred {
	CredWriteW  :: proc(Credential: ^WIN_CREDENTIALW, Flags: u32) -> win.BOOL ---
	CredReadW   :: proc(TargetName: win.LPCWSTR, Type: u32, Flags: u32, Credential: ^^WIN_CREDENTIALW) -> win.BOOL ---
	CredDeleteW :: proc(TargetName: win.LPCWSTR, Type: u32, Flags: u32) -> win.BOOL ---
	CredFree    :: proc(Buffer: rawptr) ---
}

keychain_save_token :: proc(target_key: string, token: string) -> bool {
	if len(target_key) == 0 || len(token) == 0 || len(token) > CRED_MAX_BLOB_SIZE {
		return false
	}
	wtarget := win.utf8_to_wstring(target_key, context.temp_allocator)
	wuser := win.utf8_to_wstring("visidrive", context.temp_allocator)
	if wtarget == nil || wuser == nil {
		return false
	}
	cred := WIN_CREDENTIALW{
		Type               = CRED_TYPE_GENERIC,
		TargetName         = wtarget,
		CredentialBlobSize = u32(len(token)),
		CredentialBlob     = raw_data(token),
		Persist            = CRED_PERSIST_LOCAL_MACHINE,
		UserName           = wuser,
	}
	return bool(CredWriteW(&cred, 0))
}

keychain_load_token :: proc(target_key: string, allocator := context.allocator) -> (token: string, ok: bool) {
	if len(target_key) == 0 {
		return "", false
	}
	wtarget := win.utf8_to_wstring(target_key, context.temp_allocator)
	if wtarget == nil {
		return "", false
	}
	cred: ^WIN_CREDENTIALW = nil
	if !CredReadW(wtarget, CRED_TYPE_GENERIC, 0, &cred) || cred == nil {
		return "", false
	}
	defer {
		if cred.CredentialBlob != nil && cred.CredentialBlobSize > 0 {
			mem.zero(cred.CredentialBlob, int(cred.CredentialBlobSize))
		}
		CredFree(cred)
	}
	if cred.CredentialBlob == nil || cred.CredentialBlobSize == 0 {
		return "", false
	}
	raw := ([^]u8)(cred.CredentialBlob)[:int(cred.CredentialBlobSize)]
	return strings.clone(string(raw), allocator), true
}

keychain_delete_token :: proc(target_key: string) {
	if len(target_key) == 0 {
		return
	}
	wtarget := win.utf8_to_wstring(target_key, context.temp_allocator)
	if wtarget == nil {
		return
	}
	_ = CredDeleteW(wtarget, CRED_TYPE_GENERIC, 0)
}
