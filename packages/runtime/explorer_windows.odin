#+build windows
package syncruntime

import "core:fmt"
import "core:os"
import "core:strings"
import "core:unicode/utf16"
import win "core:sys/windows"
import "visidrive:engine"

// Per-user (HKCU, no UAC) Windows Explorer integration:
//   1. Pins the VisiDrive sync folder in Explorer's Navigation Pane sidebar.
//   2. Writes a hidden desktop.ini for the custom VisiDrive folder icon.
//   3. Registers Explorer right-click menu entries (Open in VisiDrive, Share,
//      Copy VisiDrive link) scoped via AppliesTo to items inside sync_dir.

@(private = "file")
VISIDRIVE_NAV_CLSID :: "{D7C4E910-5B3A-4F6E-9A21-7C3F8B4E2D10}"

@(private = "file") SHCNE_ASSOCCHANGED :: win.LONG(0x08000000)
@(private = "file") SHCNF_IDLIST       :: win.UINT(0x0000)

foreign import advapi32_vd_reg "system:advapi32.lib"
@(default_calling_convention = "system")
foreign advapi32_vd_reg {
	RegDeleteTreeW :: proc(hKey: win.HKEY, lpSubKey: win.LPCWSTR) -> win.LSTATUS ---
	RegDeleteValueW :: proc(hKey: win.HKEY, lpValueName: win.LPCWSTR) -> win.LSTATUS ---
}

@(private = "file")
reg_set_sz :: proc(subkey: string, name: string, value: string) {
	wsub := win.utf8_to_wstring(subkey, context.temp_allocator)
	if wsub == nil {
		return
	}
	hkey: win.HKEY = nil
	if win.RegCreateKeyExW(win.HKEY_CURRENT_USER, wsub, 0, nil, win.REG_OPTION_NON_VOLATILE, win.KEY_WRITE, nil, &hkey, nil) != 0 {
		return
	}
	defer win.RegCloseKey(hkey)

	wname: win.LPCWSTR = nil
	if len(name) > 0 {
		wname = win.utf8_to_wstring(name, context.temp_allocator)
	}
	buf := make([]u16, len(value) + 1, context.temp_allocator)
	n := utf16.encode_string(buf[:len(value)], value)
	buf[n] = 0
	_ = win.RegSetValueExW(hkey, wname, 0, win.REG_SZ, (^win.BYTE)(raw_data(buf)), win.DWORD((n + 1) * 2))
}

@(private = "file")
reg_set_dword :: proc(subkey: string, name: string, value: u32) {
	wsub := win.utf8_to_wstring(subkey, context.temp_allocator)
	if wsub == nil {
		return
	}
	hkey: win.HKEY = nil
	if win.RegCreateKeyExW(win.HKEY_CURRENT_USER, wsub, 0, nil, win.REG_OPTION_NON_VOLATILE, win.KEY_WRITE, nil, &hkey, nil) != 0 {
		return
	}
	defer win.RegCloseKey(hkey)

	wname := win.utf8_to_wstring(name, context.temp_allocator)
	v := win.DWORD(value)
	_ = win.RegSetValueExW(hkey, wname, 0, win.REG_DWORD, (^win.BYTE)(&v), win.DWORD(size_of(win.DWORD)))
}

@(private = "file")
reg_delete_tree :: proc(subkey: string) {
	wsub := win.utf8_to_wstring(subkey, context.temp_allocator)
	if wsub == nil {
		return
	}
	_ = RegDeleteTreeW(win.HKEY_CURRENT_USER, wsub)
}

@(private = "file")
reg_delete_value :: proc(subkey: string, name: string) {
	wsub := win.utf8_to_wstring(subkey, context.temp_allocator)
	wname := win.utf8_to_wstring(name, context.temp_allocator)
	if wsub == nil || wname == nil {
		return
	}
	hkey: win.HKEY = nil
	if win.RegOpenKeyExW(win.HKEY_CURRENT_USER, wsub, 0, win.KEY_WRITE, &hkey) != 0 {
		return
	}
	defer win.RegCloseKey(hkey)
	_ = RegDeleteValueW(hkey, wname)
}

