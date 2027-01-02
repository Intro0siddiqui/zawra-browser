//! Zawra Browser — GObject-free Zig Page API Bridge
//!
//! Zero-overhead `extern struct` / `enum(c_int)` mirrors, all 49 `extern "c"`
//! declarations, and fail-loudly Zig wrappers over the flat C-ABI contract in
//! `patches/webkit/Source/WebKit/UIProcess/API/zawra/ZawraPageAPI.h`.

const std = @import("std");
const builtin = @import("builtin");

fn logErr(comptime fmt: []const u8, args: anytype) void {
    if (!builtin.is_test) {
        std.log.err(fmt, args);
    }
}

// ============================================================================
// Version & Status Codes (AGENTS.md §5)
// ============================================================================

pub const ZAWRA_PAGE_API_VERSION: u32 = 2;

pub const ZAWRA_OK: i32 = 0;
pub const ZAWRA_ERROR_FAILURE: i32 = -2_147_467_259; // 0x80004005
pub const ZAWRA_ERROR_INVALID_ARG: i32 = -2_147_024_809; // 0x80070057

/// XPCOM/nsresult-compatible status codes returned by `ZawraPageAPI.h`.
pub const Status = enum(i32) {
    ok = ZAWRA_OK,
    failure = ZAWRA_ERROR_FAILURE,
    invalid_arg = ZAWRA_ERROR_INVALID_ARG,
    _,

    pub fn fromCode(rc: i32) Status {
        return @fromBackingInt(@intCast(rc));
    }

    pub fn isOk(self: Status) bool {
        return self == .ok;
    }

    pub fn toError(self: Status) PageError!void {
        return statusToError(@backingInt(self));
    }
};

/// Errors returned by the Zig Page API bridge wrappers.
pub const PageError = error{
    InvalidArg,
    Failure,
    NullHandle,
};

/// Maps a raw C-ABI `int32_t` status code to a Zig error union.
pub fn statusToError(rc: i32) PageError!void {
    return switch (rc) {
        ZAWRA_OK => {},
        ZAWRA_ERROR_INVALID_ARG => PageError.InvalidArg,
        else => PageError.Failure,
    };
}

// ============================================================================
// Opaque Handles
// ============================================================================

pub const ZawraEngineContext = opaque {};
pub const ZawraPageHandle = opaque {};

// ============================================================================
// Enums & Flags
// ============================================================================

pub const LoadEvent = enum(c_int) {
    started = 0,
    redirected = 1,
    committed = 2,
    finished = 3,
    failed = 4,
};

pub const NavigationPolicyDecision = enum(c_int) {
    allow = 0,
    ignore = 1,
    download = 2,
};

pub const PermissionKind = enum(c_int) {
    geolocation = 0,
    notifications = 1,
    microphone = 2,
    camera = 3,
    clipboard = 4,
    media_key_system = 5,
    device_info = 6,
};

pub const PermissionDecision = enum(c_int) {
    prompt = 0,
    allow = 1,
    deny = 2,
};

pub const PointerEventKind = enum(c_int) {
    move = 0,
    button_down = 1,
    button_up = 2,
    scroll = 3,
};

pub const KeyEventState = enum(c_int) {
    released = 0,
    pressed = 1,
};

pub const KeyModifiers = enum(u32) {
    none = 0,
    shift = 1 << 0,
    alt = 1 << 1,
    ctrl = 1 << 2,
    meta = 1 << 3,
    _,
};

pub const FindOptions = enum(u32) {
    none = 0,
    case_insensitive = 1 << 0,
    at_word_starts = 1 << 1,
    treat_medial_capital_as_word_start = 1 << 2,
    backwards = 1 << 3,
    wrap_around = 1 << 4,
    _,
};

pub const DownloadEventKind = enum(c_int) {
    started = 0,
    destination_decided = 1,
    progress = 2,
    finished = 3,
    failed = 4,
};

pub const JsDialogKind = enum(c_int) {
    alert = 0,
    confirm = 1,
    prompt = 2,
};

pub const ProcessTerminationReason = enum(c_int) {
    crashed = 0,
    exceeded_memory_limit = 1,
    terminated_by_api = 2,
};

pub const TerminationReason = ProcessTerminationReason;

pub const UserScriptKind = enum(c_int) {
    js = 0,
    css = 1,
};

pub const UserScriptInjectionTime = enum(c_int) {
    document_start = 0,
    document_end = 1,
};

pub const ContextMenuAction = enum(c_int) {
    back = 0,
    forward = 1,
    reload = 2,
    open_link_new_tab = 3,
    copy_link = 4,
    save_image = 5,
    copy_text = 6,
    inspect = 7,
};

// Bitmask convenience constants matching C header names.
pub const ZAWRA_MOD_NONE: u32 = @backingInt(KeyModifiers.none);
pub const ZAWRA_MOD_SHIFT: u32 = @backingInt(KeyModifiers.shift);
pub const ZAWRA_MOD_ALT: u32 = @backingInt(KeyModifiers.alt);
pub const ZAWRA_MOD_CTRL: u32 = @backingInt(KeyModifiers.ctrl);
pub const ZAWRA_MOD_META: u32 = @backingInt(KeyModifiers.meta);

pub const ZAWRA_FIND_NONE: u32 = @backingInt(FindOptions.none);
pub const ZAWRA_FIND_CASE_INSENSITIVE: u32 = @backingInt(FindOptions.case_insensitive);
pub const ZAWRA_FIND_AT_WORD_STARTS: u32 = @backingInt(FindOptions.at_word_starts);
pub const ZAWRA_FIND_TREAT_MEDIAL_CAPITAL_AS_WORD_START: u32 = @backingInt(FindOptions.treat_medial_capital_as_word_start);
pub const ZAWRA_FIND_BACKWARDS: u32 = @backingInt(FindOptions.backwards);
pub const ZAWRA_FIND_WRAP_AROUND: u32 = @backingInt(FindOptions.wrap_around);

// ============================================================================
// Structs (100% C-ABI Parity with ZawraPageAPI.h)
// ============================================================================

pub const EngineConfig = extern struct {
    profile_dir: ?[*:0]const u8 = null,
    cache_dir: ?[*:0]const u8 = null,
    default_user_agent: ?[*:0]const u8 = null,
    memory_limit_mb: u32 = 0,
    conservative_memory_threshold: f64 = 0.0,
    strict_memory_threshold: f64 = 0.0,
    kill_memory_threshold: f64 = 0.0,
    memory_poll_interval_sec: f64 = 0.0,
    ephemeral: bool = false,
    dark_mode: bool = false,
    enable_developer_extras: bool = false,
    enable_console_to_stdout: bool = false,
};

pub const PageConfig = extern struct {
    width: u32 = 0,
    height: u32 = 0,
    device_scale_factor: f64 = 0.0,
    initial_zoom_level: f64 = 0.0,
    user_agent: ?[*:0]const u8 = null,
    native_display_handle: ?*anyopaque = null,
    native_parent_surface: ?*anyopaque = null,
    is_private: bool = false,
    is_headless: bool = false,
    enable_developer_extras: bool = false,
    enable_console_to_stdout: bool = false,
    enable_favicons: bool = false,
    dark_mode: bool = false,
};

pub const DownloadEvent = extern struct {
    id: u64 = 0,
    kind: DownloadEventKind = .started,
    url: ?[*:0]const u8 = null,
    filename: ?[*:0]const u8 = null,
    dest_path: ?[*:0]const u8 = null,
    received_bytes: u64 = 0,
    progress: f64 = 0.0,
    error_message: ?[*:0]const u8 = null,
};

