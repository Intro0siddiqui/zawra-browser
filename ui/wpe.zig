//! Zawra Browser — Direct WPE WebKit Wayland Subsurface Bridge
//!
//! Owns WPE WebKit lifecycle on Thread 1:
//! - Loads libWPEWebKit-2.0.so via std.DynLib
//! - Directly drives the Wayland subsurface lifecycle
//! - Directly forwards mouse, keyboard, resize, and URL load events
//! - Directly pumps GLib event iteration on Thread 1

const std = @import("std");
const builtin = @import("builtin");
const wayland = @cImport({
    @cInclude("wayland-client.h");
});

extern "c" fn g_main_context_iteration(context: ?*anyopaque, may_block: c_int) callconv(.c) c_int;

fn mock_g_main_context_iteration(_: ?*anyopaque, _: c_int) callconv(.c) c_int {
    return 0;
}

const g_main_context_iteration_fn = if (builtin.is_test) mock_g_main_context_iteration else g_main_context_iteration;

extern "c" fn Zawra_History_Record(url: [*:0]const u8, title: [*:0]const u8) callconv(.c) i32;

const WebKitCookieInserterFn = *const fn ([*:0]const u8, [*:0]const u8, [*:0]const u8, [*:0]const u8, i64, c_int, c_int) callconv(.c) void;
extern "c" fn Zawra_Register_WebKit_Cookie_Inserter(cb: ?WebKitCookieInserterFn) callconv(.c) void;
extern "c" fn Zawra_Import_Cookies(source: [*:0]const u8) callconv(.c) c_int;

fn mock_Zawra_History_Record(_: [*:0]const u8, _: [*:0]const u8) callconv(.c) i32 {
    return 0;
}

fn mock_Zawra_Register_WebKit_Cookie_Inserter(_: ?WebKitCookieInserterFn) callconv(.c) void {}
fn mock_Zawra_Import_Cookies(_: [*:0]const u8) callconv(.c) c_int {
    return 0;
}

extern "c" fn Zawra_Sieve_GetCosmeticCss(url: [*:0]const u8) callconv(.c) ?[*:0]u8;
extern "c" fn Zawra_Sieve_GetInjectedScript(url: [*:0]const u8) callconv(.c) ?[*:0]u8;
extern "c" fn Zawra_Sieve_FreeString(ptr: ?[*:0]u8) callconv(.c) void;
extern "c" fn Zawra_Sieve_GetBlockedCount() callconv(.c) u64;
extern "c" fn Zawra_Sieve_GetTotalRequests() callconv(.c) u64;
extern "c" fn Zawra_Sieve_IsDomainEnabled(domain: [*:0]const u8) callconv(.c) c_int;
extern "c" fn Zawra_Sieve_SetDomainEnabled(domain: [*:0]const u8, enabled: c_int) callconv(.c) c_int;

pub var mock_sieve_blocked_count: u64 = 0;
pub var mock_sieve_total_requests: u64 = 0;
var mock_sieve_disabled_domain_buf: [256]u8 = [_]u8{0} ** 256;
var mock_sieve_disabled_domain_len: usize = 0;

pub fn resetMockSieveState() void {
    mock_sieve_blocked_count = 0;
    mock_sieve_total_requests = 0;
    mock_sieve_disabled_domain_len = 0;
}

fn mock_Zawra_Sieve_GetCosmeticCss(_: [*:0]const u8) callconv(.c) ?[*:0]u8 {
    return null;
}

fn mock_Zawra_Sieve_GetInjectedScript(_: [*:0]const u8) callconv(.c) ?[*:0]u8 {
    return null;
}

fn mock_Zawra_Sieve_FreeString(_: ?[*:0]u8) callconv(.c) void {}

fn mock_Zawra_Sieve_GetBlockedCount() callconv(.c) u64 {
    return mock_sieve_blocked_count;
}

fn mock_Zawra_Sieve_GetTotalRequests() callconv(.c) u64 {
    return mock_sieve_total_requests;
}

fn mock_Zawra_Sieve_IsDomainEnabled(domain: [*:0]const u8) callconv(.c) c_int {
    const slice = std.mem.span(domain);
    if (slice.len == 0 or mock_sieve_disabled_domain_len == 0) return 1;
    if (std.mem.eql(u8, slice, mock_sieve_disabled_domain_buf[0..mock_sieve_disabled_domain_len])) {
        return 0;
    }
    return 1;
}

fn mock_Zawra_Sieve_SetDomainEnabled(domain: [*:0]const u8, enabled: c_int) callconv(.c) c_int {
    const slice = std.mem.span(domain);
    if (slice.len == 0) return 0;
    if (enabled == 0) {
        const copy_len = @min(slice.len, mock_sieve_disabled_domain_buf.len);
        @memcpy(mock_sieve_disabled_domain_buf[0..copy_len], slice[0..copy_len]);
        mock_sieve_disabled_domain_len = copy_len;
    } else if (std.mem.eql(u8, slice, mock_sieve_disabled_domain_buf[0..mock_sieve_disabled_domain_len])) {
        mock_sieve_disabled_domain_len = 0;
    }
    return 1;
}

const history_record_fn = if (builtin.is_test) mock_Zawra_History_Record else Zawra_History_Record;
const register_cookie_inserter_fn = if (builtin.is_test) mock_Zawra_Register_WebKit_Cookie_Inserter else Zawra_Register_WebKit_Cookie_Inserter;
const import_cookies_fn = if (builtin.is_test) mock_Zawra_Import_Cookies else Zawra_Import_Cookies;
const sieve_get_cosmetic_css_fn = if (builtin.is_test) mock_Zawra_Sieve_GetCosmeticCss else Zawra_Sieve_GetCosmeticCss;
const sieve_get_injected_script_fn = if (builtin.is_test) mock_Zawra_Sieve_GetInjectedScript else Zawra_Sieve_GetInjectedScript;
const sieve_free_string_fn = if (builtin.is_test) mock_Zawra_Sieve_FreeString else Zawra_Sieve_FreeString;
const sieve_get_blocked_count_fn = if (builtin.is_test) mock_Zawra_Sieve_GetBlockedCount else Zawra_Sieve_GetBlockedCount;
const sieve_get_total_requests_fn = if (builtin.is_test) mock_Zawra_Sieve_GetTotalRequests else Zawra_Sieve_GetTotalRequests;
const sieve_is_domain_enabled_fn = if (builtin.is_test) mock_Zawra_Sieve_IsDomainEnabled else Zawra_Sieve_IsDomainEnabled;
const sieve_set_domain_enabled_fn = if (builtin.is_test) mock_Zawra_Sieve_SetDomainEnabled else Zawra_Sieve_SetDomainEnabled;

const GObjectNewFn = *const fn (usize, [*:0]const u8, ...) callconv(.c) ?*anyopaque;

const WpeSymbols = struct {
    wpe_display_wayland_set_custom_wl_display: ?*const fn (?*anyopaque) callconv(.c) void = null,
    wpe_toplevel_wayland_set_parent_surface: ?*const fn (?*anyopaque, ?*anyopaque, c_int, c_int) callconv(.c) void = null,
    wpe_toplevel_wayland_set_subsurface_position: ?*const fn (?*anyopaque, c_int, c_int) callconv(.c) void = null,
    wpe_toplevel_wayland_get_wl_subsurface: ?*const fn (?*anyopaque) callconv(.c) ?*anyopaque = null,
    wpe_toplevel_wayland_get_wl_surface: ?*const fn (?*anyopaque) callconv(.c) ?*anyopaque = null,
    wpe_display_wayland_new: ?*const fn () callconv(.c) ?*anyopaque = null,
    wpe_display_connect: ?*const fn (?*anyopaque, ?*?*anyopaque) callconv(.c) c_int = null,
    wpe_display_get_settings: ?*const fn (?*anyopaque) callconv(.c) ?*anyopaque = null,
    wpe_settings_set_boolean: ?*const fn (?*anyopaque, [*:0]const u8, c_int, u32, ?*?*anyopaque) callconv(.c) c_int = null,
    webkit_web_view_get_type: ?*const fn () callconv(.c) usize = null,
    g_object_new: ?GObjectNewFn = null,
    webkit_web_view_get_wpe_view: ?*const fn (?*anyopaque) callconv(.c) ?*anyopaque = null,
    wpe_view_get_toplevel: ?*const fn (?*anyopaque) callconv(.c) ?*anyopaque = null,
    wpe_toplevel_resize: ?*const fn (?*anyopaque, c_int, c_int) callconv(.c) void = null,
    wpe_view_resized: ?*const fn (?*anyopaque, c_int, c_int) callconv(.c) void = null,
    wpe_view_map: ?*const fn (?*anyopaque) callconv(.c) void = null,
    wpe_view_unmap: ?*const fn (?*anyopaque) callconv(.c) void = null,
    wpe_view_set_visible: ?*const fn (?*anyopaque, c_int) callconv(.c) void = null,
    wpe_view_focus_in: ?*const fn (?*anyopaque) callconv(.c) void = null,
    wpe_view_focus_out: ?*const fn (?*anyopaque) callconv(.c) void = null,
    g_object_ref: ?*const fn (?*anyopaque) callconv(.c) ?*anyopaque = null,
    g_object_unref: ?*const fn (?*anyopaque) callconv(.c) void = null,
    webkit_web_view_load_uri: ?*const fn (?*anyopaque, [*:0]const u8) callconv(.c) void = null,
    wpe_view_event: ?*const fn (?*anyopaque, ?*anyopaque) callconv(.c) void = null,
    wpe_event_unref: ?*const fn (?*anyopaque) callconv(.c) void = null,
    wpe_event_pointer_move_new: ?*const fn (u32, ?*anyopaque, u32, u32, u32, f64, f64, f64, f64) callconv(.c) ?*anyopaque = null,
    wpe_event_pointer_button_new: ?*const fn (u32, ?*anyopaque, u32, u32, u32, u32, f64, f64, u32) callconv(.c) ?*anyopaque = null,
    wpe_event_scroll_new: ?*const fn (?*anyopaque, u32, u32, u32, f64, f64, c_int, c_int, f64, f64) callconv(.c) ?*anyopaque = null,
    wpe_event_keyboard_new: ?*const fn (u32, ?*anyopaque, u32, u32, u32, u32, u32) callconv(.c) ?*anyopaque = null,
    g_signal_connect_data: ?*const fn (
        instance: ?*anyopaque,
        detailed_signal: [*:0]const u8,
        c_handler: ?*const anyopaque,
        data: ?*anyopaque,
        destroy_data: ?*anyopaque,
        connect_flags: c_int,
    ) callconv(.c) c_ulong = null,
    g_signal_handler_disconnect: ?*const fn (instance: ?*anyopaque, handler_id: c_ulong) callconv(.c) void = null,
    webkit_web_view_get_settings: ?*const fn (?*anyopaque) callconv(.c) ?*anyopaque = null,
    webkit_settings_set_user_agent: ?*const fn (?*anyopaque, [*:0]const u8) callconv(.c) void = null,
    webkit_settings_set_enable_developer_extras: ?*const fn (?*anyopaque, c_int) callconv(.c) void = null,
    webkit_web_view_get_uri: ?*const fn (?*anyopaque) callconv(.c) ?[*:0]const u8 = null,
    webkit_web_view_get_title: ?*const fn (?*anyopaque) callconv(.c) ?[*:0]const u8 = null,
    webkit_web_view_reload: ?*const fn (?*anyopaque) callconv(.c) void = null,
    webkit_web_view_reload_bypass_cache: ?*const fn (?*anyopaque) callconv(.c) void = null,
    webkit_web_view_go_back: ?*const fn (?*anyopaque) callconv(.c) void = null,
    webkit_web_view_go_forward: ?*const fn (?*anyopaque) callconv(.c) void = null,
    webkit_web_view_can_go_back: ?*const fn (?*anyopaque) callconv(.c) c_int = null,
    webkit_web_view_can_go_forward: ?*const fn (?*anyopaque) callconv(.c) c_int = null,
    webkit_web_view_get_zoom_level: ?*const fn (?*anyopaque) callconv(.c) f64 = null,
    webkit_web_view_set_zoom_level: ?*const fn (?*anyopaque, f64) callconv(.c) void = null,
    webkit_network_session_get_default: ?*const fn () callconv(.c) ?*anyopaque = null,
    webkit_network_session_get_cookie_manager: ?*const fn (?*anyopaque) callconv(.c) ?*anyopaque = null,
    webkit_cookie_manager_set_persistent_storage: ?*const fn (?*anyopaque, [*:0]const u8, c_int) callconv(.c) void = null,
    webkit_cookie_manager_add_cookie: ?*const fn (?*anyopaque, ?*anyopaque, ?*anyopaque, ?*const anyopaque, ?*anyopaque) callconv(.c) void = null,
    soup_cookie_new: ?*const fn ([*:0]const u8, [*:0]const u8, [*:0]const u8, [*:0]const u8, i64) callconv(.c) ?*anyopaque = null,
    soup_cookie_set_secure: ?*const fn (?*anyopaque, c_int) callconv(.c) void = null,
    soup_cookie_set_http_only: ?*const fn (?*anyopaque, c_int) callconv(.c) void = null,
    soup_cookie_free: ?*const fn (?*anyopaque) callconv(.c) void = null,
    webkit_web_view_get_user_content_manager: ?*const fn (?*anyopaque) callconv(.c) ?*anyopaque = null,
    webkit_user_content_manager_remove_all_scripts: ?*const fn (?*anyopaque) callconv(.c) void = null,
    webkit_user_content_manager_remove_all_style_sheets: ?*const fn (?*anyopaque) callconv(.c) void = null,
    webkit_user_script_new: ?*const fn ([*:0]const u8, c_int, c_int, ?*const ?[*:0]const u8, ?*const ?[*:0]const u8) callconv(.c) ?*anyopaque = null,
    webkit_user_content_manager_add_script: ?*const fn (?*anyopaque, ?*anyopaque) callconv(.c) void = null,
    webkit_user_script_unref: ?*const fn (?*anyopaque) callconv(.c) void = null,
    webkit_user_style_sheet_new: ?*const fn ([*:0]const u8, c_int, c_int, ?*const ?[*:0]const u8, ?*const ?[*:0]const u8) callconv(.c) ?*anyopaque = null,
    webkit_user_content_manager_add_style_sheet: ?*const fn (?*anyopaque, ?*anyopaque) callconv(.c) void = null,
    webkit_user_style_sheet_unref: ?*const fn (?*anyopaque) callconv(.c) void = null,
    webkit_web_view_get_network_session: ?*const fn (?*anyopaque) callconv(.c) ?*anyopaque = null,
    webkit_network_session_get_website_data_manager: ?*const fn (?*anyopaque) callconv(.c) ?*anyopaque = null,
    webkit_website_data_manager_set_favicons_enabled: ?*const fn (?*anyopaque, c_int) callconv(.c) void = null,
    webkit_web_view_get_page_icons: ?*const fn (?*anyopaque) callconv(.c) ?*anyopaque = null,
    webkit_image_list_get_length: ?*const fn (?*anyopaque) callconv(.c) c_uint = null,
    webkit_image_list_get: ?*const fn (?*anyopaque, c_uint) callconv(.c) ?*anyopaque = null,
    webkit_image_list_unref: ?*const fn (?*anyopaque) callconv(.c) void = null,
    webkit_image_get_width: ?*const fn (?*anyopaque) callconv(.c) c_int = null,
    webkit_image_get_height: ?*const fn (?*anyopaque) callconv(.c) c_int = null,
    webkit_image_get_stride: ?*const fn (?*anyopaque) callconv(.c) c_int = null,
    webkit_image_as_bytes: ?*const fn (?*anyopaque) callconv(.c) ?*anyopaque = null,
    g_bytes_get_data: ?*const fn (?*anyopaque, ?*usize) callconv(.c) ?[*]const u8 = null,
    g_bytes_unref: ?*const fn (?*anyopaque) callconv(.c) void = null,
    webkit_download_set_destination: ?*const fn (?*anyopaque, [*:0]const u8) callconv(.c) void = null,
    webkit_download_get_request: ?*const fn (?*anyopaque) callconv(.c) ?*anyopaque = null,
    webkit_uri_request_get_uri: ?*const fn (?*anyopaque) callconv(.c) ?[*:0]const u8 = null,
    webkit_download_get_estimated_progress: ?*const fn (?*anyopaque) callconv(.c) f64 = null,
    webkit_download_get_received_data_length: ?*const fn (?*anyopaque) callconv(.c) u64 = null,
    webkit_download_cancel: ?*const fn (?*anyopaque) callconv(.c) void = null,
    webkit_web_context_get_type: ?*const fn () callconv(.c) usize = null,
    webkit_web_context_get_default: ?*const fn () callconv(.c) ?*anyopaque = null,
    webkit_web_context_set_cache_model: ?*const fn (?*anyopaque, c_int) callconv(.c) void = null,
    webkit_memory_pressure_settings_new: ?*const fn () callconv(.c) ?*anyopaque = null,
    webkit_memory_pressure_settings_free: ?*const fn (?*anyopaque) callconv(.c) void = null,
    webkit_memory_pressure_settings_set_memory_limit: ?*const fn (?*anyopaque, c_uint) callconv(.c) void = null,
    webkit_memory_pressure_settings_set_conservative_threshold: ?*const fn (?*anyopaque, f64) callconv(.c) void = null,
    webkit_memory_pressure_settings_set_strict_threshold: ?*const fn (?*anyopaque, f64) callconv(.c) void = null,
    webkit_memory_pressure_settings_set_kill_threshold: ?*const fn (?*anyopaque, f64) callconv(.c) void = null,
    webkit_memory_pressure_settings_set_poll_interval: ?*const fn (?*anyopaque, f64) callconv(.c) void = null,
    webkit_network_session_set_memory_pressure_settings: ?*const fn (?*anyopaque) callconv(.c) void = null,
    webkit_network_session_new_ephemeral: ?*const fn () callconv(.c) ?*anyopaque = null,
    webkit_navigation_action_get_request: ?*const fn (?*anyopaque) callconv(.c) ?*anyopaque = null,
    webkit_web_view_get_find_controller: ?*const fn (?*anyopaque) callconv(.c) ?*anyopaque = null,
    webkit_find_controller_search: ?*const fn (?*anyopaque, [*:0]const u8, u32, u32) callconv(.c) void = null,
    webkit_find_controller_search_next: ?*const fn (?*anyopaque) callconv(.c) void = null,
    webkit_find_controller_search_previous: ?*const fn (?*anyopaque) callconv(.c) void = null,
    webkit_find_controller_search_finish: ?*const fn (?*anyopaque) callconv(.c) void = null,
    webkit_file_chooser_request_get_select_multiple: ?*const fn (?*anyopaque) callconv(.c) c_int = null,
    webkit_file_chooser_request_select_files: ?*const fn (?*anyopaque, [*c]const [*c]const u8) callconv(.c) void = null,
    webkit_file_chooser_request_cancel: ?*const fn (?*anyopaque) callconv(.c) void = null,
    g_variant_type_new: ?*const fn ([*:0]const u8) callconv(.c) ?*anyopaque = null,
    g_variant_type_free: ?*const fn (?*anyopaque) callconv(.c) void = null,
    g_variant_builder_new: ?*const fn (?*anyopaque) callconv(.c) ?*anyopaque = null,
    g_variant_builder_add_value: ?*const fn (?*anyopaque, ?*anyopaque) callconv(.c) void = null,
    g_variant_builder_end: ?*const fn (?*anyopaque) callconv(.c) ?*anyopaque = null,
    g_variant_builder_unref: ?*const fn (?*anyopaque) callconv(.c) void = null,
    g_variant_new_string: ?*const fn ([*:0]const u8) callconv(.c) ?*anyopaque = null,
    g_variant_new_boolean: ?*const fn (c_int) callconv(.c) ?*anyopaque = null,
    g_variant_new_variant: ?*const fn (?*anyopaque) callconv(.c) ?*anyopaque = null,
    g_variant_new_dict_entry: ?*const fn (?*anyopaque, ?*anyopaque) callconv(.c) ?*anyopaque = null,
    g_variant_new_tuple: ?*const fn ([*]const ?*anyopaque, usize) callconv(.c) ?*anyopaque = null,
    g_variant_unref: ?*const fn (?*anyopaque) callconv(.c) void = null,
    g_variant_n_children: ?*const fn (?*anyopaque) callconv(.c) usize = null,
    g_variant_get_child_value: ?*const fn (?*anyopaque, usize) callconv(.c) ?*anyopaque = null,
    g_variant_get_uint32: ?*const fn (?*anyopaque) callconv(.c) u32 = null,
    g_variant_lookup_value: ?*const fn (?*anyopaque, [*:0]const u8, ?*anyopaque) callconv(.c) ?*anyopaque = null,
    g_variant_get_string: ?*const fn (?*anyopaque, ?*usize) callconv(.c) ?[*:0]const u8 = null,
    g_filename_from_uri: ?*const fn ([*:0]const u8, ?*?[*:0]u8, ?*?*GError) callconv(.c) ?[*:0]u8 = null,
    g_free: ?*const fn (?*anyopaque) callconv(.c) void = null,
    g_error_free: ?*const fn (?*GError) callconv(.c) void = null,
    g_bus_get_sync: ?*const fn (c_int, ?*anyopaque, ?*?*GError) callconv(.c) ?*anyopaque = null,
    g_dbus_connection_get_unique_name: ?*const fn (?*anyopaque) callconv(.c) ?[*:0]const u8 = null,
    g_dbus_connection_signal_subscribe: ?*const fn (?*anyopaque, ?[*:0]const u8, ?[*:0]const u8, ?[*:0]const u8, ?[*:0]const u8, ?[*:0]const u8, u32, ?*const anyopaque, ?*anyopaque, ?*const anyopaque) callconv(.c) u32 = null,
    g_dbus_connection_signal_unsubscribe: ?*const fn (?*anyopaque, u32) callconv(.c) void = null,
    g_dbus_connection_call: ?*const fn (?*anyopaque, ?[*:0]const u8, [*:0]const u8, [*:0]const u8, [*:0]const u8, ?*anyopaque, ?*anyopaque, u32, c_int, ?*anyopaque, ?*const anyopaque, ?*anyopaque) callconv(.c) void = null,
    g_dbus_connection_call_finish: ?*const fn (?*anyopaque, ?*anyopaque, ?*?*GError) callconv(.c) ?*anyopaque = null,
};

