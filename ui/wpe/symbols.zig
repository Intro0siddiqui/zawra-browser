//! Zawra Browser — WPE WebKit, GLib, and GIO Dynamic Symbol Table
//!
//! Declares C-ABI function pointer types and provides comptime struct-field
//! reflection helpers (`loadSymbols`, `fillMissingSymbols`) to resolve symbols
//! from `zrt.dynlib.Library` without manual per-symbol lookup boilerplate.

const std = @import("std");
const zrt = @import("zrt");

pub const GError = extern struct {
    domain: u32,
    code: c_int,
    message: ?[*:0]const u8,
};

pub const GObjectNewFn = *const fn (usize, [*:0]const u8, ...) callconv(.c) ?*anyopaque;

pub const WpeSymbols = struct {
    wpe_display_wayland_set_custom_wl_display: ?*const fn (?*anyopaque) callconv(.c) void = null,
    wpe_toplevel_wayland_set_parent_surface: ?*const fn (?*anyopaque, ?*anyopaque, c_int, c_int) callconv(.c) void = null,
    wpe_toplevel_wayland_set_subsurface_position: ?*const fn (?*anyopaque, c_int, c_int) callconv(.c) void = null,
    wpe_toplevel_wayland_get_wl_subsurface: ?*const fn (?*anyopaque) callconv(.c) ?*anyopaque = null,
    wpe_toplevel_wayland_get_wl_surface: ?*const fn (?*anyopaque) callconv(.c) ?*anyopaque = null,
    wpe_display_wayland_new: ?*const fn () callconv(.c) ?*anyopaque = null,
    wpe_display_headless_new: ?*const fn () callconv(.c) ?*anyopaque = null,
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
    webkit_settings_set_enable_write_console_messages_to_stdout: ?*const fn (?*anyopaque, c_int) callconv(.c) void = null,
    webkit_settings_get_all_features: ?*const fn () callconv(.c) ?*anyopaque = null,
    webkit_settings_set_feature_enabled: ?*const fn (?*anyopaque, ?*anyopaque, c_int) callconv(.c) void = null,
    webkit_feature_list_find: ?*const fn (?*anyopaque, [*:0]const u8) callconv(.c) ?*anyopaque = null,
    webkit_feature_list_unref: ?*const fn (?*anyopaque) callconv(.c) void = null,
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
    webkit_web_view_evaluate_javascript: ?*const fn (?*anyopaque, [*:0]const u8, isize, ?[*:0]const u8, ?[*:0]const u8, ?*anyopaque, ?*const anyopaque, ?*anyopaque) callconv(.c) void = null,
    webkit_web_view_evaluate_javascript_finish: ?*const fn (?*anyopaque, ?*anyopaque, ?*?*GError) callconv(.c) ?*anyopaque = null,
    jsc_value_to_string: ?*const fn (?*anyopaque) callconv(.c) ?[*:0]u8 = null,
    webkit_network_session_new: ?*const fn ([*:0]const u8, [*:0]const u8) callconv(.c) ?*anyopaque = null,
    webkit_network_session_get_default: ?*const fn () callconv(.c) ?*anyopaque = null,
    webkit_network_session_get_cookie_manager: ?*const fn (?*anyopaque) callconv(.c) ?*anyopaque = null,
    webkit_cookie_manager_set_persistent_storage: ?*const fn (?*anyopaque, [*:0]const u8, c_int) callconv(.c) void = null,
    webkit_cookie_manager_add_cookie: ?*const fn (?*anyopaque, ?*anyopaque, ?*anyopaque, ?*const anyopaque, ?*anyopaque) callconv(.c) void = null,
    webkit_cookie_new: ?*const fn ([*:0]const u8, [*:0]const u8, [*:0]const u8, [*:0]const u8, i64) callconv(.c) ?*anyopaque = null,
    webkit_cookie_set_secure: ?*const fn (?*anyopaque, c_int) callconv(.c) void = null,
    webkit_cookie_set_http_only: ?*const fn (?*anyopaque, c_int) callconv(.c) void = null,
    webkit_cookie_free: ?*const fn (?*anyopaque) callconv(.c) void = null,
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
    webkit_policy_decision_download: ?*const fn (?*anyopaque) callconv(.c) void = null,
    webkit_response_policy_decision_get_response: ?*const fn (?*anyopaque) callconv(.c) ?*anyopaque = null,
    webkit_uri_response_get_http_headers: ?*const fn (?*anyopaque) callconv(.c) ?*anyopaque = null,
    g_hash_table_lookup: ?*const fn (?*anyopaque, ?*const anyopaque) callconv(.c) ?*anyopaque = null,
    webkit_authentication_request_cancel: ?*const fn (?*anyopaque) callconv(.c) void = null,
    webkit_authentication_request_get_host: ?*const fn (?*anyopaque) callconv(.c) ?[*:0]const u8 = null,
    webkit_authentication_request_get_realm: ?*const fn (?*anyopaque) callconv(.c) ?[*:0]const u8 = null,
    webkit_authentication_request_get_port: ?*const fn (?*anyopaque) callconv(.c) c_uint = null,
    webkit_authentication_request_is_for_proxy: ?*const fn (?*anyopaque) callconv(.c) c_int = null,
    webkit_authentication_request_authenticate: ?*const fn (?*anyopaque, ?*anyopaque) callconv(.c) void = null,
    webkit_credential_new: ?*const fn ([*:0]const u8, [*:0]const u8, c_int) callconv(.c) ?*anyopaque = null,
    webkit_credential_free: ?*const fn (?*anyopaque) callconv(.c) void = null,
    webkit_hit_test_result_context_is_link: ?*const fn (?*anyopaque) callconv(.c) c_int = null,
    webkit_hit_test_result_get_link_uri: ?*const fn (?*anyopaque) callconv(.c) ?[*:0]const u8 = null,
    webkit_hit_test_result_context_is_image: ?*const fn (?*anyopaque) callconv(.c) c_int = null,
    webkit_hit_test_result_get_image_uri: ?*const fn (?*anyopaque) callconv(.c) ?[*:0]const u8 = null,
    webkit_hit_test_result_context_is_selection: ?*const fn (?*anyopaque) callconv(.c) c_int = null,
    webkit_permission_request_allow: ?*const fn (?*anyopaque) callconv(.c) void = null,
    webkit_permission_request_deny: ?*const fn (?*anyopaque) callconv(.c) void = null,
    webkit_web_view_download_uri: ?*const fn (?*anyopaque, [*:0]const u8) callconv(.c) ?*anyopaque = null,
    webkit_web_view_execute_editing_command: ?*const fn (?*anyopaque, [*:0]const u8) callconv(.c) void = null,
    webkit_web_view_get_inspector: ?*const fn (?*anyopaque) callconv(.c) ?*anyopaque = null,
    webkit_web_inspector_show: ?*const fn (?*anyopaque) callconv(.c) void = null,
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
    webkit_navigation_policy_decision_get_navigation_action: ?*const fn (?*anyopaque) callconv(.c) ?*anyopaque = null,
    webkit_navigation_action_get_request: ?*const fn (?*anyopaque) callconv(.c) ?*anyopaque = null,
    webkit_web_view_get_find_controller: ?*const fn (?*anyopaque) callconv(.c) ?*anyopaque = null,
    webkit_find_controller_search: ?*const fn (?*anyopaque, [*:0]const u8, u32, u32) callconv(.c) void = null,
    webkit_find_controller_search_next: ?*const fn (?*anyopaque) callconv(.c) void = null,
    webkit_find_controller_search_previous: ?*const fn (?*anyopaque) callconv(.c) void = null,
    webkit_find_controller_search_finish: ?*const fn (?*anyopaque) callconv(.c) void = null,
    webkit_find_controller_count_matches: ?*const fn (?*anyopaque, [*:0]const u8, u32, u32) callconv(.c) void = null,
    webkit_policy_decision_ignore: ?*const fn (?*anyopaque) callconv(.c) void = null,
    webkit_uri_response_get_mime_type: ?*const fn (?*anyopaque) callconv(.c) ?[*:0]const u8 = null,
    webkit_uri_response_get_uri: ?*const fn (?*anyopaque) callconv(.c) ?[*:0]const u8 = null,
    webkit_web_context_register_uri_scheme: ?*const fn (?*anyopaque, [*:0]const u8, ?*const anyopaque, ?*anyopaque, ?*const anyopaque) callconv(.c) void = null,
    webkit_web_context_get_security_manager: ?*const fn (?*anyopaque) callconv(.c) ?*anyopaque = null,
    webkit_security_manager_register_uri_scheme_as_secure: ?*const fn (?*anyopaque, [*:0]const u8) callconv(.c) void = null,
    webkit_security_manager_register_uri_scheme_as_cors_enabled: ?*const fn (?*anyopaque, [*:0]const u8) callconv(.c) void = null,
    webkit_uri_scheme_request_get_uri: ?*const fn (?*anyopaque) callconv(.c) ?[*:0]const u8 = null,
    webkit_uri_scheme_request_finish: ?*const fn (?*anyopaque, ?*anyopaque, i64, ?[*:0]const u8) callconv(.c) void = null,
    webkit_uri_scheme_request_finish_error: ?*const fn (?*anyopaque, ?*GError) callconv(.c) void = null,
    g_memory_input_stream_new_from_data: ?*const fn (?*const anyopaque, isize, ?*const anyopaque) callconv(.c) ?*anyopaque = null,
    g_error_new_literal: ?*const fn (u32, c_int, [*:0]const u8) callconv(.c) ?*GError = null,
    webkit_file_chooser_request_get_select_multiple: ?*const fn (?*anyopaque) callconv(.c) c_int = null,
    webkit_file_chooser_request_select_files: ?*const fn (?*anyopaque, [*c]const [*c]const u8) callconv(.c) void = null,
    webkit_file_chooser_request_cancel: ?*const fn (?*anyopaque) callconv(.c) void = null,
    g_type_name_from_instance: ?*const fn (?*anyopaque) callconv(.c) ?[*:0]const u8 = null,
    webkit_network_session_allow_tls_certificate_for_host: ?*const fn (?*anyopaque, ?*anyopaque, [*:0]const u8) callconv(.c) void = null,
    webkit_web_view_set_is_muted: ?*const fn (?*anyopaque, c_int) callconv(.c) void = null,
    webkit_web_view_get_is_muted: ?*const fn (?*anyopaque) callconv(.c) c_int = null,
    webkit_web_view_is_playing_audio: ?*const fn (?*anyopaque) callconv(.c) c_int = null,
    g_free: ?*const fn (?*anyopaque) callconv(.c) void = null,
    g_error_free: ?*const fn (?*GError) callconv(.c) void = null,
    g_main_context_iteration: ?*const fn (?*anyopaque, c_int) callconv(.c) c_int = null,
};

