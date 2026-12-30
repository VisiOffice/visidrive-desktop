#+build windows
package api

import win "core:sys/windows"

open_system_browser :: proc(url: string) -> bool {
	if len(url) == 0 {
		return false
	}
	wurl := win.utf8_to_wstring(url, context.temp_allocator)
	wverb := win.utf8_to_wstring("open", context.temp_allocator)
	if wurl == nil || wverb == nil {
		return false
	}
	res := win.ShellExecuteW(nil, wverb, wurl, nil, nil, win.SW_SHOWNORMAL)
	return uintptr(rawptr(res)) > 32
}
