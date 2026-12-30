#+build windows
package cloudfiles

import "base:runtime"
import "core:fmt"
import "core:os"
import "core:path/filepath"
import "core:strings"
import "core:sync"
import win "core:sys/windows"
import "visidrive:api"
import "visidrive:engine"

// Windows Cloud Files API (cldapi.dll) sync root provider.
// Provides 0-byte online-only placeholders, transparent on-demand Range
// hydration when any app opens a file, Explorer status badges (cloud outline /
// green check), and "Always keep on this device" / "Free up space".

@(private = "file")
VISIDRIVE_PROVIDER_GUID :: win.GUID{
	Data1 = 0x5B2D9C41,
	Data2 = 0x8E14,
	Data3 = 0x4A73,
	Data4 = {0x9D, 0x2F, 0x6A, 0x18, 0x3C, 0xE4, 0x71, 0xB5},
}

// Cloud Filter requires 4 KiB-aligned transfer chunks except for the final EOF chunk.
@(private = "file")
HYDRATION_CHUNK_SIZE :: i64(256 * 1024)

Cloud_Provider :: struct {
	cf:        ^CldApi,
	sync_dir:  string,
	client:    api.Client,
	conn_key:  CF_CONNECTION_KEY,
	connected: bool,
	mu:        sync.Mutex,
	cancelled: map[i64]bool,
	ctx:       runtime.Context,
}

@(private = "file")
to_win_path :: proc(p: string, allocator := context.temp_allocator) -> win.LPCWSTR {
	native, _ := strings.replace_all(p, "/", "\\", context.temp_allocator)
	return win.utf8_to_wstring(native, allocator)
}

@(private = "file")
cf_is_cancelled :: proc(p: ^Cloud_Provider, transfer_key: i64) -> bool {
	sync.mutex_lock(&p.mu)
	defer sync.mutex_unlock(&p.mu)
	return p.cancelled[transfer_key]
}

@(private = "file")
cf_clear_cancelled :: proc(p: ^Cloud_Provider, transfer_key: i64) {
	sync.mutex_lock(&p.mu)
	defer sync.mutex_unlock(&p.mu)
	delete_key(&p.cancelled, transfer_key)
}

@(private = "file")
cf_send_transfer :: proc(
	p: ^Cloud_Provider,
	info: ^CF_CALLBACK_INFO,
	status: NTSTATUS,
	buf: rawptr,
	offset: i64,
	length: i64,
) -> win.HRESULT {
	op_info := CF_OPERATION_INFO{
		StructSize        = u32(size_of(CF_OPERATION_INFO)),
		Type              = CF_OPERATION_TYPE_TRANSFER_DATA,
		ConnectionKey     = info.ConnectionKey,
		TransferKey       = info.TransferKey,
		CorrelationVector = info.CorrelationVector,
		RequestKey        = info.RequestKey,
	}
	op_params := CF_OPERATION_PARAMETERS{
		ParamSize = u32(offset_of(CF_OPERATION_PARAMETERS, u) + size_of(CF_OP_TRANSFER_DATA)),
	}
	op_params.u.TransferData = CF_OP_TRANSFER_DATA{
		CompletionStatus = status,
		Buffer           = buf,
		Offset           = offset,
		Length           = length,
	}
	return p.cf.Execute(&op_info, &op_params)
}

