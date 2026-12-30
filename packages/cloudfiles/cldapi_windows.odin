#+build windows
package cloudfiles

import "core:sync"
import win "core:sys/windows"

// Pure-Odin dynamic bindings for Windows Cloud Files API (cldapi.dll / cfapi.h).
// Loaded dynamically at runtime via LoadLibraryW("cldapi.dll") so VisiDrive has
// zero hard DLL import dependency and falls back cleanly on non-NTFS or older
// Windows environments.
//
// Struct layouts and enum values are verified against the real Windows SDK
// <cfapi.h> by packages/cloudfiles/abi_check.c in CI.

FILE_ATTRIBUTE_RECALL_ON_OPEN        :: win.DWORD(0x00040000)
FILE_ATTRIBUTE_PINNED                :: win.DWORD(0x00080000)
FILE_ATTRIBUTE_UNPINNED              :: win.DWORD(0x00100000)
FILE_ATTRIBUTE_RECALL_ON_DATA_ACCESS :: win.DWORD(0x00400000)
FILE_ATTRIBUTE_OFFLINE               :: win.DWORD(0x00001000)

NTSTATUS :: i32
USN      :: i64

STATUS_SUCCESS                        :: NTSTATUS(0)
STATUS_UNSUCCESSFUL                   :: NTSTATUS(i64(0xC0000001) - 0x1_0000_0000)
STATUS_CLOUD_FILE_NETWORK_UNAVAILABLE :: NTSTATUS(i64(0xC000CF11) - 0x1_0000_0000)
STATUS_CLOUD_FILE_REQUEST_CANCELED    :: NTSTATUS(i64(0xC000CF1B) - 0x1_0000_0000)

CF_CONNECTION_KEY :: distinct i64
CF_TRANSFER_KEY   :: i64
CF_REQUEST_KEY    :: i64

CF_HYDRATION_POLICY_PARTIAL     :: u16(0)
CF_HYDRATION_POLICY_PROGRESSIVE :: u16(1)
CF_HYDRATION_POLICY_FULL        :: u16(2)
CF_HYDRATION_POLICY_ALWAYS_FULL :: u16(3)

CF_HYDRATION_POLICY_MODIFIER_NONE                    :: u16(0)
CF_HYDRATION_POLICY_MODIFIER_VALIDATION_REQUIRED     :: u16(1)
CF_HYDRATION_POLICY_MODIFIER_STREAMING_ALLOWED       :: u16(2)
CF_HYDRATION_POLICY_MODIFIER_AUTO_DEHYDRATION_ALLOWED :: u16(4)

CF_POPULATION_POLICY_PARTIAL     :: u16(0)
CF_POPULATION_POLICY_FULL        :: u16(2)
CF_POPULATION_POLICY_ALWAYS_FULL :: u16(3)
CF_POPULATION_POLICY_MODIFIER_NONE :: u16(0)

CF_INSYNC_POLICY_NONE                        :: u32(0x00000000)
CF_INSYNC_POLICY_TRACK_FILE_CREATION_TIME    :: u32(0x00000001)
CF_INSYNC_POLICY_TRACK_FILE_LAST_WRITE_TIME  :: u32(0x00000010)
CF_INSYNC_POLICY_TRACK_ALL                   :: u32(0x00FFFFFF)
CF_INSYNC_POLICY_PRESERVE_INSYNC_FOR_SYNC_ENGINE :: u32(0x80000000)

CF_HARDLINK_POLICY_NONE    :: u32(0)
CF_HARDLINK_POLICY_ALLOWED :: u32(1)

CF_PLACEHOLDER_MANAGEMENT_POLICY_DEFAULT :: u32(0)

CF_REGISTER_FLAG_NONE                               :: u32(0)
CF_REGISTER_FLAG_UPDATE                             :: u32(1)
CF_REGISTER_FLAG_DISABLE_ON_DEMAND_POPULATION_ON_ROOT :: u32(2)
CF_REGISTER_FLAG_MARK_IN_SYNC_ON_ROOT               :: u32(4)