pub const ContextMenuInfo = extern struct {
    x: f32 = 0.0,
    y: f32 = 0.0,
    link_uri: ?[*:0]const u8 = null,
    image_uri: ?[*:0]const u8 = null,
    has_selection: bool = false,
    can_go_back: bool = false,
    can_go_forward: bool = false,
};

pub const TlsInfo = extern struct {
    host: ?[*:0]const u8 = null,
    uri: ?[*:0]const u8 = null,
    tls_errors: u32 = 0,
    certificate_der: ?[*]const u8 = null,
    certificate_der_len: usize = 0,
    certificate_handle: ?*anyopaque = null,
};

pub const AuthChallenge = extern struct {
    host: ?[*:0]const u8 = null,
    realm: ?[*:0]const u8 = null,
    port: u16 = 0,
    is_proxy: bool = false,
    request_handle: ?*anyopaque = null,
};

pub const FrameReadyInfo = extern struct {
    width: u32 = 0,
    height: u32 = 0,
    stride: u32 = 0,
    format: u32 = 0,
    dmabuf_fd: i32 = -1,
    modifier: u64 = 0,
    shm_pixels: ?[*]const u8 = null,
    shm_len: usize = 0,
};

pub const DmaBufPlane = extern struct {
    fd: i32 = -1,
    offset: u32 = 0,
    stride: u32 = 0,
    _pad: u32 = 0,
};

pub const DmaBufMultiPlaneInfo = extern struct {
    width: u32 = 0,
    height: u32 = 0,
    drm_format: u32 = 0,
    plane_count: u32 = 0,
    drm_modifier: u64 = 0,
    color_model: u32 = 0,
    color_range: u32 = 0,
    planes: [4]DmaBufPlane = .{ .{}, .{}, .{}, .{} },
    dest_x: f32 = 0,
    dest_y: f32 = 0,
    dest_w: f32 = 0,
    dest_h: f32 = 0,
};

pub const UserScriptSpec = extern struct {
    kind: UserScriptKind = .js,
    injection_time: UserScriptInjectionTime = .document_start,
    source: ?[*]const u8 = null,
    source_len: usize = 0,
    allow_patterns: ?[*]const ?[*:0]const u8 = null,
    allow_pattern_count: usize = 0,
    exclude_patterns: ?[*]const ?[*:0]const u8 = null,
    exclude_pattern_count: usize = 0,
    top_frame_only: bool = false,
};

// ============================================================================
// Callback Types & VTable
// ============================================================================

pub const JsEvalCallback = ?*const fn (
    page: ?*ZawraPageHandle,
    result_json_or_text: ?[*:0]const u8,
    error_message: ?[*:0]const u8,
    user_data: ?*anyopaque,
) callconv(.c) void;

pub const PrintCallback = ?*const fn (
    page: ?*ZawraPageHandle,
    status: i32,
    output_path: ?[*:0]const u8,
    error_message: ?[*:0]const u8,
    user_data: ?*anyopaque,
) callconv(.c) void;

pub const UriSchemeHandler = ?*const fn (
    engine: ?*ZawraEngineContext,
    uri: ?[*:0]const u8,
    out_body: ?*?*const u8,
    out_body_len: ?*usize,
    out_content_type: ?*?[*:0]const u8,
    user_data: ?*anyopaque,
) callconv(.c) i32;

pub const PageCallbacks = extern struct {
    user_data: ?*anyopaque = null,

    on_load_changed: ?*const fn (
        page: ?*ZawraPageHandle,
        event: LoadEvent,
        failing_uri: ?[*:0]const u8,
        error_code: i32,
        error_message: ?[*:0]const u8,
        user_data: ?*anyopaque,
    ) callconv(.c) void = null,

    on_title_changed: ?*const fn (
        page: ?*ZawraPageHandle,
        title: ?[*:0]const u8,
        user_data: ?*anyopaque,
    ) callconv(.c) void = null,

    on_uri_changed: ?*const fn (
        page: ?*ZawraPageHandle,
        uri: ?[*:0]const u8,
        user_data: ?*anyopaque,
    ) callconv(.c) void = null,

    on_favicon_changed: ?*const fn (
        page: ?*ZawraPageHandle,
        page_uri: ?[*:0]const u8,
        rgba_pixels: ?[*]const u8,
        width: u32,
        height: u32,
        user_data: ?*anyopaque,
    ) callconv(.c) void = null,

    on_progress_changed: ?*const fn (
        page: ?*ZawraPageHandle,
        progress: f64,
        user_data: ?*anyopaque,
    ) callconv(.c) void = null,

    on_navigation_policy: ?*const fn (
        page: ?*ZawraPageHandle,
        uri: ?[*:0]const u8,
        mime_type: ?[*:0]const u8,
        is_response: bool,
        is_new_window: bool,
        is_attachment: bool,
        user_data: ?*anyopaque,
    ) callconv(.c) NavigationPolicyDecision = null,

    on_create_new_page: ?*const fn (
        page: ?*ZawraPageHandle,
        uri: ?[*:0]const u8,
        is_private: bool,
        user_data: ?*anyopaque,
    ) callconv(.c) ?*ZawraPageHandle = null,

    on_download: ?*const fn (
        page: ?*ZawraPageHandle,
        event: ?*const DownloadEvent,
        user_data: ?*anyopaque,
    ) callconv(.c) void = null,

    on_permission_request: ?*const fn (
        page: ?*ZawraPageHandle,
        kind: PermissionKind,
        origin: ?[*:0]const u8,
        request_handle: ?*anyopaque,
        user_data: ?*anyopaque,
    ) callconv(.c) PermissionDecision = null,

    on_auth_challenge: ?*const fn (
        page: ?*ZawraPageHandle,
        challenge: ?*const AuthChallenge,
        user_data: ?*anyopaque,
    ) callconv(.c) bool = null,

    on_context_menu: ?*const fn (
        page: ?*ZawraPageHandle,
        info: ?*const ContextMenuInfo,
        user_data: ?*anyopaque,
    ) callconv(.c) bool = null,

    on_js_dialog: ?*const fn (
        page: ?*ZawraPageHandle,
        kind: JsDialogKind,
        message: ?[*:0]const u8,
        default_text: ?[*:0]const u8,
        out_result: ?[*]u8,
        out_result_cap: usize,
        user_data: ?*anyopaque,
    ) callconv(.c) bool = null,

    on_process_terminated: ?*const fn (
        page: ?*ZawraPageHandle,
        reason: ProcessTerminationReason,
        exit_code: i32,
        user_data: ?*anyopaque,
    ) callconv(.c) void = null,

    on_tls_info: ?*const fn (
        page: ?*ZawraPageHandle,
        info: ?*const TlsInfo,
        is_error: bool,
        user_data: ?*anyopaque,
    ) callconv(.c) bool = null,

    on_frame_ready: ?*const fn (
        page: ?*ZawraPageHandle,
        frame: ?*const FrameReadyInfo,
        user_data: ?*anyopaque,
    ) callconv(.c) void = null,

    on_fullscreen_changed: ?*const fn (
        page: ?*ZawraPageHandle,
        entering: bool,
        user_data: ?*anyopaque,
    ) callconv(.c) void = null,

    on_hover_uri_changed: ?*const fn (
        page: ?*ZawraPageHandle,
        uri_or_null: ?[*:0]const u8,
        user_data: ?*anyopaque,
    ) callconv(.c) void = null,

    on_find_result: ?*const fn (
        page: ?*ZawraPageHandle,
        match_count: u32,
        failed: bool,
        user_data: ?*anyopaque,
    ) callconv(.c) void = null,
    on_run_file_chooser: ?*const fn (
        page: ?*ZawraPageHandle,
        request: ?*anyopaque,
        user_data: ?*anyopaque,
    ) callconv(.c) bool = null,

    on_multiplane_frame_ready: ?*const fn (
        page: ?*ZawraPageHandle,
        frame: ?*const DmaBufMultiPlaneInfo,
        user_data: ?*anyopaque,
    ) callconv(.c) void = null,

    on_console_message: ?*const fn (
        page: ?*ZawraPageHandle,
        level: u8,
        source: ?[*:0]const u8,
        line: u32,
        message: ?[*:0]const u8,
        user_data: ?*anyopaque,
    ) callconv(.c) void = null,

    on_inspector_message: ?*const fn (
        page: ?*ZawraPageHandle,
        json: ?[*]const u8,
        len: usize,
        user_data: ?*anyopaque,
    ) callconv(.c) void = null,
};