// on_fetch_data is invoked by cldflt.sys on a Windows threadpool thread whenever
// any application reads a dehydrated online-only placeholder.
@(private = "file")
on_fetch_data :: proc "system" (info: ^CF_CALLBACK_INFO, params: ^CF_CALLBACK_PARAMETERS) {
	if info == nil || params == nil || info.CallbackContext == nil {
		return
	}
	p := (^Cloud_Provider)(info.CallbackContext)
	context = p.ctx
	defer free_all(context.temp_allocator)

	req_off := params.u.FetchData.RequiredFileOffset
	req_len := params.u.FetchData.RequiredLength
	file_size := info.FileSize

	// Validate FileIdentity blob embedded in the placeholder.
	if info.FileIdentity == nil || info.FileIdentityLength == 0 {
		_ = cf_send_transfer(p, info, STATUS_UNSUCCESSFUL, nil, req_off, req_len)
		return
	}
	id_bytes := ([^]u8)(info.FileIdentity)[:int(info.FileIdentityLength)]
	ident, ok := decode_file_identity(id_bytes, context.temp_allocator)
	if !ok {
		_ = cf_send_transfer(p, info, STATUS_UNSUCCESSFUL, nil, req_off, req_len)
		return
	}

	// Zero-byte file needs no network call.
	if req_len <= 0 || file_size <= 0 {
		_ = cf_send_transfer(p, info, STATUS_SUCCESS, nil, 0, 0)
		return
	}

	client := p.client
	dl_url, uerr := api.fetch_download_url(&client, ident.node_id, "", ident.version_id, context.temp_allocator)
	if uerr != "" || len(dl_url) == 0 {
		_ = cf_send_transfer(p, info, STATUS_CLOUD_FILE_NETWORK_UNAVAILABLE, nil, req_off, req_len)
		return
	}

	defer cf_clear_cancelled(p, info.TransferKey)

	end_off := min(req_off + req_len, file_size)
	pos := req_off
	completed := i64(0)
	total := end_off - req_off

	for pos < end_off {
		if cf_is_cancelled(p, info.TransferKey) {
			_ = cf_send_transfer(p, info, STATUS_CLOUD_FILE_REQUEST_CANCELED, nil, pos, end_off - pos)
			return
		}
		chunk_len := min(HYDRATION_CHUNK_SIZE, end_off - pos)
		data, rerr := api.download_range_bytes(dl_url, pos, chunk_len, context.temp_allocator)
		if rerr != "" || i64(len(data)) != chunk_len {
			_ = cf_send_transfer(p, info, STATUS_CLOUD_FILE_NETWORK_UNAVAILABLE, nil, pos, end_off - pos)
			return
		}
		hr := cf_send_transfer(p, info, STATUS_SUCCESS, raw_data(data), pos, chunk_len)
		if hr < 0 {
			return
		}
		pos += chunk_len
		completed += chunk_len
		_ = p.cf.ReportProviderProgress(info.ConnectionKey, info.TransferKey, total, completed)
	}
}

@(private = "file")
on_cancel_fetch_data :: proc "system" (info: ^CF_CALLBACK_INFO, params: ^CF_CALLBACK_PARAMETERS) {
	_ = params
	if info == nil || info.CallbackContext == nil {
		return
	}
	p := (^Cloud_Provider)(info.CallbackContext)
	context = p.ctx
	sync.mutex_lock(&p.mu)
	p.cancelled[info.TransferKey] = true
	sync.mutex_unlock(&p.mu)
}

@(private = "file")
on_notify_dehydrate :: proc "system" (info: ^CF_CALLBACK_INFO, params: ^CF_CALLBACK_PARAMETERS) {
	_ = params
	if info == nil || info.CallbackContext == nil {
		return
	}
	p := (^Cloud_Provider)(info.CallbackContext)
	op_info := CF_OPERATION_INFO{
		StructSize        = u32(size_of(CF_OPERATION_INFO)),
		Type              = CF_OPERATION_TYPE_ACK_DEHYDRATE,
		ConnectionKey     = info.ConnectionKey,
		TransferKey       = info.TransferKey,
		CorrelationVector = info.CorrelationVector,
		RequestKey        = info.RequestKey,
	}
	op_params := CF_OPERATION_PARAMETERS{
		ParamSize = u32(offset_of(CF_OPERATION_PARAMETERS, u) + size_of(CF_OP_ACK_DEHYDRATE)),
	}
	op_params.u.AckDehydrate = CF_OP_ACK_DEHYDRATE{
		CompletionStatus   = STATUS_SUCCESS,
		FileIdentity       = info.FileIdentity,
		FileIdentityLength = info.FileIdentityLength,
	}
	_ = p.cf.Execute(&op_info, &op_params)
}

