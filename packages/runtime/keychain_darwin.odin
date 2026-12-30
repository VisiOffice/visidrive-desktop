#+build darwin
package syncruntime

import "core:mem"
import "core:strings"
import cf "core:sys/darwin/CoreFoundation"
import sec "core:sys/darwin/Security"

// macOS Keychain Services storage for the VisiDrive device token.
// Stores the bearer token as a Generic Password item under service
// "app.visioffice.visidrive" so credentials.json never holds the raw secret.

@(private = "file") DARWIN_KC_SERVICE  :: "app.visioffice.visidrive"
@(private = "file") DARWIN_KC_UTF8     :: cf.StringEncoding(0x08000100)

@(private = "file")
kc_cf_str :: proc(s: string) -> cf.StringRef {
	if len(s) == 0 {
		empty: u8 = 0
		return cf.StringCreateWithBytes(nil, &empty, 0, DARWIN_KC_UTF8, false)
	}
	return cf.StringCreateWithBytes(nil, raw_data(s), cf.Index(len(s)), DARWIN_KC_UTF8, false)
}

@(private = "file")
kc_cf_data :: proc(s: string) -> cf.DataRef {
	if len(s) == 0 {
		empty: u8 = 0
		return cf.DataCreate(nil, &empty, 0)
	}
	return cf.DataCreate(nil, raw_data(s), cf.Index(len(s)))
}

keychain_save_token :: proc(target_key: string, token: string) -> bool {
	if len(target_key) == 0 || len(token) == 0 {
		return false
	}
	cf_svc := kc_cf_str(DARWIN_KC_SERVICE)
	if cf_svc == nil {
		return false
	}
	defer cf.Release(cf.TypeRef(cf_svc))

	cf_acct := kc_cf_str(target_key)
	if cf_acct == nil {
		return false
	}
	defer cf.Release(cf.TypeRef(cf_acct))

	cf_val := kc_cf_data(token)
	if cf_val == nil {
		return false
	}
	defer cf.Release(cf.TypeRef(cf_val))

	add_keys := [4]rawptr{
		rawptr(sec.kSecClass),
		rawptr(sec.kSecAttrService),
		rawptr(sec.kSecAttrAccount),
		rawptr(sec.kSecValueData),
	}
	add_vals := [4]rawptr{
		rawptr(sec.kSecClassGenericPassword),
		rawptr(cf_svc),
		rawptr(cf_acct),
		rawptr(cf_val),
	}
	add_dict := cf.DictionaryCreate(
		nil,
		&add_keys[0],
		&add_vals[0],
		cf.Index(len(add_keys)),
		&cf.kTypeDictionaryKeyCallBacks,
		&cf.kTypeDictionaryValueCallBacks,
	)
	if add_dict == nil {
		return false
	}
	defer cf.Release(cf.TypeRef(add_dict))

	status := sec.SecItemAdd(add_dict, nil)
	if status == sec.errSecSuccess {
		return true
	}
	if status != sec.errSecDuplicateItem {
		return false
	}

	q_keys := [3]rawptr{
		rawptr(sec.kSecClass),
		rawptr(sec.kSecAttrService),
		rawptr(sec.kSecAttrAccount),
	}
	q_vals := [3]rawptr{
		rawptr(sec.kSecClassGenericPassword),
		rawptr(cf_svc),
		rawptr(cf_acct),
	}
	q_dict := cf.DictionaryCreate(
		nil,
		&q_keys[0],
		&q_vals[0],
		cf.Index(len(q_keys)),
		&cf.kTypeDictionaryKeyCallBacks,
		&cf.kTypeDictionaryValueCallBacks,
	)
	if q_dict == nil {
		return false
	}
	defer cf.Release(cf.TypeRef(q_dict))

	u_keys := [1]rawptr{rawptr(sec.kSecValueData)}
	u_vals := [1]rawptr{rawptr(cf_val)}
	u_dict := cf.DictionaryCreate(
		nil,
		&u_keys[0],
		&u_vals[0],
		1,
		&cf.kTypeDictionaryKeyCallBacks,
		&cf.kTypeDictionaryValueCallBacks,
	)
	if u_dict == nil {
		return false
	}
	defer cf.Release(cf.TypeRef(u_dict))

	return sec.SecItemUpdate(q_dict, u_dict) == sec.errSecSuccess
}

keychain_load_token :: proc(target_key: string, allocator := context.allocator) -> (token: string, ok: bool) {
	if len(target_key) == 0 {
		return "", false
	}
	cf_svc := kc_cf_str(DARWIN_KC_SERVICE)
	if cf_svc == nil {
		return "", false
	}
	defer cf.Release(cf.TypeRef(cf_svc))

	cf_acct := kc_cf_str(target_key)
	if cf_acct == nil {
		return "", false
	}
	defer cf.Release(cf.TypeRef(cf_acct))

	q_keys := [5]rawptr{
		rawptr(sec.kSecClass),
		rawptr(sec.kSecAttrService),
		rawptr(sec.kSecAttrAccount),
		rawptr(sec.kSecReturnData),
		rawptr(sec.kSecMatchLimit),
	}
	q_vals := [5]rawptr{
		rawptr(sec.kSecClassGenericPassword),
		rawptr(cf_svc),
		rawptr(cf_acct),
		rawptr(cf.kBooleanTrue),
		rawptr(sec.kSecMatchLimitOne),
	}
	q_dict := cf.DictionaryCreate(
		nil,
		&q_keys[0],
		&q_vals[0],
		cf.Index(len(q_keys)),
		&cf.kTypeDictionaryKeyCallBacks,
		&cf.kTypeDictionaryValueCallBacks,
	)
	if q_dict == nil {
		return "", false
	}
	defer cf.Release(cf.TypeRef(q_dict))

	result: cf.TypeRef
	if sec.SecItemCopyMatching(q_dict, &result) != sec.errSecSuccess || result == nil {
		if result != nil {
			cf.Release(result)
		}
		return "", false
	}
	defer cf.Release(result)

	if cf.GetTypeID(result) != cf.DataGetTypeID() {
		return "", false
	}
	data := cf.DataRef(result)
	n := int(cf.DataGetLength(data))
	src := cf.DataGetBytePtr(data)
	if n <= 0 || src == nil {
		return "", false
	}
	buf := make([]u8, n, allocator)
	mem.copy(raw_data(buf), src, n)
	return string(buf), true
}

keychain_delete_token :: proc(target_key: string) {
	if len(target_key) == 0 {
		return
	}
	cf_svc := kc_cf_str(DARWIN_KC_SERVICE)
	if cf_svc == nil {
		return
	}
	defer cf.Release(cf.TypeRef(cf_svc))

	cf_acct := kc_cf_str(target_key)
	if cf_acct == nil {
		return
	}
	defer cf.Release(cf.TypeRef(cf_acct))

	q_keys := [3]rawptr{
		rawptr(sec.kSecClass),
		rawptr(sec.kSecAttrService),
		rawptr(sec.kSecAttrAccount),
	}
	q_vals := [3]rawptr{
		rawptr(sec.kSecClassGenericPassword),
		rawptr(cf_svc),
		rawptr(cf_acct),
	}
	q_dict := cf.DictionaryCreate(
		nil,
		&q_keys[0],
		&q_vals[0],
		cf.Index(len(q_keys)),
		&cf.kTypeDictionaryKeyCallBacks,
		&cf.kTypeDictionaryValueCallBacks,
	)
	if q_dict == nil {
		return
	}
	defer cf.Release(cf.TypeRef(q_dict))

	_ = sec.SecItemDelete(q_dict)
}