var soup_lib: ?std.DynLib = null;

// Intentionally kept loaded for the process lifetime: GLib/GType registers static
// types and class structs that cannot be safely unloaded via dlclose().
var wpe_lib: ?std.DynLib = null;
var gobject_lib: ?std.DynLib = null;
var glib_lib: ?std.DynLib = null;
var gio_lib: ?std.DynLib = null;
var syms: WpeSymbols = .{};

// WebKitCacheModel enum (WebKitWebContext.h):
// 0 = WEBKIT_CACHE_MODEL_DOCUMENT_VIEWER
// 1 = WEBKIT_CACHE_MODEL_WEB_BROWSER
// 2 = WEBKIT_CACHE_MODEL_DOCUMENT_BROWSER
const WEBKIT_CACHE_MODEL_DOCUMENT_BROWSER: c_int = 2;

pub const MAX_TAB_VIEWS: usize = 32;

pub const TabWebView = struct {
    in_use: bool = false,
    tab_id: u32 = 0,
    is_private: bool = false,
    web_view: ?*anyopaque = null,
    wpe_view: ?*anyopaque = null,
    toplevel: ?*anyopaque = null,
    child_surface: ?*anyopaque = null,
    subsurface: ?*anyopaque = null,
    signal_handler_ids: [8]c_ulong = .{ 0, 0, 0, 0, 0, 0, 0, 0 },
    visible: bool = false,
    pending_first_commit: bool = false,
    has_loaded: bool = false,
    last_w: u32 = 0,
    last_h: u32 = 0,
    last_x: i32 = 0,
    last_y: i32 = 0,
};

// Backwards-compatible pointer to the currently active TabWebView's WebKitWebView.
pub var global_web_view: ?*anyopaque = null;

var tab_views: [MAX_TAB_VIEWS]TabWebView = [_]TabWebView{.{}} ** MAX_TAB_VIEWS;
var active_tab_id: u32 = 0;
var active_subsurface_allowed: bool = false;

// Shared process-wide Wayland + WPE + WebKit handles
var wl_display_handle: ?*anyopaque = null;
var wl_compositor_handle: ?*anyopaque = null;
var wl_subcompositor_handle: ?*anyopaque = null;
var parent_surface_handle: ?*anyopaque = null;
var wpe_display: ?*anyopaque = null;
var web_context: ?*anyopaque = null;
var owns_web_context: bool = false;
var network_session: ?*anyopaque = null;
var ephemeral_network_session: ?*anyopaque = null;
var download_started_handler_id: c_ulong = 0;
var default_vp_x: i32 = 260;
var default_vp_y: i32 = 0;
var default_vp_w: u32 = 1020;
var default_vp_h: u32 = 800;
var initialized: bool = false;

fn findTabView(tab_id: u32) ?*TabWebView {
    if (tab_id == 0) return null;
    for (&tab_views) |*tv| {
        if (tv.in_use and tv.tab_id == tab_id) return tv;
    }
    return null;
}

fn findActiveTabView() ?*TabWebView {
    if (active_tab_id != 0) {
        if (findTabView(active_tab_id)) |tv| return tv;
    }
    return null;
}

fn decodeTabId(user_data: ?*anyopaque) u32 {
    if (user_data) |ptr| {
        const raw = @intFromPtr(ptr);
        if (raw > 0 and raw <= std.math.maxInt(u32)) {
            return @intCast(raw);
        }
    }
    return active_tab_id;
}

pub fn tabHasLoaded(tab_id: u32) bool {
    if (findTabView(tab_id)) |tv| {
        return tv.has_loaded;
    }
    return false;
}

pub fn isInitialized() bool {
    return initialized;
}

pub fn getActiveTabId() u32 {
    return active_tab_id;
}

fn openWpeLibrary() !std.DynLib {
    // 1. Check explicit environment override
    if (std.c.getenv("ZAWRA_WPE_LIB_PATH")) |env_path| {
        if (std.DynLib.open(std.mem.span(env_path))) |lib| return lib else |_| {}
    }
    if (std.c.getenv("WPE_PATH")) |wpe_path| {
        if (std.DynLib.open(std.mem.span(wpe_path))) |lib| return lib else |_| {}
    }

    // 2. Known local build directories
    const fallbacks = [_][]const u8{
        "/home/intro/spectre-enviroment/browser/zawra-browser/webkit/build/lib/libWPEWebKit-2.0.so",
        "libWPEWebKit-2.0.so",
        "libWPEWebKit-2.0.so.1",
        "/usr/lib/libWPEWebKit-2.0.so",
        "/usr/lib64/libWPEWebKit-2.0.so",
        "/usr/lib/x86_64-linux-gnu/libWPEWebKit-2.0.so",
    };

    for (fallbacks) |path| {
        if (std.DynLib.open(path)) |lib| {
            return lib;
        } else |_| {}
    }

    return error.WpeLibraryNotFound;
}

fn appendCrashLog(process_name: []const u8, reason: []const u8) void {
    const home_dir: []const u8 = if (std.c.getenv("HOME")) |h| std.mem.span(h) else "/home/intro";
    var log_path_buf: [256]u8 = undefined;
    const log_path = std.fmt.bufPrintZ(&log_path_buf, "{s}/.zawra/crash.log", .{home_dir}) catch return;

    const file = std.c.fopen(log_path.ptr, "a") orelse return;
    defer _ = std.c.fclose(file);

    var line_buf: [256]u8 = undefined;
    const line = std.fmt.bufPrint(&line_buf, "[CRASH] Process: {s} | Reason: {s}\n", .{
        process_name, reason,
    }) catch return;

    _ = std.c.fwrite(line.ptr, 1, line.len, file);
}

pub const GError = extern struct {
    domain: u32,
    code: c_int,
    message: ?[*:0]const u8,
};

fn onWebProcessTerminated(
    _: ?*anyopaque,
    reason: c_int,
    user_data: ?*anyopaque,
) callconv(.c) void {
    const tab_id = decodeTabId(user_data);
    // WebKit 2.54 WebKitWebProcessTerminationReason:
    // 0 = WEBKIT_WEB_PROCESS_CRASHED
    // 1 = WEBKIT_WEB_PROCESS_EXCEEDED_MEMORY_LIMIT
    // 2 = WEBKIT_WEB_PROCESS_TERMINATED_BY_API
    if (reason == 2) {
        std.debug.print("[ZAWRA-WPE] Web process terminated for tab {d}: WEBKIT_WEB_PROCESS_TERMINATED_BY_API (2).\n", .{tab_id});
        return;
    }

    const reason_str: []const u8 = switch (reason) {
        0 => "WEBKIT_WEB_PROCESS_CRASHED (Abnormal signal, abort, or GPF)",
        1 => "WEBKIT_WEB_PROCESS_EXCEEDED_MEMORY_LIMIT (OOM)",
        else => "UNKNOWN_TERMINATION_REASON",
    };

    std.debug.print(
        "\n" ++
        "╔═════════════════════════════════════════════════════════════════════╗\n" ++
        "║ [ZAWRA-CRASH] WebKit Child Process Terminated!                      ║\n" ++
        "║   Process : WPEWebProcess (tab_id={d:<32})║\n" ++
        "║   Reason  : {s:<48}║\n" ++
        "║   Code    : {d:<48}║\n" ++
        "║   LogFile : ~/.zawra/crash.log                                      ║\n" ++
        "╚═════════════════════════════════════════════════════════════════════╝\n",
        .{ tab_id, reason_str, reason },
    );

    appendCrashLog("WPEWebProcess", reason_str);
}

const ExitPacket = extern struct {
    pid: u32,
    status: u32,
};

extern "c" fn hajr_get_supervisor_status_fd(process_type: u32) callconv(.c) c_int;

fn mock_hajr_get_supervisor_status_fd(_: u32) callconv(.c) c_int {
    return -1;
}

const getSupervisorStatusFd = if (builtin.is_test) mock_hajr_get_supervisor_status_fd else hajr_get_supervisor_status_fd;

pub fn checkSupervisorStatus() void {
    const fd = getSupervisorStatusFd(0); // 0 = web process
    if (fd < 0) return;

    var pfd = [_]std.os.linux.pollfd{.{
        .fd = fd,
        .events = std.os.linux.POLL.IN | std.os.linux.POLL.HUP | std.os.linux.POLL.ERR,
        .revents = 0,
    }};
    const poll_res = std.os.linux.syscall3(.poll, @intFromPtr(&pfd), 1, 0);
    if (poll_res > 0 and (pfd[0].revents & (std.os.linux.POLL.IN | std.os.linux.POLL.HUP)) != 0) {
        var packet: ExitPacket = undefined;
        const n = std.os.linux.syscall3(.read, @as(usize, @intCast(fd)), @intFromPtr(&packet), @sizeOf(ExitPacket));
        if (@as(isize, @bitCast(n)) == @sizeOf(ExitPacket)) {
            if (std.posix.W.IFSIGNALED(packet.status)) {
                const sig = @intFromEnum(std.posix.W.TERMSIG(packet.status));
                const sig_name: []const u8 = switch (sig) {
                    31 => "SIGSYS (Seccomp policy denial)",
                    11 => "SIGSEGV (Segmentation fault)",
                    6 => "SIGABRT (Abort / Assertion failure)",
                    9 => "SIGKILL (Killed)",
                    else => "SIGNAL",
                };
                std.debug.print(
                    "\n" ++
                    "╔═════════════════════════════════════════════════════════════════════╗\n" ++
                    "║ [HAJR-SUPERVISOR] WebKit Child Process Terminated by Signal!        ║\n" ++
                    "║   Process : WPEWebProcess (PID {d:<39})║\n" ++
                    "║   Signal  : {d:<4} ({s:<42})║\n" ++
                    "║   LogFile : ~/.zawra/crash.log                                      ║\n" ++
                    "╚═════════════════════════════════════════════════════════════════════╝\n",
                    .{ packet.pid, sig, sig_name },
                );
                var reason_buf: [128]u8 = undefined;
                const reason = std.fmt.bufPrint(&reason_buf, "Terminated by signal {d} ({s})", .{ sig, sig_name }) catch "Signal termination";
                appendCrashLog("WPEWebProcess", reason);
            } else if (std.posix.W.IFEXITED(packet.status)) {
                const code = std.posix.W.EXITSTATUS(packet.status);
                if (code != 0) {
                    std.debug.print("[HAJR-SUPERVISOR] WPEWebProcess exited with error code {d}\n", .{code});
                    var reason_buf: [128]u8 = undefined;
                    const reason = std.fmt.bufPrint(&reason_buf, "Exited with code {d}", .{code}) catch "Non-zero exit";
                    appendCrashLog("WPEWebProcess", reason);
                }
            }
        }
    }
}

fn onLoadFailed(
    _: ?*anyopaque,
    load_event: c_int,
    failing_uri: ?[*:0]const u8,
    gerror: ?*const GError,
    user_data: ?*anyopaque,
) callconv(.c) c_int {
    _ = load_event;
    const tab_id = decodeTabId(user_data);
    if (findTabView(tab_id)) |tv| {
        tv.pending_first_commit = false;
    }
    const uri_str = if (failing_uri) |u| std.mem.span(u) else "<unknown-uri>";
    const err_msg = if (gerror) |ge| if (ge.message) |m| std.mem.span(m) else "No error message" else "No GError info";
    const err_code = if (gerror) |ge| ge.code else 0;

    std.debug.print(
        "\n[ZAWRA-LOAD-FAIL] Failed to load URL: '{s}'\n" ++
        "  Error code: {d}\n" ++
        "  Reason:     {s}\n",
        .{ uri_str, err_code, err_msg },
    );
    return 0; // Return FALSE to allow default handling
}

pub const MetadataCallback = *const fn (tab_id: u32, maybe_uri: ?[]const u8, maybe_title: ?[]const u8) void;
var metadata_callback: ?MetadataCallback = null;

pub fn setMetadataCallback(cb: ?MetadataCallback) void {
    metadata_callback = cb;
}

pub const FaviconCallback = *const fn (tab_id: u32, page_uri: []const u8, rgba_32x32: *const [32 * 32 * 4]u8) void;
var favicon_callback: ?FaviconCallback = null;

pub fn setFaviconCallback(cb: ?FaviconCallback) void {
    favicon_callback = cb;
}

pub const DownloadEventKind = enum(u8) {
    started = 0,
    destination_decided = 1,
    progress = 2,
    finished = 3,
    failed = 4,
};

pub const DownloadEvent = struct {
    id: u64,
    kind: DownloadEventKind,
    url: []const u8,
    filename: []const u8,
    dest_path: []const u8,
    received_bytes: u64,
    progress: f64,
};

pub const DownloadCallback = *const fn (event: DownloadEvent) void;
var download_callback: ?DownloadCallback = null;

pub fn setDownloadCallback(cb: ?DownloadCallback) void {
    download_callback = cb;
}

pub const NewTabCallback = *const fn (url: []const u8, is_private: bool) void;
var new_tab_callback: ?NewTabCallback = null;

pub fn setNewTabCallback(cb: ?NewTabCallback) void {
    new_tab_callback = cb;
}

fn onCreateNewView(
    view: ?*anyopaque,
    navigation_action: ?*anyopaque,
    user_data: ?*anyopaque,
) callconv(.c) ?*anyopaque {
    _ = view;
    const nav_action = navigation_action orelse return null;
    const get_req = syms.webkit_navigation_action_get_request orelse return null;
    const get_uri = syms.webkit_uri_request_get_uri orelse return null;
    const req = get_req(nav_action) orelse return null;
    const c_uri = get_uri(req) orelse return null;
    const uri = std.mem.span(c_uri);
    if (uri.len == 0) return null;

    const tab_id = decodeTabId(user_data);
    const is_private = if (findTabView(tab_id)) |tv| tv.is_private else false;
    if (new_tab_callback) |cb| {
        cb(uri, is_private);
    }
    return null;
}

const G_BUS_TYPE_SESSION: c_int = 2;
const G_DBUS_SIGNAL_FLAGS_NONE: u32 = 0;
const G_DBUS_CALL_FLAGS_NONE: u32 = 0;
const G_DBUS_TIMEOUT_DEFAULT: c_int = -1;

const FileChooserPortalCtx = struct {
    conn: ?*anyopaque = null,
    request: ?*anyopaque = null,
    sub_id: u32 = 0,
    completed: bool = false,
    call_finished: bool = false,
};

var file_chooser_token_counter: u64 = 0;

fn hexNibble(ch: u8) ?u8 {
    if (ch >= '0' and ch <= '9') return ch - '0';
    if (ch >= 'a' and ch <= 'f') return ch - 'a' + 10;
    if (ch >= 'A' and ch <= 'F') return ch - 'A' + 10;
    return null;
}

pub fn sanitizeDbusUniqueName(unique_name: []const u8, out_buf: []u8) []const u8 {
    if (out_buf.len == 0) return "";
    var src = unique_name;
    if (src.len > 0 and src[0] == ':') {
        src = src[1..];
    }
    const copy_len = @min(src.len, out_buf.len);
    for (src[0..copy_len], 0..) |ch, i| {
        out_buf[i] = if (ch == '.') '_' else ch;
    }
    return out_buf[0..copy_len];
}

pub fn percentDecodeFileUri(allocator: std.mem.Allocator, uri: []const u8) ![:0]u8 {
    var path_part = uri;
    if (std.mem.startsWith(u8, path_part, "file://localhost/")) {
        path_part = path_part["file://localhost".len..];
    } else if (std.mem.startsWith(u8, path_part, "file://")) {
        path_part = path_part["file://".len..];
    }

    var out = try allocator.allocSentinel(u8, path_part.len, 0);
    errdefer allocator.free(out);

    var r: usize = 0;
    var w: usize = 0;
    while (r < path_part.len) {
        if (path_part[r] == '%' and r + 2 < path_part.len) {
            if (hexNibble(path_part[r + 1])) |hi| {
                if (hexNibble(path_part[r + 2])) |lo| {
                    out[w] = (hi << 4) | lo;
                    w += 1;
                    r += 3;
                    continue;
                }
            }
        }
        out[w] = path_part[r];
        w += 1;
        r += 1;
    }
    out[w] = 0;
    if (w == path_part.len) {
        return out;
    }
    const shrunk = try allocator.dupeZ(u8, out[0..w]);
    allocator.free(out);
    return shrunk;
}

fn cancelAndUnrefFileChooser(request: ?*anyopaque) void {
    const req = request orelse return;
    if (syms.webkit_file_chooser_request_cancel) |cancel_fn| {
        cancel_fn(req);
    }
    if (syms.g_object_unref) |unref_fn| {
        unref_fn(req);
    }
}

fn finishFileChooserCtx(ctx: *FileChooserPortalCtx, cancel_if_pending: bool) void {
    if (!ctx.completed) {
        ctx.completed = true;
        if (ctx.sub_id != 0) {
            if (ctx.conn) |conn| {
                if (syms.g_dbus_connection_signal_unsubscribe) |unsub_fn| {
                    unsub_fn(conn, ctx.sub_id);
                }
            }
            ctx.sub_id = 0;
        }
        if (ctx.request) |req| {
            if (cancel_if_pending) {
                if (syms.webkit_file_chooser_request_cancel) |cancel_fn| {
                    cancel_fn(req);
                }
            }
            if (syms.g_object_unref) |unref_fn| {
                unref_fn(req);
            }
            ctx.request = null;
        }
    }

    if (ctx.completed and ctx.call_finished) {
        if (ctx.conn) |conn| {
            if (syms.g_object_unref) |unref_fn| {
                unref_fn(conn);
            }
            ctx.conn = null;
        }
        std.heap.c_allocator.destroy(ctx);
    }
}