CF_CONNECT_FLAG_NONE                        :: u32(0)
CF_CONNECT_FLAG_REQUIRE_PROCESS_INFO        :: u32(2)
CF_CONNECT_FLAG_REQUIRE_FULL_FILE_PATH      :: u32(4)
CF_CONNECT_FLAG_BLOCK_SELF_IMPLICIT_HYDRATION :: u32(8)

CF_CREATE_FLAG_NONE :: u32(0)

CF_PLACEHOLDER_CREATE_FLAG_NONE                        :: u32(0)
CF_PLACEHOLDER_CREATE_FLAG_DISABLE_ON_DEMAND_POPULATION :: u32(1)
CF_PLACEHOLDER_CREATE_FLAG_MARK_IN_SYNC                :: u32(2)
CF_PLACEHOLDER_CREATE_FLAG_SUPERSEDE                   :: u32(4)
CF_PLACEHOLDER_CREATE_FLAG_ALWAYS_FULL                 :: u32(8)

CF_CONVERT_FLAG_NONE                       :: u32(0)
CF_CONVERT_FLAG_MARK_IN_SYNC               :: u32(1)
CF_CONVERT_FLAG_DEHYDRATE                  :: u32(2)
CF_CONVERT_FLAG_ENABLE_ON_DEMAND_POPULATION :: u32(4)
CF_CONVERT_FLAG_ALWAYS_FULL                :: u32(8)
CF_CONVERT_FLAG_FORCE_CONVERT_TO_CLOUD_FILE :: u32(16)

CF_UPDATE_FLAG_NONE                        :: u32(0)
CF_UPDATE_FLAG_VERIFY_IN_SYNC              :: u32(1)
CF_UPDATE_FLAG_MARK_IN_SYNC                :: u32(2)
CF_UPDATE_FLAG_DEHYDRATE                   :: u32(4)
CF_UPDATE_FLAG_CLEAR_IN_SYNC               :: u32(64)

CF_IN_SYNC_STATE_NOT_IN_SYNC :: u32(0)
CF_IN_SYNC_STATE_IN_SYNC     :: u32(1)
CF_SET_IN_SYNC_FLAG_NONE     :: u32(0)

CF_PIN_STATE_UNSPECIFIED :: u32(0)
CF_PIN_STATE_PINNED      :: u32(1)
CF_PIN_STATE_UNPINNED    :: u32(2)
CF_PIN_STATE_EXCLUDED    :: u32(3)
CF_PIN_STATE_INHERIT     :: u32(4)

CF_SET_PIN_FLAG_NONE    :: u32(0)
CF_SET_PIN_FLAG_RECURSE :: u32(1)

CF_HYDRATE_FLAG_NONE   :: u32(0)
CF_DEHYDRATE_FLAG_NONE :: u32(0)

CF_OPEN_FILE_FLAG_NONE          :: u32(0)
CF_OPEN_FILE_FLAG_EXCLUSIVE     :: u32(1)
CF_OPEN_FILE_FLAG_WRITE_ACCESS  :: u32(2)
CF_OPEN_FILE_FLAG_DELETE_ACCESS :: u32(4)

CF_PLACEHOLDER_INFO_BASIC    :: u32(0)
CF_PLACEHOLDER_INFO_STANDARD :: u32(1)