// ============================================================================
// C-ABI Extern Declarations (49 / 49 from ZawraPageAPI.h)
// ============================================================================

// Engine Context Lifecycle (6)
pub extern "c" fn zawra_engine_create(config: ?*const EngineConfig) ?*ZawraEngineContext;
pub extern "c" fn zawra_engine_destroy(engine: ?*ZawraEngineContext) void;
pub extern "c" fn zawra_engine_pump_events(engine: ?*ZawraEngineContext, may_block: bool) i32;
pub extern "c" fn zawra_engine_pump_events_timeout(engine: ?*ZawraEngineContext, timeout_ms: i32) i32;
pub extern "c" fn zawra_engine_watch_fd(engine: ?*ZawraEngineContext, fd: i32) i32;
pub extern "c" fn zawra_engine_unwatch_fd(engine: ?*ZawraEngineContext, fd: i32) i32;
pub extern "c" fn zawra_engine_wake(engine: ?*ZawraEngineContext) i32;
pub extern "c" fn zawra_engine_set_dark_mode(engine: ?*ZawraEngineContext, enabled: bool) i32;
pub extern "c" fn zawra_engine_send_memory_pressure(engine: ?*ZawraEngineContext, is_critical: i32) i32;
pub extern "c" fn zawra_engine_register_uri_scheme(
    engine: ?*ZawraEngineContext,
    scheme: ?[*:0]const u8,
    is_secure: bool,
    is_cors_enabled: bool,
    handler: UriSchemeHandler,
    user_data: ?*anyopaque,
) i32;
pub extern "c" fn zawra_engine_allow_tls_certificate_for_host(
    engine: ?*ZawraEngineContext,
    host: ?[*:0]const u8,
    certificate_handle: ?*anyopaque,
) i32;

// Page Lifecycle & Viewport (9)
pub extern "c" fn zawra_page_create(
    engine: ?*ZawraEngineContext,
    config: ?*const PageConfig,
    callbacks: ?*const PageCallbacks,
) ?*ZawraPageHandle;
pub extern "c" fn zawra_page_destroy(page: ?*ZawraPageHandle) void;
pub extern "c" fn zawra_page_set_callbacks(
    page: ?*ZawraPageHandle,
    callbacks: ?*const PageCallbacks,
) i32;
pub extern "c" fn zawra_file_chooser_ref(request: ?*anyopaque) ?*anyopaque;
pub extern "c" fn zawra_file_chooser_unref(request: ?*anyopaque) void;
pub extern "c" fn zawra_file_chooser_get_multiple(request: ?*anyopaque) c_int;
pub extern "c" fn zawra_file_chooser_select_files(request: ?*anyopaque, files: [*c]const [*c]const u8) void;
pub extern "c" fn zawra_file_chooser_cancel(request: ?*anyopaque) void;
pub extern "c" fn zawra_page_resize(page: ?*ZawraPageHandle, width: u32, height: u32) i32;
pub extern "c" fn zawra_page_set_visible(page: ?*ZawraPageHandle, visible: bool) i32;
pub extern "c" fn zawra_page_set_focus(page: ?*ZawraPageHandle, focused: bool) i32;
pub extern "c" fn zawra_page_set_subsurface_position(page: ?*ZawraPageHandle, x: i32, y: i32) i32;
pub extern "c" fn zawra_page_set_zoom(page: ?*ZawraPageHandle, zoom_level: f64) i32;
pub extern "c" fn zawra_page_get_zoom(page: ?*const ZawraPageHandle) f64;

// Navigation & Metadata (12)
pub extern "c" fn zawra_page_load_uri(page: ?*ZawraPageHandle, uri: ?[*:0]const u8) i32;
pub extern "c" fn zawra_page_load_html(
    page: ?*ZawraPageHandle,
    html: ?[*:0]const u8,
    base_uri: ?[*:0]const u8,
) i32;
pub extern "c" fn zawra_page_reload(page: ?*ZawraPageHandle) i32;
pub extern "c" fn zawra_page_reload_bypass_cache(page: ?*ZawraPageHandle) i32;
pub extern "c" fn zawra_page_stop(page: ?*ZawraPageHandle) i32;
pub extern "c" fn zawra_page_go_back(page: ?*ZawraPageHandle) i32;
pub extern "c" fn zawra_page_go_forward(page: ?*ZawraPageHandle) i32;
pub extern "c" fn zawra_page_can_go_back(page: ?*const ZawraPageHandle) bool;
pub extern "c" fn zawra_page_can_go_forward(page: ?*const ZawraPageHandle) bool;
pub extern "c" fn zawra_page_get_uri(page: ?*const ZawraPageHandle) ?[*:0]const u8;
pub extern "c" fn zawra_page_get_title(page: ?*const ZawraPageHandle) ?[*:0]const u8;
pub extern "c" fn zawra_page_get_estimated_progress(page: ?*const ZawraPageHandle) f64;

// Find in Page (5)
pub extern "c" fn zawra_page_find_in_page(
    page: ?*ZawraPageHandle,
    query: ?[*:0]const u8,
    options: u32,
    max_match_count: u32,
) i32;
pub extern "c" fn zawra_page_find_next(page: ?*ZawraPageHandle) i32;
pub extern "c" fn zawra_page_find_prev(page: ?*ZawraPageHandle) i32;
pub extern "c" fn zawra_page_find_finish(page: ?*ZawraPageHandle) i32;
pub extern "c" fn zawra_page_find_count_matches(
    page: ?*ZawraPageHandle,
    query: ?[*:0]const u8,
    options: u32,
    max_match_count: u32,
) i32;

// JavaScript, Printing, Editing & DevTools (4)
pub extern "c" fn zawra_page_run_javascript(
    page: ?*ZawraPageHandle,
    script: ?[*:0]const u8,
    script_len: i64,
    callback: JsEvalCallback,
    user_data: ?*anyopaque,
) i32;
pub extern "c" fn zawra_page_print_to_pdf(
    page: ?*ZawraPageHandle,
    output_path: ?[*:0]const u8,
    callback: PrintCallback,
    user_data: ?*anyopaque,
) i32;
pub extern "c" fn zawra_page_execute_editing_command(
    page: ?*ZawraPageHandle,
    command: ?[*:0]const u8,
) i32;
pub extern "c" fn zawra_page_abi_verify(abi_version: u32, callbacks_size: usize) i32;
pub extern "c" fn zawra_page_last_error() ?[*:0]const u8;
pub extern "c" fn zawra_page_open_inspector(page: ?*ZawraPageHandle) i32;
pub extern "c" fn zawra_page_inspector_connect(page: ?*ZawraPageHandle) i32;
pub extern "c" fn zawra_page_inspector_disconnect(page: ?*ZawraPageHandle) i32;
pub extern "c" fn zawra_page_inspector_send_message(
    page: ?*ZawraPageHandle,
    json: [*]const u8,
    len: usize,
) i32;