fn selectFilesFromPortalResponse(request: *anyopaque, parameters: *anyopaque) bool {
    const n_children_fn = syms.g_variant_n_children orelse return false;
    const get_child_fn = syms.g_variant_get_child_value orelse return false;
    const get_u32_fn = syms.g_variant_get_uint32 orelse return false;
    const lookup_val_fn = syms.g_variant_lookup_value orelse return false;
    const get_str_fn = syms.g_variant_get_string orelse return false;
    const unref_var_fn = syms.g_variant_unref orelse return false;
    const select_files_fn = syms.webkit_file_chooser_request_select_files orelse return false;

    if (n_children_fn(parameters) < 2) return false;

    const resp_var = get_child_fn(parameters, 0) orelse return false;
    defer unref_var_fn(resp_var);
    const response_code = get_u32_fn(resp_var);
    if (response_code != 0) return false;

    const results_var = get_child_fn(parameters, 1) orelse return false;
    defer unref_var_fn(results_var);

    var as_type: ?*anyopaque = null;
    if (syms.g_variant_type_new) |type_new_fn| {
        as_type = type_new_fn("as");
    }
    defer if (as_type) |t| {
        if (syms.g_variant_type_free) |type_free_fn| type_free_fn(t);
    };

    const uris_var = lookup_val_fn(results_var, "uris", as_type) orelse return false;
    defer unref_var_fn(uris_var);

    const uri_count = n_children_fn(uris_var);
    if (uri_count == 0) return false;

    const allocator = std.heap.c_allocator;
    const c_files = allocator.alloc([*c]const u8, uri_count + 1) catch |err| {
        std.debug.print("[ZAWRA-PORTAL] Failed to allocate file list: {}\n", .{err});
        return false;
    };
    @memset(c_files, null);

    const owned_paths = allocator.alloc(?[:0]u8, uri_count) catch |err| {
        std.debug.print("[ZAWRA-PORTAL] Failed to allocate owned paths: {}\n", .{err});
        allocator.free(c_files);
        return false;
    };
    @memset(owned_paths, null);
    defer {
        for (owned_paths) |maybe_path| {
            if (maybe_path) |p| allocator.free(p);
        }
        allocator.free(owned_paths);
        allocator.free(c_files);
    }

    var out_count: usize = 0;
    var i: usize = 0;
    while (i < uri_count) : (i += 1) {
        const uri_item = get_child_fn(uris_var, i) orelse continue;
        defer unref_var_fn(uri_item);

        const c_uri = get_str_fn(uri_item, null) orelse continue;
        var converted: ?[:0]u8 = null;

        if (syms.g_filename_from_uri) |from_uri_fn| {
            var ferr: ?*GError = null;
            if (from_uri_fn(c_uri, null, &ferr)) |g_path| {
                defer if (syms.g_free) |free_fn| free_fn(g_path);
                converted = allocator.dupeZ(u8, std.mem.span(g_path)) catch |err| blk: {
                    std.debug.print("[ZAWRA-PORTAL] Failed to copy path: {}\n", .{err});
                    break :blk null;
                };
            } else {
                if (ferr) |e| {
                    if (syms.g_error_free) |efree| efree(e);
                }
            }
        }

        if (converted == null) {
            converted = percentDecodeFileUri(allocator, std.mem.span(c_uri)) catch |err| blk: {
                std.debug.print("[ZAWRA-PORTAL] Failed to percent-decode URI: {}\n", .{err});
                break :blk null;
            };
        }

        if (converted) |path_z| {
            std.debug.print("[ZAWRA-PORTAL] selected file: {s}\n", .{path_z});
            owned_paths[out_count] = path_z;
            c_files[out_count] = path_z.ptr;
            out_count += 1;
        }
    }

    if (out_count == 0) return false;
    c_files[out_count] = null;
    select_files_fn(request, c_files.ptr);
    return true;
}

fn onPortalFileChooserResponse(
    _: ?*anyopaque,
    _: ?[*:0]const u8,
    _: ?[*:0]const u8,
    _: ?[*:0]const u8,
    _: ?[*:0]const u8,
    parameters: ?*anyopaque,
    user_data: ?*anyopaque,
) callconv(.c) void {
    const raw_ctx = user_data orelse return;
    const ctx: *FileChooserPortalCtx = @ptrCast(@alignCast(raw_ctx));
    if (ctx.completed) return;

    var selected = false;
    if (ctx.request) |req| {
        if (parameters) |params| {
            selected = selectFilesFromPortalResponse(req, params);
        }
    }
    finishFileChooserCtx(ctx, !selected);
}

fn onPortalOpenFileReply(
    source_object: ?*anyopaque,
    res: ?*anyopaque,
    user_data: ?*anyopaque,
) callconv(.c) void {
    const raw_ctx = user_data orelse return;
    const ctx: *FileChooserPortalCtx = @ptrCast(@alignCast(raw_ctx));
    ctx.call_finished = true;

    const conn = source_object orelse ctx.conn;
    var call_ok = false;
    if (conn) |c| {
        if (syms.g_dbus_connection_call_finish) |finish_fn| {
            var gerr: ?*GError = null;
            if (finish_fn(c, res, &gerr)) |reply_var| {
                if (syms.g_variant_unref) |unref_var| unref_var(reply_var);
                call_ok = true;
            } else {
                if (gerr) |e| {
                    const msg = if (e.message) |m| std.mem.span(m) else "Unknown GDBus error";
                    std.debug.print("[ZAWRA-PORTAL] FileChooser.OpenFile call failed: {s}\n", .{msg});
                    if (syms.g_error_free) |efree| efree(e);
                }
            }
        }
    }

    if (!call_ok) {
        finishFileChooserCtx(ctx, true);
    } else if (ctx.completed) {
        finishFileChooserCtx(ctx, false);
    }
}

fn buildOpenFileParams(handle_token: [*:0]const u8, select_multiple: bool) ?*anyopaque {
    const type_new_fn = syms.g_variant_type_new orelse return null;
    const type_free_fn = syms.g_variant_type_free orelse return null;
    const builder_new_fn = syms.g_variant_builder_new orelse return null;
    const builder_add_fn = syms.g_variant_builder_add_value orelse return null;
    const builder_end_fn = syms.g_variant_builder_end orelse return null;
    const builder_unref_fn = syms.g_variant_builder_unref orelse return null;
    const new_str_fn = syms.g_variant_new_string orelse return null;
    const new_bool_fn = syms.g_variant_new_boolean orelse return null;
    const new_var_fn = syms.g_variant_new_variant orelse return null;
    const new_dict_fn = syms.g_variant_new_dict_entry orelse return null;
    const new_tuple_fn = syms.g_variant_new_tuple orelse return null;
    const unref_var_fn = syms.g_variant_unref orelse return null;

    const dict_type = type_new_fn("a{sv}") orelse return null;
    defer type_free_fn(dict_type);

    const builder = builder_new_fn(dict_type) orelse return null;
    defer builder_unref_fn(builder);

    const k_token = new_str_fn("handle_token") orelse return null;
    const v_token_raw = new_str_fn(handle_token) orelse {
        unref_var_fn(k_token);
        return null;
    };
    const v_token = new_var_fn(v_token_raw) orelse {
        unref_var_fn(v_token_raw);
        unref_var_fn(k_token);
        return null;
    };
    const e_token = new_dict_fn(k_token, v_token) orelse {
        unref_var_fn(v_token);
        unref_var_fn(k_token);
        return null;
    };
    builder_add_fn(builder, e_token);

    const k_mult = new_str_fn("multiple") orelse return null;
    const v_mult_raw = new_bool_fn(if (select_multiple) 1 else 0) orelse {
        unref_var_fn(k_mult);
        return null;
    };
    const v_mult = new_var_fn(v_mult_raw) orelse {
        unref_var_fn(v_mult_raw);
        unref_var_fn(k_mult);
        return null;
    };
    const e_mult = new_dict_fn(k_mult, v_mult) orelse {
        unref_var_fn(v_mult);
        unref_var_fn(k_mult);
        return null;
    };
    builder_add_fn(builder, e_mult);

    const options_dict = builder_end_fn(builder) orelse return null;
    const parent_window = new_str_fn("") orelse {
        unref_var_fn(options_dict);
        return null;
    };
    const title = new_str_fn("Select File") orelse {
        unref_var_fn(parent_window);
        unref_var_fn(options_dict);
        return null;
    };

    const children = [_]?*anyopaque{ parent_window, title, options_dict };
    const tuple = new_tuple_fn(&children, children.len) orelse {
        unref_var_fn(title);
        unref_var_fn(parent_window);
        unref_var_fn(options_dict);
        return null;
    };
    return tuple;
}

fn onRunFileChooser(
    _: ?*anyopaque,
    request_ptr: ?*anyopaque,
    _: ?*anyopaque,
) callconv(.c) c_int {
    const req = request_ptr orelse return 0;
    const ref_fn = syms.g_object_ref orelse return 0;
    _ = ref_fn(req);

    const bus_get_fn = syms.g_bus_get_sync orelse {
        cancelAndUnrefFileChooser(req);
        return 1;
    };
    const get_unique_fn = syms.g_dbus_connection_get_unique_name orelse {
        cancelAndUnrefFileChooser(req);
        return 1;
    };
    const sub_fn = syms.g_dbus_connection_signal_subscribe orelse {
        cancelAndUnrefFileChooser(req);
        return 1;
    };
    const call_fn = syms.g_dbus_connection_call orelse {
        cancelAndUnrefFileChooser(req);
        return 1;
    };

    var bus_err: ?*GError = null;
    const conn = bus_get_fn(G_BUS_TYPE_SESSION, null, &bus_err) orelse {
        if (bus_err) |e| {
            const msg = if (e.message) |m| std.mem.span(m) else "Session bus unavailable";
            std.debug.print("[ZAWRA-PORTAL] g_bus_get_sync failed: {s}\n", .{msg});
            if (syms.g_error_free) |efree| efree(e);
        }
        cancelAndUnrefFileChooser(req);
        return 1;
    };

    const unique_c = get_unique_fn(conn) orelse {
        if (syms.g_object_unref) |unref_fn| unref_fn(conn);
        cancelAndUnrefFileChooser(req);
        return 1;
    };
    var sender_buf: [128]u8 = undefined;
    const sanitized_sender = sanitizeDbusUniqueName(std.mem.span(unique_c), &sender_buf);
    if (sanitized_sender.len == 0) {
        if (syms.g_object_unref) |unref_fn| unref_fn(conn);
        cancelAndUnrefFileChooser(req);
        return 1;
    }

    file_chooser_token_counter +%= 1;
    var token_buf: [64]u8 = undefined;
    const token_z = std.fmt.bufPrintZ(&token_buf, "zawra_fc_{d}", .{file_chooser_token_counter}) catch |err| {
        std.debug.print("[ZAWRA-PORTAL] Failed to format handle token: {}\n", .{err});
        if (syms.g_object_unref) |unref_fn| unref_fn(conn);
        cancelAndUnrefFileChooser(req);
        return 1;
    };

    var req_path_buf: [256]u8 = undefined;
    const req_path_z = std.fmt.bufPrintZ(
        &req_path_buf,
        "/org/freedesktop/portal/desktop/request/{s}/{s}",
        .{ sanitized_sender, token_z },
    ) catch |err| {
        std.debug.print("[ZAWRA-PORTAL] Failed to format request path: {}\n", .{err});
        if (syms.g_object_unref) |unref_fn| unref_fn(conn);
        cancelAndUnrefFileChooser(req);
        return 1;
    };

    const select_multiple = if (syms.webkit_file_chooser_request_get_select_multiple) |mult_fn|
        (mult_fn(req) != 0)
    else
        false;

    const params = buildOpenFileParams(token_z.ptr, select_multiple) orelse {
        if (syms.g_object_unref) |unref_fn| unref_fn(conn);
        cancelAndUnrefFileChooser(req);
        return 1;
    };

    const ctx = std.heap.c_allocator.create(FileChooserPortalCtx) catch |err| {
        std.debug.print("[ZAWRA-PORTAL] Failed to allocate portal context: {}\n", .{err});
        if (syms.g_variant_unref) |unref_var| unref_var(params);
        if (syms.g_object_unref) |unref_fn| unref_fn(conn);
        cancelAndUnrefFileChooser(req);
        return 1;
    };
    ctx.* = .{
        .conn = conn,
        .request = req,
        .sub_id = 0,
        .completed = false,
        .call_finished = false,
    };

    // Subscribe to org.freedesktop.portal.Request::Response BEFORE calling OpenFile
    ctx.sub_id = sub_fn(
        conn,
        "org.freedesktop.portal.Desktop",
        "org.freedesktop.portal.Request",
        "Response",
        req_path_z.ptr,
        null,
        G_DBUS_SIGNAL_FLAGS_NONE,
        @ptrCast(&onPortalFileChooserResponse),
        ctx,
        null,
    );
    if (ctx.sub_id == 0) {
        if (syms.g_variant_unref) |unref_var| unref_var(params);
        ctx.call_finished = true;
        finishFileChooserCtx(ctx, true);
        return 1;
    }

    call_fn(
        conn,
        "org.freedesktop.portal.Desktop",
        "/org/freedesktop/portal/desktop",
        "org.freedesktop.portal.FileChooser",
        "OpenFile",
        params,
        null,
        G_DBUS_CALL_FLAGS_NONE,
        G_DBUS_TIMEOUT_DEFAULT,
        null,
        @ptrCast(&onPortalOpenFileReply),
        ctx,
    );
    return 1;
}

pub fn sanitizeFilename(suggested: []const u8, out_buf: []u8) []const u8 {
    if (out_buf.len == 0) return "";
    // Take only the trailing path component after '/' or '\'
    var base = suggested;
    if (std.mem.lastIndexOfAny(u8, base, "/\\")) |sep_idx| {
        base = base[sep_idx + 1 ..];
    }
    base = std.mem.trim(u8, base, " \t\r\n");

    var out_len: usize = 0;
    var i: usize = 0;
    while (i < base.len and out_len < out_buf.len) {
        if (i + 1 < base.len and base[i] == '.' and base[i + 1] == '.') {
            i += 2;
            continue;
        }
        const ch = base[i];
        i += 1;
        if (ch == '/' or ch == '\\' or ch == 0 or ch < 0x20) continue;
        out_buf[out_len] = ch;
        out_len += 1;
    }

    const cleaned = std.mem.trim(u8, out_buf[0..out_len], " .");
    if (cleaned.len == 0) {
        const fallback = "download";
        const copy_len = @min(fallback.len, out_buf.len);
        @memcpy(out_buf[0..copy_len], fallback[0..copy_len]);
        return out_buf[0..copy_len];
    }
    if (cleaned.ptr != out_buf.ptr) {
        std.mem.copyForwards(u8, out_buf[0..cleaned.len], cleaned);
    }
    return out_buf[0..cleaned.len];
}

fn getDownloadUri(download: ?*anyopaque) []const u8 {
    const dl = download orelse return "";
    const get_req = syms.webkit_download_get_request orelse return "";
    const get_uri = syms.webkit_uri_request_get_uri orelse return "";
    const req = get_req(dl) orelse return "";
    if (get_uri(req)) |u| {
        return std.mem.span(u);
    }
    return "";
}

fn onDownloadDecideDestination(
    download: ?*anyopaque,
    suggested_filename: ?[*:0]const u8,
    _: ?*anyopaque,
) callconv(.c) c_int {
    const dl = download orelse return 0;
    const raw_name = if (suggested_filename) |sf| std.mem.span(sf) else "";

    var safe_name_buf: [256]u8 = undefined;
    const safe_name = sanitizeFilename(raw_name, &safe_name_buf);

    const home_dir: []const u8 = if (std.c.getenv("HOME")) |h| std.mem.span(h) else "/tmp";
    var dir_buf: [512]u8 = undefined;
    const downloads_dir_z = std.fmt.bufPrintZ(&dir_buf, "{s}/Downloads", .{home_dir}) catch return 0;
    _ = std.c.mkdir(downloads_dir_z.ptr, 0o755);

    var dest_buf: [1024]u8 = undefined;
    const dest_z = std.fmt.bufPrintZ(&dest_buf, "{s}/{s}", .{ downloads_dir_z, safe_name }) catch return 0;

    if (syms.webkit_download_set_destination) |set_dest| {
        set_dest(dl, dest_z.ptr);
    }

    if (download_callback) |cb| {
        cb(DownloadEvent{
            .id = @intFromPtr(dl),
            .kind = .destination_decided,
            .url = getDownloadUri(dl),
            .filename = safe_name,
            .dest_path = dest_z,
            .received_bytes = if (syms.webkit_download_get_received_data_length) |f| f(dl) else 0,
            .progress = if (syms.webkit_download_get_estimated_progress) |f| f(dl) else 0.0,
        });
    }
    return 1;
}

fn onDownloadReceivedData(
    download: ?*anyopaque,
    _: u64,
    _: ?*anyopaque,
) callconv(.c) void {
    const dl = download orelse return;
    if (download_callback) |cb| {
        cb(DownloadEvent{
            .id = @intFromPtr(dl),
            .kind = .progress,
            .url = getDownloadUri(dl),
            .filename = "",
            .dest_path = "",
            .received_bytes = if (syms.webkit_download_get_received_data_length) |f| f(dl) else 0,
            .progress = if (syms.webkit_download_get_estimated_progress) |f| f(dl) else 0.0,
        });
    }
}

fn onDownloadFinished(
    download: ?*anyopaque,
    _: ?*anyopaque,
) callconv(.c) void {
    const dl = download orelse return;
    if (download_callback) |cb| {
        cb(DownloadEvent{
            .id = @intFromPtr(dl),
            .kind = .finished,
            .url = getDownloadUri(dl),
            .filename = "",
            .dest_path = "",
            .received_bytes = if (syms.webkit_download_get_received_data_length) |f| f(dl) else 0,
            .progress = 1.0,
        });
    }
}

fn onDownloadFailed(
    download: ?*anyopaque,
    gerror: ?*const GError,
    _: ?*anyopaque,
) callconv(.c) void {
    const dl = download orelse return;
    const err_msg = if (gerror) |ge| if (ge.message) |m| std.mem.span(m) else "Unknown error" else "Unknown error";
    std.debug.print("[ZAWRA-DOWNLOAD] Download failed: {s}\n", .{err_msg});
    if (download_callback) |cb| {
        cb(DownloadEvent{
            .id = @intFromPtr(dl),
            .kind = .failed,
            .url = getDownloadUri(dl),
            .filename = "",
            .dest_path = "",
            .received_bytes = if (syms.webkit_download_get_received_data_length) |f| f(dl) else 0,
            .progress = if (syms.webkit_download_get_estimated_progress) |f| f(dl) else 0.0,
        });
    }
}

fn onDownloadStarted(
    _: ?*anyopaque,
    download: ?*anyopaque,
    _: ?*anyopaque,
) callconv(.c) void {
    const dl = download orelse return;
    if (syms.g_signal_connect_data) |connect_sig| {
        _ = connect_sig(dl, "decide-destination", @ptrCast(&onDownloadDecideDestination), null, null, 0);
        _ = connect_sig(dl, "received-data", @ptrCast(&onDownloadReceivedData), null, null, 0);
        _ = connect_sig(dl, "finished", @ptrCast(&onDownloadFinished), null, null, 0);
        _ = connect_sig(dl, "failed", @ptrCast(&onDownloadFailed), null, null, 0);
    }
    if (download_callback) |cb| {
        cb(DownloadEvent{
            .id = @intFromPtr(dl),
            .kind = .started,
            .url = getDownloadUri(dl),
            .filename = "",
            .dest_path = "",
            .received_bytes = 0,
            .progress = 0.0,
        });
    }
}

