#pragma once

#ifndef ZAWRA_FFI_H
#define ZAWRA_FFI_H

/*
 * Zawra Browser — C/C++ FFI Bridge Header (initial bootstrap header)
 *
 * Mirrors the existing Rust C-ABI entrypoints in src/bridge/ and
 * src/engine/, and forward-declares the flat GObject-free ZawraPageAPI types
 * so C++ and Zig `@cImport` can include this header immediately prior to
 * running cbindgen.
 *
 * Regenerate via: ./tools/gen_ffi_header.sh
 */

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

/* ============================================================================
 * Forward Declarations — ZawraPageAPI
 * Full contract: patches/webkit/Source/WebKit/UIProcess/API/zawra/ZawraPageAPI.h
 * ============================================================================ */

typedef struct ZawraEngineContext ZawraEngineContext;
typedef struct ZawraPageHandle ZawraPageHandle;
typedef struct ZawraEngineConfig ZawraEngineConfig;
typedef struct ZawraPageConfig ZawraPageConfig;
typedef struct ZawraPageCallbacks ZawraPageCallbacks;

/* Note: C11/C++17 do not permit opaque enum forward declarations without a
 * fixed underlying type. Include ZawraPageAPI.h for ZawraLoadEvent,
 * ZawraNavigationPolicyDecision, ZawraPermissionKind, and
 * ZawraPermissionDecision. */

/* ============================================================================
 * Subsystem Lifecycle (src/wpe_glue/init.rs)
 * ============================================================================ */

int32_t Z_Init_Subsystems(const char* profile_path);
void Z_Shutdown_Subsystems(void);

/* ============================================================================
 * Z-Net Channel Bridge (src/wpe_glue/networking.rs)
 * ============================================================================ */

void* Z_Net_CreateChannel(const char* url);
void Z_Net_DestroyChannel(void* channel);
int32_t Z_Net_Open(void* channel, void** out_stream);
int32_t Z_Net_AsyncOpen(void* channel, void* listener);
int32_t Z_Net_Read(void* stream, char* buf, uint32_t count, uint32_t* bytes_read);
int32_t Z_Net_SetRequestMethod(void* channel, const char* method);
int32_t Z_Net_SetRequestHeader(void* channel, const char* name, const char* value);
int32_t Z_Net_SetRequestBody(void* channel, const uint8_t* body, size_t len);
int32_t Z_Net_IsPending(void* channel, bool* pending);
int32_t Z_Net_GetContentType(void* channel, const char** out_type);
int32_t Z_Net_GetContentCharset(void* channel, const char** out_charset);

/* ============================================================================
 * Engine Input Normalizer (src/engine/input.rs)
 * ============================================================================ */

#define ZAWRA_KEY_NAME_CAPACITY 32

typedef struct ZawraModifierFlags {
    uint32_t bits;
} ZawraModifierFlags;

typedef struct ZawraScrollEvent {
    double x;
    double y;
    double delta_x;
    double delta_y;
    uint32_t source;
    bool precise_deltas;
    bool is_stop;
    uint32_t timestamp_ms;
} ZawraScrollEvent;

typedef struct ZawraNormalizedKey {
    uint32_t keysym;
    uint32_t hardware_keycode;
    uint32_t unicode_scalar;
    uint8_t key_name[ZAWRA_KEY_NAME_CAPACITY];
    uint8_t key_name_len;
    bool is_printable;
} ZawraNormalizedKey;

int32_t Z_Input_NormalizeEvdevKey(
    uint32_t evdev_code,
    ZawraModifierFlags modifiers,
    ZawraNormalizedKey* out);

int32_t Z_Input_TransformPointer(
    double window_x,
    double window_y,
    double offset_x,
    double offset_y,
    double viewport_w,
    double viewport_h,
    double dpi_scale,
    bool clamp,
    double* out_x,
    double* out_y);

int32_t Z_Input_ScaleScroll(
    const ZawraScrollEvent* scroll,
    double offset_x,
    double offset_y,
    double dpi_scale,
    ZawraScrollEvent* out);

/* ============================================================================
 * Engine Controller Policies (src/engine/controller.rs)
 * ============================================================================ */

int32_t Z_Ctrl_SanitizeFilename(
    const char* suggested,
    char* out_buf,
    size_t out_cap);

int32_t Z_Ctrl_EvalNavigation(
    const char* uri,
    const char* mime_type,
    bool is_new_window,
    bool has_user_gesture,
    bool has_download_attr,
    uint8_t* out_decision);

int32_t Z_Ctrl_MatchUserscriptPattern(
    const char* pattern,
    const char* url,
    bool* out_matched);

