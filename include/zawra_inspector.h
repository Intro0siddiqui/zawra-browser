#pragma once

#ifndef ZAWRA_INSPECTOR_H
#define ZAWRA_INSPECTOR_H

/*
 * Zawra Browser — Explicit FFI Error Boundary & Inspector Router C Header
 *
 * Single authoritative C header matching:
 *   - src/ffi_error.rs
 *   - src/inspector/mod.rs
 */

#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

/* ============================================================================
 * ABI & Framing Constants
 * ============================================================================ */

#define ZAWRA_INSPECTOR_ABI_VERSION     ((uint32_t)1u)
#define ZAWRA_INSPECTOR_MAX_FRAME_BYTES ((size_t)(4u * 1024u * 1024u))

/* ============================================================================
 * FFI Status Codes (matches ZawraFfiStatus in src/ffi_error.rs)
 * ============================================================================ */

typedef enum ZawraFfiStatus {
    ZAWRA_FFI_OK             = 0,
    ZAWRA_FFI_INVALID_ARG    = 1,
    ZAWRA_FFI_NULL_HANDLE    = 2,
    ZAWRA_FFI_FRAME_TOO_LARGE = 3,
    ZAWRA_FFI_INVALID_UTF8   = 4,
    ZAWRA_FFI_INVALID_JSON   = 5,
    ZAWRA_FFI_UNKNOWN_TARGET = 6,
    ZAWRA_FFI_NOT_READY      = 7,
    ZAWRA_FFI_ABI_MISMATCH   = 8,
    ZAWRA_FFI_INTERNAL_PANIC = 9,
} ZawraFfiStatus;

/* ============================================================================
 * Opaque Handle & Callback Table (matches src/inspector/mod.rs)
 * ============================================================================ */

typedef struct ZawraInspectorRouter ZawraInspectorRouter;

typedef void (*ZawraInspectorSendPipeFn)(
    const uint8_t* ptr,
    size_t len,
    void* user_data
);

typedef void (*ZawraInspectorSendWebKitFn)(
    uint32_t tab_id,
    const uint8_t* ptr,
    size_t len,
    void* user_data
);

typedef void (*ZawraInspectorShellCommandFn)(
    const uint8_t* cmd_json,
    size_t len,
    void* user_data
);

typedef struct ZawraInspectorCallbacks {
    uint32_t abi_version;
    size_t struct_size;
    void* user_data;
    ZawraInspectorSendPipeFn on_send_pipe;
    ZawraInspectorSendWebKitFn on_send_webkit_inspector;
    ZawraInspectorShellCommandFn on_shell_command;
} ZawraInspectorCallbacks;

/* ============================================================================
 * Error Boundary & ABI Verification (src/ffi_error.rs)
 * ============================================================================ */

/*
 * Copies the calling thread's last error formatted as:
 *   [status] layer::func (file:line): message
 * Writes a NUL-terminated UTF-8 string into out_buf (up to cap bytes).
 * Returns bytes written excluding the trailing NUL (0 if out_buf is NULL or cap == 0).
 */
size_t zawra_ffi_last_error_copy(uint8_t* out_buf, size_t cap);

/*
 * Verifies caller abi_version == ZAWRA_INSPECTOR_ABI_VERSION and
 * callbacks_size == sizeof(ZawraInspectorCallbacks).
 * Returns ZAWRA_FFI_OK (0) or ZAWRA_FFI_ABI_MISMATCH (8).
 */
int32_t zawra_ffi_abi_verify(uint32_t abi_version, size_t callbacks_size);

/* ============================================================================
 * Inspector Router Lifecycle & Routing (src/inspector/mod.rs)
 * ============================================================================ */

/*
 * Creates a new InspectorRouter. Returns NULL on error (check
 * zawra_ffi_last_error_copy for details).
 */
ZawraInspectorRouter* zawra_inspector_router_new(const ZawraInspectorCallbacks* callbacks);

/* Frees a router created by zawra_inspector_router_new. NULL is a no-op. */
void zawra_inspector_router_free(ZawraInspectorRouter* router);

/* Feeds a chunk of NUL-delimited JSON-RPC bytes from the control pipe. */
int32_t zawra_inspector_router_feed_pipe(
    ZawraInspectorRouter* router,
    const uint8_t* data,
    size_t len
);

/* Delivers an outgoing JSON-RPC event/response from WebKit's Inspector. */
int32_t zawra_inspector_router_webkit_event(
    ZawraInspectorRouter* router,
    uint32_t tab_id,
    const uint8_t* data,
    size_t len
);

/* Registers or updates a page target mapping tab_id <-> "page-<id>". */
int32_t zawra_inspector_router_register_target(
    ZawraInspectorRouter* router,
    uint32_t tab_id,
    uint32_t context_id,
    const uint8_t* url_ptr,
    size_t url_len
);

/* Unregisters a page target by tab_id. */
int32_t zawra_inspector_router_unregister_target(
    ZawraInspectorRouter* router,
    uint32_t tab_id
);

#ifdef __cplusplus
} /* extern "C" */
#endif

#endif /* ZAWRA_INSPECTOR_H */