pub fn downsampleBgraPremulToRgba32(
    src: []const u8,
    src_w: usize,
    src_h: usize,
    stride: usize,
    out_rgba: *[32 * 32 * 4]u8,
) void {
    if (src_w == 0 or src_h == 0 or stride < src_w * 4) return;
    var dy: usize = 0;
    while (dy < 32) : (dy += 1) {
        const y0 = (dy * src_h) / 32;
        const y1 = @min(src_h, @max(y0 + 1, ((dy + 1) * src_h) / 32));
        var dx: usize = 0;
        while (dx < 32) : (dx += 1) {
            const x0 = (dx * src_w) / 32;
            const x1 = @min(src_w, @max(x0 + 1, ((dx + 1) * src_w) / 32));

            var sum_b: u32 = 0;
            var sum_g: u32 = 0;
            var sum_r: u32 = 0;
            var sum_a: u32 = 0;
            var count: u32 = 0;

            var y = y0;
            while (y < y1) : (y += 1) {
                const row_off = y * stride;
                var x = x0;
                while (x < x1) : (x += 1) {
                    const off = row_off + x * 4;
                    if (off + 3 < src.len) {
                        sum_b += src[off + 0];
                        sum_g += src[off + 1];
                        sum_r += src[off + 2];
                        sum_a += src[off + 3];
                        count += 1;
                    }
                }
            }

            const dst_off = (dy * 32 + dx) * 4;
            if (count == 0) {
                out_rgba[dst_off + 0] = 0;
                out_rgba[dst_off + 1] = 0;
                out_rgba[dst_off + 2] = 0;
                out_rgba[dst_off + 3] = 0;
                continue;
            }

            const a = sum_a / count;
            if (a == 0) {
                out_rgba[dst_off + 0] = 0;
                out_rgba[dst_off + 1] = 0;
                out_rgba[dst_off + 2] = 0;
                out_rgba[dst_off + 3] = 0;
            } else {
                const avg_r = sum_r / count;
                const avg_g = sum_g / count;
                const avg_b = sum_b / count;
                const r = @min(@as(u32, 255), (avg_r * 255 + a / 2) / a);
                const g = @min(@as(u32, 255), (avg_g * 255 + a / 2) / a);
                const b = @min(@as(u32, 255), (avg_b * 255 + a / 2) / a);
                out_rgba[dst_off + 0] = @intCast(r);
                out_rgba[dst_off + 1] = @intCast(g);
                out_rgba[dst_off + 2] = @intCast(b);
                out_rgba[dst_off + 3] = @intCast(@min(@as(u32, 255), a));
            }
        }
    }
}

fn syncPageMetadataForTab(tab_id: u32, view_override: ?*anyopaque) void {
    const view: ?*anyopaque = if (view_override) |v| v else if (findTabView(tab_id)) |tv| tv.web_view else null;
    if (view) |v| {
        var current_uri: ?[]const u8 = null;
        if (syms.webkit_web_view_get_uri) |get_uri_fn| {
            if (get_uri_fn(v)) |u| {
                current_uri = std.mem.span(u);
            }
        }
        var current_title: ?[]const u8 = null;
        if (syms.webkit_web_view_get_title) |get_title_fn| {
            if (get_title_fn(v)) |t| {
                current_title = std.mem.span(t);
            }
        }
        if (metadata_callback) |cb| {
            cb(tab_id, current_uri, current_title);
        }
    }
}

pub fn syncPageMetadata() void {
    syncPageMetadataForTab(active_tab_id, null);
}

fn getMonotonicNs() i64 {
    var ts: std.os.linux.timespec = undefined;
    _ = std.os.linux.syscall2(.clock_gettime, 1, @intFromPtr(&ts));
    return @as(i64, ts.sec) * 1_000_000_000 + ts.nsec;
}

var nav_t0_ns: i64 = 0;
var nav_started_ms: f64 = 0.0;
var nav_committed_ms: f64 = 0.0;
var nav_finished_ms: f64 = 0.0;
var nav_url_buf: [2048]u8 = undefined;
var nav_url_len: usize = 0;

fn recordHistoryTimed(url: [*:0]const u8, title: [*:0]const u8) void {
    const start_ns = getMonotonicNs();
    _ = history_record_fn(url, title);
    const elapsed_ns = getMonotonicNs() - start_ns;
    const elapsed_ms = @as(f64, @floatFromInt(@max(0, elapsed_ns))) / 1_000_000.0;
    std.debug.print("[PERF-FFI] Zawra_History_Record took {d:.3} ms\n", .{elapsed_ms});
}

fn detachSurfaceBuffer(surface_ptr: ?*anyopaque) void {
    if (surface_ptr) |cs| {
        const wl_surf: *wayland.wl_surface = @ptrCast(@alignCast(cs));
        wayland.wl_surface_attach(wl_surf, null, 0, 0);
        wayland.wl_surface_commit(wl_surf);
    }
}

fn applyEmptyInputRegionForSurface(surface_ptr: ?*anyopaque) void {
    const comp_ptr = wl_compositor_handle orelse return;
    const cs_ptr = surface_ptr orelse return;
    const wl_comp: *wayland.wl_compositor = @ptrCast(@alignCast(comp_ptr));
    const wl_surf: *wayland.wl_surface = @ptrCast(@alignCast(cs_ptr));
    const empty_region = wayland.wl_compositor_create_region(wl_comp) orelse return;
    wayland.wl_surface_set_input_region(wl_surf, empty_region);
    wayland.wl_surface_commit(wl_surf);
    wayland.wl_region_destroy(empty_region);
}

fn showTabView(tv: *TabWebView) void {
    if (tv.wpe_view) |view| {
        if (syms.wpe_view_set_visible) |f| f(view, 1);
        if (syms.wpe_view_map) |f| f(view);
        if (syms.wpe_view_focus_in) |f| f(view);
    }

    if (tv.toplevel) |top| {
        if (syms.wpe_toplevel_wayland_set_subsurface_position) |f| f(top, tv.last_x, tv.last_y);
    }
    if (tv.subsurface) |sub| {
        const wl_sub: *wayland.wl_subsurface = @ptrCast(@alignCast(sub));
        wayland.wl_subsurface_set_desync(wl_sub);
        wayland.wl_subsurface_set_position(wl_sub, tv.last_x, tv.last_y);
        if (parent_surface_handle) |ps| {
            const wl_parent: *wayland.wl_surface = @ptrCast(@alignCast(ps));
            wayland.wl_subsurface_place_above(wl_sub, wl_parent);
        }
    }
    if (parent_surface_handle) |ps| {
        const wl_parent: *wayland.wl_surface = @ptrCast(@alignCast(ps));
        wayland.wl_surface_commit(wl_parent);
    }

    applyEmptyInputRegionForSurface(tv.child_surface);

    // Nudge WPEViewWayland cached dimensions (w - 1 -> w) to force a fresh DMA-BUF commit
    // after unmap + null buffer detach in hideTabView().
    const target_w: u32 = if (tv.last_w > 0) tv.last_w else default_vp_w;
    const target_h: u32 = if (tv.last_h > 0) tv.last_h else default_vp_h;
    if (target_w > 0 and target_h > 0) {
        const max_dim: u32 = @intCast(std.math.maxInt(c_int));
        const clamped_w: u32 = @min(target_w, max_dim);
        const clamped_h: u32 = @min(target_h, max_dim);
        const nudge_w: c_int = if (clamped_w > 1)
            @intCast(clamped_w - 1)
        else
            @intCast(@min(clamped_w + 1, max_dim));
        const final_w: c_int = @intCast(clamped_w);
        const final_h: c_int = @intCast(clamped_h);
        if (tv.toplevel) |top| {
            if (syms.wpe_toplevel_resize) |resize_top| resize_top(top, nudge_w, final_h);
        }
        if (tv.wpe_view) |view| {
            if (syms.wpe_view_resized) |resized_view| resized_view(view, nudge_w, final_h);
        }
        if (tv.toplevel) |top| {
            if (syms.wpe_toplevel_resize) |resize_top| resize_top(top, final_w, final_h);
        }
        if (tv.wpe_view) |view| {
            if (syms.wpe_view_resized) |resized_view| resized_view(view, final_w, final_h);
        }
    }

    tv.visible = true;
}

fn hideTabView(tv: *TabWebView) void {
    if (tv.wpe_view) |view| {
        if (syms.wpe_view_focus_out) |f| f(view);
        if (syms.wpe_view_set_visible) |f| f(view, 0);
    }
    if (tv.subsurface) |sub| {
        if (parent_surface_handle) |ps| {
            const wl_sub: *wayland.wl_subsurface = @ptrCast(@alignCast(sub));
            const wl_parent: *wayland.wl_surface = @ptrCast(@alignCast(ps));
            wayland.wl_subsurface_place_below(wl_sub, wl_parent);
            wayland.wl_surface_commit(wl_parent);
        }
    }
    tv.visible = false;
}

fn onLoadChanged(
    view_ptr: ?*anyopaque,
    load_event: c_int,
    user_data: ?*anyopaque,
) callconv(.c) void {
    const tab_id = decodeTabId(user_data);
    const tv = findTabView(tab_id);
    const view: ?*anyopaque = if (view_ptr) |v| v else if (tv) |t| t.web_view else null;

    const event_name = switch (load_event) {
        0 => "STARTED",
        1 => "REDIRECTED",
        2 => "COMMITTED",
        3 => "FINISHED",
        else => "UNKNOWN",
    };
    std.debug.print("[ZAWRA-LOAD] Tab {d} page load state: {s} ({d})\n", .{ tab_id, event_name, load_event });

    if (load_event == 0 or load_event == 1) {
        if (view) |v| {
            if (syms.webkit_web_view_get_uri) |get_uri_fn| {
                if (get_uri_fn(v)) |u| {
                    applySieveForUrlOnView(v, std.mem.span(u));
                }
            }
        }
    }

    if (load_event == 0 or load_event == 2 or load_event == 3) {
        const now_ns = getMonotonicNs();
        if (load_event == 0 and nav_t0_ns == 0) {
            nav_t0_ns = now_ns;
            nav_started_ms = 0.0;
            nav_committed_ms = 0.0;
            nav_finished_ms = 0.0;
        }
        const elapsed_ms: f64 = if (nav_t0_ns > 0)
            @as(f64, @floatFromInt(@max(0, now_ns - nav_t0_ns))) / 1_000_000.0
        else
            0.0;
        switch (load_event) {
            0 => nav_started_ms = elapsed_ms,
            2 => nav_committed_ms = elapsed_ms,
            3 => nav_finished_ms = elapsed_ms,
            else => {},
        }
        var current_url: []const u8 = if (nav_url_len > 0) nav_url_buf[0..nav_url_len] else "<unknown>";
        if (view) |v| {
            if (syms.webkit_web_view_get_uri) |get_uri_fn| {
                if (get_uri_fn(v)) |u| {
                    const u_slice = std.mem.span(u);
                    if (u_slice.len > 0) {
                        current_url = u_slice;
                    }
                }
            }
        }
        std.debug.print("[PERF-NAV] {s} | started={d:.1}ms committed={d:.1}ms finished={d:.1}ms\n", .{
            current_url, nav_started_ms, nav_committed_ms, nav_finished_ms,
        });
        if (load_event == 3) {
            nav_t0_ns = 0;
        }
    }

    // Zero stale-frame flash: reveal subsurface once WebKit commits/finishes the page
    if (load_event == 2 or load_event == 3) {
        if (tv) |t| {
            if (t.pending_first_commit or !t.visible) {
                t.pending_first_commit = false;
                if (tab_id == active_tab_id and active_subsurface_allowed) {
                    var is_non_internal = true;
                    if (view) |v| {
                        if (syms.webkit_web_view_get_uri) |get_uri_fn| {
                            if (get_uri_fn(v)) |u| {
                                const u_slice = std.mem.span(u);
                                if (std.mem.startsWith(u8, u_slice, "zawra://") or std.mem.startsWith(u8, u_slice, "about:")) {
                                    is_non_internal = false;
                                }
                            }
                        }
                    }
                    if (is_non_internal) {
                        showTabView(t);
                    }
                }
            }
        }
        syncPageMetadataForTab(tab_id, view);
    }
    const is_private_tab = if (tv) |t| t.is_private else false;
    if (load_event == 3 and !is_private_tab) {
        if (view) |v| {
            if (syms.webkit_web_view_get_uri) |get_uri_fn| {
                if (get_uri_fn(v)) |u| {
                    const u_slice = std.mem.span(u);
                    if (u_slice.len > 0 and !std.mem.startsWith(u8, u_slice, "zawra://") and !std.mem.startsWith(u8, u_slice, "about:")) {
                        var title_ptr: [*:0]const u8 = "";
                        if (syms.webkit_web_view_get_title) |get_title_fn| {
                            if (get_title_fn(v)) |t| {
                                title_ptr = t;
                            }
                        }
                        recordHistoryTimed(u, title_ptr);
                    }
                }
            }
        }
    }
}

fn onNotifyUri(
    view_ptr: ?*anyopaque,
    _: ?*anyopaque,
    user_data: ?*anyopaque,
) callconv(.c) void {
    const tab_id = decodeTabId(user_data);
    syncPageMetadataForTab(tab_id, view_ptr);
}

fn onNotifyPageIcons(
    view_ptr: ?*anyopaque,
    _: ?*anyopaque,
    user_data: ?*anyopaque,
) callconv(.c) void {
    const tab_id = decodeTabId(user_data);
    const fallback_view = if (findTabView(tab_id)) |tv| tv.web_view else global_web_view;
    const view = view_ptr orelse fallback_view orelse return;
    const cb = favicon_callback orelse return;
    const get_icons = syms.webkit_web_view_get_page_icons orelse return;
    const list_len_fn = syms.webkit_image_list_get_length orelse return;
    const list_get_fn = syms.webkit_image_list_get orelse return;
    const list_unref_fn = syms.webkit_image_list_unref orelse return;
    const img_w_fn = syms.webkit_image_get_width orelse return;
    const img_h_fn = syms.webkit_image_get_height orelse return;
    const img_stride_fn = syms.webkit_image_get_stride orelse return;
    const img_bytes_fn = syms.webkit_image_as_bytes orelse return;
    const bytes_data_fn = syms.g_bytes_get_data orelse return;
    const bytes_unref_fn = syms.g_bytes_unref orelse return;

    var page_uri: []const u8 = "";
    if (syms.webkit_web_view_get_uri) |get_uri_fn| {
        if (get_uri_fn(view)) |u| {
            page_uri = std.mem.span(u);
        }
    }

    const list = get_icons(view) orelse return;
    defer list_unref_fn(list);

    const count = list_len_fn(list);
    if (count == 0) return;

    var best_img: ?*anyopaque = null;
    var best_score: i64 = std.math.maxInt(i64);
    var idx: c_uint = 0;
    while (idx < count) : (idx += 1) {
        const img = list_get_fn(list, idx) orelse continue;
        const w = img_w_fn(img);
        const h = img_h_fn(img);
        if (w <= 0 or h <= 0) continue;
        const in_range = (w >= 24 and w <= 64 and h >= 24 and h <= 64);
        const dist: i64 = @as(i64, @abs(w - 32)) + @as(i64, @abs(h - 32));
        const score: i64 = if (in_range) dist else (10000 + dist);
        if (score < best_score) {
            best_score = score;
            best_img = img;
        }
    }

    const chosen = best_img orelse return;
    const raw_w = img_w_fn(chosen);
    const raw_h = img_h_fn(chosen);
    const raw_stride = img_stride_fn(chosen);
    if (raw_w <= 0 or raw_h <= 0 or raw_stride <= 0) return;
    const src_w: usize = @intCast(raw_w);
    const src_h: usize = @intCast(raw_h);
    const stride: usize = @intCast(raw_stride);
    if (stride < src_w * 4) return;

    const gbytes = img_bytes_fn(chosen) orelse return;
    defer bytes_unref_fn(gbytes);

    var data_len: usize = 0;
    const raw_ptr = bytes_data_fn(gbytes, &data_len) orelse return;
    if (data_len < stride * src_h) return;

    var out_rgba: [32 * 32 * 4]u8 = [_]u8{0} ** (32 * 32 * 4);
    downsampleBgraPremulToRgba32(raw_ptr[0..data_len], src_w, src_h, stride, &out_rgba);
    cb(tab_id, page_uri, &out_rgba);
}

fn onNotifyTitle(
    view_ptr: ?*anyopaque,
    _: ?*anyopaque,
    user_data: ?*anyopaque,
) callconv(.c) void {
    const tab_id = decodeTabId(user_data);
    syncPageMetadataForTab(tab_id, view_ptr);
    const tv = findTabView(tab_id);
    if (tv) |t| {
        if (t.is_private) return;
    }
    const view: ?*anyopaque = if (view_ptr) |v| v else if (tv) |t| t.web_view else null;
    if (view) |v| {
        if (syms.webkit_web_view_get_uri) |get_uri_fn| {
            if (get_uri_fn(v)) |u| {
                const u_slice = std.mem.span(u);
                if (u_slice.len > 0 and !std.mem.startsWith(u8, u_slice, "zawra://") and !std.mem.startsWith(u8, u_slice, "about:")) {
                    if (syms.webkit_web_view_get_title) |get_title_fn| {
                        if (get_title_fn(v)) |t| {
                            recordHistoryTimed(u, t);
                        }
                    }
                }
            }
        }
    }
}