/* ============================================================================
 * Engine Network & File Protocol Helpers (src/engine/net_helpers.rs)
 * ============================================================================ */

typedef struct ZDirEntry {
    const char* name_ptr;
    size_t name_len;
    uint8_t is_dir;
    uint8_t is_symlink;
} ZDirEntry;

bool Z_NetHelper_FindUserinfo8(
    const uint8_t* ptr,
    size_t len,
    size_t* out_auth_start,
    size_t* out_at);

bool Z_NetHelper_FindUserinfo16(
    const uint16_t* ptr,
    size_t len,
    size_t* out_auth_start,
    size_t* out_at);

bool Z_NetHelper_ContainsUrlUserinfo(
    const uint8_t* ptr,
    size_t len);

bool Z_NetHelper_ParseSingleRange(
    const char* header_ptr,
    size_t header_len,
    int64_t file_size,
    int64_t* out_start,
    int64_t* out_end);

int32_t Z_NetHelper_BuildDirListingHtml(
    const char* path_ptr,
    size_t path_len,
    const ZDirEntry* entries_ptr,
    size_t entries_len,
    uint8_t** out_ptr,
    size_t* out_len);

void Z_NetHelper_FreeBuffer(uint8_t* ptr, size_t len);


/* ============================================================================
 * Engine IndexedDB Binary Codec (src/engine/idb_codec.rs)
 * ============================================================================ */

typedef struct Z_IDBObjectStoreMeta {
    uint64_t os_id;
    const uint8_t* name_ptr;
    size_t name_len;
    const uint8_t* key_path_ptr;
    size_t key_path_len;
    uint8_t auto_increment;
} Z_IDBObjectStoreMeta;

typedef struct Z_IDBIndexMeta {
    uint64_t index_id;
    uint64_t os_id;
    const uint8_t* name_ptr;
    size_t name_len;
    const uint8_t* key_path_ptr;
    size_t key_path_len;
    uint8_t unique;
    uint8_t multi_entry;
} Z_IDBIndexMeta;

typedef struct Z_IDBScanEntry {
    const uint8_t* key_ptr;
    size_t key_len;
    const uint8_t* val_ptr;
    size_t val_len;
} Z_IDBScanEntry;

typedef struct Z_IDBIndexKeyParts {
    uint64_t index_id;
    const uint8_t* index_key_ptr;
    size_t index_key_len;
    const uint8_t* primary_key_ptr;
    size_t primary_key_len;
} Z_IDBIndexKeyParts;