// Input Forwarding (3)
pub extern "c" fn zawra_page_send_key_event(
    page: ?*ZawraPageHandle,
    keycode: u32,
    state: KeyEventState,
    modifiers: u32,
    time_ms: u32,
) i32;
pub extern "c" fn zawra_page_send_pointer_event(
    page: ?*ZawraPageHandle,
    kind: PointerEventKind,
    x: f64,
    y: f64,
    button: u32,
    modifiers: u32,
    time_ms: u32,
) i32;
pub extern "c" fn zawra_page_send_scroll_event(
    page: ?*ZawraPageHandle,
    x: f64,
    y: f64,
    delta_x: f64,
    delta_y: f64,
    source: u32,
    time_ms: u32,
    is_stop: bool,
) i32;

// Audio Control (3)
pub extern "c" fn zawra_page_set_muted(page: ?*ZawraPageHandle, muted: bool) i32;
pub extern "c" fn zawra_page_get_muted(page: ?*const ZawraPageHandle) bool;
pub extern "c" fn zawra_page_is_playing_audio(page: ?*const ZawraPageHandle) bool;

// Userscripts & Userstyles (2)
pub extern "c" fn zawra_page_add_userscript(
    page: ?*ZawraPageHandle,
    spec: ?*const UserScriptSpec,
) i32;
pub extern "c" fn zawra_page_clear_userscripts(page: ?*ZawraPageHandle) i32;

// Downloads, Permissions & Authentication Helpers (5)
pub extern "c" fn zawra_page_download_uri(page: ?*ZawraPageHandle, uri: ?[*:0]const u8) i32;
pub extern "c" fn zawra_download_cancel(download_id: u64) i32;
pub extern "c" fn zawra_permission_resolve(request_handle: ?*anyopaque, allow: bool) i32;
pub extern "c" fn zawra_auth_authenticate(
    request_handle: ?*anyopaque,
    username: ?[*:0]const u8,
    password: ?[*:0]const u8,
) i32;
pub extern "c" fn zawra_auth_cancel(request_handle: ?*anyopaque) i32;

// ============================================================================
// Ergonomic Fail-Loudly Zig Wrappers
// ============================================================================

fn checkStatus(comptime call_name: []const u8, rc: i32) PageError!void {
    if (rc != ZAWRA_OK) {
        logErr("[ZAWRA-PAGE] {s} failed: rc=0x{x}", .{ call_name, @as(u32, @bitCast(rc)) });
        return statusToError(rc);
    }
}

/// Safe wrapper over `*ZawraEngineContext`.
pub const Engine = struct {
    handle: *ZawraEngineContext,

    pub fn create(config: *const EngineConfig) PageError!Engine {
        const ptr = zawra_engine_create(config) orelse {
            logErr(
                "[ZAWRA-PAGE] zawra_engine_create returned null (ephemeral={}, dark_mode={})",
                .{ config.ephemeral, config.dark_mode },
            );
            return PageError.NullHandle;
        };
        return .{ .handle = ptr };
    }

    pub fn destroy(self: Engine) void {
        zawra_engine_destroy(self.handle);
    }

    pub fn pumpEvents(self: Engine, may_block: bool) PageError!void {
        return checkStatus("zawra_engine_pump_events", zawra_engine_pump_events(self.handle, may_block));
    }

    pub fn pumpEventsTimeout(self: Engine, timeout_ms: i32) PageError!void {
        return checkStatus("zawra_engine_pump_events_timeout", zawra_engine_pump_events_timeout(self.handle, timeout_ms));
    }

    pub fn watchFd(self: Engine, fd: i32) PageError!void {
        return checkStatus("zawra_engine_watch_fd", zawra_engine_watch_fd(self.handle, fd));
    }

    pub fn unwatchFd(self: Engine, fd: i32) PageError!void {
        return checkStatus("zawra_engine_unwatch_fd", zawra_engine_unwatch_fd(self.handle, fd));
    }

    pub fn wake(self: Engine) PageError!void {
        return checkStatus("zawra_engine_wake", zawra_engine_wake(self.handle));
    }

    pub fn setDarkMode(self: Engine, enabled: bool) PageError!void {
        return checkStatus("zawra_engine_set_dark_mode", zawra_engine_set_dark_mode(self.handle, enabled));
    }

    pub fn sendMemoryPressure(self: Engine, is_critical: bool) PageError!void {
        return checkStatus(
            "zawra_engine_send_memory_pressure",
            zawra_engine_send_memory_pressure(self.handle, if (is_critical) 1 else 0),
        );
    }

    pub fn registerUriScheme(
        self: Engine,
        scheme: [:0]const u8,
        is_secure: bool,
        is_cors_enabled: bool,
        handler: UriSchemeHandler,
        user_data: ?*anyopaque,
    ) PageError!void {
        const rc = zawra_engine_register_uri_scheme(
            self.handle,
            scheme.ptr,
            is_secure,
            is_cors_enabled,
            handler,
            user_data,
        );
        if (rc != ZAWRA_OK) {
            logErr(
                "[ZAWRA-PAGE] zawra_engine_register_uri_scheme failed: rc=0x{x} scheme={s}",
                .{ @as(u32, @bitCast(rc)), scheme },
            );
            return statusToError(rc);
        }
    }

    pub fn allowTlsCertificateForHost(
        self: Engine,
        host: [:0]const u8,
        certificate_handle: ?*anyopaque,
    ) PageError!void {
        const rc = zawra_engine_allow_tls_certificate_for_host(self.handle, host.ptr, certificate_handle);
        if (rc != ZAWRA_OK) {
            logErr(
                "[ZAWRA-PAGE] zawra_engine_allow_tls_certificate_for_host failed: rc=0x{x} host={s}",
                .{ @as(u32, @bitCast(rc)), host },
            );
            return statusToError(rc);
        }
    }

    pub fn createPage(
        self: Engine,
        config: *const PageConfig,
        callbacks: ?*const PageCallbacks,
    ) PageError!Page {
        const ptr = zawra_page_create(self.handle, config, callbacks) orelse {
            logErr(
                "[ZAWRA-PAGE] zawra_page_create returned null (size={d}x{d}, private={}, headless={})",
                .{ config.width, config.height, config.is_private, config.is_headless },
            );
            return PageError.NullHandle;
        };
        return .{ .handle = ptr };
    }
};