pub fn init(
    wl_display: ?*anyopaque,
    wl_surface: ?*anyopaque,
    wl_subcompositor: ?*anyopaque,
    wl_compositor: ?*anyopaque,
    x: i32,
    y: i32,
    width: i32,
    height: i32,
) !void {
    if (initialized) return;

    var lib = wpe_lib orelse try openWpeLibrary();
    wpe_lib = lib;

    var unref_fn = lib.lookup(*const fn (?*anyopaque) callconv(.c) void, "g_object_unref");
    if (unref_fn == null) {
        if (gobject_lib) |*glib| {
            unref_fn = glib.lookup(*const fn (?*anyopaque) callconv(.c) void, "g_object_unref");
        }
    }
    if (unref_fn == null) {
        const gobj_names = [_][]const u8{ "libgobject-2.0.so.0", "libgobject-2.0.so" };
        for (gobj_names) |name| {
            if (std.DynLib.open(name)) |glib| {
                var mut_glib = glib;
                unref_fn = mut_glib.lookup(*const fn (?*anyopaque) callconv(.c) void, "g_object_unref");
                if (unref_fn != null) {
                    gobject_lib = mut_glib;
                    break;
                }
                mut_glib.close();
            } else |_| {}
        }
    }

    var bytes_data_fn = lib.lookup(*const fn (?*anyopaque, ?*usize) callconv(.c) ?[*]const u8, "g_bytes_get_data");
    var bytes_unref_fn = lib.lookup(*const fn (?*anyopaque) callconv(.c) void, "g_bytes_unref");
    if (bytes_data_fn == null or bytes_unref_fn == null) {
        if (glib_lib) |*glib| {
            if (bytes_data_fn == null) bytes_data_fn = glib.lookup(*const fn (?*anyopaque, ?*usize) callconv(.c) ?[*]const u8, "g_bytes_get_data");
            if (bytes_unref_fn == null) bytes_unref_fn = glib.lookup(*const fn (?*anyopaque) callconv(.c) void, "g_bytes_unref");
        }
    }
    if (bytes_data_fn == null or bytes_unref_fn == null) {
        const glib_names = [_][]const u8{ "libglib-2.0.so.0", "libglib-2.0.so" };
        for (glib_names) |name| {
            if (std.DynLib.open(name)) |glib| {
                var mut_glib = glib;
                const d_fn = mut_glib.lookup(*const fn (?*anyopaque, ?*usize) callconv(.c) ?[*]const u8, "g_bytes_get_data");
                const u_fn = mut_glib.lookup(*const fn (?*anyopaque) callconv(.c) void, "g_bytes_unref");
                if (d_fn != null and u_fn != null) {
                    bytes_data_fn = d_fn;
                    bytes_unref_fn = u_fn;
                    glib_lib = mut_glib;
                    break;
                }
                mut_glib.close();
            } else |_| {}
        }
    }

    if (gobject_lib == null) {
        const gobj_names = [_][]const u8{ "libgobject-2.0.so.0", "libgobject-2.0.so" };
        for (gobj_names) |name| {
            if (std.DynLib.open(name)) |glib| {
                gobject_lib = glib;
                break;
            } else |_| {}
        }
    }
    if (glib_lib == null) {
        const glib_names = [_][]const u8{ "libglib-2.0.so.0", "libglib-2.0.so" };
        for (glib_names) |name| {
            if (std.DynLib.open(name)) |glib| {
                glib_lib = glib;
                break;
            } else |_| {}
        }
    }
    if (gio_lib == null) {
        const gio_names = [_][]const u8{ "libgio-2.0.so.0", "libgio-2.0.so" };
        for (gio_names) |name| {
            if (std.DynLib.open(name)) |glib| {
                gio_lib = glib;
                break;
            } else |_| {}
        }
    }

    var ref_fn = lib.lookup(*const fn (?*anyopaque) callconv(.c) ?*anyopaque, "g_object_ref");
    if (ref_fn == null) {
        if (gobject_lib) |*glib| {
            ref_fn = glib.lookup(*const fn (?*anyopaque) callconv(.c) ?*anyopaque, "g_object_ref");
        }
    }

    var sig_disconnect_fn = lib.lookup(*const fn (?*anyopaque, c_ulong) callconv(.c) void, "g_signal_handler_disconnect");
    if (sig_disconnect_fn == null) {
        if (gobject_lib) |*glib| {
            sig_disconnect_fn = glib.lookup(*const fn (?*anyopaque, c_ulong) callconv(.c) void, "g_signal_handler_disconnect");
        }
    }

    syms = WpeSymbols{
        .wpe_display_wayland_set_custom_wl_display = lib.lookup(*const fn (?*anyopaque) callconv(.c) void, "wpe_display_wayland_set_custom_wl_display"),
        .wpe_toplevel_wayland_set_parent_surface = lib.lookup(*const fn (?*anyopaque, ?*anyopaque, c_int, c_int) callconv(.c) void, "wpe_toplevel_wayland_set_parent_surface"),
        .wpe_toplevel_wayland_set_subsurface_position = lib.lookup(*const fn (?*anyopaque, c_int, c_int) callconv(.c) void, "wpe_toplevel_wayland_set_subsurface_position"),
        .wpe_toplevel_wayland_get_wl_subsurface = lib.lookup(*const fn (?*anyopaque) callconv(.c) ?*anyopaque, "wpe_toplevel_wayland_get_wl_subsurface"),
        .wpe_toplevel_wayland_get_wl_surface = lib.lookup(*const fn (?*anyopaque) callconv(.c) ?*anyopaque, "wpe_toplevel_wayland_get_wl_surface"),
        .wpe_display_wayland_new = lib.lookup(*const fn () callconv(.c) ?*anyopaque, "wpe_display_wayland_new"),
        .wpe_display_connect = lib.lookup(*const fn (?*anyopaque, ?*?*anyopaque) callconv(.c) c_int, "wpe_display_connect"),
        .wpe_display_get_settings = lib.lookup(*const fn (?*anyopaque) callconv(.c) ?*anyopaque, "wpe_display_get_settings"),
        .wpe_settings_set_boolean = lib.lookup(*const fn (?*anyopaque, [*:0]const u8, c_int, u32, ?*?*anyopaque) callconv(.c) c_int, "wpe_settings_set_boolean"),
        .webkit_web_view_get_type = lib.lookup(*const fn () callconv(.c) usize, "webkit_web_view_get_type"),
        .g_object_new = lib.lookup(GObjectNewFn, "g_object_new"),
        .webkit_web_view_get_wpe_view = lib.lookup(*const fn (?*anyopaque) callconv(.c) ?*anyopaque, "webkit_web_view_get_wpe_view"),
        .wpe_view_get_toplevel = lib.lookup(*const fn (?*anyopaque) callconv(.c) ?*anyopaque, "wpe_view_get_toplevel"),
        .wpe_toplevel_resize = lib.lookup(*const fn (?*anyopaque, c_int, c_int) callconv(.c) void, "wpe_toplevel_resize"),
        .wpe_view_resized = lib.lookup(*const fn (?*anyopaque, c_int, c_int) callconv(.c) void, "wpe_view_resized"),
        .wpe_view_map = lib.lookup(*const fn (?*anyopaque) callconv(.c) void, "wpe_view_map"),
        .wpe_view_unmap = lib.lookup(*const fn (?*anyopaque) callconv(.c) void, "wpe_view_unmap"),
        .wpe_view_set_visible = lib.lookup(*const fn (?*anyopaque, c_int) callconv(.c) void, "wpe_view_set_visible"),
        .wpe_view_focus_in = lib.lookup(*const fn (?*anyopaque) callconv(.c) void, "wpe_view_focus_in"),
        .wpe_view_focus_out = lib.lookup(*const fn (?*anyopaque) callconv(.c) void, "wpe_view_focus_out"),
        .g_object_ref = ref_fn,
        .g_object_unref = unref_fn,
        .webkit_web_view_load_uri = lib.lookup(*const fn (?*anyopaque, [*:0]const u8) callconv(.c) void, "webkit_web_view_load_uri"),
        .wpe_view_event = lib.lookup(*const fn (?*anyopaque, ?*anyopaque) callconv(.c) void, "wpe_view_event"),
        .wpe_event_unref = lib.lookup(*const fn (?*anyopaque) callconv(.c) void, "wpe_event_unref"),
        .wpe_event_pointer_move_new = lib.lookup(*const fn (u32, ?*anyopaque, u32, u32, u32, f64, f64, f64, f64) callconv(.c) ?*anyopaque, "wpe_event_pointer_move_new"),
        .wpe_event_pointer_button_new = lib.lookup(*const fn (u32, ?*anyopaque, u32, u32, u32, u32, f64, f64, u32) callconv(.c) ?*anyopaque, "wpe_event_pointer_button_new"),
        .wpe_event_scroll_new = lib.lookup(*const fn (?*anyopaque, u32, u32, u32, f64, f64, c_int, c_int, f64, f64) callconv(.c) ?*anyopaque, "wpe_event_scroll_new"),
        .wpe_event_keyboard_new = lib.lookup(*const fn (u32, ?*anyopaque, u32, u32, u32, u32, u32) callconv(.c) ?*anyopaque, "wpe_event_keyboard_new"),
        .g_signal_connect_data = lib.lookup(*const fn (?*anyopaque, [*:0]const u8, ?*const anyopaque, ?*anyopaque, ?*anyopaque, c_int) callconv(.c) c_ulong, "g_signal_connect_data"),
        .g_signal_handler_disconnect = sig_disconnect_fn,
        .webkit_web_view_get_settings = lib.lookup(*const fn (?*anyopaque) callconv(.c) ?*anyopaque, "webkit_web_view_get_settings"),
        .webkit_settings_set_user_agent = lib.lookup(*const fn (?*anyopaque, [*:0]const u8) callconv(.c) void, "webkit_settings_set_user_agent"),
        .webkit_settings_set_enable_developer_extras = lib.lookup(*const fn (?*anyopaque, c_int) callconv(.c) void, "webkit_settings_set_enable_developer_extras"),
        .webkit_web_view_get_uri = lib.lookup(*const fn (?*anyopaque) callconv(.c) ?[*:0]const u8, "webkit_web_view_get_uri"),
        .webkit_web_view_get_title = lib.lookup(*const fn (?*anyopaque) callconv(.c) ?[*:0]const u8, "webkit_web_view_get_title"),
        .webkit_web_view_reload = lib.lookup(*const fn (?*anyopaque) callconv(.c) void, "webkit_web_view_reload"),
        .webkit_web_view_reload_bypass_cache = lib.lookup(*const fn (?*anyopaque) callconv(.c) void, "webkit_web_view_reload_bypass_cache"),
        .webkit_web_view_go_back = lib.lookup(*const fn (?*anyopaque) callconv(.c) void, "webkit_web_view_go_back"),
        .webkit_web_view_go_forward = lib.lookup(*const fn (?*anyopaque) callconv(.c) void, "webkit_web_view_go_forward"),
        .webkit_web_view_can_go_back = lib.lookup(*const fn (?*anyopaque) callconv(.c) c_int, "webkit_web_view_can_go_back"),
        .webkit_web_view_can_go_forward = lib.lookup(*const fn (?*anyopaque) callconv(.c) c_int, "webkit_web_view_can_go_forward"),
        .webkit_web_view_get_zoom_level = lib.lookup(*const fn (?*anyopaque) callconv(.c) f64, "webkit_web_view_get_zoom_level"),
        .webkit_web_view_set_zoom_level = lib.lookup(*const fn (?*anyopaque, f64) callconv(.c) void, "webkit_web_view_set_zoom_level"),
        .webkit_network_session_get_default = lib.lookup(*const fn () callconv(.c) ?*anyopaque, "webkit_network_session_get_default"),
        .webkit_network_session_get_cookie_manager = lib.lookup(*const fn (?*anyopaque) callconv(.c) ?*anyopaque, "webkit_network_session_get_cookie_manager"),
        .webkit_cookie_manager_set_persistent_storage = lib.lookup(*const fn (?*anyopaque, [*:0]const u8, c_int) callconv(.c) void, "webkit_cookie_manager_set_persistent_storage"),
        .webkit_cookie_manager_add_cookie = lib.lookup(*const fn (?*anyopaque, ?*anyopaque, ?*anyopaque, ?*const anyopaque, ?*anyopaque) callconv(.c) void, "webkit_cookie_manager_add_cookie"),
        .webkit_web_view_get_user_content_manager = lib.lookup(*const fn (?*anyopaque) callconv(.c) ?*anyopaque, "webkit_web_view_get_user_content_manager"),
        .webkit_user_content_manager_remove_all_scripts = lib.lookup(*const fn (?*anyopaque) callconv(.c) void, "webkit_user_content_manager_remove_all_scripts"),
        .webkit_user_content_manager_remove_all_style_sheets = lib.lookup(*const fn (?*anyopaque) callconv(.c) void, "webkit_user_content_manager_remove_all_style_sheets"),
        .webkit_user_script_new = lib.lookup(*const fn ([*:0]const u8, c_int, c_int, ?*const ?[*:0]const u8, ?*const ?[*:0]const u8) callconv(.c) ?*anyopaque, "webkit_user_script_new"),
        .webkit_user_content_manager_add_script = lib.lookup(*const fn (?*anyopaque, ?*anyopaque) callconv(.c) void, "webkit_user_content_manager_add_script"),
        .webkit_user_script_unref = lib.lookup(*const fn (?*anyopaque) callconv(.c) void, "webkit_user_script_unref"),
        .webkit_user_style_sheet_new = lib.lookup(*const fn ([*:0]const u8, c_int, c_int, ?*const ?[*:0]const u8, ?*const ?[*:0]const u8) callconv(.c) ?*anyopaque, "webkit_user_style_sheet_new"),
        .webkit_user_content_manager_add_style_sheet = lib.lookup(*const fn (?*anyopaque, ?*anyopaque) callconv(.c) void, "webkit_user_content_manager_add_style_sheet"),
        .webkit_user_style_sheet_unref = lib.lookup(*const fn (?*anyopaque) callconv(.c) void, "webkit_user_style_sheet_unref"),
        .webkit_web_view_get_network_session = lib.lookup(*const fn (?*anyopaque) callconv(.c) ?*anyopaque, "webkit_web_view_get_network_session"),
        .webkit_network_session_get_website_data_manager = lib.lookup(*const fn (?*anyopaque) callconv(.c) ?*anyopaque, "webkit_network_session_get_website_data_manager"),
        .webkit_website_data_manager_set_favicons_enabled = lib.lookup(*const fn (?*anyopaque, c_int) callconv(.c) void, "webkit_website_data_manager_set_favicons_enabled"),
        .webkit_web_view_get_page_icons = lib.lookup(*const fn (?*anyopaque) callconv(.c) ?*anyopaque, "webkit_web_view_get_page_icons"),
        .webkit_image_list_get_length = lib.lookup(*const fn (?*anyopaque) callconv(.c) c_uint, "webkit_image_list_get_length"),
        .webkit_image_list_get = lib.lookup(*const fn (?*anyopaque, c_uint) callconv(.c) ?*anyopaque, "webkit_image_list_get"),
        .webkit_image_list_unref = lib.lookup(*const fn (?*anyopaque) callconv(.c) void, "webkit_image_list_unref"),
        .webkit_image_get_width = lib.lookup(*const fn (?*anyopaque) callconv(.c) c_int, "webkit_image_get_width"),
        .webkit_image_get_height = lib.lookup(*const fn (?*anyopaque) callconv(.c) c_int, "webkit_image_get_height"),
        .webkit_image_get_stride = lib.lookup(*const fn (?*anyopaque) callconv(.c) c_int, "webkit_image_get_stride"),
        .webkit_image_as_bytes = lib.lookup(*const fn (?*anyopaque) callconv(.c) ?*anyopaque, "webkit_image_as_bytes"),
        .g_bytes_get_data = bytes_data_fn,
        .g_bytes_unref = bytes_unref_fn,
        .webkit_download_set_destination = lib.lookup(*const fn (?*anyopaque, [*:0]const u8) callconv(.c) void, "webkit_download_set_destination"),
        .webkit_download_get_request = lib.lookup(*const fn (?*anyopaque) callconv(.c) ?*anyopaque, "webkit_download_get_request"),
        .webkit_uri_request_get_uri = lib.lookup(*const fn (?*anyopaque) callconv(.c) ?[*:0]const u8, "webkit_uri_request_get_uri"),
        .webkit_download_get_estimated_progress = lib.lookup(*const fn (?*anyopaque) callconv(.c) f64, "webkit_download_get_estimated_progress"),
        .webkit_download_get_received_data_length = lib.lookup(*const fn (?*anyopaque) callconv(.c) u64, "webkit_download_get_received_data_length"),
        .webkit_download_cancel = lib.lookup(*const fn (?*anyopaque) callconv(.c) void, "webkit_download_cancel"),
        .webkit_web_context_get_type = lib.lookup(*const fn () callconv(.c) usize, "webkit_web_context_get_type"),
        .webkit_web_context_get_default = lib.lookup(*const fn () callconv(.c) ?*anyopaque, "webkit_web_context_get_default"),
        .webkit_web_context_set_cache_model = lib.lookup(*const fn (?*anyopaque, c_int) callconv(.c) void, "webkit_web_context_set_cache_model"),
        .webkit_memory_pressure_settings_new = lib.lookup(*const fn () callconv(.c) ?*anyopaque, "webkit_memory_pressure_settings_new"),
        .webkit_memory_pressure_settings_free = lib.lookup(*const fn (?*anyopaque) callconv(.c) void, "webkit_memory_pressure_settings_free"),
        .webkit_memory_pressure_settings_set_memory_limit = lib.lookup(*const fn (?*anyopaque, c_uint) callconv(.c) void, "webkit_memory_pressure_settings_set_memory_limit"),
        .webkit_memory_pressure_settings_set_conservative_threshold = lib.lookup(*const fn (?*anyopaque, f64) callconv(.c) void, "webkit_memory_pressure_settings_set_conservative_threshold"),
        .webkit_memory_pressure_settings_set_strict_threshold = lib.lookup(*const fn (?*anyopaque, f64) callconv(.c) void, "webkit_memory_pressure_settings_set_strict_threshold"),
        .webkit_memory_pressure_settings_set_kill_threshold = lib.lookup(*const fn (?*anyopaque, f64) callconv(.c) void, "webkit_memory_pressure_settings_set_kill_threshold"),
        .webkit_memory_pressure_settings_set_poll_interval = lib.lookup(*const fn (?*anyopaque, f64) callconv(.c) void, "webkit_memory_pressure_settings_set_poll_interval"),
        .webkit_network_session_set_memory_pressure_settings = lib.lookup(*const fn (?*anyopaque) callconv(.c) void, "webkit_network_session_set_memory_pressure_settings"),
        .webkit_network_session_new_ephemeral = lib.lookup(*const fn () callconv(.c) ?*anyopaque, "webkit_network_session_new_ephemeral"),
        .webkit_navigation_action_get_request = lib.lookup(*const fn (?*anyopaque) callconv(.c) ?*anyopaque, "webkit_navigation_action_get_request"),
        .webkit_web_view_get_find_controller = lib.lookup(*const fn (?*anyopaque) callconv(.c) ?*anyopaque, "webkit_web_view_get_find_controller"),
        .webkit_find_controller_search = lib.lookup(*const fn (?*anyopaque, [*:0]const u8, u32, u32) callconv(.c) void, "webkit_find_controller_search"),
        .webkit_find_controller_search_next = lib.lookup(*const fn (?*anyopaque) callconv(.c) void, "webkit_find_controller_search_next"),
        .webkit_find_controller_search_previous = lib.lookup(*const fn (?*anyopaque) callconv(.c) void, "webkit_find_controller_search_previous"),
        .webkit_find_controller_search_finish = lib.lookup(*const fn (?*anyopaque) callconv(.c) void, "webkit_find_controller_search_finish"),
        .webkit_file_chooser_request_get_select_multiple = lib.lookup(*const fn (?*anyopaque) callconv(.c) c_int, "webkit_file_chooser_request_get_select_multiple"),
        .webkit_file_chooser_request_select_files = lib.lookup(*const fn (?*anyopaque, [*c]const [*c]const u8) callconv(.c) void, "webkit_file_chooser_request_select_files"),
        .webkit_file_chooser_request_cancel = lib.lookup(*const fn (?*anyopaque) callconv(.c) void, "webkit_file_chooser_request_cancel"),
    };

    // Resolve GLib GVariant / URI / memory helpers (prefer libglib-2.0, fallback to WPEWebKit)
    {
        const g = if (glib_lib) |*glib| glib else &lib;
        syms.g_variant_type_new = g.lookup(*const fn ([*:0]const u8) callconv(.c) ?*anyopaque, "g_variant_type_new") orelse lib.lookup(*const fn ([*:0]const u8) callconv(.c) ?*anyopaque, "g_variant_type_new");
        syms.g_variant_type_free = g.lookup(*const fn (?*anyopaque) callconv(.c) void, "g_variant_type_free") orelse lib.lookup(*const fn (?*anyopaque) callconv(.c) void, "g_variant_type_free");
        syms.g_variant_builder_new = g.lookup(*const fn (?*anyopaque) callconv(.c) ?*anyopaque, "g_variant_builder_new") orelse lib.lookup(*const fn (?*anyopaque) callconv(.c) ?*anyopaque, "g_variant_builder_new");
        syms.g_variant_builder_add_value = g.lookup(*const fn (?*anyopaque, ?*anyopaque) callconv(.c) void, "g_variant_builder_add_value") orelse lib.lookup(*const fn (?*anyopaque, ?*anyopaque) callconv(.c) void, "g_variant_builder_add_value");
        syms.g_variant_builder_end = g.lookup(*const fn (?*anyopaque) callconv(.c) ?*anyopaque, "g_variant_builder_end") orelse lib.lookup(*const fn (?*anyopaque) callconv(.c) ?*anyopaque, "g_variant_builder_end");
        syms.g_variant_builder_unref = g.lookup(*const fn (?*anyopaque) callconv(.c) void, "g_variant_builder_unref") orelse lib.lookup(*const fn (?*anyopaque) callconv(.c) void, "g_variant_builder_unref");
        syms.g_variant_new_string = g.lookup(*const fn ([*:0]const u8) callconv(.c) ?*anyopaque, "g_variant_new_string") orelse lib.lookup(*const fn ([*:0]const u8) callconv(.c) ?*anyopaque, "g_variant_new_string");
        syms.g_variant_new_boolean = g.lookup(*const fn (c_int) callconv(.c) ?*anyopaque, "g_variant_new_boolean") orelse lib.lookup(*const fn (c_int) callconv(.c) ?*anyopaque, "g_variant_new_boolean");
        syms.g_variant_new_variant = g.lookup(*const fn (?*anyopaque) callconv(.c) ?*anyopaque, "g_variant_new_variant") orelse lib.lookup(*const fn (?*anyopaque) callconv(.c) ?*anyopaque, "g_variant_new_variant");
        syms.g_variant_new_dict_entry = g.lookup(*const fn (?*anyopaque, ?*anyopaque) callconv(.c) ?*anyopaque, "g_variant_new_dict_entry") orelse lib.lookup(*const fn (?*anyopaque, ?*anyopaque) callconv(.c) ?*anyopaque, "g_variant_new_dict_entry");
        syms.g_variant_new_tuple = g.lookup(*const fn ([*]const ?*anyopaque, usize) callconv(.c) ?*anyopaque, "g_variant_new_tuple") orelse lib.lookup(*const fn ([*]const ?*anyopaque, usize) callconv(.c) ?*anyopaque, "g_variant_new_tuple");
        syms.g_variant_unref = g.lookup(*const fn (?*anyopaque) callconv(.c) void, "g_variant_unref") orelse lib.lookup(*const fn (?*anyopaque) callconv(.c) void, "g_variant_unref");
        syms.g_variant_n_children = g.lookup(*const fn (?*anyopaque) callconv(.c) usize, "g_variant_n_children") orelse lib.lookup(*const fn (?*anyopaque) callconv(.c) usize, "g_variant_n_children");
        syms.g_variant_get_child_value = g.lookup(*const fn (?*anyopaque, usize) callconv(.c) ?*anyopaque, "g_variant_get_child_value") orelse lib.lookup(*const fn (?*anyopaque, usize) callconv(.c) ?*anyopaque, "g_variant_get_child_value");
        syms.g_variant_get_uint32 = g.lookup(*const fn (?*anyopaque) callconv(.c) u32, "g_variant_get_uint32") orelse lib.lookup(*const fn (?*anyopaque) callconv(.c) u32, "g_variant_get_uint32");
        syms.g_variant_lookup_value = g.lookup(*const fn (?*anyopaque, [*:0]const u8, ?*anyopaque) callconv(.c) ?*anyopaque, "g_variant_lookup_value") orelse lib.lookup(*const fn (?*anyopaque, [*:0]const u8, ?*anyopaque) callconv(.c) ?*anyopaque, "g_variant_lookup_value");
        syms.g_variant_get_string = g.lookup(*const fn (?*anyopaque, ?*usize) callconv(.c) ?[*:0]const u8, "g_variant_get_string") orelse lib.lookup(*const fn (?*anyopaque, ?*usize) callconv(.c) ?[*:0]const u8, "g_variant_get_string");
        syms.g_filename_from_uri = g.lookup(*const fn ([*:0]const u8, ?*?[*:0]u8, ?*?*GError) callconv(.c) ?[*:0]u8, "g_filename_from_uri") orelse lib.lookup(*const fn ([*:0]const u8, ?*?[*:0]u8, ?*?*GError) callconv(.c) ?[*:0]u8, "g_filename_from_uri");
        syms.g_free = g.lookup(*const fn (?*anyopaque) callconv(.c) void, "g_free") orelse lib.lookup(*const fn (?*anyopaque) callconv(.c) void, "g_free");
        syms.g_error_free = g.lookup(*const fn (?*GError) callconv(.c) void, "g_error_free") orelse lib.lookup(*const fn (?*GError) callconv(.c) void, "g_error_free");
    }

    // Resolve GIO GDBus helpers (prefer libgio-2.0, fallback to WPEWebKit)
    {
        const gio = if (gio_lib) |*glib| glib else &lib;
        syms.g_bus_get_sync = gio.lookup(*const fn (c_int, ?*anyopaque, ?*?*GError) callconv(.c) ?*anyopaque, "g_bus_get_sync") orelse lib.lookup(*const fn (c_int, ?*anyopaque, ?*?*GError) callconv(.c) ?*anyopaque, "g_bus_get_sync");
        syms.g_dbus_connection_get_unique_name = gio.lookup(*const fn (?*anyopaque) callconv(.c) ?[*:0]const u8, "g_dbus_connection_get_unique_name") orelse lib.lookup(*const fn (?*anyopaque) callconv(.c) ?[*:0]const u8, "g_dbus_connection_get_unique_name");
        syms.g_dbus_connection_signal_subscribe = gio.lookup(*const fn (?*anyopaque, ?[*:0]const u8, ?[*:0]const u8, ?[*:0]const u8, ?[*:0]const u8, ?[*:0]const u8, u32, ?*const anyopaque, ?*anyopaque, ?*const anyopaque) callconv(.c) u32, "g_dbus_connection_signal_subscribe") orelse lib.lookup(*const fn (?*anyopaque, ?[*:0]const u8, ?[*:0]const u8, ?[*:0]const u8, ?[*:0]const u8, ?[*:0]const u8, u32, ?*const anyopaque, ?*anyopaque, ?*const anyopaque) callconv(.c) u32, "g_dbus_connection_signal_subscribe");
        syms.g_dbus_connection_signal_unsubscribe = gio.lookup(*const fn (?*anyopaque, u32) callconv(.c) void, "g_dbus_connection_signal_unsubscribe") orelse lib.lookup(*const fn (?*anyopaque, u32) callconv(.c) void, "g_dbus_connection_signal_unsubscribe");
        syms.g_dbus_connection_call = gio.lookup(*const fn (?*anyopaque, ?[*:0]const u8, [*:0]const u8, [*:0]const u8, [*:0]const u8, ?*anyopaque, ?*anyopaque, u32, c_int, ?*anyopaque, ?*const anyopaque, ?*anyopaque) callconv(.c) void, "g_dbus_connection_call") orelse lib.lookup(*const fn (?*anyopaque, ?[*:0]const u8, [*:0]const u8, [*:0]const u8, [*:0]const u8, ?*anyopaque, ?*anyopaque, u32, c_int, ?*anyopaque, ?*const anyopaque, ?*anyopaque) callconv(.c) void, "g_dbus_connection_call");
        syms.g_dbus_connection_call_finish = gio.lookup(*const fn (?*anyopaque, ?*anyopaque, ?*?*GError) callconv(.c) ?*anyopaque, "g_dbus_connection_call_finish") orelse lib.lookup(*const fn (?*anyopaque, ?*anyopaque, ?*?*GError) callconv(.c) ?*anyopaque, "g_dbus_connection_call_finish");
    }

    if (soup_lib == null) {
        soup_lib = std.DynLib.open("libsoup-3.0.so.0") catch null;
    }
    if (soup_lib) |*slib| {
        syms.soup_cookie_new = slib.lookup(*const fn ([*:0]const u8, [*:0]const u8, [*:0]const u8, [*:0]const u8, i64) callconv(.c) ?*anyopaque, "soup_cookie_new");
        syms.soup_cookie_set_secure = slib.lookup(*const fn (?*anyopaque, c_int) callconv(.c) void, "soup_cookie_set_secure");
        syms.soup_cookie_set_http_only = slib.lookup(*const fn (?*anyopaque, c_int) callconv(.c) void, "soup_cookie_set_http_only");
        syms.soup_cookie_free = slib.lookup(*const fn (?*anyopaque) callconv(.c) void, "soup_cookie_free");
    } else {
        syms.soup_cookie_new = lib.lookup(*const fn ([*:0]const u8, [*:0]const u8, [*:0]const u8, [*:0]const u8, i64) callconv(.c) ?*anyopaque, "soup_cookie_new");
        syms.soup_cookie_set_secure = lib.lookup(*const fn (?*anyopaque, c_int) callconv(.c) void, "soup_cookie_set_secure");
        syms.soup_cookie_set_http_only = lib.lookup(*const fn (?*anyopaque, c_int) callconv(.c) void, "soup_cookie_set_http_only");
        syms.soup_cookie_free = lib.lookup(*const fn (?*anyopaque) callconv(.c) void, "soup_cookie_free");
    }

    errdefer {
        deinit();
        syms = .{};
    }

    wl_display_handle = wl_display;
    parent_surface_handle = wl_surface;
    wl_subcompositor_handle = wl_subcompositor;
    wl_compositor_handle = wl_compositor;
    default_vp_x = x;
    default_vp_y = y;
    default_vp_w = if (width > 0) @intCast(width) else 1;
    default_vp_h = if (height > 0) @intCast(height) else 1;

    std.debug.print("[ZAWRA-WPE] Attached Wayland handles: disp={?*anyopaque}, surf={?*anyopaque}, subcomp={?*anyopaque}, comp={?*anyopaque}\n", .{ wl_display, wl_surface, wl_subcompositor, wl_compositor });

    // 1. Configure parent surface for subsurface attachment
    // Sole-reader contract: once WPEDisplayWayland connects to wl_display, its GLib GSource
    // becomes the sole reader/dispatcher on wl_display; callers must not call ZG_PollEvents.
    if (syms.wpe_display_wayland_set_custom_wl_display) |f| f(wl_display);
    if (syms.wpe_toplevel_wayland_set_parent_surface) |f| f(wl_surface, wl_subcompositor, x, y);

    // 2. Initialize Wayland WPE display
    const display_new_fn = syms.wpe_display_wayland_new orelse return error.MissingSymbol;
    const display = display_new_fn() orelse return error.DisplayCreateFailed;
    wpe_display = display;

    if (syms.wpe_display_connect) |connect_fn| {
        var err: ?*anyopaque = null;
        if (connect_fn(display, &err) == 0) {
            std.debug.print("[ZAWRA-WPE] wpe_display_connect failed\n", .{});
            return error.DisplayConnectFailed;
        }
    }

    // Enable prefers-color-scheme: dark for websites via WPEPlatform settings
    setDarkMode(web_dark_mode);

    // 3. WebKit 2.54 Memory Governance — Network Process (must be set before network session spawns)
    if (syms.webkit_network_session_set_memory_pressure_settings) |set_net_mem| {
        if (createMemoryPressureSettings(256, 0.5, 0.75, 1.0, 15.0)) |net_mem| {
            defer if (syms.webkit_memory_pressure_settings_free) |free_fn| free_fn(net_mem);
            set_net_mem(net_mem);
            std.debug.print("[ZAWRA-WPE] Network process memory pressure configured (limit=256MB, poll=15.0s)\n", .{});
        }
    }

    // 4. WebKit 2.54 Memory Governance — Shared WebKitWebContext (Web Processes)
    if (syms.webkit_web_context_get_type) |ctx_type_fn| {
        if (syms.g_object_new) |g_object_new_fn| {
            if (createMemoryPressureSettings(768, 0.5, 0.75, 1.0, 10.0)) |web_mem| {
                defer if (syms.webkit_memory_pressure_settings_free) |free_fn| free_fn(web_mem);
                const ctx_type = ctx_type_fn();
                if (g_object_new_fn(ctx_type, "memory-pressure-settings", web_mem, @as(?*anyopaque, null))) |ctx| {
                    web_context = ctx;
                    owns_web_context = true;
                    std.debug.print("[ZAWRA-WPE] Shared WebKitWebContext created with memory pressure (limit=768MB, poll=10.0s)\n", .{});
                }
            }
        }
    }
    if (web_context == null) {
        if (syms.webkit_web_context_get_default) |get_def_ctx| {
            web_context = get_def_ctx();
            owns_web_context = false;
        }
    }
    if (web_context) |ctx| {
        if (syms.webkit_web_context_set_cache_model) |set_cache| {
            set_cache(ctx, WEBKIT_CACHE_MODEL_DOCUMENT_BROWSER);
            std.debug.print("[ZAWRA-WPE] WebKitWebContext cache model set to DOCUMENT_BROWSER (2)\n", .{});
        }
    }

    // 5. Initialize shared NetworkSession (favicons + global download-started listener)
    if (syms.webkit_network_session_get_default) |get_def| {
        attachNetworkSession(get_def());
    }

    initialized = true;
    register_cookie_inserter_fn(&addCookieToWebKit);
    if (std.c.getenv("ZAWRA_IMPORT_COOKIES")) |src_ptr| {
        _ = import_cookies_fn(src_ptr);
    }
    std.debug.print("[ZAWRA-WPE] Shared WPEPlatform & WebKitWebContext initialized successfully\n", .{});
}

