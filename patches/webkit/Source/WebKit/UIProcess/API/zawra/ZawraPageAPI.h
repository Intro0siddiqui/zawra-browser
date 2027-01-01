#pragma once

#ifndef ZAWRA_PAGE_API_H
#define ZAWRA_PAGE_API_H

/*
 * Zawra Browser — Flat C-ABI Contract over WebKit::WebPageProxy / WebProcessPool
 *
 * Self-contained, GObject-free, GLib-free C11/C++17 header defining the stable
 * boundary between the Zig UI shell, Rust engine glue, and WPE WebKit C++ internals.
 *
 * Error code convention (AGENTS.md §5):
 *   Functions returning int32_t use XPCOM/nsresult-compatible status codes:
 *     ZAWRA_OK                = 0
 *     ZAWRA_ERROR_FAILURE     = -2147467259 (0x80004005)
 *     ZAWRA_ERROR_INVALID_ARG = -2147024809 (0x80070057)
 */

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#define ZAWRA_PAGE_API_VERSION 2u

#if !defined(ZAWRA_API)
#  if defined(_WIN32) || defined(__CYGWIN__)
#    define ZAWRA_API __declspec(dllexport)
#  elif defined(__GNUC__) || defined(__clang__)
#    define ZAWRA_API __attribute__((visibility("default")))
#  else
#    define ZAWRA_API
#  endif
#endif

#define ZAWRA_OK ((int32_t)0)
#define ZAWRA_ERROR_FAILURE ((int32_t)(-2147467259))
#define ZAWRA_ERROR_INVALID_ARG ((int32_t)(-2147024809))