@(private = "file")
on_notify_delete :: proc "system" (info: ^CF_CALLBACK_INFO, params: ^CF_CALLBACK_PARAMETERS) {
	_ = params
	if info == nil || info.CallbackContext == nil {
		return
	}
	p := (^Cloud_Provider)(info.CallbackContext)
	op_info := CF_OPERATION_INFO{
		StructSize        = u32(size_of(CF_OPERATION_INFO)),
		Type              = CF_OPERATION_TYPE_ACK_DELETE,
		ConnectionKey     = info.ConnectionKey,
		TransferKey       = info.TransferKey,
		CorrelationVector = info.CorrelationVector,
		RequestKey        = info.RequestKey,
	}
	op_params := CF_OPERATION_PARAMETERS{
		ParamSize = u32(offset_of(CF_OPERATION_PARAMETERS, u) + size_of(CF_OP_ACK_DELETE)),
	}
	op_params.u.AckDelete = CF_OP_ACK_DELETE{CompletionStatus = STATUS_SUCCESS}
	_ = p.cf.Execute(&op_info, &op_params)
}

@(private = "file")
on_notify_rename :: proc "system" (info: ^CF_CALLBACK_INFO, params: ^CF_CALLBACK_PARAMETERS) {
	_ = params
	if info == nil || info.CallbackContext == nil {
		return
	}
	p := (^Cloud_Provider)(info.CallbackContext)
	op_info := CF_OPERATION_INFO{
		StructSize        = u32(size_of(CF_OPERATION_INFO)),
		Type              = CF_OPERATION_TYPE_ACK_RENAME,
		ConnectionKey     = info.ConnectionKey,
		TransferKey       = info.TransferKey,
		CorrelationVector = info.CorrelationVector,
		RequestKey        = info.RequestKey,
	}
	op_params := CF_OPERATION_PARAMETERS{
		ParamSize = u32(offset_of(CF_OPERATION_PARAMETERS, u) + size_of(CF_OP_ACK_RENAME)),
	}
	op_params.u.AckRename = CF_OP_ACK_RENAME{CompletionStatus = STATUS_SUCCESS}
	_ = p.cf.Execute(&op_info, &op_params)
}