fn createMemoryPressureSettings(
    memory_limit_mb: c_uint,
    conservative: f64,
    strict: f64,
    kill: f64,
    poll_interval_s: f64,
) ?*anyopaque {
    const new_fn = syms.webkit_memory_pressure_settings_new orelse return null;
    const settings = new_fn() orelse return null;
    // WebKit initializes strictThresholdFraction to 0.5 and asserts
    // conservative < strict <= kill; apply higher thresholds before lower ones.
    if (syms.webkit_memory_pressure_settings_set_memory_limit) |f| f(settings, memory_limit_mb);
    if (syms.webkit_memory_pressure_settings_set_kill_threshold) |f| f(settings, kill);
    if (syms.webkit_memory_pressure_settings_set_strict_threshold) |f| f(settings, strict);
    if (syms.webkit_memory_pressure_settings_set_conservative_threshold) |f| f(settings, conservative);
    if (syms.webkit_memory_pressure_settings_set_poll_interval) |f| f(settings, poll_interval_s);
    return settings;
}

fn attachNetworkSession(maybe_session: ?*anyopaque) void {
    if (network_session != null) return;
    const ns = maybe_session orelse return;
    network_session = ns;
    if (syms.webkit_website_data_manager_set_favicons_enabled) |set_fav| {
        if (syms.webkit_network_session_get_website_data_manager) |get_wdm| {
            if (get_wdm(ns)) |wdm| {
                set_fav(wdm, 1);
            }
        }
    }
    if (syms.webkit_network_session_get_cookie_manager) |get_cm| {
        if (syms.webkit_cookie_manager_set_persistent_storage) |set_storage| {
            if (get_cm(ns)) |cm| {
                set_storage(cm, "/home/intro/.zawra/profile/cookies.txt", 0);
            }
        }
    }
    if (syms.g_signal_connect_data) |connect_sig| {
        download_started_handler_id = connect_sig(ns, "download-started", @ptrCast(&onDownloadStarted), null, null, 0);
    }
}

fn getOrCreateEphemeralSession() ?*anyopaque {
    if (ephemeral_network_session) |ns| return ns;
    const new_ephemeral = syms.webkit_network_session_new_ephemeral orelse return null;
    if (syms.webkit_network_session_set_memory_pressure_settings) |set_net_mem| {
        if (createMemoryPressureSettings(256, 0.5, 0.75, 1.0, 15.0)) |net_mem| {
            defer if (syms.webkit_memory_pressure_settings_free) |free_fn| free_fn(net_mem);
            set_net_mem(net_mem);
        }
    }
    const ns = new_ephemeral() orelse return null;
    if (syms.webkit_website_data_manager_set_favicons_enabled) |set_fav| {
        if (syms.webkit_network_session_get_website_data_manager) |get_wdm| {
            if (get_wdm(ns)) |wdm| {
                set_fav(wdm, 1);
            }
        }
    }
    if (syms.webkit_network_session_get_cookie_manager) |get_cm| {
        if (syms.webkit_cookie_manager_set_persistent_storage) |set_storage| {
            if (get_cm(ns)) |cm| {
                set_storage(cm, "/home/intro/.zawra/profile/cookies.txt", 0);
            }
        }
    }
    ephemeral_network_session = ns;
    std.debug.print("[ZAWRA-WPE] Created lazy ephemeral WebKitNetworkSession (256MB memory pressure)\n", .{});
    return ns;
}

pub fn createTabView(tab_id: u32, vp_x: i32, vp_y: i32, vp_w: u32, vp_h: u32) !void {
    return createTabViewEx(tab_id, false, vp_x, vp_y, vp_w, vp_h);
}

pub fn createTabViewEx(tab_id: u32, is_private: bool, vp_x: i32, vp_y: i32, vp_w: u32, vp_h: u32) !void {
    if (!initialized) return error.NotInitialized;
    if (tab_id == 0) return error.InvalidTabId;
    if (findTabView(tab_id) != null) return;

    var slot: ?*TabWebView = null;
    for (&tab_views) |*tv| {
        if (!tv.in_use) {
            slot = tv;
            break;
        }
    }
    const tv = slot orelse return error.TabPoolFull;

    const display = wpe_display orelse return error.NotInitialized;
    const view_type_fn = syms.webkit_web_view_get_type orelse return error.MissingSymbol;
    const g_object_new_fn = syms.g_object_new orelse return error.MissingSymbol;

    if (syms.wpe_toplevel_wayland_set_parent_surface) |set_parent| {
        set_parent(parent_surface_handle, wl_subcompositor_handle, vp_x, vp_y);
    }

    const view_type = view_type_fn();
    const eph_session: ?*anyopaque = if (is_private) getOrCreateEphemeralSession() else null;
    const created_view = if (eph_session) |ns| blk: {
        if (web_context) |ctx| {
            break :blk g_object_new_fn(
                view_type,
                "display",
                display,
                @as([*:0]const u8, "web-context"),
                ctx,
                @as([*:0]const u8, "network-session"),
                ns,
                @as(?*anyopaque, null),
            );
        } else {
            break :blk g_object_new_fn(
                view_type,
                "display",
                display,
                @as([*:0]const u8, "network-session"),
                ns,
                @as(?*anyopaque, null),
            );
        }
    } else if (web_context) |ctx|
        g_object_new_fn(view_type, "display", display, @as([*:0]const u8, "web-context"), ctx, @as(?*anyopaque, null))
    else
        g_object_new_fn(view_type, "display", display, @as(?*anyopaque, null));
    const wv = created_view orelse return error.WebViewCreateFailed;

    if (syms.webkit_web_view_get_settings) |get_settings_fn| {
        if (get_settings_fn(wv)) |settings| {
            if (syms.webkit_settings_set_user_agent) |set_ua_fn| {
                set_ua_fn(settings, "Mozilla/5.0 (X11; Linux x86_64) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.0 Safari/605.1.15");
            }
            if (syms.webkit_settings_set_enable_developer_extras) |set_dev_extras_fn| {
                set_dev_extras_fn(settings, 1);
            }
        }
    }

    var sig_ids: [8]c_ulong = .{ 0, 0, 0, 0, 0, 0, 0, 0 };
    if (syms.g_signal_connect_data) |connect_sig| {
        const ud: ?*anyopaque = @ptrFromInt(@as(usize, tab_id));
        sig_ids[0] = connect_sig(wv, "web-process-terminated", @ptrCast(&onWebProcessTerminated), ud, null, 0);
        sig_ids[1] = connect_sig(wv, "load-failed", @ptrCast(&onLoadFailed), ud, null, 0);
        sig_ids[2] = connect_sig(wv, "load-changed", @ptrCast(&onLoadChanged), ud, null, 0);
        sig_ids[3] = connect_sig(wv, "notify::uri", @ptrCast(&onNotifyUri), ud, null, 0);
        sig_ids[4] = connect_sig(wv, "notify::title", @ptrCast(&onNotifyTitle), ud, null, 0);
        sig_ids[5] = connect_sig(wv, "notify::page-icons", @ptrCast(&onNotifyPageIcons), ud, null, 0);
        sig_ids[6] = connect_sig(wv, "create", @ptrCast(&onCreateNewView), ud, null, 0);
        sig_ids[7] = connect_sig(wv, "run-file-chooser", @ptrCast(&onRunFileChooser), ud, null, 0);
    }

    if (!is_private and network_session == null) {
        if (syms.webkit_web_view_get_network_session) |get_ns| {
            attachNetworkSession(get_ns(wv));
        }
    }

    var tab_wpe_view: ?*anyopaque = null;
    var tab_toplevel: ?*anyopaque = null;
    var tab_subsurface: ?*anyopaque = null;
    var tab_child_surface: ?*anyopaque = null;

    if (syms.webkit_web_view_get_wpe_view) |f| {
        tab_wpe_view = f(wv);
    }
    if (syms.wpe_view_get_toplevel) |f| {
        tab_toplevel = f(tab_wpe_view);
    }
    if (syms.wpe_toplevel_wayland_get_wl_subsurface) |f| {
        if (tab_toplevel) |top| tab_subsurface = f(top);
    }
    if (syms.wpe_toplevel_wayland_get_wl_surface) |f| {
        if (tab_toplevel) |top| tab_child_surface = f(top);
    }

    const safe_w: u32 = if (vp_w > 0) vp_w else 1;
    const safe_h: u32 = if (vp_h > 0) vp_h else 1;

    if (tab_toplevel) |top| {
        if (syms.wpe_toplevel_wayland_set_subsurface_position) |f| f(top, vp_x, vp_y);
        if (syms.wpe_toplevel_resize) |f| f(top, @intCast(safe_w), @intCast(safe_h));
    }
    if (tab_subsurface) |sub| {
        const wl_sub: *wayland.wl_subsurface = @ptrCast(@alignCast(sub));
        wayland.wl_subsurface_set_desync(wl_sub);
    }
    applyEmptyInputRegionForSurface(tab_child_surface);

    // Keep newly created tab view detached & hidden until explicitly activated
    if (tab_wpe_view) |v| {
        if (syms.wpe_view_set_visible) |f| f(v, 0);
    }
    detachSurfaceBuffer(tab_child_surface);

    tv.* = TabWebView{
        .in_use = true,
        .tab_id = tab_id,
        .is_private = is_private,
        .web_view = wv,
        .wpe_view = tab_wpe_view,
        .toplevel = tab_toplevel,
        .child_surface = tab_child_surface,
        .subsurface = tab_subsurface,
        .signal_handler_ids = sig_ids,
        .visible = false,
        .pending_first_commit = false,
        .has_loaded = false,
        .last_w = safe_w,
        .last_h = safe_h,
        .last_x = vp_x,
        .last_y = vp_y,
    };

    if (active_tab_id == tab_id) {
        global_web_view = wv;
    }

    std.debug.print("[ZAWRA-WPE] Created TabWebView tab_id={d} ({}, {}, {}x{})\n", .{ tab_id, vp_x, vp_y, safe_w, safe_h });
}