void Z_IDBCodec_FreeBuffer(uint8_t* ptr, size_t len);
uint64_t Z_IDBCodec_HashIdentifier(const uint8_t* client_origin, size_t client_len, const uint8_t* top_origin, size_t top_len, const uint8_t* db_name, size_t db_len);
int32_t Z_IDBCodec_BuildRegistryKey(const uint8_t* top_origin, size_t top_len, const uint8_t* client_origin, size_t client_len, const uint8_t* db_name, size_t db_len, uint8_t** out_ptr, size_t* out_len);
size_t Z_IDBCodec_BuildPrefixKey(uint64_t db_id, uint8_t key_type, uint8_t* out_buf, size_t out_cap);
size_t Z_IDBCodec_BuildOSPrefixKey(uint64_t db_id, uint8_t key_type, uint64_t os_id, uint8_t* out_buf, size_t out_cap);
size_t Z_IDBCodec_BuildIndexPrefixKey(uint64_t db_id, uint8_t key_type, uint64_t os_id, uint64_t index_id, uint8_t* out_buf, size_t out_cap);
int32_t Z_IDBCodec_BuildRecordKey(uint64_t db_id, uint64_t os_id, const uint8_t* key_ptr, size_t key_len, uint8_t** out_ptr, size_t* out_len);
int32_t Z_IDBCodec_BuildIndexRecordKey(uint64_t db_id, uint64_t os_id, uint64_t index_id, const uint8_t* index_key_ptr, size_t index_key_len, const uint8_t* primary_key_ptr, size_t primary_key_len, uint8_t** out_ptr, size_t* out_len);
size_t Z_IDBCodec_WriteU64LE(uint64_t val, uint8_t* out_buf, size_t out_cap);
size_t Z_IDBCodec_WriteU32LE(uint32_t val, uint8_t* out_buf, size_t out_cap);
uint64_t Z_IDBCodec_ReadU64LE(const uint8_t* buf, size_t buf_len, size_t* cursor);
uint32_t Z_IDBCodec_ReadU32LE(const uint8_t* buf, size_t buf_len, size_t* cursor);
size_t Z_IDBCodec_EncodeDatabaseMeta(uint64_t version, uint64_t max_index_id, uint64_t max_os_id, uint8_t* out_buf, size_t out_cap);
int32_t Z_IDBCodec_DecodeDatabaseMeta(const uint8_t* buf, size_t buf_len, uint64_t* out_version, uint64_t* out_max_index_id, uint64_t* out_max_os_id);
int32_t Z_IDBCodec_EncodeObjectStoreMeta(uint64_t os_id, const uint8_t* name_ptr, size_t name_len, const uint8_t* key_path_ptr, size_t key_path_len, uint8_t auto_increment, uint8_t** out_ptr, size_t* out_len);
int32_t Z_IDBCodec_DecodeObjectStoreMeta(const uint8_t* buf, size_t buf_len, Z_IDBObjectStoreMeta* out_meta);
int32_t Z_IDBCodec_EncodeIndexMeta(uint64_t index_id, uint64_t os_id, const uint8_t* name_ptr, size_t name_len, const uint8_t* key_path_ptr, size_t key_path_len, uint8_t unique, uint8_t multi_entry, uint8_t** out_ptr, size_t* out_len);
int32_t Z_IDBCodec_DecodeIndexMeta(const uint8_t* buf, size_t buf_len, Z_IDBIndexMeta* out_meta);
int32_t Z_IDBCodec_EncodeLenPrefixed(const uint8_t* data_ptr, size_t data_len, uint8_t** out_ptr, size_t* out_len);
int32_t Z_IDBCodec_DecodeLenPrefixed(const uint8_t* buf, size_t buf_len, const uint8_t** out_data_ptr, size_t* out_data_len);
int32_t Z_IDBCodec_NextScanEntry(const uint8_t* buf, size_t buf_len, size_t* cursor, uint8_t require_nonzero_val, Z_IDBScanEntry* out_entry);
int32_t Z_IDBCodec_ParseIndexKeySuffix(const uint8_t* key, size_t key_len, size_t prefix_len, uint8_t has_index_id, Z_IDBIndexKeyParts* out_parts);
int32_t Z_IDBCodec_NextGeneratorValue(uint64_t current, uint64_t* out_next);
int32_t Z_IDBCodec_MaybeUpdateGeneratorValue(uint64_t current, double candidate, uint64_t* out_new);

/* ============================================================================
 * Engine HTTP Auth & Sieve Request-Type Helpers (src/engine/http_auth.rs)
 * ============================================================================ */

#define Z_AUTH_SCHEME_NONE   0u
#define Z_AUTH_SCHEME_BASIC  1u
#define Z_AUTH_SCHEME_DIGEST 2u

typedef struct ZHttpAuthChallenge {
    uint8_t* buf_ptr;
    size_t buf_len;
    uint32_t scheme;
    uint8_t has_qop;
    uint8_t is_md5_sess;
    size_t realm_offset;
    size_t realm_len;
    size_t nonce_offset;
    size_t nonce_len;
    size_t opaque_offset;
    size_t opaque_len;
    size_t algorithm_offset;
    size_t algorithm_len;
} ZHttpAuthChallenge;

const char* Z_HttpAuth_InferSieveRequestType(
    const char* sec_fetch_dest_ptr,
    size_t sec_fetch_dest_len,
    const char* accept_ptr,
    size_t accept_len,
    const char* path_ptr,
    size_t path_len);
int32_t Z_HttpAuth_Md5Hex(
    const uint8_t* input_ptr,
    size_t input_len,
    uint8_t* out_buf,
    size_t out_cap);
bool Z_HttpAuth_SelectChallenge(
    const char* header_ptr,
    size_t header_len,
    ZHttpAuthChallenge* out_challenge);
int32_t Z_HttpAuth_BuildBasicHeader(
    const char* user_ptr,
    size_t user_len,
    const char* pass_ptr,
    size_t pass_len,
    uint8_t** out_ptr,
    size_t* out_len);
int32_t Z_HttpAuth_BuildDigestHeader(
    const char* user_ptr,
    size_t user_len,
    const char* pass_ptr,
    size_t pass_len,
    const char* method_ptr,
    size_t method_len,
    const char* uri_ptr,
    size_t uri_len,
    const char* realm_ptr,
    size_t realm_len,
    const char* nonce_ptr,
    size_t nonce_len,
    const char* opaque_ptr,
    size_t opaque_len,
    const char* algorithm_ptr,
    size_t algorithm_len,
    const char* cnonce_ptr,
    size_t cnonce_len,
    bool has_qop,
    uint8_t** out_ptr,
    size_t* out_len);