// provider_start registers sync_dir as a Windows Cloud Files sync root and
// connects the hydration callbacks. Returns (nil, false) cleanly if cldapi.dll
// or NTFS Cloud Filter is unavailable so the daemon falls back to full sync.
provider_start :: proc(sync_dir: string, device_id: string, client: api.Client) -> (p: ^Cloud_Provider, ok: bool) {
	cf, loaded := cldapi_load()
	if !loaded || len(sync_dir) == 0 {
		return nil, false
	}
	if !os.exists(sync_dir) {
		_ = os.make_directory_all(sync_dir)
	}

	wroot := to_win_path(sync_dir)
	wname := win.utf8_to_wstring("VisiDrive", context.temp_allocator)
	wver := win.utf8_to_wstring("0.3.0", context.temp_allocator)
	if wroot == nil || wname == nil || wver == nil {
		return nil, false
	}

	root_id := fmt.tprintf("visidrive:%s", device_id)
	reg := CF_SYNC_REGISTRATION{
		StructSize             = u32(size_of(CF_SYNC_REGISTRATION)),
		ProviderName           = wname,
		ProviderVersion        = wver,
		SyncRootIdentity       = raw_data(root_id),
		SyncRootIdentityLength = u32(len(root_id)),
		ProviderId             = VISIDRIVE_PROVIDER_GUID,
	}
	policies := CF_SYNC_POLICIES{
		StructSize = u32(size_of(CF_SYNC_POLICIES)),
		Hydration = {
			Primary  = CF_HYDRATION_POLICY_PROGRESSIVE,
			Modifier = CF_HYDRATION_POLICY_MODIFIER_AUTO_DEHYDRATION_ALLOWED,
		},
		Population = {
			Primary  = CF_POPULATION_POLICY_FULL,
			Modifier = CF_POPULATION_POLICY_MODIFIER_NONE,
		},
		InSync                = CF_INSYNC_POLICY_TRACK_FILE_CREATION_TIME | CF_INSYNC_POLICY_TRACK_FILE_LAST_WRITE_TIME | CF_INSYNC_POLICY_PRESERVE_INSYNC_FOR_SYNC_ENGINE,
		HardLink              = CF_HARDLINK_POLICY_NONE,
		PlaceholderManagement = CF_PLACEHOLDER_MANAGEMENT_POLICY_DEFAULT,
	}

	flags := CF_REGISTER_FLAG_UPDATE | CF_REGISTER_FLAG_DISABLE_ON_DEMAND_POPULATION_ON_ROOT | CF_REGISTER_FLAG_MARK_IN_SYNC_ON_ROOT
	hr := cf.RegisterSyncRoot(wroot, &reg, &policies, flags)
	if hr < 0 {
		// Retry once without UPDATE in case it is a fresh sync root on older builds.
		hr = cf.RegisterSyncRoot(wroot, &reg, &policies, CF_REGISTER_FLAG_DISABLE_ON_DEMAND_POPULATION_ON_ROOT | CF_REGISTER_FLAG_MARK_IN_SYNC_ON_ROOT)
		if hr < 0 {
			return nil, false
		}
	}

	p = new(Cloud_Provider)
	p.cf = cf
	p.sync_dir = strings.clone(sync_dir)
	p.client = client
	p.cancelled = make(map[i64]bool)
	p.ctx = runtime.default_context()

	callbacks := [6]CF_CALLBACK_REGISTRATION{
		{Type = CF_CALLBACK_TYPE_FETCH_DATA, Callback = on_fetch_data},
		{Type = CF_CALLBACK_TYPE_CANCEL_FETCH_DATA, Callback = on_cancel_fetch_data},
		{Type = CF_CALLBACK_TYPE_NOTIFY_DEHYDRATE, Callback = on_notify_dehydrate},
		{Type = CF_CALLBACK_TYPE_NOTIFY_DELETE, Callback = on_notify_delete},
		{Type = CF_CALLBACK_TYPE_NOTIFY_RENAME, Callback = on_notify_rename},
		{Type = CF_CALLBACK_TYPE_NONE, Callback = nil},
	}

	conn_flags := CF_CONNECT_FLAG_REQUIRE_PROCESS_INFO | CF_CONNECT_FLAG_REQUIRE_FULL_FILE_PATH | CF_CONNECT_FLAG_BLOCK_SELF_IMPLICIT_HYDRATION
	chr := cf.ConnectSyncRoot(wroot, &callbacks[0], p, conn_flags, &p.conn_key)
	if chr < 0 {
		delete(p.sync_dir)
		delete(p.cancelled)
		free(p)
		return nil, false
	}
	p.connected = true
	return p, true
}

provider_stop :: proc(p: ^Cloud_Provider) {
	if p == nil {
		return
	}
	if p.connected && p.cf != nil {
		_ = p.cf.DisconnectSyncRoot(p.conn_key)
		p.connected = false
	}
	delete(p.sync_dir)
	delete(p.cancelled)
	free(p)
}

provider_unregister :: proc(sync_dir: string) {
	if len(sync_dir) == 0 {
		return
	}
	cf, loaded := cldapi_load()
	if !loaded {
		return
	}
	if wroot := to_win_path(sync_dir); wroot != nil {
		_ = cf.UnregisterSyncRoot(wroot)
	}
}

// query_placeholder_basic reads CF_PLACEHOLDER_BASIC_INFO using zero-access
// CreateFileW (which NEVER triggers hydration).
@(private = "file")
query_placeholder_basic :: proc(cf: ^CldApi, full_path: string, allocator := context.temp_allocator) -> (pin_state: u32, in_sync: u32, ident: File_Identity, ok: bool) {
	wpath := to_win_path(full_path)
	if wpath == nil {
		return 0, 0, {}, false
	}
	h := win.CreateFileW(
		wpath,
		0, // zero data access -> never hydrates!
		win.FILE_SHARE_READ | win.FILE_SHARE_WRITE | win.FILE_SHARE_DELETE,
		nil,
		win.OPEN_EXISTING,
		win.FILE_FLAG_BACKUP_SEMANTICS,
		nil,
	)
	if h == win.INVALID_HANDLE_VALUE {
		return 0, 0, {}, false
	}
	defer win.CloseHandle(h)

	buf: [4096 + 64]u8
	ret_len: u32 = 0
	if cf.GetPlaceholderInfo(h, CF_PLACEHOLDER_INFO_BASIC, &buf[0], u32(len(buf)), &ret_len) < 0 {
		return 0, 0, {}, false
	}
	basic := (^CF_PLACEHOLDER_BASIC_INFO)(&buf[0])
	pin_state = basic.PinState
	in_sync = basic.InSyncState
	if basic.FileIdentityLength > 0 && u32(offset_of(CF_PLACEHOLDER_BASIC_INFO, FileIdentity)) + basic.FileIdentityLength <= u32(len(buf)) {
		raw := ([^]u8)(&basic.FileIdentity[0])[:int(basic.FileIdentityLength)]
		if dec, dec_ok := decode_file_identity(raw, allocator); dec_ok {
			ident = dec
		}
	}
	return pin_state, in_sync, ident, true
}

