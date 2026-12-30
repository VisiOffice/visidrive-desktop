// Compile-time ABI verification against the real Windows SDK <cfapi.h>.
// Compiled in CI with MSVC x64 (`cl /nologo /c /W4 packages/cloudfiles/abi_check.c`)
// to prove our Odin Cloud Files struct sizes, offsets, and enum values match
// Microsoft's cfapi.h byte-for-byte.

#define WIN32_NO_STATUS
#include <windows.h>
#undef WIN32_NO_STATUS
#include <ntstatus.h>
#include <cfapi.h>
#include <stddef.h>

static_assert(sizeof(CF_SYNC_REGISTRATION) == 72, "CF_SYNC_REGISTRATION size mismatch");
static_assert(sizeof(CF_SYNC_POLICIES) == 24, "CF_SYNC_POLICIES size mismatch");
static_assert(sizeof(FILE_BASIC_INFO) == 40, "FILE_BASIC_INFO size mismatch");
static_assert(sizeof(CF_FS_METADATA) == 48, "CF_FS_METADATA size mismatch");
static_assert(sizeof(CF_PLACEHOLDER_CREATE_INFO) == 88, "CF_PLACEHOLDER_CREATE_INFO size mismatch");
static_assert(sizeof(CF_PLACEHOLDER_BASIC_INFO) == 32, "CF_PLACEHOLDER_BASIC_INFO size mismatch");
static_assert(sizeof(CF_CALLBACK_INFO) == 152, "CF_CALLBACK_INFO size mismatch");
static_assert(sizeof(CF_CALLBACK_REGISTRATION) == 16, "CF_CALLBACK_REGISTRATION size mismatch");
static_assert(sizeof(CF_OPERATION_INFO) == 48, "CF_OPERATION_INFO size mismatch");

static_assert(offsetof(CF_CALLBACK_PARAMETERS, FetchData) == 8, "CF_CALLBACK_PARAMETERS.FetchData offset");
static_assert(offsetof(CF_OPERATION_PARAMETERS, TransferData) == 8, "CF_OPERATION_PARAMETERS.TransferData offset");
static_assert(offsetof(CF_OPERATION_PARAMETERS, AckDehydrate) == 8, "CF_OPERATION_PARAMETERS.AckDehydrate offset");
static_assert(offsetof(CF_PLACEHOLDER_BASIC_INFO, FileIdentity) == 28, "CF_PLACEHOLDER_BASIC_INFO.FileIdentity offset");

static_assert(CF_CALLBACK_TYPE_FETCH_DATA == 0, "CF_CALLBACK_TYPE_FETCH_DATA");
static_assert(CF_CALLBACK_TYPE_CANCEL_FETCH_DATA == 2, "CF_CALLBACK_TYPE_CANCEL_FETCH_DATA");
static_assert(CF_CALLBACK_TYPE_NOTIFY_DEHYDRATE == 7, "CF_CALLBACK_TYPE_NOTIFY_DEHYDRATE");
static_assert(CF_CALLBACK_TYPE_NOTIFY_DELETE == 9, "CF_CALLBACK_TYPE_NOTIFY_DELETE");
static_assert(CF_CALLBACK_TYPE_NOTIFY_RENAME == 11, "CF_CALLBACK_TYPE_NOTIFY_RENAME");
static_assert((unsigned int)CF_CALLBACK_TYPE_NONE == 0xFFFFFFFFu, "CF_CALLBACK_TYPE_NONE");

static_assert(CF_OPERATION_TYPE_TRANSFER_DATA == 0, "CF_OPERATION_TYPE_TRANSFER_DATA");
static_assert(CF_OPERATION_TYPE_ACK_DEHYDRATE == 5, "CF_OPERATION_TYPE_ACK_DEHYDRATE");
static_assert(CF_OPERATION_TYPE_ACK_DELETE == 6, "CF_OPERATION_TYPE_ACK_DELETE");
static_assert(CF_OPERATION_TYPE_ACK_RENAME == 7, "CF_OPERATION_TYPE_ACK_RENAME");

static_assert(CF_HYDRATION_POLICY_PROGRESSIVE == 1, "CF_HYDRATION_POLICY_PROGRESSIVE");
static_assert(CF_HYDRATION_POLICY_FULL == 2, "CF_HYDRATION_POLICY_FULL");
static_assert(CF_POPULATION_POLICY_FULL == 2, "CF_POPULATION_POLICY_FULL");
static_assert(CF_PLACEHOLDER_CREATE_FLAG_MARK_IN_SYNC == 2, "CF_PLACEHOLDER_CREATE_FLAG_MARK_IN_SYNC");
static_assert(CF_CONVERT_FLAG_MARK_IN_SYNC == 1, "CF_CONVERT_FLAG_MARK_IN_SYNC");
static_assert(CF_UPDATE_FLAG_MARK_IN_SYNC == 2, "CF_UPDATE_FLAG_MARK_IN_SYNC");
static_assert(CF_UPDATE_FLAG_DEHYDRATE == 4, "CF_UPDATE_FLAG_DEHYDRATE");
static_assert(CF_PIN_STATE_PINNED == 1, "CF_PIN_STATE_PINNED");
static_assert(CF_PIN_STATE_UNPINNED == 2, "CF_PIN_STATE_UNPINNED");
static_assert(CF_IN_SYNC_STATE_IN_SYNC == 1, "CF_IN_SYNC_STATE_IN_SYNC");
static_assert(STATUS_CLOUD_FILE_NETWORK_UNAVAILABLE == (NTSTATUS)0xC000CF11, "STATUS_CLOUD_FILE_NETWORK_UNAVAILABLE");
static_assert(STATUS_CLOUD_FILE_REQUEST_CANCELED == (NTSTATUS)0xC000CF1B, "STATUS_CLOUD_FILE_REQUEST_CANCELED");

int visidrive_cfapi_abi_ok(void) { return 1; }
