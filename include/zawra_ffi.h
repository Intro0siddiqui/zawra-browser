#pragma once

#ifndef ZAWRA_FFI_H
#define ZAWRA_FFI_H

/*
 * Zawra Browser — C/C++ FFI Bridge Header (initial bootstrap header)
 *
 * Mirrors the existing Rust C-ABI entrypoints in src/wpe_glue/ and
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

#ifdef __cplusplus
} /* extern "C" */
#endif

#endif /* ZAWRA_FFI_H */