CF_CALLBACK_TYPE_FETCH_DATA                 :: u32(0)
CF_CALLBACK_TYPE_VALIDATE_DATA              :: u32(1)
CF_CALLBACK_TYPE_CANCEL_FETCH_DATA          :: u32(2)
CF_CALLBACK_TYPE_FETCH_PLACEHOLDERS         :: u32(3)
CF_CALLBACK_TYPE_CANCEL_FETCH_PLACEHOLDERS  :: u32(4)
CF_CALLBACK_TYPE_NOTIFY_FILE_OPEN_COMPLETION :: u32(5)
CF_CALLBACK_TYPE_NOTIFY_FILE_CLOSE_COMPLETION :: u32(6)
CF_CALLBACK_TYPE_NOTIFY_DEHYDRATE           :: u32(7)
CF_CALLBACK_TYPE_NOTIFY_DEHYDRATE_COMPLETION :: u32(8)
CF_CALLBACK_TYPE_NOTIFY_DELETE              :: u32(9)
CF_CALLBACK_TYPE_NOTIFY_DELETE_COMPLETION   :: u32(10)
CF_CALLBACK_TYPE_NOTIFY_RENAME              :: u32(11)
CF_CALLBACK_TYPE_NOTIFY_RENAME_COMPLETION   :: u32(12)
CF_CALLBACK_TYPE_NONE                       :: u32(0xFFFFFFFF)

CF_OPERATION_TYPE_TRANSFER_DATA         :: u32(0)
CF_OPERATION_TYPE_RETRIEVE_DATA         :: u32(1)
CF_OPERATION_TYPE_ACK_DATA              :: u32(2)
CF_OPERATION_TYPE_RESTART_HYDRATION     :: u32(3)
CF_OPERATION_TYPE_TRANSFER_PLACEHOLDERS :: u32(4)
CF_OPERATION_TYPE_ACK_DEHYDRATE         :: u32(5)
CF_OPERATION_TYPE_ACK_DELETE            :: u32(6)
CF_OPERATION_TYPE_ACK_RENAME            :: u32(7)

CF_HYDRATION_POLICY :: struct {
	Primary:  u16,
	Modifier: u16,
}

CF_POPULATION_POLICY :: struct {
	Primary:  u16,
	Modifier: u16,
}

CF_SYNC_REGISTRATION :: struct {
	StructSize:             u32,
	ProviderName:           win.LPCWSTR,
	ProviderVersion:        win.LPCWSTR,
	SyncRootIdentity:       rawptr,
	SyncRootIdentityLength: u32,
	FileIdentity:           rawptr,
	FileIdentityLength:     u32,
	ProviderId:             win.GUID,
}

CF_SYNC_POLICIES :: struct {
	StructSize:            u32,
	Hydration:             CF_HYDRATION_POLICY,
	Population:            CF_POPULATION_POLICY,
	InSync:                u32,
	HardLink:              u32,
	PlaceholderManagement: u32,
}

CF_FILE_BASIC_INFO :: struct {
	CreationTime:   i64,
	LastAccessTime: i64,
	LastWriteTime:  i64,
	ChangeTime:     i64,
	FileAttributes: u32,
}

CF_FS_METADATA :: struct {
	BasicInfo: CF_FILE_BASIC_INFO,
	FileSize:  i64,
}

CF_PLACEHOLDER_CREATE_INFO :: struct {
	RelativeFileName:   win.LPCWSTR,
	FsMetadata:         CF_FS_METADATA,
	FileIdentity:       rawptr,
	FileIdentityLength: u32,
	Flags:              u32,
	Result:             win.HRESULT,
	CreateUsn:          USN,
}

CF_FILE_RANGE :: struct {
	StartingOffset: i64,
	Length:         i64,
}

CF_PLACEHOLDER_BASIC_INFO :: struct {
	PinState:           u32,
	InSyncState:        u32,
	FileId:             i64,
	SyncRootFileId:     i64,
	FileIdentityLength: u32,
	FileIdentity:       [1]u8,
}

CF_CALLBACK_INFO :: struct {
	StructSize:             u32,
	ConnectionKey:          CF_CONNECTION_KEY,
	CallbackContext:        rawptr,
	VolumeGuidName:         win.LPCWSTR,
	VolumeDosName:          win.LPCWSTR,
	VolumeSerialNumber:     u32,
	SyncRootFileId:         i64,
	SyncRootIdentity:       rawptr,
	SyncRootIdentityLength: u32,
	FileId:                 i64,
	FileSize:               i64,
	FileIdentity:           rawptr,
	FileIdentityLength:     u32,
	NormalizedPath:         win.LPCWSTR,
	TransferKey:            CF_TRANSFER_KEY,
	PriorityHint:           u8,
	CorrelationVector:      rawptr,
	ProcessInfo:            rawptr,
	RequestKey:             CF_REQUEST_KEY,
}