#ifdef __cplusplus
extern "C" {
#endif

/* ============================================================================
 * Opaque Handles
 * ============================================================================ */

typedef struct ZawraEngineContext ZawraEngineContext;
typedef struct ZawraPageHandle ZawraPageHandle;

/* ============================================================================
 * Enums & Flags
 * ============================================================================ */

typedef enum ZawraLoadEvent {
    ZAWRA_LOAD_STARTED = 0,
    ZAWRA_LOAD_REDIRECTED = 1,
    ZAWRA_LOAD_COMMITTED = 2,
    ZAWRA_LOAD_FINISHED = 3,
    ZAWRA_LOAD_FAILED = 4
} ZawraLoadEvent;

typedef enum ZawraNavigationPolicyDecision {
    ZAWRA_NAV_POLICY_ALLOW = 0,
    ZAWRA_NAV_POLICY_IGNORE = 1,
    ZAWRA_NAV_POLICY_DOWNLOAD = 2
} ZawraNavigationPolicyDecision;

typedef enum ZawraPermissionKind {
    ZAWRA_PERMISSION_GEOLOCATION = 0,
    ZAWRA_PERMISSION_NOTIFICATIONS = 1,
    ZAWRA_PERMISSION_MICROPHONE = 2,
    ZAWRA_PERMISSION_CAMERA = 3,
    ZAWRA_PERMISSION_CLIPBOARD = 4,
    ZAWRA_PERMISSION_MEDIA_KEY_SYSTEM = 5,
    ZAWRA_PERMISSION_DEVICE_INFO = 6
} ZawraPermissionKind;

typedef enum ZawraPermissionDecision {
    ZAWRA_PERMISSION_PROMPT = 0,
    ZAWRA_PERMISSION_ALLOW = 1,
    ZAWRA_PERMISSION_DENY = 2
} ZawraPermissionDecision;

typedef enum ZawraPointerEventKind {
    ZAWRA_POINTER_MOVE = 0,
    ZAWRA_POINTER_BUTTON_DOWN = 1,
    ZAWRA_POINTER_BUTTON_UP = 2,
    ZAWRA_POINTER_SCROLL = 3
} ZawraPointerEventKind;

typedef enum ZawraKeyEventState {
    ZAWRA_KEY_RELEASED = 0,
    ZAWRA_KEY_PRESSED = 1
} ZawraKeyEventState;

typedef enum ZawraKeyModifiers {
    ZAWRA_MOD_NONE = 0u,
    ZAWRA_MOD_SHIFT = 1u << 0,
    ZAWRA_MOD_ALT = 1u << 1,
    ZAWRA_MOD_CTRL = 1u << 2,
    ZAWRA_MOD_META = 1u << 3
} ZawraKeyModifiers;

typedef enum ZawraFindOptions {
    ZAWRA_FIND_NONE = 0u,
    ZAWRA_FIND_CASE_INSENSITIVE = 1u << 0,
    ZAWRA_FIND_AT_WORD_STARTS = 1u << 1,
    ZAWRA_FIND_TREAT_MEDIAL_CAPITAL_AS_WORD_START = 1u << 2,
    ZAWRA_FIND_BACKWARDS = 1u << 3,
    ZAWRA_FIND_WRAP_AROUND = 1u << 4
} ZawraFindOptions;

typedef enum ZawraDownloadEventKind {
    ZAWRA_DOWNLOAD_STARTED = 0,
    ZAWRA_DOWNLOAD_DESTINATION_DECIDED = 1,
    ZAWRA_DOWNLOAD_PROGRESS = 2,
    ZAWRA_DOWNLOAD_FINISHED = 3,
    ZAWRA_DOWNLOAD_FAILED = 4
} ZawraDownloadEventKind;

typedef enum ZawraJsDialogKind {
    ZAWRA_JS_DIALOG_ALERT = 0,
    ZAWRA_JS_DIALOG_CONFIRM = 1,
    ZAWRA_JS_DIALOG_PROMPT = 2
} ZawraJsDialogKind;

typedef enum ZawraProcessTerminationReason {
    ZAWRA_PROCESS_CRASHED = 0,
    ZAWRA_PROCESS_EXCEEDED_MEMORY_LIMIT = 1,
    ZAWRA_PROCESS_TERMINATED_BY_API = 2
} ZawraProcessTerminationReason;

typedef enum ZawraUserScriptKind {
    ZAWRA_USER_SCRIPT_JS = 0,
    ZAWRA_USER_SCRIPT_CSS = 1
} ZawraUserScriptKind;

typedef enum ZawraUserScriptInjectionTime {
    ZAWRA_USER_SCRIPT_DOCUMENT_START = 0,
    ZAWRA_USER_SCRIPT_DOCUMENT_END = 1
} ZawraUserScriptInjectionTime;

typedef enum ZawraContextMenuAction {
    ZAWRA_CONTEXT_ACTION_BACK = 0,
    ZAWRA_CONTEXT_ACTION_FORWARD = 1,
    ZAWRA_CONTEXT_ACTION_RELOAD = 2,
    ZAWRA_CONTEXT_ACTION_OPEN_LINK_NEW_TAB = 3,
    ZAWRA_CONTEXT_ACTION_COPY_LINK = 4,
    ZAWRA_CONTEXT_ACTION_SAVE_IMAGE = 5,
    ZAWRA_CONTEXT_ACTION_COPY_TEXT = 6,
    ZAWRA_CONTEXT_ACTION_INSPECT = 7
} ZawraContextMenuAction;

/* ============================================================================
 * Structs
 * ============================================================================ */

typedef struct ZawraEngineConfig {
    const char* profile_dir;
    const char* cache_dir;
    const char* default_user_agent;
    uint32_t memory_limit_mb;
    double conservative_memory_threshold;
    double strict_memory_threshold;
    double kill_memory_threshold;
    double memory_poll_interval_sec;
    bool ephemeral;
    bool dark_mode;
    bool enable_developer_extras;
    bool enable_console_to_stdout;
} ZawraEngineConfig;

typedef struct ZawraPageConfig {
    uint32_t width;
    uint32_t height;
    double device_scale_factor;
    double initial_zoom_level;
    const char* user_agent;
    void* native_display_handle;
    void* native_parent_surface;
    bool is_private;
    bool is_headless;
    bool enable_developer_extras;
    bool enable_console_to_stdout;
    bool enable_favicons;
    bool dark_mode;
} ZawraPageConfig;

typedef struct ZawraDownloadEvent {
    uint64_t id;
    ZawraDownloadEventKind kind;
    const char* url;
    const char* filename;
    const char* dest_path;
    uint64_t received_bytes;
    double progress;
    const char* error_message;
} ZawraDownloadEvent;

typedef struct ZawraContextMenuInfo {
    float x;
    float y;
    const char* link_uri;
    const char* image_uri;
    bool has_selection;
    bool can_go_back;
    bool can_go_forward;
} ZawraContextMenuInfo;

typedef struct ZawraTlsInfo {
    const char* host;
    const char* uri;
    uint32_t tls_errors;
    const uint8_t* certificate_der;
    size_t certificate_der_len;
    void* certificate_handle;
} ZawraTlsInfo;

typedef struct ZawraAuthChallenge {
    const char* host;
    const char* realm;
    uint16_t port;
    bool is_proxy;
    void* request_handle;
} ZawraAuthChallenge;

typedef struct ZawraFrameReadyInfo {
    uint32_t width;
    uint32_t height;
    uint32_t stride;
    uint32_t format;
    int32_t dmabuf_fd;
    uint64_t modifier;
    const uint8_t* shm_pixels;
    size_t shm_len;
} ZawraFrameReadyInfo;

typedef struct ZawraDmaBufPlane {
    int32_t fd;
    uint32_t offset;
    uint32_t stride;
    uint32_t _pad;
} ZawraDmaBufPlane;

typedef struct ZawraDmaBufMultiPlaneInfo {
    uint32_t width;
    uint32_t height;
    uint32_t drm_format;
    uint32_t plane_count;
    uint64_t drm_modifier;
    uint32_t color_model;
    uint32_t color_range;
    ZawraDmaBufPlane planes[4];
    float dest_x;
    float dest_y;
    float dest_w;
    float dest_h;
} ZawraDmaBufMultiPlaneInfo;

typedef struct ZawraUserScriptSpec {
    ZawraUserScriptKind kind;
    ZawraUserScriptInjectionTime injection_time;
    const char* source;
    size_t source_len;
    const char* const* allow_patterns;
    size_t allow_pattern_count;
    const char* const* exclude_patterns;
    size_t exclude_pattern_count;
    bool top_frame_only;
} ZawraUserScriptSpec;

/* ============================================================================
 * Callback Types
 * ============================================================================ */

typedef void (*ZawraJsEvalCallback)(
    ZawraPageHandle* page,
    const char* result_json_or_text,
    const char* error_message,
    void* user_data);

typedef void (*ZawraPrintCallback)(
    ZawraPageHandle* page,
    int32_t status,
    const char* output_path,
    const char* error_message,
    void* user_data);

typedef int32_t (*ZawraUriSchemeHandler)(
    ZawraEngineContext* engine,
    const char* uri,
    const uint8_t** out_body,
    size_t* out_body_len,
    const char** out_content_type,
    void* user_data);

typedef struct ZawraPageCallbacks {
    void* user_data;

    /* Load lifecycle & failure details */
    void (*on_load_changed)(
        ZawraPageHandle* page,
        ZawraLoadEvent event,
        const char* failing_uri,
        int32_t error_code,
        const char* error_message,
        void* user_data);

    /* Metadata & chrome updates */
    void (*on_title_changed)(
        ZawraPageHandle* page,
        const char* title,
        void* user_data);

    void (*on_uri_changed)(
        ZawraPageHandle* page,
        const char* uri,
        void* user_data);

    void (*on_favicon_changed)(
        ZawraPageHandle* page,
        const char* page_uri,
        const uint8_t* rgba_pixels,
        uint32_t width,
        uint32_t height,
        void* user_data);

    void (*on_progress_changed)(
        ZawraPageHandle* page,
        double progress,
        void* user_data);

    /* Navigation policy & new window/tab creation */
    ZawraNavigationPolicyDecision (*on_navigation_policy)(
        ZawraPageHandle* page,
        const char* uri,
        const char* mime_type,
        bool is_response,
        bool is_new_window,
        bool is_attachment,
        void* user_data);

    ZawraPageHandle* (*on_create_new_page)(
        ZawraPageHandle* page,
        const char* uri,
        bool is_private,
        void* user_data);

    /* Downloads */
    void (*on_download)(
        ZawraPageHandle* page,
        const ZawraDownloadEvent* event,
        void* user_data);

    /* Permissions & HTTP auth */
    ZawraPermissionDecision (*on_permission_request)(
        ZawraPageHandle* page,
        ZawraPermissionKind kind,
        const char* origin,
        void* request_handle,
        void* user_data);

    bool (*on_auth_challenge)(
        ZawraPageHandle* page,
        const ZawraAuthChallenge* challenge,
        void* user_data);

    /* Context menu */
    bool (*on_context_menu)(
        ZawraPageHandle* page,
        const ZawraContextMenuInfo* info,
        void* user_data);

    /* JavaScript alert/confirm/prompt dialogs */
    bool (*on_js_dialog)(
        ZawraPageHandle* page,
        ZawraJsDialogKind kind,
        const char* message,
        const char* default_text,
        char* out_result,
        size_t out_result_cap,
        void* user_data);

    /* Web process crash / termination */
    void (*on_process_terminated)(
        ZawraPageHandle* page,
        ZawraProcessTerminationReason reason,
        int32_t exit_code,
        void* user_data);

    /* TLS status & certificate errors */
    bool (*on_tls_info)(
        ZawraPageHandle* page,
        const ZawraTlsInfo* info,
        bool is_error,
        void* user_data);

    /* Compositor frame readiness */
    void (*on_frame_ready)(
        ZawraPageHandle* page,
        const ZawraFrameReadyInfo* frame,
        void* user_data);

    /* Fullscreen, hover link, and find-in-page updates */
    void (*on_fullscreen_changed)(
        ZawraPageHandle* page,
        bool entering,
        void* user_data);

    void (*on_hover_uri_changed)(
        ZawraPageHandle* page,
        const char* uri_or_null,
        void* user_data);

    void (*on_find_result)(
        ZawraPageHandle* page,
        uint32_t match_count,
        bool failed,
        void* user_data);

    /* File chooser dialog (<input type="file">) */
    bool (*on_run_file_chooser)(
        ZawraPageHandle* page,
        void* request,
        void* user_data);

    /* Multi-plane DMA-BUF frame readiness (e.g. NV12 / P010 hardware video) */
    void (*on_multiplane_frame_ready)(
        ZawraPageHandle* page,
        const ZawraDmaBufMultiPlaneInfo* frame,
        void* user_data);

    /* Live JS console messages (level: 0=log, 1=info, 2=warn, 3=err, 4=debug) */
    void (*on_console_message)(
        ZawraPageHandle* page,
        uint8_t level,
        const char* source,
        uint32_t line,
        const char* message,
        void* user_data);

    /* Raw Inspector JSON-RPC responses and events (Target.* and Target.dispatchMessageFromTarget) */
    void (*on_inspector_message)(
        ZawraPageHandle* page,
        const char* json,
        size_t len,
        void* user_data);
} ZawraPageCallbacks;

/* ============================================================================
 * ABI Verification & Diagnostics
 * ============================================================================ */

ZAWRA_API int32_t zawra_page_abi_verify(uint32_t abi_version, size_t callbacks_size);
ZAWRA_API const char* zawra_page_last_error(void);

/* ============================================================================
 * Engine Context Lifecycle
 * ============================================================================ */

ZAWRA_API ZawraEngineContext* zawra_engine_create(const ZawraEngineConfig* config);
ZAWRA_API void zawra_engine_destroy(ZawraEngineContext* engine);
ZAWRA_API int32_t zawra_engine_pump_events(ZawraEngineContext* engine, bool may_block);
ZAWRA_API int32_t zawra_engine_pump_events_timeout(ZawraEngineContext* engine, int32_t timeout_ms);
ZAWRA_API int32_t zawra_engine_watch_fd(ZawraEngineContext* engine, int32_t fd);
ZAWRA_API int32_t zawra_engine_unwatch_fd(ZawraEngineContext* engine, int32_t fd);
ZAWRA_API int32_t zawra_engine_wake(ZawraEngineContext* engine);
ZAWRA_API int32_t zawra_engine_set_dark_mode(ZawraEngineContext* engine, bool enabled);
ZAWRA_API int32_t zawra_engine_send_memory_pressure(ZawraEngineContext* engine, int32_t is_critical);
ZAWRA_API int32_t zawra_engine_register_uri_scheme(
    ZawraEngineContext* engine,
    const char* scheme,
    bool is_secure,
    bool is_cors_enabled,
    ZawraUriSchemeHandler handler,
    void* user_data);
ZAWRA_API int32_t zawra_engine_allow_tls_certificate_for_host(
    ZawraEngineContext* engine,
    const char* host,
    void* certificate_handle);

/* ============================================================================
 * Page Lifecycle & Viewport
 * ============================================================================ */

ZAWRA_API ZawraPageHandle* zawra_page_create(
    ZawraEngineContext* engine,
    const ZawraPageConfig* config,
    const ZawraPageCallbacks* callbacks);
ZAWRA_API void zawra_page_destroy(ZawraPageHandle* page);
ZAWRA_API int32_t zawra_page_set_callbacks(
    ZawraPageHandle* page,
    const ZawraPageCallbacks* callbacks);
ZAWRA_API int32_t zawra_page_resize(ZawraPageHandle* page, uint32_t width, uint32_t height);
ZAWRA_API int32_t zawra_page_set_visible(ZawraPageHandle* page, bool visible);
ZAWRA_API int32_t zawra_page_set_focus(ZawraPageHandle* page, bool focused);
ZAWRA_API int32_t zawra_page_set_subsurface_position(ZawraPageHandle* page, int32_t x, int32_t y);
ZAWRA_API int32_t zawra_page_set_zoom(ZawraPageHandle* page, double zoom_level);
ZAWRA_API double zawra_page_get_zoom(const ZawraPageHandle* page);

/* ============================================================================
 * Navigation & Metadata
 * ============================================================================ */

ZAWRA_API int32_t zawra_page_load_uri(ZawraPageHandle* page, const char* uri);
ZAWRA_API int32_t zawra_page_load_html(
    ZawraPageHandle* page,
    const char* html,
    const char* base_uri);
ZAWRA_API int32_t zawra_page_reload(ZawraPageHandle* page);
ZAWRA_API int32_t zawra_page_reload_bypass_cache(ZawraPageHandle* page);
ZAWRA_API int32_t zawra_page_stop(ZawraPageHandle* page);
ZAWRA_API int32_t zawra_page_go_back(ZawraPageHandle* page);
ZAWRA_API int32_t zawra_page_go_forward(ZawraPageHandle* page);
ZAWRA_API bool zawra_page_can_go_back(const ZawraPageHandle* page);
ZAWRA_API bool zawra_page_can_go_forward(const ZawraPageHandle* page);
ZAWRA_API const char* zawra_page_get_uri(const ZawraPageHandle* page);
ZAWRA_API const char* zawra_page_get_title(const ZawraPageHandle* page);
ZAWRA_API double zawra_page_get_estimated_progress(const ZawraPageHandle* page);

/* ============================================================================
 * Find in Page
 * ============================================================================ */

ZAWRA_API int32_t zawra_page_find_in_page(
    ZawraPageHandle* page,
    const char* query,
    uint32_t options,
    uint32_t max_match_count);
ZAWRA_API int32_t zawra_page_find_next(ZawraPageHandle* page);
ZAWRA_API int32_t zawra_page_find_prev(ZawraPageHandle* page);
ZAWRA_API int32_t zawra_page_find_finish(ZawraPageHandle* page);
ZAWRA_API int32_t zawra_page_find_count_matches(
    ZawraPageHandle* page,
    const char* query,
    uint32_t options,
    uint32_t max_match_count);

/* ============================================================================
 * JavaScript, Printing, Editing & DevTools
 * ============================================================================ */

ZAWRA_API int32_t zawra_page_run_javascript(
    ZawraPageHandle* page,
    const char* script,
    int64_t script_len,
    ZawraJsEvalCallback callback,
    void* user_data);
ZAWRA_API int32_t zawra_page_print_to_pdf(
    ZawraPageHandle* page,
    const char* output_path,
    ZawraPrintCallback callback,
    void* user_data);
ZAWRA_API int32_t zawra_page_execute_editing_command(
    ZawraPageHandle* page,
    const char* command);
ZAWRA_API int32_t zawra_page_open_inspector(ZawraPageHandle* page);
ZAWRA_API int32_t zawra_page_inspector_connect(ZawraPageHandle* page);
ZAWRA_API int32_t zawra_page_inspector_disconnect(ZawraPageHandle* page);
ZAWRA_API int32_t zawra_page_inspector_send_message(
    ZawraPageHandle* page,
    const char* json,
    size_t len);

/* ============================================================================
 * Input Forwarding
 * ============================================================================ */

ZAWRA_API int32_t zawra_page_send_key_event(
    ZawraPageHandle* page,
    uint32_t keycode,
    ZawraKeyEventState state,
    uint32_t modifiers,
    uint32_t time_ms);
ZAWRA_API int32_t zawra_page_send_pointer_event(
    ZawraPageHandle* page,
    ZawraPointerEventKind kind,
    double x,
    double y,
    uint32_t button,
    uint32_t modifiers,
    uint32_t time_ms);
ZAWRA_API int32_t zawra_page_send_scroll_event(
    ZawraPageHandle* page,
    double x,
    double y,
    double delta_x,
    double delta_y,
    uint32_t source,
    uint32_t time_ms,
    bool is_stop);

/* ============================================================================
 * Audio Control
 * ============================================================================ */

ZAWRA_API int32_t zawra_page_set_muted(ZawraPageHandle* page, bool muted);
ZAWRA_API bool zawra_page_get_muted(const ZawraPageHandle* page);
ZAWRA_API bool zawra_page_is_playing_audio(const ZawraPageHandle* page);

/* ============================================================================
 * Userscripts & Userstyles
 * ============================================================================ */

ZAWRA_API int32_t zawra_page_add_userscript(
    ZawraPageHandle* page,
    const ZawraUserScriptSpec* spec);
ZAWRA_API int32_t zawra_page_clear_userscripts(ZawraPageHandle* page);

/* ============================================================================
 * Downloads, Permissions & Authentication Helpers
 * ============================================================================ */

ZAWRA_API int32_t zawra_page_download_uri(ZawraPageHandle* page, const char* uri);
ZAWRA_API int32_t zawra_download_cancel(uint64_t download_id);
ZAWRA_API int32_t zawra_permission_resolve(void* request_handle, bool allow);
ZAWRA_API int32_t zawra_auth_authenticate(
    void* request_handle,
    const char* username,
    const char* password);
ZAWRA_API int32_t zawra_auth_cancel(void* request_handle);

/* File Chooser (<input type="file">) Helpers */
ZAWRA_API void* zawra_file_chooser_ref(void* request);
ZAWRA_API void zawra_file_chooser_unref(void* request);
ZAWRA_API int32_t zawra_file_chooser_get_multiple(void* request);
ZAWRA_API void zawra_file_chooser_select_files(void* request, const char* const* files);
ZAWRA_API void zawra_file_chooser_cancel(void* request);

#ifdef __cplusplus
} /* extern "C" */
#endif

#endif /* ZAWRA_PAGE_API_H */