@(private = "file")
hook_is_dehydrated :: proc(ctx: rawptr, full_path: string) -> (dehydrated: bool, node_id: string, sha256: string) {
	p := (^Cloud_Provider)(ctx)
	if p == nil || p.cf == nil {
		return false, "", ""
	}
	wpath := to_win_path(full_path)
	if wpath == nil {
		return false, "", ""
	}
	attrs := win.GetFileAttributesW(wpath)
	if attrs == win.INVALID_FILE_ATTRIBUTES {
		return false, "", ""
	}
	if (attrs & (FILE_ATTRIBUTE_RECALL_ON_DATA_ACCESS | FILE_ATTRIBUTE_OFFLINE)) == 0 {
		return false, "", ""
	}
	_, _, ident, ok := query_placeholder_basic(p.cf, full_path, context.temp_allocator)
	if ok {
		return true, ident.node_id, ident.sha256
	}
	return true, "", ""
}

@(private = "file")
hook_is_pinned_offline :: proc(ctx: rawptr, full_path: string) -> bool {
	_ = ctx
	wpath := to_win_path(full_path)
	if wpath == nil {
		return false
	}
	attrs := win.GetFileAttributesW(wpath)
	if attrs == win.INVALID_FILE_ATTRIBUTES {
		return false
	}
	return (attrs & FILE_ATTRIBUTE_PINNED) != 0
}

@(private = "file")
hook_create_or_update_placeholder :: proc(
	ctx: rawptr,
	sync_dir, rel_path, node_id, version_id, sha256: string,
	size: i64,
	modified: string,
	read_only: bool,
) -> string {
	p := (^Cloud_Provider)(ctx)
	if p == nil || p.cf == nil {
		return "cloud files provider not initialized"
	}

	full_dest := engine.os_join(sync_dir, rel_path, context.temp_allocator)
	parent_dir := filepath.dir(full_dest)
	base_name := filepath.base(full_dest)
	if !os.exists(parent_dir) {
		if merr := os.make_directory_all(parent_dir); merr != nil {
			return fmt.tprintf("mkdir %s: %v", parent_dir, merr)
		}
	}

	ident_bytes := encode_file_identity({node_id = node_id, version_id = version_id, sha256 = sha256}, context.temp_allocator)
	ft := rfc3339_to_windows_filetime(modified)
	file_attrs := u32(win.FILE_ATTRIBUTE_NORMAL)
	if read_only {
		file_attrs = u32(win.FILE_ATTRIBUTE_READONLY)
	}
	meta := CF_FS_METADATA{
		BasicInfo = {
			CreationTime   = ft,
			LastAccessTime = ft,
			LastWriteTime  = ft,
			ChangeTime     = ft,
			FileAttributes = file_attrs,
		},
		FileSize = size,
	}

	// If the placeholder already exists on disk, update its metadata & dehydrate in place.
	if os.exists(full_dest) {
		engine.prepare_path_for_replace(full_dest)
		wfull := to_win_path(full_dest)
		h: win.HANDLE = nil
		if p.cf.OpenFileWithOplock(wfull, CF_OPEN_FILE_FLAG_EXCLUSIVE | CF_OPEN_FILE_FLAG_WRITE_ACCESS, &h) >= 0 && h != nil {
			defer p.cf.CloseHandle(h)
			usn: USN = 0
			hr := p.cf.UpdatePlaceholder(
				h,
				&meta,
				raw_data(ident_bytes),
				u32(len(ident_bytes)),
				nil,
				0,
				CF_UPDATE_FLAG_MARK_IN_SYNC | CF_UPDATE_FLAG_DEHYDRATE,
				&usn,
				nil,
			)
			if hr >= 0 {
				return ""
			}
		}
	}

	wparent := to_win_path(parent_dir)
	wbase := win.utf8_to_wstring(base_name, context.temp_allocator)
	if wparent == nil || wbase == nil {
		return "utf16 conversion failed"
	}

	info := CF_PLACEHOLDER_CREATE_INFO{
		RelativeFileName   = wbase,
		FsMetadata         = meta,
		FileIdentity       = raw_data(ident_bytes),
		FileIdentityLength = u32(len(ident_bytes)),
		Flags              = CF_PLACEHOLDER_CREATE_FLAG_MARK_IN_SYNC | CF_PLACEHOLDER_CREATE_FLAG_SUPERSEDE,
	}
	processed: u32 = 0
	hr := p.cf.CreatePlaceholders(wparent, &info, 1, CF_CREATE_FLAG_NONE, &processed)
	if hr < 0 {
		return fmt.tprintf("CfCreatePlaceholders(%s) failed: 0x%08x (item 0x%08x)", rel_path, u32(hr), u32(info.Result))
	}
	return ""
}

