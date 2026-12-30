#+build !windows
package syncruntime

import "core:os"

// copy_to_clipboard copies text to the system clipboard using standard platform
// CLI utilities (wl-copy / xclip / xsel on Linux; pbcopy on macOS).
copy_to_clipboard :: proc(text: string) -> bool {
	candidates: [][]string
	when ODIN_OS == .Darwin {
		candidates = [][]string{{"pbcopy"}}
	} else when ODIN_OS == .Linux {
		candidates = [][]string{
			{"wl-copy"},
			{"xclip", "-selection", "clipboard"},
			{"xsel", "--clipboard", "--input"},
		}
	} else {
		return false
	}

	for cmd in candidates {
		r_pipe, w_pipe, perr := os.pipe()
		if perr != nil {
			continue
		}
		proc_handle, serr := os.process_start(os.Process_Desc{
			command = cmd,
			stdin   = r_pipe,
		})
		_ = os.close(r_pipe)
		if serr != nil {
			_ = os.close(w_pipe)
			continue
		}
		_, werr := os.write(w_pipe, transmute([]byte)text)
		_ = os.close(w_pipe)
		state, wait_err := os.process_wait(proc_handle)
		if werr == nil && wait_err == nil && state.exited && state.exit_code == 0 {
			return true
		}
	}
	return false
}