CF_CALLBACK_PARAM_FETCH_DATA :: struct {
	Flags:                 u32,
	RequiredFileOffset:    i64,
	RequiredLength:        i64,
	OptionalFileOffset:    i64,
	OptionalLength:        i64,
	LastDehydrationTime:   i64,
	LastDehydrationReason: u32,
}

CF_CALLBACK_PARAM_CANCEL :: struct {
	Flags:      u32,
	FileOffset: i64,
	Length:     i64,
}

CF_CALLBACK_PARAM_DEHYDRATE :: struct {
	Flags:  u32,
	Reason: u32,
}

CF_CALLBACK_PARAM_DELETE :: struct {
	Flags: u32,
}

CF_CALLBACK_PARAM_RENAME :: struct {
	Flags:      u32,
	TargetPath: win.LPCWSTR,
}

CF_CALLBACK_PARAMETERS_UNION :: struct #raw_union {
	FetchData: CF_CALLBACK_PARAM_FETCH_DATA,
	Cancel:    CF_CALLBACK_PARAM_CANCEL,
	Dehydrate: CF_CALLBACK_PARAM_DEHYDRATE,
	Delete:    CF_CALLBACK_PARAM_DELETE,
	Rename:    CF_CALLBACK_PARAM_RENAME,
}

CF_CALLBACK_PARAMETERS :: struct {
	ParamSize: u32,
	u:         CF_CALLBACK_PARAMETERS_UNION,
}

CF_CALLBACK :: #type proc "system" (info: ^CF_CALLBACK_INFO, params: ^CF_CALLBACK_PARAMETERS)

CF_CALLBACK_REGISTRATION :: struct {
	Type:     u32,
	Callback: CF_CALLBACK,
}

CF_OPERATION_INFO :: struct {
	StructSize:        u32,
	Type:              u32,
	ConnectionKey:     CF_CONNECTION_KEY,
	TransferKey:       CF_TRANSFER_KEY,
	CorrelationVector: rawptr,
	SyncStatus:        rawptr,
	RequestKey:        CF_REQUEST_KEY,
}

CF_OP_TRANSFER_DATA :: struct {
	Flags:            u32,
	CompletionStatus: NTSTATUS,
	Buffer:           rawptr,
	Offset:           i64,
	Length:           i64,
}

CF_OP_ACK_DEHYDRATE :: struct {
	Flags:              u32,
	CompletionStatus:   NTSTATUS,
	FileIdentity:       rawptr,
	FileIdentityLength: u32,
}

CF_OP_ACK_DELETE :: struct {
	Flags:            u32,
	CompletionStatus: NTSTATUS,
}

CF_OP_ACK_RENAME :: struct {
	Flags:            u32,
	CompletionStatus: NTSTATUS,
}

CF_OPERATION_PARAMETERS_UNION :: struct #raw_union {
	TransferData: CF_OP_TRANSFER_DATA,
	AckDehydrate: CF_OP_ACK_DEHYDRATE,
	AckDelete:    CF_OP_ACK_DELETE,
	AckRename:    CF_OP_ACK_RENAME,
}

CF_OPERATION_PARAMETERS :: struct {
	ParamSize: u32,
	u:         CF_OPERATION_PARAMETERS_UNION,
}