@(private = "file")
hook_mark_in_sync :: proc(ctx: rawptr, full_path, node_id, version_id, sha256: string) -> string {
	p := (^Cloud_Provider)(ctx)
	if p == nil || p.cf == nil || !os.exists(full_path) {
		return ""
	}
	wfull := to_win_path(full_path)
	if wfull == nil {
		return ""
	}

	ident_bytes := encode_file_identity({node_id = node_id, version_id = version_id, sha256 = sha256}, context.temp_allocator)

	// Open with attribute/placeholder write access (no data read).
	h: win.HANDLE = nil
	if p.cf.OpenFileWithOplock(wfull, CF_OPEN_FILE_FLAG_WRITE_ACCESS, &h) < 0 || h == nil {
		return ""
	}
	defer p.cf.CloseHandle(h)

	usn: USN = 0
	// Try updating an existing placeholder first; if it is a regular file, convert it.
	hr := p.cf.UpdatePlaceholder(h, nil, raw_data(ident_bytes), u32(len(ident_bytes)), nil, 0, CF_UPDATE_FLAG_MARK_IN_SYNC, &usn, nil)
	if hr < 0 {
		hr = p.cf.ConvertToPlaceholder(h, raw_data(ident_bytes), u32(len(ident_bytes)), CF_CONVERT_FLAG_MARK_IN_SYNC, &usn, nil)
	}
	_ = p.cf.SetInSyncState(h, CF_IN_SYNC_STATE_IN_SYNC, CF_SET_IN_SYNC_FLAG_NONE, &usn)
	return ""
}

provider_as_hooks :: proc(p: ^Cloud_Provider) -> engine.Cloud_Files_Hooks {
	if p == nil || !p.connected {
		return {}
	}
	return engine.Cloud_Files_Hooks{
		ctx                          = p,
		active                       = true,
		is_dehydrated                = hook_is_dehydrated,
		is_pinned_offline            = hook_is_pinned_offline,
		create_or_update_placeholder = hook_create_or_update_placeholder,
		mark_in_sync                 = hook_mark_in_sync,
	}
}

