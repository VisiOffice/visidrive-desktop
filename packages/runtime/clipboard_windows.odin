#+build windows
package syncruntime

import "core:mem"
import "core:unicode/utf16"
import win "core:sys/windows"

// copy_to_clipboard copies UTF-8 text into the native Windows clipboard as
// CF_UNICODETEXT (UTF-16LE) with zero console flash.
copy_to_clipboard :: proc(text: string) -> bool {
	if !win.OpenClipboard(nil) {
		return false
	}
	defer win.CloseClipboard()

	if !win.EmptyClipboard() {
		return false
	}

	units := make([]u16, len(text) + 1, context.temp_allocator)
	n := utf16.encode_string(units[:len(text)], text)
	units[n] = 0
	byte_len := win.SIZE_T((n + 1) * 2)

	hmem := win.GlobalAlloc(win.GMEM_MOVEABLE, byte_len)
	if hmem == nil {
		return false
	}
	ptr := win.GlobalLock(win.HGLOBAL(hmem))
	if ptr == nil {
		_ = win.GlobalFree(hmem)
		return false
	}
	mem.copy(ptr, raw_data(units), int(byte_len))
	_ = win.GlobalUnlock(win.HGLOBAL(hmem))

	if win.SetClipboardData(win.CF_UNICODETEXT, win.HANDLE(hmem)) == nil {
		_ = win.GlobalFree(hmem)
		return false
	}
	return true
}