void Z_HttpAuth_FreeBuffer(uint8_t* ptr, size_t len);

/* ============================================================================
 * Engine Page Registry & WebSocket Protocol Helpers (src/engine/page_registry.rs)
 * ============================================================================ */

void Z_PageReg_FreeBuffer(uint8_t* ptr, size_t len);
uint16_t Z_WS_DefaultPort(bool is_secure);
int32_t Z_WS_NormalizeHostHeader(const uint8_t* host_ptr, size_t host_len, uint16_t port, bool is_secure, uint8_t** out_ptr, size_t* out_len);
int32_t Z_WS_NormalizeRequestPath(const uint8_t* path_ptr, size_t path_len, const uint8_t* query_ptr, size_t query_len, uint8_t** out_ptr, size_t* out_len);
int32_t Z_WS_NormalizeSubprotocols(const uint8_t* raw_ptr, size_t raw_len, uint8_t** out_ptr, size_t* out_len);
bool Z_WS_IsReservedHandshakeHeader(const uint8_t* name_ptr, size_t name_len);
int32_t Z_WS_FormatExtraHeader(const uint8_t* name_ptr, size_t name_len, const uint8_t* val_ptr, size_t val_len, uint8_t** out_ptr, size_t* out_len);
bool Z_WS_HeaderContainsToken(const uint8_t* value_ptr, size_t value_len, const uint8_t* token_ptr, size_t token_len);
bool Z_WS_ValidateCloseCode(uint16_t code);
bool Z_WS_ValidateUtf8(const uint8_t* ptr, size_t len);
ptrdiff_t Z_WS_FindHeaderEnd(const uint8_t* buf_ptr, size_t buf_len);
int32_t Z_WS_ParseStatusLine(const uint8_t* line_ptr, size_t line_len, int32_t* out_status_code, uint8_t** out_ver_ptr, size_t* out_ver_len, uint8_t** out_reason_ptr, size_t* out_reason_len);
bool Z_WS_ValidateUpgradeResponse(int32_t status_code, const uint8_t* upgrade_ptr, size_t upgrade_len, const uint8_t* conn_ptr, size_t conn_len, int32_t accept_result);
int32_t Z_WS_BuildClosePayload(uint16_t code, const uint8_t* reason_ptr, size_t reason_len, uint8_t** out_ptr, size_t* out_len);
uint16_t Z_WS_MapCloseCodeOnEof(uint8_t state, uint16_t sent_close_code, bool is_error);
uint64_t Z_PageReg_AllocDownloadId(void);
uint64_t Z_PageReg_AllocHandleId(void);
int32_t Z_PageReg_RegisterDownload(uint64_t download_id, uint64_t page_key);
bool Z_PageReg_UnregisterDownload(uint64_t download_id);
bool Z_PageReg_ContainsDownload(uint64_t download_id);
size_t Z_PageReg_RemoveDownloadsForPage(uint64_t page_key);
int32_t Z_PageReg_RegisterPermission(uint64_t handle_key, uint64_t page_key);
bool Z_PageReg_TakePermission(uint64_t handle_key);
size_t Z_PageReg_RemovePermissionsForPage(uintptr_t page_key);
int32_t Z_PageReg_RegisterAuth(uint64_t handle_key, uint64_t page_key);
bool Z_PageReg_TakeAuth(uint64_t handle_key);
size_t Z_PageReg_RemoveAuthsForPage(uintptr_t page_key);
double Z_PageReg_NormalizeScaleFactor(double scale);
double Z_PageReg_NormalizeZoomLevel(double zoom);
bool Z_PageReg_ShouldUpdateScale(double new_scale, double current_scale);
uint32_t Z_PageReg_ComputeActivityStateMask(bool visible, bool focused);
uint32_t Z_PageReg_DiffActivityStateMask(bool prev_visible, bool prev_focused, bool new_visible, bool new_focused);
uint8_t Z_PageReg_MapMouseButton(uint32_t button);
uint16_t Z_PageReg_MapMouseButtons(uint32_t button, uint32_t kind);
int32_t Z_PageReg_MapKeyEventType(uint32_t state);
bool Z_PageReg_IsPrintableAsciiKey(uint32_t state, uint32_t keycode);
int32_t Z_PageReg_MapNavPolicyDecision(int32_t decision);
int32_t Z_PageReg_MapPermissionDecision(int32_t decision);
uint32_t Z_PageReg_AdjustFindOptions(uint32_t base_options, bool backwards);
uint16_t Z_PageReg_ClampPort(int32_t port);

#ifdef __cplusplus
} /* extern "C" */
#endif

#endif /* ZAWRA_FFI_H */