// pin_offline marks a file or directory "Always keep on this device" and
// immediately hydrates any dehydrated files inside it.
pin_offline :: proc(full_path: string) -> string {
	cf, loaded := cldapi_load()
	if !loaded {
		return "Windows Cloud Files API (cldapi.dll) is not available"
	}
	fi, serr := os.lstat(full_path, context.temp_allocator)
	if serr != nil {
		return fmt.tprintf("stat %s: %v", full_path, serr)
	}
	if fi.type == .Directory {
		wdir := to_win_path(full_path)
		h := win.CreateFileW(wdir, win.FILE_WRITE_ATTRIBUTES, win.FILE_SHARE_READ | win.FILE_SHARE_WRITE | win.FILE_SHARE_DELETE, nil, win.OPEN_EXISTING, win.FILE_FLAG_BACKUP_SEMANTICS, nil)
		if h != win.INVALID_HANDLE_VALUE {
			_ = cf.SetPinState(h, CF_PIN_STATE_PINNED, CF_SET_PIN_FLAG_RECURSE, nil)
			win.CloseHandle(h)
		}
		if fis, err := os.read_all_directory_by_path(full_path, context.temp_allocator); err == nil {
			for child in fis {
				if engine.is_ignored_name(child.name) {
					continue
				}
				_ = pin_offline(engine.os_join(full_path, child.name, context.temp_allocator))
			}
		}
		return ""
	}

	wfull := to_win_path(full_path)
	h: win.HANDLE = nil
	if hr := cf.OpenFileWithOplock(wfull, CF_OPEN_FILE_FLAG_WRITE_ACCESS, &h); hr < 0 || h == nil {
		return fmt.tprintf("open %s for pin failed: 0x%08x", full_path, u32(hr))
	}
	defer cf.CloseHandle(h)

	if hr := cf.SetPinState(h, CF_PIN_STATE_PINNED, CF_SET_PIN_FLAG_NONE, nil); hr < 0 {
		return fmt.tprintf("CfSetPinState(PINNED) failed: 0x%08x", u32(hr))
	}
	if hr := cf.HydratePlaceholder(h, 0, -1, CF_HYDRATE_FLAG_NONE, nil); hr < 0 {
		return fmt.tprintf("CfHydratePlaceholder failed: 0x%08x", u32(hr))
	}
	return ""
}

// free_up_space marks a synced file or directory online-only ("Free up space")
// and reclaims its local disk blocks. Skips files that are not in-sync so
// unsynced local edits are never discarded.
free_up_space :: proc(full_path: string) -> string {
	cf, loaded := cldapi_load()
	if !loaded {
		return "Windows Cloud Files API (cldapi.dll) is not available"
	}
	fi, serr := os.lstat(full_path, context.temp_allocator)
	if serr != nil {
		return fmt.tprintf("stat %s: %v", full_path, serr)
	}
	if fi.type == .Directory {
		wdir := to_win_path(full_path)
		h := win.CreateFileW(wdir, win.FILE_WRITE_ATTRIBUTES, win.FILE_SHARE_READ | win.FILE_SHARE_WRITE | win.FILE_SHARE_DELETE, nil, win.OPEN_EXISTING, win.FILE_FLAG_BACKUP_SEMANTICS, nil)
		if h != win.INVALID_HANDLE_VALUE {
			_ = cf.SetPinState(h, CF_PIN_STATE_UNPINNED, CF_SET_PIN_FLAG_RECURSE, nil)
			win.CloseHandle(h)
		}
		if fis, err := os.read_all_directory_by_path(full_path, context.temp_allocator); err == nil {
			for child in fis {
				if engine.is_ignored_name(child.name) {
					continue
				}
				_ = free_up_space(engine.os_join(full_path, child.name, context.temp_allocator))
			}
		}
		return ""
	}

	// Never dehydrate files that have unsynced local edits!
	_, in_sync, _, ok := query_placeholder_basic(cf, full_path, context.temp_allocator)
	if !ok || in_sync != CF_IN_SYNC_STATE_IN_SYNC {
		return "file has unsynced local changes; wait for sync before freeing space"
	}

	wfull := to_win_path(full_path)
	h: win.HANDLE = nil
	if hr := cf.OpenFileWithOplock(wfull, CF_OPEN_FILE_FLAG_EXCLUSIVE | CF_OPEN_FILE_FLAG_WRITE_ACCESS, &h); hr < 0 || h == nil {
		return fmt.tprintf("open %s for dehydrate failed: 0x%08x", full_path, u32(hr))
	}
	defer cf.CloseHandle(h)

	_ = cf.SetPinState(h, CF_PIN_STATE_UNPINNED, CF_SET_PIN_FLAG_NONE, nil)
	if hr := cf.DehydratePlaceholder(h, 0, -1, CF_DEHYDRATE_FLAG_NONE, nil); hr < 0 {
		return fmt.tprintf("CfDehydratePlaceholder failed: 0x%08x", u32(hr))
	}
	return ""
}