/// Opens the first shared library name from `names` that succeeds via `zrt.dynlib.Library.open`.
pub fn openFirstAvailable(names: []const []const u8) ?zrt.dynlib.Library {
    for (names) |name| {
        if (zrt.dynlib.Library.open(name)) |lib| {
            return lib;
        } else |_| {}
    }
    return null;
}

/// Resolves every optional function-pointer field in `dest` from `lib` using
/// comptime struct-field reflection.
pub fn loadSymbols(comptime T: type, lib: *zrt.dynlib.Library, dest: *T) void {
    const info = @typeInfo(T).@"struct";
    inline for (info.field_names, info.field_types) |name, field_type| {
        const opt_info = @typeInfo(field_type);
        if (opt_info != .optional) {
            @compileError("loadSymbols requires optional function pointer fields, found " ++ @typeName(field_type));
        }
        const FieldPtrType = opt_info.optional.child;
        @field(dest, name) = lib.lookup(FieldPtrType, name);
    }
}

/// Resolves only currently-`null` optional function-pointer fields in `dest` from `lib`,
/// preserving symbols already resolved from higher-priority libraries.
pub fn fillMissingSymbols(comptime T: type, lib: *zrt.dynlib.Library, dest: *T) void {
    const info = @typeInfo(T).@"struct";
    inline for (info.field_names, info.field_types) |name, field_type| {
        const opt_info = @typeInfo(field_type);
        if (opt_info != .optional) {
            @compileError("fillMissingSymbols requires optional function pointer fields, found " ++ @typeName(field_type));
        }
        if (@field(dest, name) == null) {
            const FieldPtrType = opt_info.optional.child;
            @field(dest, name) = lib.lookup(FieldPtrType, name);
        }
    }
}