fn destroyTabViewSlot(tv: *TabWebView) void {
    if (!tv.in_use) return;
    const closed_id = tv.tab_id;

    // 1. Disconnect all 8 WebKitWebView signals first so no callbacks fire during teardown
    if (syms.g_signal_handler_disconnect) |disconnect_sig| {
        if (tv.web_view) |wv| {
            for (&tv.signal_handler_ids) |*id| {
                if (id.* != 0) {
                    disconnect_sig(wv, id.*);
                    id.* = 0;
                }
            }
        }
    }

    // 2. Unfocus/unmap WPEView only if currently visible (avoid double-unmap), then detach buffer
    if (tv.visible) {
        if (tv.wpe_view) |v| {
            if (syms.wpe_view_focus_out) |f| f(v);
            if (syms.wpe_view_unmap) |f| f(v);
            if (syms.wpe_view_set_visible) |f| f(v, 0);
        }
        tv.visible = false;
    }
    detachSurfaceBuffer(tv.child_surface);

    // 3. Unref WebKitWebView — WPEToplevelWayland owns wl_subsurface and child wl_surface
    // and destroys them in strict LIFO order (wl_subsurface then wl_surface) on dispose.
    if (syms.g_object_unref) |unref_fn| {
        if (tv.web_view) |wv| {
            unref_fn(wv);
        }
    }

    tv.* = .{};
    if (active_tab_id == closed_id) {
        active_tab_id = 0;
        global_web_view = null;
    }
    std.debug.print("[ZAWRA-WPE] Destroyed TabWebView tab_id={d}\n", .{closed_id});
}

pub fn destroyTabView(tab_id: u32) void {
    if (findTabView(tab_id)) |tv| {
        destroyTabViewSlot(tv);
    }
}

pub fn setActiveTab(tab_id: u32, show_subsurface: bool, vp_x: i32, vp_y: i32, vp_w: u32, vp_h: u32) void {
    if (vp_w > 0 and vp_h > 0) {
        default_vp_x = vp_x;
        default_vp_y = vp_y;
        default_vp_w = vp_w;
        default_vp_h = vp_h;
    }
    active_subsurface_allowed = show_subsurface;

    if (!initialized) {
        active_tab_id = tab_id;
        return;
    }

    for (&tab_views) |*other_tv| {
        if (other_tv.in_use and other_tv.tab_id != tab_id and (other_tv.visible or other_tv.tab_id == active_tab_id)) {
            hideTabView(other_tv);
        }
    }

    active_tab_id = tab_id;
    var maybe_tv = findTabView(tab_id);
    if (maybe_tv == null and tab_id != 0 and show_subsurface) {
        createTabView(tab_id, default_vp_x, default_vp_y, default_vp_w, default_vp_h) catch |err| {
            std.debug.print("[ZAWRA-WPE] Lazy createTabView({d}) failed: {}\n", .{ tab_id, err });
        };
        maybe_tv = findTabView(tab_id);
    }

    if (maybe_tv) |tv| {
        global_web_view = tv.web_view;
        const target_w: u32 = if (vp_w > 0) vp_w else default_vp_w;
        const target_h: u32 = if (vp_h > 0) vp_h else default_vp_h;
        if (tv.toplevel) |top| {
            if (tv.last_x != vp_x or tv.last_y != vp_y) {
                if (syms.wpe_toplevel_wayland_set_subsurface_position) |f| f(top, vp_x, vp_y);
                tv.last_x = vp_x;
                tv.last_y = vp_y;
            }
            if (tv.last_w != target_w or tv.last_h != target_h) {
                if (syms.wpe_toplevel_resize) |f| f(top, @intCast(target_w), @intCast(target_h));
                applyEmptyInputRegionForSurface(tv.child_surface);
                tv.last_w = target_w;
                tv.last_h = target_h;
            }
        }
        if (show_subsurface and !tv.pending_first_commit) {
            showTabView(tv);
        } else {
            hideTabView(tv);
        }
    } else {
        global_web_view = null;
    }
}

fn addCookieToWebKit(
    name: [*:0]const u8,
    value: [*:0]const u8,
    domain: [*:0]const u8,
    path: [*:0]const u8,
    max_age: i64,
    is_secure: c_int,
    is_http_only: c_int,
) callconv(.c) void {
    const get_session = syms.webkit_network_session_get_default orelse return;
    const get_cm = syms.webkit_network_session_get_cookie_manager orelse return;
    const add_cookie = syms.webkit_cookie_manager_add_cookie orelse return;
    const cookie_new = syms.soup_cookie_new orelse return;
    const cookie_free = syms.soup_cookie_free orelse return;

    const session = get_session() orelse return;
    const manager = get_cm(session) orelse return;
    const cookie = cookie_new(name, value, domain, path, max_age) orelse return;
    if (syms.soup_cookie_set_secure) |set_sec| set_sec(cookie, is_secure);
    if (syms.soup_cookie_set_http_only) |set_http| set_http(cookie, is_http_only);
    add_cookie(manager, cookie, null, null, null);
    cookie_free(cookie);
}

pub fn deinit() void {
    var has_any_tab = false;
    for (&tab_views) |*tv| {
        if (tv.in_use) {
            has_any_tab = true;
            break;
        }
    }
    if (!initialized and !has_any_tab and wpe_display == null and web_context == null and ephemeral_network_session == null) {
        return;
    }

    // 1. Disconnect global download listener on shared network_session
    if (syms.g_signal_handler_disconnect) |disconnect_sig| {
        if (network_session) |ns| {
            if (download_started_handler_id != 0) {
                disconnect_sig(ns, download_started_handler_id);
                download_started_handler_id = 0;
            }
        }
    }

    // 2. Destroy every remaining TabWebView in reverse order (LIFO) before tearing down shared context/display
    var idx: usize = tab_views.len;
    while (idx > 0) {
        idx -= 1;
        if (tab_views[idx].in_use) {
            destroyTabViewSlot(&tab_views[idx]);
        }
    }

    // 3. Unref shared WebKitWebContext (if owned) and WPEDisplayWayland while wl_display is still alive
    if (syms.g_object_unref) |unref_fn| {
        if (ephemeral_network_session) |ens| {
            unref_fn(ens);
        }
        if (owns_web_context) {
            if (web_context) |ctx| {
                unref_fn(ctx);
            }
        }
        if (wpe_display) |disp| {
            unref_fn(disp);
        }
    }

    var i: usize = 0;
    while (i < 16) : (i += 1) {
        if (g_main_context_iteration_fn(null, 0) == 0) break;
    }

    global_web_view = null;
    active_tab_id = 0;
    active_subsurface_allowed = false;
    wl_display_handle = null;
    wl_compositor_handle = null;
    wl_subcompositor_handle = null;
    parent_surface_handle = null;
    wpe_display = null;
    web_context = null;
    owns_web_context = false;
    network_session = null;
    ephemeral_network_session = null;
    download_started_handler_id = 0;
    initialized = false;
    syms = .{};
}

pub fn pumpEvents() void {
    const start_ns = getMonotonicNs();
    const max_budget_ns: i64 = 5_000_000;
    var budget: usize = 0;
    while (g_main_context_iteration_fn(null, 0) != 0) {
        budget += 1;
        if (budget >= 256) break;
        if (getMonotonicNs() - start_ns >= max_budget_ns) break;
    }
    checkSupervisorStatus();
}

pub fn pumpEventsSingle() c_int {
    return g_main_context_iteration_fn(null, 0);
}

pub fn detachSubsurfaceBuffer() void {
    if (findActiveTabView()) |tv| {
        detachSurfaceBuffer(tv.child_surface);
    }
}

const WEBKIT_USER_CONTENT_INJECT_ALL_FRAMES: c_int = 0;
const WEBKIT_USER_CONTENT_INJECT_TOP_FRAME: c_int = 1;
const WEBKIT_USER_SCRIPT_INJECT_AT_DOCUMENT_START: c_int = 0;
const WEBKIT_USER_STYLE_LEVEL_USER: c_int = 0;

/// Queries Zawra Sieve for per-page scriptlets (`document_start`, top-frame) and
/// cosmetic element-hiding CSS, replacing any previously registered entries on the
/// active `WebKitUserContentManager`.
pub fn applySieveForUrl(url: []const u8) void {
    const tv = findActiveTabView() orelse return;
    const view = tv.web_view orelse return;
    applySieveForUrlOnView(view, url);
}

fn applySieveForUrlOnView(view: *anyopaque, url: []const u8) void {
    if (url.len == 0 or std.mem.startsWith(u8, url, "zawra://") or std.mem.startsWith(u8, url, "about:")) {
        return;
    }
    const get_ucm = syms.webkit_web_view_get_user_content_manager orelse return;
    const ucm = get_ucm(view) orelse return;

    var url_buf: [2048:0]u8 = undefined;
    if (url.len >= url_buf.len) {
        return;
    }
    @memcpy(url_buf[0..url.len], url);
    url_buf[url.len] = 0;

    if (syms.webkit_user_content_manager_remove_all_scripts) |remove_scripts| {
        remove_scripts(ucm);
    }
    if (syms.webkit_user_content_manager_remove_all_style_sheets) |remove_sheets| {
        remove_sheets(ucm);
    }

    if (sieve_get_injected_script_fn(&url_buf)) |script_ptr| {
        defer sieve_free_string_fn(script_ptr);
        if (syms.webkit_user_script_new) |script_new| {
            if (syms.webkit_user_content_manager_add_script) |add_script| {
                if (script_new(
                    script_ptr,
                    WEBKIT_USER_CONTENT_INJECT_TOP_FRAME,
                    WEBKIT_USER_SCRIPT_INJECT_AT_DOCUMENT_START,
                    null,
                    null,
                )) |user_script| {
                    defer if (syms.webkit_user_script_unref) |unref_script| unref_script(user_script);
                    add_script(ucm, user_script);
                }
            }
        }
    }

    if (sieve_get_cosmetic_css_fn(&url_buf)) |css_ptr| {
        defer sieve_free_string_fn(css_ptr);
        if (syms.webkit_user_style_sheet_new) |sheet_new| {
            if (syms.webkit_user_content_manager_add_style_sheet) |add_sheet| {
                if (sheet_new(
                    css_ptr,
                    WEBKIT_USER_CONTENT_INJECT_ALL_FRAMES,
                    WEBKIT_USER_STYLE_LEVEL_USER,
                    null,
                    null,
                )) |user_sheet| {
                    defer if (syms.webkit_user_style_sheet_unref) |unref_sheet| unref_sheet(user_sheet);
                    add_sheet(ucm, user_sheet);
                }
            }
        }
    }
}

fn ensureActiveTabView() ?*TabWebView {
    if (!initialized) return null;
    if (findActiveTabView()) |tv| return tv;
    const tid: u32 = if (active_tab_id != 0) active_tab_id else 1;
    active_tab_id = tid;
    createTabView(tid, default_vp_x, default_vp_y, default_vp_w, default_vp_h) catch |err| {
        std.debug.print("[ZAWRA-WPE] Lazy ensureActiveTabView({d}) failed: {}\n", .{ tid, err });
        return null;
    };
    return findTabView(tid);
}

pub fn loadUrl(url: []const u8) void {
    if (std.mem.startsWith(u8, url, "zawra://") or std.mem.startsWith(u8, url, "about:")) {
        return;
    }
    const tv = ensureActiveTabView() orelse return;
    const view = tv.web_view orelse return;
    const load_fn = syms.webkit_web_view_load_uri orelse return;

    var buf: [2048:0]u8 = undefined;
    if (url.len >= buf.len) {
        std.debug.print("[ZAWRA-WPE] URL too long ({} bytes)\n", .{url.len});
        return;
    }
    @memcpy(buf[0..url.len], url);
    buf[url.len] = 0;

    // Zero stale-frame flash: if this tab was showing an internal page (detached),
    // keep its wl_surface detached until WebKit emits WEBKIT_LOAD_COMMITTED.
    if (!tv.visible) {
        tv.pending_first_commit = true;
        detachSurfaceBuffer(tv.child_surface);
    }
    tv.has_loaded = true;

    applySieveForUrlOnView(view, url);

    nav_t0_ns = getMonotonicNs();
    nav_started_ms = 0.0;
    nav_committed_ms = 0.0;
    nav_finished_ms = 0.0;
    @memcpy(nav_url_buf[0..url.len], url);
    nav_url_len = url.len;

    std.debug.print("[ZAWRA-WPE] Tab {d} loading URL: {s}\n", .{ tv.tab_id, buf[0..url.len] });
    load_fn(view, &buf);
}

pub var test_reload_count: u32 = 0;
pub var test_reload_bypass_count: u32 = 0;
pub var test_back_count: u32 = 0;
pub var test_forward_count: u32 = 0;

fn activeWebViewPtr() ?*anyopaque {
    if (findActiveTabView()) |tv| {
        if (tv.web_view) |wv| return wv;
    }
    return global_web_view;
}

pub fn reload() void {
    test_reload_count += 1;
    const view = activeWebViewPtr() orelse return;
    if (syms.webkit_web_view_reload) |f| {
        std.debug.print("[ZAWRA-WPE] Reloading page\n", .{});
        f(view);
    }
}

pub fn reloadBypassCache() void {
    test_reload_bypass_count += 1;
    const view = activeWebViewPtr() orelse return;
    if (syms.webkit_web_view_reload_bypass_cache) |f| {
        std.debug.print("[ZAWRA-WPE] Reloading page (bypass cache)\n", .{});
        f(view);
    }
}

pub fn goBack() void {
    test_back_count += 1;
    const view = activeWebViewPtr() orelse return;
    if (syms.webkit_web_view_go_back) |f| {
        std.debug.print("[ZAWRA-WPE] Going back\n", .{});
        f(view);
    }
}

pub fn goForward() void {
    test_forward_count += 1;
    const view = activeWebViewPtr() orelse return;
    if (syms.webkit_web_view_go_forward) |f| {
        std.debug.print("[ZAWRA-WPE] Going forward\n", .{});
        f(view);
    }
}

pub fn canGoBack() bool {
    const view = activeWebViewPtr() orelse return false;
    if (syms.webkit_web_view_can_go_back) |f| {
        return f(view) != 0;
    }
    return false;
}

pub fn canGoForward() bool {
    const view = activeWebViewPtr() orelse return false;
    if (syms.webkit_web_view_can_go_forward) |f| {
        return f(view) != 0;
    }
    return false;
}

pub var web_dark_mode: bool = true;
pub var test_dark_mode_calls: u32 = 0;

pub fn setDarkMode(enabled: bool) void {
    web_dark_mode = enabled;
    test_dark_mode_calls += 1;
    const display = wpe_display orelse return;
    const get_wpe_settings = syms.wpe_display_get_settings orelse return;
    const wpe_settings = get_wpe_settings(display) orelse return;
    const set_bool = syms.wpe_settings_set_boolean orelse return;
    var dark_err: ?*anyopaque = null;
    _ = set_bool(wpe_settings, "/wpe-platform/dark-mode", if (enabled) 1 else 0, 1, &dark_err);
}

pub const ZOOM_STEP: f64 = 0.1;
pub const ZOOM_MIN: f64 = 0.5;
pub const ZOOM_MAX: f64 = 3.0;

pub var test_zoom_level: f64 = 1.0;
pub var test_zoom_in_count: u32 = 0;
pub var test_zoom_out_count: u32 = 0;
pub var test_zoom_reset_count: u32 = 0;

pub fn getZoomLevel() f64 {
    if (activeWebViewPtr()) |view| {
        if (syms.webkit_web_view_get_zoom_level) |get_fn| {
            return get_fn(view);
        }
    }
    return test_zoom_level;
}

pub fn setZoomLevel(level: f64) void {
    const clamped = @max(ZOOM_MIN, @min(ZOOM_MAX, level));
    test_zoom_level = clamped;
    const view = activeWebViewPtr() orelse return;
    if (syms.webkit_web_view_set_zoom_level) |set_fn| {
        set_fn(view, clamped);
    }
}

pub fn zoomIn() void {
    test_zoom_in_count += 1;
    const current = getZoomLevel();
    const next = @round((current + ZOOM_STEP) * 10.0) / 10.0;
    setZoomLevel(next);
}

pub fn zoomOut() void {
    test_zoom_out_count += 1;
    const current = getZoomLevel();
    const next = @round((current - ZOOM_STEP) * 10.0) / 10.0;
    setZoomLevel(next);
}

pub fn zoomReset() void {
    test_zoom_reset_count += 1;
    setZoomLevel(1.0);
}

const WEBKIT_FIND_OPTIONS_CASE_INSENSITIVE: u32 = 1 << 0;
const WEBKIT_FIND_OPTIONS_WRAP_AROUND: u32 = 1 << 4;

pub var test_find_search_count: u32 = 0;
pub var test_find_next_count: u32 = 0;
pub var test_find_prev_count: u32 = 0;
pub var test_find_finish_count: u32 = 0;

pub fn findText(query: []const u8) void {
    test_find_search_count += 1;
    const view = activeWebViewPtr() orelse return;
    const get_fc = syms.webkit_web_view_get_find_controller orelse return;
    const fc = get_fc(view) orelse return;
    if (query.len == 0) {
        if (syms.webkit_find_controller_search_finish) |finish_fn| {
            finish_fn(fc);
        }
        return;
    }
    const search_fn = syms.webkit_find_controller_search orelse return;
    var buf: [129:0]u8 = undefined;
    const copy_len = @min(query.len, 128);
    @memcpy(buf[0..copy_len], query[0..copy_len]);
    buf[copy_len] = 0;
    search_fn(fc, &buf, WEBKIT_FIND_OPTIONS_CASE_INSENSITIVE | WEBKIT_FIND_OPTIONS_WRAP_AROUND, 1000);
}

pub fn findNext() void {
    test_find_next_count += 1;
    const view = activeWebViewPtr() orelse return;
    const get_fc = syms.webkit_web_view_get_find_controller orelse return;
    const fc = get_fc(view) orelse return;
    if (syms.webkit_find_controller_search_next) |next_fn| {
        next_fn(fc);
    }
}

pub fn findPrev() void {
    test_find_prev_count += 1;
    const view = activeWebViewPtr() orelse return;
    const get_fc = syms.webkit_web_view_get_find_controller orelse return;
    const fc = get_fc(view) orelse return;
    if (syms.webkit_find_controller_search_previous) |prev_fn| {
        prev_fn(fc);
    }
}

pub fn findFinish() void {
    test_find_finish_count += 1;
    const view = activeWebViewPtr() orelse return;
    const get_fc = syms.webkit_web_view_get_find_controller orelse return;
    const fc = get_fc(view) orelse return;
    if (syms.webkit_find_controller_search_finish) |finish_fn| {
        finish_fn(fc);
    }
}

