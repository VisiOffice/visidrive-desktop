#+build darwin
package syncruntime

import "base:intrinsics"
import "core:dynlib"
import "core:os"
import "core:path/filepath"
import "core:strings"
import "core:sync"
import objc "core:sys/darwin/ObjectiveC"
import "visidrive:engine"

// macOS NSFileProviderManager domain registration & working-set signaling.
// Dynamically loads FileProvider.framework and resolves _NSConcreteGlobalBlock
// via dlsym so unbundled CLI / unsigned dev binaries run cleanly and we never
// emit a duplicate foreign _NSConcreteGlobalBlock symbol alongside Dagda.

@(private = "file") FP_DOMAIN_ID    :: "visidrive"
@(private = "file") FP_DOMAIN_NAME  :: "VisiDrive"
@(private = "file") FP_WORKING_SET  :: "NSFileProviderWorkingSetContainerItemIdentifier"

foreign import fp_objc "system:objc"
@(private = "file", default_calling_convention = "c")
foreign fp_objc {
	@(link_name = "objc_autoreleasePoolPush")
	fp_pool_push :: proc() -> rawptr ---
	@(link_name = "objc_autoreleasePoolPop")
	fp_pool_pop :: proc(pool: rawptr) ---
}

@(private = "file")
ObjC_Block_Descriptor :: struct {
	reserved: uintptr,
	size:     uintptr,
}

@(private = "file")
ObjC_Noop_Block :: struct {
	isa:        rawptr,
	flags:      i32,
	reserved:   i32,
	invoke:     proc "c" (block: rawptr, err: rawptr),
	descriptor: ^ObjC_Block_Descriptor,
}

@(private = "file")
fp_noop_invoke :: proc "c" (block: rawptr, err: rawptr) {
	_ = block
	_ = err
}

@(private = "file") g_fp_block_desc := ObjC_Block_Descriptor{
	reserved = 0,
	size     = size_of(ObjC_Noop_Block),
}
@(private = "file") g_fp_noop_block: ObjC_Noop_Block

@(private = "file", objc_class = "NSObject")
FP_Object :: struct {
	using _: intrinsics.objc_object,
}
@(private = "file") FP_Obj :: ^FP_Object
@(private = "file") fp_send :: intrinsics.objc_send

@(private = "file") g_fp_mu: sync.Mutex
@(private = "file") g_fp_loaded: bool
@(private = "file") g_fp_lib: dynlib.Library
@(private = "file") g_fp_sys_lib: dynlib.Library

@(private = "file")
fp_cls :: proc "contextless" (name: cstring) -> FP_Obj {
	return (FP_Obj)(objc.objc_lookUpClass(name))
}

@(private = "file")
fp_ns_str :: proc "contextless" (s: string) -> FP_Obj {
	str := fp_send(FP_Obj, fp_cls("NSString"), "alloc")
	if str == nil {
		return nil
	}
	str = fp_send(FP_Obj, str, "initWithBytes:length:encoding:", raw_data(s), uint(len(s)), uint(4))
	if str == nil {
		return nil
	}
	return fp_send(FP_Obj, str, "autorelease")
}

@(private = "file")
fp_has_embedded_appex :: proc() -> bool {
	if len(os.args) == 0 {
		return false
	}
	abs_exe, err := filepath.abs(os.args[0], context.temp_allocator)
	if err != nil {
		return false
	}
	// <App>.app/Contents/MacOS/<exe> -> <App>.app/Contents/PlugIns/VisiDriveFileProvider.appex
	macos_dir := filepath.dir(abs_exe)
	contents_dir := filepath.dir(macos_dir)
	if !strings.has_suffix(contents_dir, "/Contents") {
		return false
	}
	appex := engine.os_join(contents_dir, "PlugIns/VisiDriveFileProvider.appex", context.temp_allocator)
	return os.exists(appex)
}

@(private = "file")
fp_ensure_loaded :: proc() -> bool {
	sync.mutex_lock(&g_fp_mu)
	defer sync.mutex_unlock(&g_fp_mu)
	if !g_fp_loaded {
		if lib, ok := dynlib.load_library("/System/Library/Frameworks/FileProvider.framework/FileProvider"); ok {
			g_fp_lib = lib
		}
		if sys_lib, ok := dynlib.load_library("/usr/lib/libSystem.B.dylib"); ok {
			g_fp_sys_lib = sys_lib
			if isa, sym_ok := dynlib.symbol_address(sys_lib, "_NSConcreteGlobalBlock"); sym_ok && isa != nil {
				g_fp_noop_block = ObjC_Noop_Block{
					isa        = isa,
					flags      = 1 << 28, // BLOCK_IS_GLOBAL
					reserved   = 0,
					invoke     = fp_noop_invoke,
					descriptor = &g_fp_block_desc,
				}
			}
		}
		g_fp_loaded = true
	}
	return g_fp_noop_block.isa != nil &&
		fp_cls("NSFileProviderManager") != nil &&
		fp_cls("NSFileProviderDomain") != nil
}

@(private = "file")
fp_make_domain :: proc() -> FP_Obj {
	dom_cls := fp_cls("NSFileProviderDomain")
	if dom_cls == nil {
		return nil
	}
	alloc := fp_send(FP_Obj, dom_cls, "alloc")
	if alloc == nil {
		return nil
	}
	ns_id := fp_ns_str(FP_DOMAIN_ID)
	ns_name := fp_ns_str(FP_DOMAIN_NAME)
	if ns_id == nil || ns_name == nil {
		return nil
	}
	dom := fp_send(FP_Obj, alloc, "initWithIdentifier:displayName:", ns_id, ns_name)
	if dom == nil {
		return nil
	}
	return fp_send(FP_Obj, dom, "autorelease")
}

register_file_provider_domain :: proc() {
	if !fp_has_embedded_appex() || !fp_ensure_loaded() {
		return
	}
	pool := fp_pool_push()
	defer fp_pool_pop(pool)

	mgr_cls := fp_cls("NSFileProviderManager")
	dom := fp_make_domain()
	if mgr_cls == nil || dom == nil {
		return
	}
	fp_send(nil, mgr_cls, "addDomain:completionHandler:", dom, rawptr(&g_fp_noop_block))
}

unregister_file_provider_domain :: proc() {
	if !fp_has_embedded_appex() || !fp_ensure_loaded() {
		return
	}
	pool := fp_pool_push()
	defer fp_pool_pop(pool)

	mgr_cls := fp_cls("NSFileProviderManager")
	dom := fp_make_domain()
	if mgr_cls == nil || dom == nil {
		return
	}
	fp_send(nil, mgr_cls, "removeDomain:completionHandler:", dom, rawptr(&g_fp_noop_block))
}

signal_file_provider_working_set :: proc() {
	if !fp_has_embedded_appex() || !fp_ensure_loaded() {
		return
	}
	pool := fp_pool_push()
	defer fp_pool_pop(pool)

	mgr_cls := fp_cls("NSFileProviderManager")
	dom := fp_make_domain()
	if mgr_cls == nil || dom == nil {
		return
	}
	mgr := fp_send(FP_Obj, mgr_cls, "managerForDomain:", dom)
	if mgr == nil {
		return
	}
	ws_id := fp_ns_str(FP_WORKING_SET)
	if ws_id == nil {
		return
	}
	fp_send(nil, mgr, "signalEnumeratorForContainerItemIdentifier:completionHandler:", ws_id, rawptr(&g_fp_noop_block))
}