@(private = "file")
write_folder_desktop_ini :: proc(sync_dir: string, icon_spec: string) {
	if len(sync_dir) == 0 || len(icon_spec) == 0 {
		return
	}
	if !os.exists(sync_dir) {
		_ = os.make_directory_all(sync_dir)
	}
	ini_path := engine.os_join(sync_dir, "desktop.ini", context.temp_allocator)
	ini_native, _ := strings.replace_all(ini_path, "/", "\\", context.temp_allocator)
	wini := win.utf8_to_wstring(ini_native, context.temp_allocator)
	if wini != nil {
		// Clear hidden/system/readonly so we can refresh desktop.ini cleanly.
		_ = win.SetFileAttributesW(wini, win.FILE_ATTRIBUTE_NORMAL)
	}
	content := fmt.tprintf("[.ShellClassInfo]\r\nIconResource=%s\r\nInfoTip=VisiOffice Drive synced folder\r\n", icon_spec)
	if err := os.write_entire_file(ini_path, transmute([]byte)content); err == nil && wini != nil {
		_ = win.SetFileAttributesW(wini, win.FILE_ATTRIBUTE_HIDDEN | win.FILE_ATTRIBUTE_SYSTEM)
		dir_native, _ := strings.replace_all(sync_dir, "/", "\\", context.temp_allocator)
		if wdir := win.utf8_to_wstring(dir_native, context.temp_allocator); wdir != nil {
			attrs := win.GetFileAttributesW(wdir)
			if attrs != win.INVALID_FILE_ATTRIBUTES {
				_ = win.SetFileAttributesW(wdir, attrs | win.FILE_ATTRIBUTE_READONLY)
			}
		}
	}
}

@(private = "file")
register_context_menu_root :: proc(shell_root: string, applies_to: string, exe_native: string, icon_spec: string) {
	base := fmt.tprintf("%s\\VisiDrive", shell_root)
	reg_set_sz(base, "MUIVerb", "VisiDrive")
	reg_set_sz(base, "Icon", icon_spec)
	reg_set_sz(base, "SubCommands", "")
	reg_set_sz(base, "AppliesTo", applies_to)

	open_key := fmt.tprintf("%s\\shell\\01open", base)
	reg_set_sz(open_key, "MUIVerb", "Open in VisiDrive")
	reg_set_sz(open_key, "Icon", icon_spec)
	reg_set_sz(fmt.tprintf("%s\\command", open_key), "", fmt.tprintf("\"%s\" --open \"%%1\"", exe_native))

	share_key := fmt.tprintf("%s\\shell\\02share", base)
	reg_set_sz(share_key, "MUIVerb", "Share…")
	reg_set_sz(share_key, "Icon", icon_spec)
	reg_set_sz(fmt.tprintf("%s\\command", share_key), "", fmt.tprintf("\"%s\" --share \"%%1\"", exe_native))

	link_key := fmt.tprintf("%s\\shell\\03copylink", base)
	reg_set_sz(link_key, "MUIVerb", "Copy VisiDrive link")
	reg_set_sz(link_key, "Icon", icon_spec)
	reg_set_sz(fmt.tprintf("%s\\command", link_key), "", fmt.tprintf("\"%s\" --copy-link \"%%1\"", exe_native))

	pin_key := fmt.tprintf("%s\\shell\\04pin", base)
	reg_set_sz(pin_key, "MUIVerb", "Always keep on this device")
	reg_set_sz(pin_key, "Icon", icon_spec)
	reg_set_sz(fmt.tprintf("%s\\command", pin_key), "", fmt.tprintf("\"%s\" --pin \"%%1\"", exe_native))

	free_key := fmt.tprintf("%s\\shell\\05freespace", base)
	reg_set_sz(free_key, "MUIVerb", "Free up space")
	reg_set_sz(free_key, "Icon", icon_spec)
	reg_set_sz(fmt.tprintf("%s\\command", free_key), "", fmt.tprintf("\"%s\" --free-space \"%%1\"", exe_native))
}