/// Safe wrapper over `*ZawraPageHandle`.
pub const Page = struct {
    handle: *ZawraPageHandle,

    pub fn destroy(self: Page) void {
        zawra_page_destroy(self.handle);
    }

    pub fn setCallbacks(self: Page, callbacks: ?*const PageCallbacks) PageError!void {
        return checkStatus("zawra_page_set_callbacks", zawra_page_set_callbacks(self.handle, callbacks));
    }

    pub fn resize(self: Page, width: u32, height: u32) PageError!void {
        const rc = zawra_page_resize(self.handle, width, height);
        if (rc != ZAWRA_OK) {
            logErr(
                "[ZAWRA-PAGE] zawra_page_resize failed: rc=0x{x} size={d}x{d}",
                .{ @as(u32, @bitCast(rc)), width, height },
            );
            return statusToError(rc);
        }
    }

    pub fn setVisible(self: Page, visible: bool) PageError!void {
        return checkStatus("zawra_page_set_visible", zawra_page_set_visible(self.handle, visible));
    }

    pub fn setFocus(self: Page, focused: bool) PageError!void {
        return checkStatus("zawra_page_set_focus", zawra_page_set_focus(self.handle, focused));
    }

    pub fn setSubsurfacePosition(self: Page, x: i32, y: i32) PageError!void {
        return checkStatus(
            "zawra_page_set_subsurface_position",
            zawra_page_set_subsurface_position(self.handle, x, y),
        );
    }

    pub fn setZoom(self: Page, zoom_level: f64) PageError!void {
        return checkStatus("zawra_page_set_zoom", zawra_page_set_zoom(self.handle, zoom_level));
    }

    pub fn getZoom(self: Page) f64 {
        return zawra_page_get_zoom(self.handle);
    }

    pub fn loadUri(self: Page, uri: [:0]const u8) PageError!void {
        const rc = zawra_page_load_uri(self.handle, uri.ptr);
        if (rc != ZAWRA_OK) {
            logErr("[ZAWRA-PAGE] zawra_page_load_uri failed: rc=0x{x} uri={s}", .{ @as(u32, @bitCast(rc)), uri });
            return statusToError(rc);
        }
    }

    pub fn loadHtml(self: Page, html: [:0]const u8, base_uri: ?[:0]const u8) PageError!void {
        const base_ptr: ?[*:0]const u8 = if (base_uri) |u| u.ptr else null;
        return checkStatus("zawra_page_load_html", zawra_page_load_html(self.handle, html.ptr, base_ptr));
    }

    pub fn reload(self: Page) PageError!void {
        return checkStatus("zawra_page_reload", zawra_page_reload(self.handle));
    }

    pub fn reloadBypassCache(self: Page) PageError!void {
        return checkStatus("zawra_page_reload_bypass_cache", zawra_page_reload_bypass_cache(self.handle));
    }

    pub fn stop(self: Page) PageError!void {
        return checkStatus("zawra_page_stop", zawra_page_stop(self.handle));
    }

    pub fn goBack(self: Page) PageError!void {
        return checkStatus("zawra_page_go_back", zawra_page_go_back(self.handle));
    }

    pub fn goForward(self: Page) PageError!void {
        return checkStatus("zawra_page_go_forward", zawra_page_go_forward(self.handle));
    }

    pub fn canGoBack(self: Page) bool {
        return zawra_page_can_go_back(self.handle);
    }

    pub fn canGoForward(self: Page) bool {
        return zawra_page_can_go_forward(self.handle);
    }

    pub fn getUri(self: Page) ?[:0]const u8 {
        const ptr = zawra_page_get_uri(self.handle) orelse return null;
        return std.mem.span(ptr);
    }

    pub fn getTitle(self: Page) ?[:0]const u8 {
        const ptr = zawra_page_get_title(self.handle) orelse return null;
        return std.mem.span(ptr);
    }

    pub fn getEstimatedProgress(self: Page) f64 {
        return zawra_page_get_estimated_progress(self.handle);
    }

    pub fn findInPage(self: Page, query: [:0]const u8, options: u32, max_match_count: u32) PageError!void {
        return checkStatus(
            "zawra_page_find_in_page",
            zawra_page_find_in_page(self.handle, query.ptr, options, max_match_count),
        );
    }

    pub fn findNext(self: Page) PageError!void {
        return checkStatus("zawra_page_find_next", zawra_page_find_next(self.handle));
    }

    pub fn findPrev(self: Page) PageError!void {
        return checkStatus("zawra_page_find_prev", zawra_page_find_prev(self.handle));
    }

    pub fn findFinish(self: Page) PageError!void {
        return checkStatus("zawra_page_find_finish", zawra_page_find_finish(self.handle));
    }

    pub fn findCountMatches(self: Page, query: [:0]const u8, options: u32, max_match_count: u32) PageError!void {
        return checkStatus(
            "zawra_page_find_count_matches",
            zawra_page_find_count_matches(self.handle, query.ptr, options, max_match_count),
        );
    }

    pub fn runJavascript(
        self: Page,
        script: [:0]const u8,
        callback: JsEvalCallback,
        user_data: ?*anyopaque,
    ) PageError!void {
        const rc = zawra_page_run_javascript(
            self.handle,
            script.ptr,
            @intCast(script.len),
            callback,
            user_data,
        );
        return checkStatus("zawra_page_run_javascript", rc);
    }

    pub fn printToPdf(
        self: Page,
        output_path: [:0]const u8,
        callback: PrintCallback,
        user_data: ?*anyopaque,
    ) PageError!void {
        const rc = zawra_page_print_to_pdf(self.handle, output_path.ptr, callback, user_data);
        return checkStatus("zawra_page_print_to_pdf", rc);
    }

    pub fn executeEditingCommand(self: Page, command: [:0]const u8) PageError!void {
        return checkStatus(
            "zawra_page_execute_editing_command",
            zawra_page_execute_editing_command(self.handle, command.ptr),
        );
    }

    pub fn verifyAbi() PageError!void {
        return checkStatus(
            "zawra_page_abi_verify",
            zawra_page_abi_verify(ZAWRA_PAGE_API_VERSION, @sizeOf(PageCallbacks)),
        );
    }

    pub fn lastError() []const u8 {
        const ptr = zawra_page_last_error() orelse return "";
        return std.mem.span(ptr);
    }

    pub fn openInspector(self: Page) PageError!void {
        return checkStatus("zawra_page_open_inspector", zawra_page_open_inspector(self.handle));
    }

    pub fn inspectorConnect(self: Page) PageError!void {
        return checkStatus("zawra_page_inspector_connect", zawra_page_inspector_connect(self.handle));
    }

    pub fn inspectorDisconnect(self: Page) PageError!void {
        return checkStatus("zawra_page_inspector_disconnect", zawra_page_inspector_disconnect(self.handle));
    }

    pub fn inspectorSendMessage(self: Page, json: []const u8) PageError!void {
        if (json.len == 0) return PageError.InvalidArg;
        return checkStatus(
            "zawra_page_inspector_send_message",
            zawra_page_inspector_send_message(self.handle, json.ptr, json.len),
        );
    }

    pub fn sendKeyEvent(
        self: Page,
        keycode: u32,
        state: KeyEventState,
        modifiers: u32,
        time_ms: u32,
    ) PageError!void {
        return checkStatus(
            "zawra_page_send_key_event",
            zawra_page_send_key_event(self.handle, keycode, state, modifiers, time_ms),
        );
    }

    pub fn sendPointerEvent(
        self: Page,
        kind: PointerEventKind,
        x: f64,
        y: f64,
        button: u32,
        modifiers: u32,
        time_ms: u32,
    ) PageError!void {
        return checkStatus(
            "zawra_page_send_pointer_event",
            zawra_page_send_pointer_event(self.handle, kind, x, y, button, modifiers, time_ms),
        );
    }

    pub fn sendScrollEvent(
        self: Page,
        x: f64,
        y: f64,
        delta_x: f64,
        delta_y: f64,
        source: u32,
        time_ms: u32,
        is_stop: bool,
    ) PageError!void {
        return checkStatus(
            "zawra_page_send_scroll_event",
            zawra_page_send_scroll_event(self.handle, x, y, delta_x, delta_y, source, time_ms, is_stop),
        );
    }

    pub fn setMuted(self: Page, muted: bool) PageError!void {
        return checkStatus("zawra_page_set_muted", zawra_page_set_muted(self.handle, muted));
    }

    pub fn getMuted(self: Page) bool {
        return zawra_page_get_muted(self.handle);
    }

    pub fn isPlayingAudio(self: Page) bool {
        return zawra_page_is_playing_audio(self.handle);
    }

    pub fn addUserscript(self: Page, spec: *const UserScriptSpec) PageError!void {
        return checkStatus("zawra_page_add_userscript", zawra_page_add_userscript(self.handle, spec));
    }

    pub fn clearUserscripts(self: Page) PageError!void {
        return checkStatus("zawra_page_clear_userscripts", zawra_page_clear_userscripts(self.handle));
    }

    pub fn downloadUri(self: Page, uri: [:0]const u8) PageError!void {
        return checkStatus("zawra_page_download_uri", zawra_page_download_uri(self.handle, uri.ptr));
    }
};

/// Cancels an active download by ID.
pub fn downloadCancel(download_id: u64) PageError!void {
    return checkStatus("zawra_download_cancel", zawra_download_cancel(download_id));
}