// Compile-time x64 ABI assertions matching Windows SDK cfapi.h.
when size_of(rawptr) == 8 {
	#assert(size_of(CF_SYNC_REGISTRATION) == 72)
	#assert(size_of(CF_SYNC_POLICIES) == 24)
	#assert(size_of(CF_FILE_BASIC_INFO) == 40)
	#assert(size_of(CF_FS_METADATA) == 48)
	#assert(size_of(CF_PLACEHOLDER_CREATE_INFO) == 88)
	#assert(size_of(CF_PLACEHOLDER_BASIC_INFO) == 32)
	#assert(size_of(CF_CALLBACK_INFO) == 152)
	#assert(size_of(CF_CALLBACK_REGISTRATION) == 16)
	#assert(size_of(CF_OPERATION_INFO) == 48)
	#assert(offset_of(CF_OPERATION_PARAMETERS, u) == 8)
	#assert(offset_of(CF_CALLBACK_PARAMETERS, u) == 8)
}

// Dynamic function table loaded from cldapi.dll.
CldApi :: struct {
	loaded:                 bool,
	module:                 win.HMODULE,
	RegisterSyncRoot:       proc "system" (SyncRootPath: win.LPCWSTR, Registration: ^CF_SYNC_REGISTRATION, Policies: ^CF_SYNC_POLICIES, RegisterFlags: u32) -> win.HRESULT,
	UnregisterSyncRoot:     proc "system" (SyncRootPath: win.LPCWSTR) -> win.HRESULT,
	ConnectSyncRoot:        proc "system" (SyncRootPath: win.LPCWSTR, CallbackTable: ^CF_CALLBACK_REGISTRATION, CallbackContext: rawptr, ConnectFlags: u32, ConnectionKey: ^CF_CONNECTION_KEY) -> win.HRESULT,
	DisconnectSyncRoot:     proc "system" (ConnectionKey: CF_CONNECTION_KEY) -> win.HRESULT,
	CreatePlaceholders:     proc "system" (BaseDirectoryPath: win.LPCWSTR, PlaceholderArray: ^CF_PLACEHOLDER_CREATE_INFO, PlaceholderCount: u32, CreateFlags: u32, EntriesProcessed: ^u32) -> win.HRESULT,
	ConvertToPlaceholder:   proc "system" (FileHandle: win.HANDLE, FileIdentity: rawptr, FileIdentityLength: u32, ConvertFlags: u32, ConvertUsn: ^USN, Overlapped: ^win.OVERLAPPED) -> win.HRESULT,
	UpdatePlaceholder:      proc "system" (FileHandle: win.HANDLE, FsMetadata: ^CF_FS_METADATA, FileIdentity: rawptr, FileIdentityLength: u32, DehydrateRangeArray: ^CF_FILE_RANGE, DehydrateRangeCount: u32, UpdateFlags: u32, UpdateUsn: ^USN, Overlapped: ^win.OVERLAPPED) -> win.HRESULT,
	SetInSyncState:         proc "system" (FileHandle: win.HANDLE, InSyncState: u32, InSyncFlags: u32, InSyncUsn: ^USN) -> win.HRESULT,
	SetPinState:            proc "system" (FileHandle: win.HANDLE, PinState: u32, PinFlags: u32, Overlapped: ^win.OVERLAPPED) -> win.HRESULT,
	HydratePlaceholder:     proc "system" (FileHandle: win.HANDLE, StartingOffset: i64, Length: i64, HydrateFlags: u32, Overlapped: ^win.OVERLAPPED) -> win.HRESULT,
	DehydratePlaceholder:   proc "system" (FileHandle: win.HANDLE, StartingOffset: i64, Length: i64, DehydrateFlags: u32, Overlapped: ^win.OVERLAPPED) -> win.HRESULT,
	GetPlaceholderInfo:     proc "system" (FileHandle: win.HANDLE, InfoClass: u32, InfoBuffer: rawptr, InfoBufferLength: u32, ReturnedLength: ^u32) -> win.HRESULT,
	Execute:                proc "system" (OpInfo: ^CF_OPERATION_INFO, OpParams: ^CF_OPERATION_PARAMETERS) -> win.HRESULT,
	ReportProviderProgress: proc "system" (ConnectionKey: CF_CONNECTION_KEY, TransferKey: CF_TRANSFER_KEY, ProviderProgressTotal: i64, ProviderProgressCompleted: i64) -> win.HRESULT,
	OpenFileWithOplock:     proc "system" (FilePath: win.LPCWSTR, Flags: u32, ProtectedHandle: ^win.HANDLE) -> win.HRESULT,
	CloseHandle:            proc "system" (FileHandle: win.HANDLE),
}

