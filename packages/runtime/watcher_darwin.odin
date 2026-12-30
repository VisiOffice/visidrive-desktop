#+build darwin
package syncruntime

import "base:runtime"
import "core:c"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:sync"
import "core:time"
import cf "core:sys/darwin/CoreFoundation"
import fsev "core:sys/darwin/FSEvents"
import "visidrive:engine"

// Recursive macOS FSEvents watcher over ~/VisiDrive.
// Schedules an FSEventStream on the daemon worker thread's CFRunLoop and pumps
// it inside watcher_poll with timeout_ms, filtering out ignored OS/temp noise.

@(private = "file")
DARWIN_CF_STRING_UTF8 :: cf.StringEncoding(0x08000100)

@(private = "file")
FSEvents_State :: struct {
	dirty:    bool,
	root_dir: string,
	ctx:      runtime.Context,
}

Inotify_Watcher :: struct {
	stream:   fsev.EventStreamRef,
	run_loop: cf.RunLoopRef,
	state:    ^FSEvents_State,
	root_dir: string,
}

@(private = "file")
fsevents_callback :: proc "c" (
	streamRef: fsev.ConstFSEventStreamRef,
	clientCallBackInfo: rawptr,
	numEvents: c.size_t,
	eventPaths: rawptr,
	eventFlags: ^fsev.EventStreamEventFlags,
	eventIds: ^fsev.EventStreamEventId,
) {
	_ = streamRef
	_ = eventIds
	if clientCallBackInfo == nil || numEvents == 0 {
		return
	}
	st := (^FSEvents_State)(clientCallBackInfo)
	context = st.ctx
	defer free_all(context.temp_allocator)

	paths := ([^]cstring)(eventPaths)
	flags := ([^]fsev.EventStreamEventFlags)(eventFlags)
	n := int(numEvents)

	for i in 0 ..< n {
		f := flags[i]
		if .MustScanSubDirs in f || .UserDropped in f || .KernelDropped in f || .RootChanged in f || .EventIdsWrapped in f {
			sync.atomic_store(&st.dirty, true)
			return
		}
		if paths == nil || paths[i] == nil {
			sync.atomic_store(&st.dirty, true)
			return
		}
		full := string(paths[i])
		rel := strings.trim_prefix(full, st.root_dir)
		rel = engine.normalize_rel_path(rel, context.temp_allocator)
		if len(rel) == 0 || !engine.is_ignored_path(rel) {
			sync.atomic_store(&st.dirty, true)
			return
		}
	}
}

watcher_init :: proc(root_dir: string) -> (w: Inotify_Watcher, err_msg: string) {
	if !os.exists(root_dir) {
		_ = os.make_directory_all(root_dir)
	}

	cf_path := cf.StringCreateWithBytes(nil, raw_data(root_dir), cf.Index(len(root_dir)), DARWIN_CF_STRING_UTF8, false)
	if cf_path == nil {
		return {}, "CFStringCreateWithBytes failed for sync_dir"
	}
	defer cf.Release(cf.TypeRef(cf_path))

	vals := [1]rawptr{rawptr(cf_path)}
	paths_arr := cf.ArrayCreate(nil, &vals[0], 1, &cf.kTypeArrayCallBacks)
	if paths_arr == nil {
		return {}, "CFArrayCreate failed for FSEvents"
	}
	defer cf.Release(cf.TypeRef(paths_arr))

	state := new(FSEvents_State)
	state.root_dir = strings.clone(strings.trim_right(root_dir, "/"))
	state.ctx = runtime.default_context()

	stream_ctx := fsev.EventStreamContext{
		version = 0,
		info    = state,
	}

	flags := fsev.EventStreamCreateFlags{.FileEvents, .NoDefer}
	stream := fsev.EventStreamCreate(
		nil,
		fsevents_callback,
		&stream_ctx,
		paths_arr,
		fsev.EventStreamEventId(fsev.EventStreamEventIdSinceNow),
		0.15,
		flags,
	)
	if stream == nil {
		delete(state.root_dir)
		free(state)
		return {}, fmt.tprintf("FSEventStreamCreate failed for %s", root_dir)
	}

	rl := cf.RunLoopGetCurrent()
	fsev.EventStreamScheduleWithRunLoop(stream, rl, cf.kRunLoopDefaultMode)
	if !bool(fsev.EventStreamStart(stream)) {
		fsev.EventStreamInvalidate(stream)
		fsev.EventStreamRelease(stream)
		delete(state.root_dir)
		free(state)
		return {}, fmt.tprintf("FSEventStreamStart failed for %s", root_dir)
	}

	return Inotify_Watcher{
		stream   = stream,
		run_loop = rl,
		state    = state,
		root_dir = strings.clone(root_dir),
	}, ""
}

watcher_destroy :: proc(w: ^Inotify_Watcher) {
	if w.stream != nil {
		fsev.EventStreamStop(w.stream)
		fsev.EventStreamInvalidate(w.stream)
		fsev.EventStreamRelease(w.stream)
		w.stream = nil
	}
	if w.state != nil {
		delete(w.state.root_dir)
		free(w.state)
		w.state = nil
	}
	delete(w.root_dir)
	w^ = {}
}

watcher_poll :: proc(w: ^Inotify_Watcher, timeout_ms: i32) -> (changed: bool) {
	if w.stream == nil || w.state == nil {
		if timeout_ms > 0 {
			time.sleep(time.Duration(timeout_ms) * time.Millisecond)
		}
		return false
	}
	if sync.atomic_exchange(&w.state.dirty, false) {
		return true
	}
	secs := f64(timeout_ms) / 1000.0 if timeout_ms > 0 else 0.0
	_ = cf.RunLoopRunInMode(cf.kRunLoopDefaultMode, cf.TimeInterval(secs), true)
	return sync.atomic_exchange(&w.state.dirty, false)
}