/// Resolves a deferred permission request handle.
pub fn permissionResolve(request_handle: ?*anyopaque, allow: bool) PageError!void {
    return checkStatus("zawra_permission_resolve", zawra_permission_resolve(request_handle, allow));
}

/// Responds to an HTTP authentication challenge with credentials.
pub fn authAuthenticate(
    request_handle: ?*anyopaque,
    username: [:0]const u8,
    password: [:0]const u8,
) PageError!void {
    return checkStatus(
        "zawra_auth_authenticate",
        zawra_auth_authenticate(request_handle, username.ptr, password.ptr),
    );
}

/// Cancels an HTTP authentication challenge.
pub fn authCancel(request_handle: ?*anyopaque) PageError!void {
    return checkStatus("zawra_auth_cancel", zawra_auth_cancel(request_handle));
}

// ============================================================================
// Tests (standalone — no libWPEWebKit linkage required)
// ============================================================================

// Compile-time ABI guard: fails `zig build` immediately on any layout drift vs ZawraPageAPI.h
comptime {
    if (@import("builtin").cpu.arch == .x86_64 and @import("builtin").os.tag == .linux) {
        if (@sizeOf(PageCallbacks) != 184)
            @compileError("PageCallbacks size mismatch with ZawraPageAPI.h (expected 184 bytes)");
        if (@alignOf(PageCallbacks) != 8)
            @compileError("PageCallbacks alignment mismatch with ZawraPageAPI.h (expected 8 bytes)");
        if (@offsetOf(PageCallbacks, "on_console_message") != 168)
            @compileError("PageCallbacks.on_console_message offset mismatch (expected 168)");
        if (@offsetOf(PageCallbacks, "on_inspector_message") != 176)
            @compileError("PageCallbacks.on_inspector_message offset mismatch (expected 176)");
        if (@sizeOf(LoadEvent) != 4)
            @compileError("LoadEvent enum size mismatch with ZawraPageAPI.h (expected 4 bytes)");
    }
    if (ZAWRA_PAGE_API_VERSION != 2)
        @compileError("ZAWRA_PAGE_API_VERSION drifted from ZawraPageAPI.h v2");
}