@(private = "file") g_cld_mu: sync.Mutex
@(private = "file") g_cld_attempted: bool
@(private = "file") g_cld: CldApi

cldapi_load :: proc() -> (^CldApi, bool) {
	sync.mutex_lock(&g_cld_mu)
	defer sync.mutex_unlock(&g_cld_mu)
	if g_cld_attempted {
		return &g_cld, g_cld.loaded
	}
	g_cld_attempted = true

	wdll := win.utf8_to_wstring("cldapi.dll", context.temp_allocator)
	mod := win.LoadLibraryW(wdll)
	if mod == nil {
		return &g_cld, false
	}

	g_cld.module = mod
	g_cld.RegisterSyncRoot       = auto_cast win.GetProcAddress(mod, "CfRegisterSyncRoot")
	g_cld.UnregisterSyncRoot     = auto_cast win.GetProcAddress(mod, "CfUnregisterSyncRoot")
	g_cld.ConnectSyncRoot        = auto_cast win.GetProcAddress(mod, "CfConnectSyncRoot")
	g_cld.DisconnectSyncRoot     = auto_cast win.GetProcAddress(mod, "CfDisconnectSyncRoot")
	g_cld.CreatePlaceholders     = auto_cast win.GetProcAddress(mod, "CfCreatePlaceholders")
	g_cld.ConvertToPlaceholder   = auto_cast win.GetProcAddress(mod, "CfConvertToPlaceholder")
	g_cld.UpdatePlaceholder      = auto_cast win.GetProcAddress(mod, "CfUpdatePlaceholder")
	g_cld.SetInSyncState         = auto_cast win.GetProcAddress(mod, "CfSetInSyncState")
	g_cld.SetPinState            = auto_cast win.GetProcAddress(mod, "CfSetPinState")
	g_cld.HydratePlaceholder     = auto_cast win.GetProcAddress(mod, "CfHydratePlaceholder")
	g_cld.DehydratePlaceholder   = auto_cast win.GetProcAddress(mod, "CfDehydratePlaceholder")
	g_cld.GetPlaceholderInfo     = auto_cast win.GetProcAddress(mod, "CfGetPlaceholderInfo")
	g_cld.Execute                = auto_cast win.GetProcAddress(mod, "CfExecute")
	g_cld.ReportProviderProgress = auto_cast win.GetProcAddress(mod, "CfReportProviderProgress")
	g_cld.OpenFileWithOplock     = auto_cast win.GetProcAddress(mod, "CfOpenFileWithOplock")
	g_cld.CloseHandle            = auto_cast win.GetProcAddress(mod, "CfCloseHandle")

	g_cld.loaded = g_cld.RegisterSyncRoot != nil &&
		g_cld.UnregisterSyncRoot != nil &&
		g_cld.ConnectSyncRoot != nil &&
		g_cld.DisconnectSyncRoot != nil &&
		g_cld.CreatePlaceholders != nil &&
		g_cld.ConvertToPlaceholder != nil &&
		g_cld.UpdatePlaceholder != nil &&
		g_cld.SetInSyncState != nil &&
		g_cld.SetPinState != nil &&
		g_cld.HydratePlaceholder != nil &&
		g_cld.DehydratePlaceholder != nil &&
		g_cld.GetPlaceholderInfo != nil &&
		g_cld.Execute != nil &&
		g_cld.ReportProviderProgress != nil &&
		g_cld.OpenFileWithOplock != nil &&
		g_cld.CloseHandle != nil

	return &g_cld, g_cld.loaded
}