register_explorer_integration :: proc(sync_dir: string, exe_path: string, icon_path: string) {
	if len(sync_dir) == 0 {
		return
	}
	dir_native, _ := strings.replace_all(sync_dir, "/", "\\", context.temp_allocator)
	dir_native = strings.trim_right(dir_native, "\\")
	exe_native, _ := strings.replace_all(exe_path, "/", "\\", context.temp_allocator)
	icon_native, _ := strings.replace_all(icon_path, "/", "\\", context.temp_allocator)
	icon_spec := fmt.tprintf("%s,0", icon_native if len(icon_native) > 0 else exe_native)

	// 1. Register Navigation Pane sidebar item under HKCU\Software\Classes\CLSID.
	clsid_key := fmt.tprintf("Software\\Classes\\CLSID\\%s", VISIDRIVE_NAV_CLSID)
	reg_set_sz(clsid_key, "", "VisiDrive")
	reg_set_dword(clsid_key, "System.IsPinnedToNameSpaceTree", 1)
	reg_set_dword(clsid_key, "SortOrderIndex", 0x42)
	reg_set_sz(fmt.tprintf("%s\\DefaultIcon", clsid_key), "", icon_spec)
	reg_set_sz(fmt.tprintf("%s\\InProcServer32", clsid_key), "", "%SystemRoot%\\system32\\shell32.dll")
	reg_set_sz(fmt.tprintf("%s\\Instance", clsid_key), "CLSID", "{0E5AAE11-A475-4c5b-AB00-C66DE400274E}")
	reg_set_dword(fmt.tprintf("%s\\Instance\\InitPropertyBag", clsid_key), "Attributes", 0x11)
	reg_set_sz(fmt.tprintf("%s\\Instance\\InitPropertyBag", clsid_key), "TargetFolderPath", dir_native)
	reg_set_dword(fmt.tprintf("%s\\ShellFolder", clsid_key), "FolderValueFlags", 0x28)
	reg_set_dword(fmt.tprintf("%s\\ShellFolder", clsid_key), "Attributes", 0xF080004D)

	ns_key := fmt.tprintf("Software\\Microsoft\\Windows\\CurrentVersion\\Explorer\\Desktop\\NameSpace\\%s", VISIDRIVE_NAV_CLSID)
	reg_set_sz(ns_key, "", "VisiDrive")
	reg_set_dword("Software\\Microsoft\\Windows\\CurrentVersion\\Explorer\\HideDesktopIcons\\NewStartPanel", VISIDRIVE_NAV_CLSID, 1)

	// 2. Folder icon via desktop.ini (ignored by sync engine).
	write_folder_desktop_ini(dir_native, icon_spec)

	// 3. Context menu (scoped to files & folders inside sync_dir) when exe_path is known.
	if len(exe_native) > 0 {
		applies_to := fmt.tprintf("System.ItemPathDisplay:~<\"%s\\\"", dir_native)
		register_context_menu_root("Software\\Classes\\*\\shell", applies_to, exe_native, icon_spec)
		register_context_menu_root("Software\\Classes\\Directory\\shell", applies_to, exe_native, icon_spec)
	}

	win.SHChangeNotify(SHCNE_ASSOCCHANGED, SHCNF_IDLIST, nil, nil)
}

unregister_explorer_integration :: proc() {
	reg_delete_tree(fmt.tprintf("Software\\Classes\\CLSID\\%s", VISIDRIVE_NAV_CLSID))
	reg_delete_tree(fmt.tprintf("Software\\Microsoft\\Windows\\CurrentVersion\\Explorer\\Desktop\\NameSpace\\%s", VISIDRIVE_NAV_CLSID))
	reg_delete_value("Software\\Microsoft\\Windows\\CurrentVersion\\Explorer\\HideDesktopIcons\\NewStartPanel", VISIDRIVE_NAV_CLSID)
	reg_delete_tree("Software\\Classes\\*\\shell\\VisiDrive")
	reg_delete_tree("Software\\Classes\\Directory\\shell\\VisiDrive")
	win.SHChangeNotify(SHCNE_ASSOCCHANGED, SHCNF_IDLIST, nil, nil)
}