test "C-ABI struct sizes, alignments, and offsets match ZawraPageAPI.h" {
    // ZawraEngineConfig: size=72 align=8
    try std.testing.expectEqual(@as(usize, 72), @sizeOf(EngineConfig));
    try std.testing.expectEqual(@as(usize, 8), @alignOf(EngineConfig));
    try std.testing.expectEqual(@as(usize, 0), @offsetOf(EngineConfig, "profile_dir"));
    try std.testing.expectEqual(@as(usize, 8), @offsetOf(EngineConfig, "cache_dir"));
    try std.testing.expectEqual(@as(usize, 16), @offsetOf(EngineConfig, "default_user_agent"));
    try std.testing.expectEqual(@as(usize, 24), @offsetOf(EngineConfig, "memory_limit_mb"));
    try std.testing.expectEqual(@as(usize, 32), @offsetOf(EngineConfig, "conservative_memory_threshold"));
    try std.testing.expectEqual(@as(usize, 40), @offsetOf(EngineConfig, "strict_memory_threshold"));
    try std.testing.expectEqual(@as(usize, 48), @offsetOf(EngineConfig, "kill_memory_threshold"));
    try std.testing.expectEqual(@as(usize, 56), @offsetOf(EngineConfig, "memory_poll_interval_sec"));
    try std.testing.expectEqual(@as(usize, 64), @offsetOf(EngineConfig, "ephemeral"));
    try std.testing.expectEqual(@as(usize, 65), @offsetOf(EngineConfig, "dark_mode"));
    try std.testing.expectEqual(@as(usize, 66), @offsetOf(EngineConfig, "enable_developer_extras"));
    try std.testing.expectEqual(@as(usize, 67), @offsetOf(EngineConfig, "enable_console_to_stdout"));

    // ZawraPageConfig: size=56 align=8
    try std.testing.expectEqual(@as(usize, 56), @sizeOf(PageConfig));
    try std.testing.expectEqual(@as(usize, 8), @alignOf(PageConfig));
    try std.testing.expectEqual(@as(usize, 0), @offsetOf(PageConfig, "width"));
    try std.testing.expectEqual(@as(usize, 4), @offsetOf(PageConfig, "height"));
    try std.testing.expectEqual(@as(usize, 8), @offsetOf(PageConfig, "device_scale_factor"));
    try std.testing.expectEqual(@as(usize, 16), @offsetOf(PageConfig, "initial_zoom_level"));
    try std.testing.expectEqual(@as(usize, 24), @offsetOf(PageConfig, "user_agent"));
    try std.testing.expectEqual(@as(usize, 32), @offsetOf(PageConfig, "native_display_handle"));
    try std.testing.expectEqual(@as(usize, 40), @offsetOf(PageConfig, "native_parent_surface"));
    try std.testing.expectEqual(@as(usize, 48), @offsetOf(PageConfig, "is_private"));
    try std.testing.expectEqual(@as(usize, 49), @offsetOf(PageConfig, "is_headless"));
    try std.testing.expectEqual(@as(usize, 50), @offsetOf(PageConfig, "enable_developer_extras"));
    try std.testing.expectEqual(@as(usize, 51), @offsetOf(PageConfig, "enable_console_to_stdout"));
    try std.testing.expectEqual(@as(usize, 52), @offsetOf(PageConfig, "enable_favicons"));
    try std.testing.expectEqual(@as(usize, 53), @offsetOf(PageConfig, "dark_mode"));

    // ZawraDownloadEvent: size=64 align=8
    try std.testing.expectEqual(@as(usize, 64), @sizeOf(DownloadEvent));
    try std.testing.expectEqual(@as(usize, 8), @alignOf(DownloadEvent));
    try std.testing.expectEqual(@as(usize, 0), @offsetOf(DownloadEvent, "id"));
    try std.testing.expectEqual(@as(usize, 8), @offsetOf(DownloadEvent, "kind"));
    try std.testing.expectEqual(@as(usize, 16), @offsetOf(DownloadEvent, "url"));
    try std.testing.expectEqual(@as(usize, 24), @offsetOf(DownloadEvent, "filename"));
    try std.testing.expectEqual(@as(usize, 32), @offsetOf(DownloadEvent, "dest_path"));
    try std.testing.expectEqual(@as(usize, 40), @offsetOf(DownloadEvent, "received_bytes"));
    try std.testing.expectEqual(@as(usize, 48), @offsetOf(DownloadEvent, "progress"));
    try std.testing.expectEqual(@as(usize, 56), @offsetOf(DownloadEvent, "error_message"));

    // ZawraContextMenuInfo: size=32 align=8
    try std.testing.expectEqual(@as(usize, 32), @sizeOf(ContextMenuInfo));
    try std.testing.expectEqual(@as(usize, 8), @alignOf(ContextMenuInfo));
    try std.testing.expectEqual(@as(usize, 0), @offsetOf(ContextMenuInfo, "x"));
    try std.testing.expectEqual(@as(usize, 4), @offsetOf(ContextMenuInfo, "y"));
    try std.testing.expectEqual(@as(usize, 8), @offsetOf(ContextMenuInfo, "link_uri"));
    try std.testing.expectEqual(@as(usize, 16), @offsetOf(ContextMenuInfo, "image_uri"));
    try std.testing.expectEqual(@as(usize, 24), @offsetOf(ContextMenuInfo, "has_selection"));
    try std.testing.expectEqual(@as(usize, 25), @offsetOf(ContextMenuInfo, "can_go_back"));
    try std.testing.expectEqual(@as(usize, 26), @offsetOf(ContextMenuInfo, "can_go_forward"));

    // ZawraTlsInfo: size=48 align=8
    try std.testing.expectEqual(@as(usize, 48), @sizeOf(TlsInfo));
    try std.testing.expectEqual(@as(usize, 8), @alignOf(TlsInfo));
    try std.testing.expectEqual(@as(usize, 0), @offsetOf(TlsInfo, "host"));
    try std.testing.expectEqual(@as(usize, 8), @offsetOf(TlsInfo, "uri"));
    try std.testing.expectEqual(@as(usize, 16), @offsetOf(TlsInfo, "tls_errors"));
    try std.testing.expectEqual(@as(usize, 24), @offsetOf(TlsInfo, "certificate_der"));
    try std.testing.expectEqual(@as(usize, 32), @offsetOf(TlsInfo, "certificate_der_len"));
    try std.testing.expectEqual(@as(usize, 40), @offsetOf(TlsInfo, "certificate_handle"));

    // ZawraAuthChallenge: size=32 align=8
    try std.testing.expectEqual(@as(usize, 32), @sizeOf(AuthChallenge));
    try std.testing.expectEqual(@as(usize, 8), @alignOf(AuthChallenge));
    try std.testing.expectEqual(@as(usize, 0), @offsetOf(AuthChallenge, "host"));
    try std.testing.expectEqual(@as(usize, 8), @offsetOf(AuthChallenge, "realm"));
    try std.testing.expectEqual(@as(usize, 16), @offsetOf(AuthChallenge, "port"));
    try std.testing.expectEqual(@as(usize, 18), @offsetOf(AuthChallenge, "is_proxy"));
    try std.testing.expectEqual(@as(usize, 24), @offsetOf(AuthChallenge, "request_handle"));

    // ZawraFrameReadyInfo: size=48 align=8
    try std.testing.expectEqual(@as(usize, 48), @sizeOf(FrameReadyInfo));
    try std.testing.expectEqual(@as(usize, 8), @alignOf(FrameReadyInfo));
    try std.testing.expectEqual(@as(usize, 0), @offsetOf(FrameReadyInfo, "width"));
    try std.testing.expectEqual(@as(usize, 4), @offsetOf(FrameReadyInfo, "height"));
    try std.testing.expectEqual(@as(usize, 8), @offsetOf(FrameReadyInfo, "stride"));
    try std.testing.expectEqual(@as(usize, 12), @offsetOf(FrameReadyInfo, "format"));
    try std.testing.expectEqual(@as(usize, 16), @offsetOf(FrameReadyInfo, "dmabuf_fd"));
    try std.testing.expectEqual(@as(usize, 24), @offsetOf(FrameReadyInfo, "modifier"));
    try std.testing.expectEqual(@as(usize, 32), @offsetOf(FrameReadyInfo, "shm_pixels"));
    try std.testing.expectEqual(@as(usize, 40), @offsetOf(FrameReadyInfo, "shm_len"));

    // ZawraUserScriptSpec: size=64 align=8
    try std.testing.expectEqual(@as(usize, 64), @sizeOf(UserScriptSpec));
    try std.testing.expectEqual(@as(usize, 8), @alignOf(UserScriptSpec));
    try std.testing.expectEqual(@as(usize, 0), @offsetOf(UserScriptSpec, "kind"));
    try std.testing.expectEqual(@as(usize, 4), @offsetOf(UserScriptSpec, "injection_time"));
    try std.testing.expectEqual(@as(usize, 8), @offsetOf(UserScriptSpec, "source"));
    try std.testing.expectEqual(@as(usize, 16), @offsetOf(UserScriptSpec, "source_len"));
    try std.testing.expectEqual(@as(usize, 24), @offsetOf(UserScriptSpec, "allow_patterns"));
    try std.testing.expectEqual(@as(usize, 32), @offsetOf(UserScriptSpec, "allow_pattern_count"));
    try std.testing.expectEqual(@as(usize, 40), @offsetOf(UserScriptSpec, "exclude_patterns"));
    try std.testing.expectEqual(@as(usize, 48), @offsetOf(UserScriptSpec, "exclude_pattern_count"));
    try std.testing.expectEqual(@as(usize, 56), @offsetOf(UserScriptSpec, "top_frame_only"));

    // ZawraDmaBufPlane / ZawraDmaBufMultiPlaneInfo: size=16 and size=112 align=8
    try std.testing.expectEqual(@as(usize, 16), @sizeOf(DmaBufPlane));
    try std.testing.expectEqual(@as(usize, 112), @sizeOf(DmaBufMultiPlaneInfo));
    try std.testing.expectEqual(@as(usize, 8), @alignOf(DmaBufMultiPlaneInfo));
    try std.testing.expectEqual(@as(usize, 96), @offsetOf(DmaBufMultiPlaneInfo, "dest_x"));
    try std.testing.expectEqual(@as(usize, 100), @offsetOf(DmaBufMultiPlaneInfo, "dest_y"));
    try std.testing.expectEqual(@as(usize, 104), @offsetOf(DmaBufMultiPlaneInfo, "dest_w"));
    try std.testing.expectEqual(@as(usize, 108), @offsetOf(DmaBufMultiPlaneInfo, "dest_h"));

    // ZawraPageCallbacks: size=184 align=8
    try std.testing.expectEqual(@as(usize, 184), @sizeOf(PageCallbacks));
    try std.testing.expectEqual(@as(usize, 8), @alignOf(PageCallbacks));
    try std.testing.expectEqual(@as(usize, 0), @offsetOf(PageCallbacks, "user_data"));
    try std.testing.expectEqual(@as(usize, 8), @offsetOf(PageCallbacks, "on_load_changed"));
    try std.testing.expectEqual(@as(usize, 16), @offsetOf(PageCallbacks, "on_title_changed"));
    try std.testing.expectEqual(@as(usize, 24), @offsetOf(PageCallbacks, "on_uri_changed"));
    try std.testing.expectEqual(@as(usize, 32), @offsetOf(PageCallbacks, "on_favicon_changed"));
    try std.testing.expectEqual(@as(usize, 40), @offsetOf(PageCallbacks, "on_progress_changed"));
    try std.testing.expectEqual(@as(usize, 48), @offsetOf(PageCallbacks, "on_navigation_policy"));
    try std.testing.expectEqual(@as(usize, 56), @offsetOf(PageCallbacks, "on_create_new_page"));
    try std.testing.expectEqual(@as(usize, 64), @offsetOf(PageCallbacks, "on_download"));
    try std.testing.expectEqual(@as(usize, 72), @offsetOf(PageCallbacks, "on_permission_request"));
    try std.testing.expectEqual(@as(usize, 80), @offsetOf(PageCallbacks, "on_auth_challenge"));
    try std.testing.expectEqual(@as(usize, 88), @offsetOf(PageCallbacks, "on_context_menu"));
    try std.testing.expectEqual(@as(usize, 96), @offsetOf(PageCallbacks, "on_js_dialog"));
    try std.testing.expectEqual(@as(usize, 104), @offsetOf(PageCallbacks, "on_process_terminated"));
    try std.testing.expectEqual(@as(usize, 112), @offsetOf(PageCallbacks, "on_tls_info"));
    try std.testing.expectEqual(@as(usize, 120), @offsetOf(PageCallbacks, "on_frame_ready"));
    try std.testing.expectEqual(@as(usize, 128), @offsetOf(PageCallbacks, "on_fullscreen_changed"));
    try std.testing.expectEqual(@as(usize, 136), @offsetOf(PageCallbacks, "on_hover_uri_changed"));
    try std.testing.expectEqual(@as(usize, 144), @offsetOf(PageCallbacks, "on_find_result"));
    try std.testing.expectEqual(@as(usize, 152), @offsetOf(PageCallbacks, "on_run_file_chooser"));
    try std.testing.expectEqual(@as(usize, 160), @offsetOf(PageCallbacks, "on_multiplane_frame_ready"));
    try std.testing.expectEqual(@as(usize, 168), @offsetOf(PageCallbacks, "on_console_message"));
    try std.testing.expectEqual(@as(usize, 176), @offsetOf(PageCallbacks, "on_inspector_message"));
}