pub fn sieveGetBlockedCount() u64 {
    return sieve_get_blocked_count_fn();
}

pub fn sieveGetTotalRequests() u64 {
    return sieve_get_total_requests_fn();
}

pub fn sieveIsDomainEnabled(domain: []const u8) bool {
    if (domain.len == 0) return true;
    var buf: [256:0]u8 = undefined;
    const copy_len = @min(domain.len, 255);
    @memcpy(buf[0..copy_len], domain[0..copy_len]);
    buf[copy_len] = 0;
    return sieve_is_domain_enabled_fn(&buf) != 0;
}

pub fn sieveSetDomainEnabled(domain: []const u8, enabled: bool) bool {
    if (domain.len == 0) return false;
    var buf: [256:0]u8 = undefined;
    const copy_len = @min(domain.len, 255);
    @memcpy(buf[0..copy_len], domain[0..copy_len]);
    buf[copy_len] = 0;
    return sieve_set_domain_enabled_fn(&buf, if (enabled) 1 else 0) != 0;
}

pub fn resize(width: u32, height: u32) void {
    const safe_w: u32 = if (width > 0) width else 1;
    const safe_h: u32 = if (height > 0) height else 1;
    default_vp_w = safe_w;
    default_vp_h = safe_h;
    const tv = findActiveTabView() orelse return;
    const top = tv.toplevel orelse return;
    if (syms.wpe_toplevel_resize) |f| {
        f(top, @intCast(safe_w), @intCast(safe_h));
    }
    tv.last_w = safe_w;
    tv.last_h = safe_h;
    applyEmptyInputRegionForSurface(tv.child_surface);
}

pub fn setFocus(focused: bool) void {
    const tv = findActiveTabView() orelse return;
    const view = tv.wpe_view orelse return;
    if (focused) {
        if (syms.wpe_view_focus_in) |f| f(view);
    } else {
        if (syms.wpe_view_focus_out) |f| f(view);
    }
}

pub fn setSubsurfacePosition(x: i32, y: i32) void {
    default_vp_x = x;
    default_vp_y = y;
    const tv = findActiveTabView() orelse return;
    const top = tv.toplevel orelse return;
    if (syms.wpe_toplevel_wayland_set_subsurface_position) |f| {
        f(top, x, y);
    }
    tv.last_x = x;
    tv.last_y = y;
}

pub fn setSubsurfaceVisible(visible: bool) void {
    active_subsurface_allowed = visible;
    const tv = findActiveTabView() orelse return;
    if (visible) {
        if (tv.pending_first_commit) return;
        showTabView(tv);
    } else {
        tv.pending_first_commit = false;
        hideTabView(tv);
    }
}

pub fn sendPointer(event_type: u32, local_x: f64, local_y: f64, button: u32, state: u32) void {
    const tv = findActiveTabView() orelse return;
    const view = tv.wpe_view orelse return;
    const event_fn = syms.wpe_view_event orelse return;
    const unref_fn = syms.wpe_event_unref orelse return;

    const ev: ?*anyopaque = switch (event_type) {
        0 => if (syms.wpe_event_pointer_move_new) |f|
            f(3, view, 0, 0, 0, local_x, local_y, 0.0, 0.0)
        else
            null,
        1 => if (syms.wpe_event_pointer_button_new) |f|
            f(1, view, 0, 0, 0, if (button == 0) 1 else button, local_x, local_y, 1)
        else
            null,
        2 => if (syms.wpe_event_pointer_button_new) |f|
            f(2, view, 0, 0, 0, if (button == 0) 1 else button, local_x, local_y, 0)
        else
            null,
        3 => if (syms.wpe_event_scroll_new) |f| blk: {
            // `button` carries wl_pointer axis (0 = vertical, 1 = horizontal);
            // `state` carries wl_fixed_t (24.8 signed fixed point). WPE negates Wayland axis deltas.
            const fixed_val: i32 = @bitCast(state);
            const delta: f64 = -@as(f64, @floatFromInt(fixed_val)) / 256.0;
            const delta_x: f64 = if (button == 1) delta else 0.0;
            const delta_y: f64 = if (button == 0) delta else 0.0;
            break :blk f(view, 0, 0, 0, delta_x, delta_y, 1, 0, local_x, local_y);
        } else null,
        else => null,
    };

    if (ev) |e| {
        event_fn(view, e);
        unref_fn(e);
    }
}

pub fn sendScroll(local_x: f64, local_y: f64, delta_x: f64, delta_y: f64, source: u32, time_ms: u32, is_stop: bool) void {
    const tv = findActiveTabView() orelse return;
    const view = tv.wpe_view orelse return;
    const event_fn = syms.wpe_view_event orelse return;
    const unref_fn = syms.wpe_event_unref orelse return;
    const scroll_new_fn = syms.wpe_event_scroll_new orelse return;

    // `precise_deltas = 1` for Wayland wl_fixed_t pixel deltas; `is_stop = 1` triggers
    // WebKit kinetic/momentum coasting when `source == WPE_INPUT_SOURCE_TOUCHPAD` (4).
    const ev = scroll_new_fn(
        view,
        source,
        time_ms,
        0,
        delta_x,
        delta_y,
        1,
        if (is_stop) 1 else 0,
        local_x,
        local_y,
    ) orelse return;
    event_fn(view, ev);
    unref_fn(ev);
}

pub fn evdevToKeysym(key: u32, shift: bool) u32 {
    // 1. Special & Navigation Keys
    switch (key) {
        // Return / Enter
        28 => return 0xff0d, // KEY_ENTER -> XK_Return
        96 => return 0xff8d, // KEY_KPENTER -> XK_KP_Enter
        // Backspace
        14 => return 0xff08, // KEY_BACKSPACE -> XK_BackSpace
        // Tab
        15 => return if (shift) 0xfe20 else 0xff09, // KEY_TAB -> XK_ISO_Left_Tab / XK_Tab
        // Linefeed
        101 => return 0xff0a, // KEY_LINEFEED -> XK_Linefeed
        // Escape
        1 => return 0xff1b, // KEY_ESC -> XK_Escape
        // Space
        57 => return 0x0020, // KEY_SPACE -> XK_space
        // Delete & Insert
        111 => return 0xffff, // KEY_DELETE -> XK_Delete
        110 => return 0xff63, // KEY_INSERT -> XK_Insert
        // Directional arrows
        105 => return 0xff51, // KEY_LEFT -> XK_Left
        103 => return 0xff52, // KEY_UP -> XK_Up
        106 => return 0xff53, // KEY_RIGHT -> XK_Right
        108 => return 0xff54, // KEY_DOWN -> XK_Down
        // Navigation block
        102 => return 0xff50, // KEY_HOME -> XK_Home
        107 => return 0xff57, // KEY_END -> XK_End
        104 => return 0xff55, // KEY_PAGEUP -> XK_Page_Up
        109 => return 0xff56, // KEY_PAGEDOWN -> XK_Page_Down
        // Modifiers
        42 => return 0xffe1, // KEY_LEFTSHIFT -> XK_Shift_L
        54 => return 0xffe2, // KEY_RIGHTSHIFT -> XK_Shift_R
        29 => return 0xffe3, // KEY_LEFTCTRL -> XK_Control_L
        97 => return 0xffe4, // KEY_RIGHTCTRL -> XK_Control_R
        56 => return 0xffe9, // KEY_LEFTALT -> XK_Alt_L
        100 => return 0xffea, // KEY_RIGHTALT -> XK_Alt_R
        125 => return 0xffeb, // KEY_LEFTMETA -> XK_Super_L
        126 => return 0xffec, // KEY_RIGHTMETA -> XK_Super_R
        58 => return 0xffe5, // KEY_CAPSLOCK -> XK_Caps_Lock
        // Keypad numbers & operations
        82 => return 0xffb0, // KEY_KP0 -> XK_KP_0
        79 => return 0xffb1, // KEY_KP1 -> XK_KP_1
        80 => return 0xffb2, // KEY_KP2 -> XK_KP_2
        81 => return 0xffb3, // KEY_KP3 -> XK_KP_3
        75 => return 0xffb4, // KEY_KP4 -> XK_KP_4
        76 => return 0xffb5, // KEY_KP5 -> XK_KP_5
        77 => return 0xffb6, // KEY_KP6 -> XK_KP_6
        71 => return 0xffb7, // KEY_KP7 -> XK_KP_7
        72 => return 0xffb8, // KEY_KP8 -> XK_KP_8
        73 => return 0xffb9, // KEY_KP9 -> XK_KP_9
        83 => return 0xffae, // KEY_KPDOT -> XK_KP_Decimal
        98 => return 0xffaf, // KEY_KPSLASH -> XK_KP_Divide
        55 => return 0xffaa, // KEY_KPASTERISK -> XK_KP_Multiply
        74 => return 0xffad, // KEY_KPMINUS -> XK_KP_Subtract
        78 => return 0xffab, // KEY_KPPLUS -> XK_KP_Add
        117 => return 0xffbd, // KEY_KPEQUAL -> XK_KP_Equal
        // Function keys
        59 => return 0xffbe, // KEY_F1
        60 => return 0xffbf, // KEY_F2
        61 => return 0xffc0, // KEY_F3
        62 => return 0xffc1, // KEY_F4
        63 => return 0xffc2, // KEY_F5
        64 => return 0xffc3, // KEY_F6
        65 => return 0xffc4, // KEY_F7
        66 => return 0xffc5, // KEY_F8
        67 => return 0xffc6, // KEY_F9
        68 => return 0xffc7, // KEY_F10
        87 => return 0xffc8, // KEY_F11
        88 => return 0xffc9, // KEY_F12
        else => {},
    }

    // 2. Letters A-Z / a-z
    const letter: u32 = switch (key) {
        16 => 'q',
        17 => 'w',
        18 => 'e',
        19 => 'r',
        20 => 't',
        21 => 'y',
        22 => 'u',
        23 => 'i',
        24 => 'o',
        25 => 'p',
        30 => 'a',
        31 => 's',
        32 => 'd',
        33 => 'f',
        34 => 'g',
        35 => 'h',
        36 => 'j',
        37 => 'k',
        38 => 'l',
        44 => 'z',
        45 => 'x',
        46 => 'c',
        47 => 'v',
        48 => 'b',
        49 => 'n',
        50 => 'm',
        else => 0,
    };
    if (letter != 0) {
        if (shift) {
            return letter - 32; // 'A'..'Z'
        } else {
            return letter;      // 'a'..'z'
        }
    }

    // 3. Number row (1..0) and punctuation
    if (!shift) {
        switch (key) {
            2 => return '1',
            3 => return '2',
            4 => return '3',
            5 => return '4',
            6 => return '5',
            7 => return '6',
            8 => return '7',
            9 => return '8',
            10 => return '9',
            11 => return '0',
            12 => return '-',
            13 => return '=',
            26 => return '[',
            27 => return ']',
            43 => return '\\',
            39 => return ';',
            40 => return '\'',
            41 => return '`',
            51 => return ',',
            52 => return '.',
            53 => return '/',
            86 => return '<', // KEY_102ND (ISO)
            else => {},
        }
    } else {
        switch (key) {
            2 => return '!',
            3 => return '@',
            4 => return '#',
            5 => return '$',
            6 => return '%',
            7 => return '^',
            8 => return '&',
            9 => return '*',
            10 => return '(',
            11 => return ')',
            12 => return '_',
            13 => return '+',
            26 => return '{',
            27 => return '}',
            43 => return '|',
            39 => return ':',
            40 => return '"',
            41 => return '~',
            51 => return '<',
            52 => return '>',
            53 => return '?',
            86 => return '>', // KEY_102ND (ISO shifted)
            else => {},
        }
    }

    // 4. Fallback: if already an ASCII or keysym value
    if (key >= 32 and key <= 126) {
        return key;
    }
    if (key >= 0xff00) {
        return key;
    }

    return 0;
}

pub fn sendKey(key: u32, state: u32, modifiers: u32) void {
    sendKeyboard(key, state, modifiers);
}

pub fn sendKeyboard(key: u32, state: u32, modifiers: u32) void {
    const tv = findActiveTabView() orelse return;
    const view = tv.wpe_view orelse return;
    const event_fn = syms.wpe_view_event orelse return;
    const unref_fn = syms.wpe_event_unref orelse return;
    const key_new = syms.wpe_event_keyboard_new orelse return;

    const ev_type: u32 = if (state == 1) 7 else 8;
    const shift = (modifiers & (1 << 0)) != 0;
    const alt = (modifiers & (1 << 1)) != 0;
    const ctrl = (modifiers & (1 << 2)) != 0;

    var wpe_modifiers: u32 = 0;
    if (ctrl) wpe_modifiers |= (1 << 0); // WPE_MODIFIER_KEYBOARD_CONTROL
    if (shift) wpe_modifiers |= (1 << 1); // WPE_MODIFIER_KEYBOARD_SHIFT
    if (alt) wpe_modifiers |= (1 << 2);   // WPE_MODIFIER_KEYBOARD_ALT

    const hardware_keycode: u32 = key + 8;
    const keysym: u32 = evdevToKeysym(key, shift);

    const ev = key_new(ev_type, view, 2, 0, wpe_modifiers, hardware_keycode, keysym);
    if (ev) |e| {
        event_fn(view, e);
        unref_fn(e);
    }
}

test "evdevToKeysym printable and navigation mapping" {
    // Letters
    try std.testing.expectEqual(@as(u32, 'a'), evdevToKeysym(30, false));
    try std.testing.expectEqual(@as(u32, 'A'), evdevToKeysym(30, true));
    try std.testing.expectEqual(@as(u32, 'z'), evdevToKeysym(44, false));
    try std.testing.expectEqual(@as(u32, 'Z'), evdevToKeysym(44, true));

    // Digits and shifted symbols
    try std.testing.expectEqual(@as(u32, '1'), evdevToKeysym(2, false));
    try std.testing.expectEqual(@as(u32, '!'), evdevToKeysym(2, true));
    try std.testing.expectEqual(@as(u32, '0'), evdevToKeysym(11, false));
    try std.testing.expectEqual(@as(u32, ')'), evdevToKeysym(11, true));

    // Punctuation
    try std.testing.expectEqual(@as(u32, '-'), evdevToKeysym(12, false));
    try std.testing.expectEqual(@as(u32, '_'), evdevToKeysym(12, true));
    try std.testing.expectEqual(@as(u32, '['), evdevToKeysym(26, false));
    try std.testing.expectEqual(@as(u32, '{'), evdevToKeysym(26, true));
    try std.testing.expectEqual(@as(u32, ' '), evdevToKeysym(57, false));

    // Return & Backspace & Tab
    try std.testing.expectEqual(@as(u32, 0xff0d), evdevToKeysym(28, false)); // XK_Return
    try std.testing.expectEqual(@as(u32, 0xff08), evdevToKeysym(14, false)); // XK_BackSpace
    try std.testing.expectEqual(@as(u32, 0xff09), evdevToKeysym(15, false)); // XK_Tab
    try std.testing.expectEqual(@as(u32, 0xfe20), evdevToKeysym(15, true));  // XK_ISO_Left_Tab

    // Navigation
    try std.testing.expectEqual(@as(u32, 0xff51), evdevToKeysym(105, false)); // XK_Left
    try std.testing.expectEqual(@as(u32, 0xff52), evdevToKeysym(103, false)); // XK_Up
    try std.testing.expectEqual(@as(u32, 0xff53), evdevToKeysym(106, false)); // XK_Right
    try std.testing.expectEqual(@as(u32, 0xff54), evdevToKeysym(108, false)); // XK_Down
    try std.testing.expectEqual(@as(u32, 0xff50), evdevToKeysym(102, false)); // XK_Home
    try std.testing.expectEqual(@as(u32, 0xff57), evdevToKeysym(107, false)); // XK_End
    try std.testing.expectEqual(@as(u32, 0xff55), evdevToKeysym(104, false)); // XK_Page_Up
    try std.testing.expectEqual(@as(u32, 0xff56), evdevToKeysym(109, false)); // XK_Page_Down
    try std.testing.expectEqual(@as(u32, 0xffff), evdevToKeysym(111, false)); // XK_Delete
    try std.testing.expectEqual(@as(u32, 0xff63), evdevToKeysym(110, false)); // XK_Insert
    try std.testing.expectEqual(@as(u32, 0xff1b), evdevToKeysym(1, false));   // XK_Escape

    // Keypad
    try std.testing.expectEqual(@as(u32, 0xff8d), evdevToKeysym(96, false)); // XK_KP_Enter
    try std.testing.expectEqual(@as(u32, 0xffb0), evdevToKeysym(82, false)); // XK_KP_0
    try std.testing.expectEqual(@as(u32, 0xffb9), evdevToKeysym(73, false)); // XK_KP_9
    try std.testing.expectEqual(@as(u32, 0xffab), evdevToKeysym(78, false)); // XK_KP_Add

    // Modifiers & Function Keys
    try std.testing.expectEqual(@as(u32, 0xffe1), evdevToKeysym(42, false)); // XK_Shift_L
    try std.testing.expectEqual(@as(u32, 0xffe3), evdevToKeysym(29, false)); // XK_Control_L
    try std.testing.expectEqual(@as(u32, 0xffe9), evdevToKeysym(56, false)); // XK_Alt_L
    try std.testing.expectEqual(@as(u32, 0xffbe), evdevToKeysym(59, false)); // XK_F1
    try std.testing.expectEqual(@as(u32, 0xffc9), evdevToKeysym(88, false)); // XK_F12
}

test "downsampleBgraPremulToRgba32 converts premultiplied BGRA8 to straight RGBA8" {
    var src: [4 * 4 * 4]u8 = undefined;
    var i: usize = 0;
    while (i < 16) : (i += 1) {
        // Premultiplied BGRA for half-transparent red (R=255, G=0, B=0, A=128 -> R_pm=128)
        src[i * 4 + 0] = 0;
        src[i * 4 + 1] = 0;
        src[i * 4 + 2] = 128;
        src[i * 4 + 3] = 128;
    }
    var out: [32 * 32 * 4]u8 = [_]u8{0} ** (32 * 32 * 4);
    downsampleBgraPremulToRgba32(&src, 4, 4, 16, &out);
    try std.testing.expectEqual(@as(u8, 255), out[0]);
    try std.testing.expectEqual(@as(u8, 0), out[1]);
    try std.testing.expectEqual(@as(u8, 0), out[2]);
    try std.testing.expectEqual(@as(u8, 128), out[3]);
}

test "sanitizeFilename strips path separators and traversal" {
    var buf: [256]u8 = undefined;
    try std.testing.expectEqualStrings("report.pdf", sanitizeFilename("../../etc/report.pdf", &buf));
    try std.testing.expectEqualStrings("archive.tar.gz", sanitizeFilename("/tmp/dir/archive.tar.gz", &buf));
    try std.testing.expectEqualStrings("download", sanitizeFilename("../../..", &buf));
    try std.testing.expectEqualStrings("download", sanitizeFilename("", &buf));
}

test "sanitizeDbusUniqueName strips leading colon and replaces dots" {
    var buf: [64]u8 = undefined;
    try std.testing.expectEqualStrings("1_42", sanitizeDbusUniqueName(":1.42", &buf));
    try std.testing.expectEqualStrings("1_123_4", sanitizeDbusUniqueName(":1.123.4", &buf));
    try std.testing.expectEqualStrings("plain_name", sanitizeDbusUniqueName("plain.name", &buf));
}

test "percentDecodeFileUri decodes file URIs cleanly" {
    const allocator = std.testing.allocator;
    const p1 = try percentDecodeFileUri(allocator, "file:///home/intro/my%20doc%231.pdf");
    defer allocator.free(p1);
    try std.testing.expectEqualStrings("/home/intro/my doc#1.pdf", p1);

    const p2 = try percentDecodeFileUri(allocator, "file://localhost/tmp/test%2Bfile.txt");
    defer allocator.free(p2);
    try std.testing.expectEqualStrings("/tmp/test+file.txt", p2);
}
