#+build !windows
package api

import "core:os"

open_system_browser :: proc(url: string) -> bool {
	when ODIN_OS == .Linux {
		proc_desc := os.Process_Desc{
			command = []string{"xdg-open", url},
		}
		_, err := os.process_start(proc_desc)
		return err == nil
	} else when ODIN_OS == .Darwin {
		proc_desc := os.Process_Desc{
			command = []string{"open", url},
		}
		_, err := os.process_start(proc_desc)
		return err == nil
	} else {
		return false
	}
}