test "enum discriminants and sizes match ZawraPageAPI.h" {
    try std.testing.expectEqual(@as(usize, 4), @sizeOf(LoadEvent));
    try std.testing.expectEqual(@as(c_int, 0), @backingInt(LoadEvent.started));
    try std.testing.expectEqual(@as(c_int, 1), @backingInt(LoadEvent.redirected));
    try std.testing.expectEqual(@as(c_int, 2), @backingInt(LoadEvent.committed));
    try std.testing.expectEqual(@as(c_int, 3), @backingInt(LoadEvent.finished));
    try std.testing.expectEqual(@as(c_int, 4), @backingInt(LoadEvent.failed));

    try std.testing.expectEqual(@as(c_int, 0), @backingInt(NavigationPolicyDecision.allow));
    try std.testing.expectEqual(@as(c_int, 1), @backingInt(NavigationPolicyDecision.ignore));
    try std.testing.expectEqual(@as(c_int, 2), @backingInt(NavigationPolicyDecision.download));

    try std.testing.expectEqual(@as(c_int, 0), @backingInt(PermissionKind.geolocation));
    try std.testing.expectEqual(@as(c_int, 6), @backingInt(PermissionKind.device_info));
    try std.testing.expectEqual(@as(c_int, 0), @backingInt(PermissionDecision.prompt));
    try std.testing.expectEqual(@as(c_int, 1), @backingInt(PermissionDecision.allow));
    try std.testing.expectEqual(@as(c_int, 2), @backingInt(PermissionDecision.deny));

    try std.testing.expectEqual(@as(c_int, 0), @backingInt(PointerEventKind.move));
    try std.testing.expectEqual(@as(c_int, 3), @backingInt(PointerEventKind.scroll));
    try std.testing.expectEqual(@as(c_int, 0), @backingInt(KeyEventState.released));
    try std.testing.expectEqual(@as(c_int, 1), @backingInt(KeyEventState.pressed));

    try std.testing.expectEqual(@as(u32, 0), ZAWRA_MOD_NONE);
    try std.testing.expectEqual(@as(u32, 1), ZAWRA_MOD_SHIFT);
    try std.testing.expectEqual(@as(u32, 2), ZAWRA_MOD_ALT);
    try std.testing.expectEqual(@as(u32, 4), ZAWRA_MOD_CTRL);
    try std.testing.expectEqual(@as(u32, 8), ZAWRA_MOD_META);

    try std.testing.expectEqual(@as(u32, 0), ZAWRA_FIND_NONE);
    try std.testing.expectEqual(@as(u32, 1), ZAWRA_FIND_CASE_INSENSITIVE);
    try std.testing.expectEqual(@as(u32, 2), ZAWRA_FIND_AT_WORD_STARTS);
    try std.testing.expectEqual(@as(u32, 4), ZAWRA_FIND_TREAT_MEDIAL_CAPITAL_AS_WORD_START);
    try std.testing.expectEqual(@as(u32, 8), ZAWRA_FIND_BACKWARDS);
    try std.testing.expectEqual(@as(u32, 16), ZAWRA_FIND_WRAP_AROUND);

    try std.testing.expectEqual(@as(c_int, 0), @backingInt(DownloadEventKind.started));
    try std.testing.expectEqual(@as(c_int, 4), @backingInt(DownloadEventKind.failed));
    try std.testing.expectEqual(@as(c_int, 0), @backingInt(JsDialogKind.alert));
    try std.testing.expectEqual(@as(c_int, 2), @backingInt(JsDialogKind.prompt));

    try std.testing.expectEqual(@as(c_int, 0), @backingInt(TerminationReason.crashed));
    try std.testing.expectEqual(@as(c_int, 1), @backingInt(TerminationReason.exceeded_memory_limit));
    try std.testing.expectEqual(@as(c_int, 2), @backingInt(TerminationReason.terminated_by_api));

    try std.testing.expectEqual(@as(c_int, 0), @backingInt(UserScriptKind.js));
    try std.testing.expectEqual(@as(c_int, 1), @backingInt(UserScriptKind.css));
    try std.testing.expectEqual(@as(c_int, 0), @backingInt(UserScriptInjectionTime.document_start));
    try std.testing.expectEqual(@as(c_int, 1), @backingInt(UserScriptInjectionTime.document_end));

    try std.testing.expectEqual(@as(c_int, 0), @backingInt(ContextMenuAction.back));
    try std.testing.expectEqual(@as(c_int, 7), @backingInt(ContextMenuAction.inspect));
}

test "statusToError and Status enum mapping" {
    try statusToError(ZAWRA_OK);
    try std.testing.expectError(PageError.InvalidArg, statusToError(ZAWRA_ERROR_INVALID_ARG));
    try std.testing.expectError(PageError.Failure, statusToError(ZAWRA_ERROR_FAILURE));
    try std.testing.expectError(PageError.Failure, statusToError(-1));

    try std.testing.expect(Status.fromCode(ZAWRA_OK).isOk());
    try std.testing.expect(!Status.fromCode(ZAWRA_ERROR_INVALID_ARG).isOk());
    try Status.fromCode(ZAWRA_OK).toError();
    try std.testing.expectError(PageError.InvalidArg, Status.fromCode(ZAWRA_ERROR_INVALID_ARG).toError());
    try std.testing.expectError(PageError.Failure, Status.fromCode(ZAWRA_ERROR_FAILURE).toError());
}

test "zero-initialized defaults for PageCallbacks, EngineConfig, and PageConfig" {
    const cbs: PageCallbacks = .{};
    try std.testing.expect(cbs.user_data == null);
    try std.testing.expect(cbs.on_load_changed == null);
    try std.testing.expect(cbs.on_title_changed == null);
    try std.testing.expect(cbs.on_uri_changed == null);
    try std.testing.expect(cbs.on_favicon_changed == null);
    try std.testing.expect(cbs.on_progress_changed == null);
    try std.testing.expect(cbs.on_navigation_policy == null);
    try std.testing.expect(cbs.on_create_new_page == null);
    try std.testing.expect(cbs.on_download == null);
    try std.testing.expect(cbs.on_permission_request == null);
    try std.testing.expect(cbs.on_auth_challenge == null);
    try std.testing.expect(cbs.on_context_menu == null);
    try std.testing.expect(cbs.on_js_dialog == null);
    try std.testing.expect(cbs.on_process_terminated == null);
    try std.testing.expect(cbs.on_tls_info == null);
    try std.testing.expect(cbs.on_frame_ready == null);
    try std.testing.expect(cbs.on_fullscreen_changed == null);
    try std.testing.expect(cbs.on_hover_uri_changed == null);
    try std.testing.expect(cbs.on_find_result == null);

    const eng_cfg: EngineConfig = .{};
    try std.testing.expect(eng_cfg.profile_dir == null);
    try std.testing.expectEqual(@as(u32, 0), eng_cfg.memory_limit_mb);
    try std.testing.expect(!eng_cfg.ephemeral);
    try std.testing.expect(!eng_cfg.dark_mode);

    const page_cfg: PageConfig = .{};
    try std.testing.expectEqual(@as(u32, 0), page_cfg.width);
    try std.testing.expectEqual(@as(u32, 0), page_cfg.height);
    try std.testing.expect(page_cfg.user_agent == null);
    try std.testing.expect(!page_cfg.is_private);
    try std.testing.expect(!page_cfg.is_headless);
}