test "WpeSymbols comptime reflection and loadSymbols/fillMissingSymbols compile cleanly" {
    const info = @typeInfo(WpeSymbols).@"struct";
    try std.testing.expect(info.field_names.len >= 96);

    inline for (info.field_names, info.field_types) |name, field_type| {
        const opt_info = @typeInfo(field_type);
        try std.testing.expect(opt_info == .optional);
        try std.testing.expect(name.len > 0);
    }

    const empty: WpeSymbols = .{};
    try std.testing.expect(empty.wpe_display_wayland_new == null);
    try std.testing.expect(empty.wpe_display_headless_new == null);
    try std.testing.expect(empty.g_main_context_iteration == null);
    try std.testing.expect(empty.webkit_web_context_register_uri_scheme == null);
    try std.testing.expect(empty.webkit_find_controller_count_matches == null);
    try std.testing.expect(empty.webkit_web_view_evaluate_javascript == null);
    try std.testing.expect(empty.webkit_web_view_evaluate_javascript_finish == null);
    try std.testing.expect(empty.jsc_value_to_string == null);

    // Force full semantic analysis of comptime reflection against WpeSymbols.
    const load_wrapper = struct {
        fn run(lib: *zrt.dynlib.Library, dest: *WpeSymbols) void {
            loadSymbols(WpeSymbols, lib, dest);
        }
    }.run;
    const fill_wrapper = struct {
        fn run(lib: *zrt.dynlib.Library, dest: *WpeSymbols) void {
            fillMissingSymbols(WpeSymbols, lib, dest);
        }
    }.run;
    try std.testing.expect(@intFromPtr(&load_wrapper) != 0);
    try std.testing.expect(@intFromPtr(&fill_wrapper) != 0);
}
