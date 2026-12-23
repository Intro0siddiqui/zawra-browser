//! Zawra Browser — Direct WPE WebKit Wayland Subsurface Bridge
//!
//! Owns WPE WebKit lifecycle on Thread 1:
//! - Loads libWPEWebKit-2.0.so via zrt.dynlib.Library
//! - Directly drives the Wayland subsurface lifecycle
//! - Delegates input, page actions, and GLib/WebKit signals to `ui/webview/` submodules
//! - Directly pumps GLib event iteration on Thread 1

const std = @import("std");
const builtin = @import("builtin");
const zrt = @import("zrt");
const wayland_bridge = @import("webview/wayland_bridge.zig");
const symbols = @import("webview/symbols.zig");
const portal = @import("webview/portal.zig");
const pdf_scheme = @import("webview/pdf_scheme.zig");
const keymap = @import("webview/keymap.zig");
const favicon = @import("webview/favicon.zig");
const profile_cache = @import("webview/profile_cache.zig");
const downloads = @import("webview/downloads.zig");
pub const sieve_ffi = @import("webview/sieve_ffi.zig");
const crash = @import("webview/crash.zig");
pub const context_menu = @import("webview/context_menu.zig");
pub const permissions = @import("webview/permissions.zig");
pub const userscripts = @import("webview/userscripts.zig");
pub const print_view = @import("webview/print_view.zig");
const context = @import("webview/context.zig");
const input = @import("webview/input.zig");
const actions = @import("webview/actions.zig");
const signals = @import("webview/signals.zig");

const WpeSymbols = symbols.WpeSymbols;
pub const GError = symbols.GError;
pub const MAX_TAB_VIEWS: usize = context.MAX_TAB_VIEWS;
pub const TabWebView = context.TabWebView;

pub const sanitizeDbusUniqueName = portal.sanitizeDbusUniqueName;
pub const percentDecodeFileUri = portal.percentDecodeFileUri;
pub const evdevToKeysym = keymap.evdevToKeysym;
pub const downsampleBgraPremulToRgba32 = favicon.downsampleBgraPremulToRgba32;
pub const prewarmWebProcessFontconfigCache = profile_cache.prewarmWebProcessFontconfigCache;
pub const DownloadEventKind = downloads.DownloadEventKind;
pub const DownloadEvent = downloads.DownloadEvent;
pub const DownloadCallback = downloads.DownloadCallback;
pub const setDownloadCallback = downloads.setDownloadCallback;
pub const sanitizeFilename = downloads.sanitizeFilename;
pub const cancelDownload = downloads.cancelDownload;
pub const openDownloadFile = downloads.openDownloadFile;
pub const showDownloadInFolder = downloads.showDownloadInFolder;
pub const sieveIsDomainEnabled = sieve_ffi.sieveIsDomainEnabled;
pub const sieveSetDomainEnabled = sieve_ffi.sieveSetDomainEnabled;
pub const sieveGetBlockedCount = sieve_ffi.sieveGetBlockedCount;
pub const sieveGetTotalRequests = sieve_ffi.sieveGetTotalRequests;
pub const resetMockSieveState = sieve_ffi.resetMockSieveState;
pub const hasWebProcessCrashed = crash.hasWebProcessCrashed;
pub const getWebProcessCrashCount = crash.getWebProcessCrashCount;
pub const getLastWebProcessTerminationReason = crash.getLastWebProcessTerminationReason;
pub const getLastSupervisorSignal = crash.getLastSupervisorSignal;
pub const getLastSupervisorExitCode = crash.getLastSupervisorExitCode;
pub const resetWebProcessCrashState = crash.resetWebProcessCrashState;
pub const checkSupervisorStatus = crash.checkSupervisorStatus;

// Re-export callback types & setters from signals.zig
pub const HoverCallback = signals.HoverCallback;
pub const setHoverCallback = signals.setHoverCallback;
pub const ContextMenuCallback = signals.ContextMenuCallback;
pub const setContextMenuCallback = signals.setContextMenuCallback;
pub const PermissionCallback = signals.PermissionCallback;
pub const setPermissionCallback = signals.setPermissionCallback;
pub const AuthPromptCallback = signals.AuthPromptCallback;
pub const setAuthPromptCallback = signals.setAuthPromptCallback;
pub const TlsErrorCallback = signals.TlsErrorCallback;
pub const setTlsErrorCallback = signals.setTlsErrorCallback;
pub const FullscreenCallback = signals.FullscreenCallback;
pub const setFullscreenCallback = signals.setFullscreenCallback;
pub const MetadataCallback = signals.MetadataCallback;
pub const setMetadataCallback = signals.setMetadataCallback;
pub const FaviconCallback = signals.FaviconCallback;
pub const setFaviconCallback = signals.setFaviconCallback;
pub const NewTabCallback = signals.NewTabCallback;
pub const setNewTabCallback = signals.setNewTabCallback;
pub const getLoadedUserscriptCount = signals.getLoadedUserscriptCount;

// Zoom constants from actions.zig
pub const ZOOM_STEP: f64 = actions.ZOOM_STEP;
pub const ZOOM_MIN: f64 = actions.ZOOM_MIN;
pub const ZOOM_MAX: f64 = actions.ZOOM_MAX;

// Intentionally kept loaded for the process lifetime: GLib/GType registers static
// types and class structs that cannot be safely unloaded via dlclose().
var wpe_lib: ?zrt.dynlib.Library = null;
var gobject_lib: ?zrt.dynlib.Library = null;
var glib_lib: ?zrt.dynlib.Library = null;
var gio_lib: ?zrt.dynlib.Library = null;

// WebKitCacheModel enum (WebKitWebContext.h):
// 0 = WEBKIT_CACHE_MODEL_DOCUMENT_VIEWER
// 1 = WEBKIT_CACHE_MODEL_WEB_BROWSER
// 2 = WEBKIT_CACHE_MODEL_DOCUMENT_BROWSER
const WEBKIT_CACHE_MODEL_DOCUMENT_BROWSER: c_int = 2;

var state: context.State = .{};

// Backwards-compatible pointer to the currently active TabWebView's WebKitWebView.
pub var global_web_view: ?*anyopaque = null;

// Public state & test observability counters
pub var test_auth_submit_count: usize = 0;
pub var test_print_count: usize = 0;
pub var test_tls_allow_count: u32 = 0;
pub var test_mute_toggle_count: u32 = 0;
pub var test_reload_count: u32 = 0;
pub var test_reload_bypass_count: u32 = 0;
pub var test_back_count: u32 = 0;
pub var test_forward_count: u32 = 0;
pub var web_dark_mode: bool = true;
pub var test_dark_mode_calls: u32 = 0;
pub var test_zoom_level: f64 = 1.0;
pub var test_zoom_in_count: u32 = 0;
pub var test_zoom_out_count: u32 = 0;
pub var test_zoom_reset_count: u32 = 0;
pub var test_download_uri_count: u32 = 0;
pub var test_last_download_uri_buf: [1024]u8 = @splat(0);
pub var test_last_download_uri_len: usize = 0;
pub var test_copy_selection_count: u32 = 0;
pub var test_clipboard_copy_count: u32 = 0;
pub var test_last_clipboard_buf: [1024]u8 = @splat(0);
pub var test_last_clipboard_len: usize = 0;
pub var test_inspector_open_count: u32 = 0;
pub var active_tab_load_finished: bool = false;
pub var test_find_search_count: u32 = 0;
pub var test_find_next_count: u32 = 0;
pub var test_find_prev_count: u32 = 0;
pub var test_find_finish_count: u32 = 0;

fn setGlobalWebView(wv: ?*anyopaque) void {
    global_web_view = wv;
    state.global_web_view = wv;
}

pub fn tabHasLoaded(tab_id: u32) bool {
    if (state.findTabView(tab_id)) |tv| {
        return tv.has_loaded;
    }
    return false;
}

pub fn isInitialized() bool {
    return state.initialized;
}

pub fn getActiveTabId() u32 {
    return state.active_tab_id;
}

pub fn isActiveTabLoaded() bool {
    return state.active_tab_load_finished;
}

pub fn ownsCustomWaylandDisplay() bool {
    return state.wpe_owns_custom_wl_display;
}

pub fn getTestLastDownloadUri() []const u8 {
    return test_last_download_uri_buf[0..test_last_download_uri_len];
}

pub fn getTestLastClipboard() []const u8 {
    return test_last_clipboard_buf[0..test_last_clipboard_len];
}

fn openWpeLibrary() !zrt.dynlib.Library {
    const alloc = std.heap.c_allocator;
    // 1. Check explicit environment override
    if (zrt.env.getNonEmpty(alloc, "ZAWRA_WPE_LIB_PATH") catch null) |env_path| {
        defer alloc.free(env_path);
        if (zrt.dynlib.Library.open(env_path)) |lib| return lib else |_| {}
    }
    if (zrt.env.getNonEmpty(alloc, "WPE_PATH") catch null) |wpe_path| {
        defer alloc.free(wpe_path);
        if (zrt.dynlib.Library.open(wpe_path)) |lib| return lib else |_| {}
    }

    // 2. Standard system library search paths
    const fallbacks = [_][]const u8{
        "libWPEWebKit-2.0.so",
        "libWPEWebKit-2.0.so.1",
        "/usr/lib/libWPEWebKit-2.0.so",
        "/usr/lib64/libWPEWebKit-2.0.so",
        "/usr/lib/x86_64-linux-gnu/libWPEWebKit-2.0.so",
    };

    for (fallbacks) |path| {
        if (zrt.dynlib.Library.open(path)) |lib| {
            return lib;
        } else |_| {}
    }

    return error.WpeLibraryNotFound;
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
    if (state.initialized) return;

    if (wpe_lib == null) {
        wpe_lib = try openWpeLibrary();
    }
    const lib = &wpe_lib.?;

    if (gobject_lib == null) gobject_lib = symbols.openFirstAvailable(&.{ "libgobject-2.0.so.0", "libgobject-2.0.so" });
    if (glib_lib == null) glib_lib = symbols.openFirstAvailable(&.{ "libglib-2.0.so.0", "libglib-2.0.so" });
    if (gio_lib == null) gio_lib = symbols.openFirstAvailable(&.{ "libgio-2.0.so.0", "libgio-2.0.so" });

    state.syms = .{};
    symbols.loadSymbols(WpeSymbols, lib, &state.syms);
    if (gobject_lib) |*gobj| symbols.fillMissingSymbols(WpeSymbols, gobj, &state.syms);
    if (glib_lib) |*glib| symbols.fillMissingSymbols(WpeSymbols, glib, &state.syms);
    if (gio_lib) |*gio| symbols.fillMissingSymbols(WpeSymbols, gio, &state.syms);
    signals.bindContext(&state);
    portal.bindSymbols(&state.syms);
    pdf_scheme.bindSymbols(&state.syms);
    downloads.bindSymbols(&state.syms);
    downloads.setInlinePdfReadyCallback(&signals.onInlinePdfReady);
    crash.bindActiveTabId(&state.active_tab_id);

    errdefer {
        deinit();
    }

    state.wl_display_handle = wl_display;
    state.parent_surface_handle = wl_surface;
    state.wl_subcompositor_handle = wl_subcompositor;
    state.wl_compositor_handle = wl_compositor;
    state.default_vp_x = x;
    state.default_vp_y = y;
    state.default_vp_w = if (width > 0) @intCast(width) else 1;
    state.default_vp_h = if (height > 0) @intCast(height) else 1;
    state.console_debug_enabled = blk: {
        const alloc = std.heap.c_allocator;
        const val = (zrt.env.getNonEmpty(alloc, "ZAWRA_CONSOLE_DEBUG") catch null) orelse break :blk false;
        defer alloc.free(val);
        break :blk !std.mem.eql(u8, val, "0");
    };

    resetWebProcessCrashState();
    state.is_headless_mode = (wl_display == null);

    if (state.is_headless_mode) {
        std.debug.print("[ZAWRA-WPE] Initializing WPEPlatform headless display ({}x{})\n", .{ state.default_vp_w, state.default_vp_h });
        const display_new_fn = state.syms.wpe_display_headless_new orelse return error.MissingSymbol;
        const display = display_new_fn() orelse return error.DisplayCreateFailed;
        state.wpe_display = display;
    } else {
        std.debug.print("[ZAWRA-WPE] Attached Wayland handles: disp={?*anyopaque}, surf={?*anyopaque}, subcomp={?*anyopaque}, comp={?*anyopaque}\n", .{ wl_display, wl_surface, wl_subcompositor, wl_compositor });

        // 1. Configure parent surface for subsurface attachment
        // Sole-reader contract: only skip ZG_PollEvents when WPEDisplayWayland actually
        // accepts our wl_display and attaches its GLib GSource to it.
        if (state.syms.wpe_display_wayland_set_custom_wl_display) |f| {
            f(wl_display);
            state.wpe_owns_custom_wl_display = true;
        } else {
            state.wpe_owns_custom_wl_display = false;
            std.debug.print("[ZAWRA-WPE] WARNING: wpe_display_wayland_set_custom_wl_display missing; z-graphics retains wl_display polling\n", .{});
        }
        if (state.syms.wpe_toplevel_wayland_set_parent_surface) |f| {
            f(wl_surface, wl_subcompositor, x, y);
        } else {
            std.debug.print("[ZAWRA-WPE] WARNING: wpe_toplevel_wayland_set_parent_surface missing; subsurface parenting unavailable\n", .{});
        }

        // 2. Initialize Wayland WPE display
        const display_new_fn = state.syms.wpe_display_wayland_new orelse return error.MissingSymbol;
        const display = display_new_fn() orelse return error.DisplayCreateFailed;
        state.wpe_display = display;
    }

    if (state.syms.wpe_display_connect) |connect_fn| {
        var err: ?*anyopaque = null;
        if (connect_fn(state.wpe_display, &err) == 0) {
            std.debug.print("[ZAWRA-WPE] wpe_display_connect failed\n", .{});
            return error.DisplayConnectFailed;
        }
    }

    // Enable prefers-color-scheme: dark for websites via WPEPlatform settings
    setDarkMode(web_dark_mode);

    // 3. WebKit 2.54 Memory Governance — Network Process (must be set before network session spawns)
    if (state.syms.webkit_network_session_set_memory_pressure_settings) |set_net_mem| {
        if (createMemoryPressureSettings(256, 0.5, 0.75, 1.0, 15.0)) |net_mem| {
            defer if (state.syms.webkit_memory_pressure_settings_free) |free_fn| free_fn(net_mem);
            set_net_mem(net_mem);
            std.debug.print("[ZAWRA-WPE] Network process memory pressure configured (limit=256MB, poll=15.0s)\n", .{});
        }
    }

    // 4. WebKit 2.54 Memory Governance — Shared WebKitWebContext (Web Processes)
    if (state.syms.webkit_web_context_get_type) |ctx_type_fn| {
        if (state.syms.g_object_new) |g_object_new_fn| {
            if (createMemoryPressureSettings(768, 0.5, 0.75, 1.0, 10.0)) |web_mem| {
                defer if (state.syms.webkit_memory_pressure_settings_free) |free_fn| free_fn(web_mem);
                const ctx_type = ctx_type_fn();
                if (g_object_new_fn(ctx_type, "memory-pressure-settings", web_mem, @as(?*anyopaque, null))) |ctx| {
                    state.web_context = ctx;
                    state.owns_web_context = true;
                    std.debug.print("[ZAWRA-WPE] Shared WebKitWebContext created with memory pressure (limit=768MB, poll=10.0s)\n", .{});
                }
            }
        }
    }
    if (state.web_context == null) {
        if (state.syms.webkit_web_context_get_default) |get_def_ctx| {
            state.web_context = get_def_ctx();
            state.owns_web_context = false;
        }
    }
    if (state.web_context) |ctx| {
        if (state.syms.webkit_web_context_set_cache_model) |set_cache| {
            set_cache(ctx, WEBKIT_CACHE_MODEL_DOCUMENT_BROWSER);
            std.debug.print("[ZAWRA-WPE] WebKitWebContext cache model set to DOCUMENT_BROWSER (2)\n", .{});
        }
        pdf_scheme.registerScheme(ctx);
    }

    // 5. Initialize shared NetworkSession (favicons + global download-started listener)
    // Use <profile>/{data,cache} so NetworkProcess Landlock allows CacheStorage/HSTS writes.
    var data_path_buf: [600]u8 = undefined;
    var cache_path_buf: [600]u8 = undefined;
    if (state.syms.webkit_network_session_new) |new_ns| {
        const data_z = profile_cache.formatProfileSubpath(&data_path_buf, "data");
        const cache_z = profile_cache.formatProfileSubpath(&cache_path_buf, "cache");
        if (data_z != null and cache_z != null) {
            profile_cache.makePath(data_z.?);
            profile_cache.makePath(cache_z.?);
            var sw_path_buf: [600]u8 = undefined;
            if (profile_cache.formatProfileSubpath(&sw_path_buf, "data/serviceworkers")) |sw_z| {
                profile_cache.makePath(sw_z);
            }
            if (new_ns(data_z.?.ptr, cache_z.?.ptr)) |ns| {
                attachNetworkSession(ns, true);
            }
        }
    }
    if (state.network_session == null) {
        if (state.syms.webkit_network_session_get_default) |get_def| {
            attachNetworkSession(get_def(), false);
        }
    }

    state.initialized = true;
    sieve_ffi.register_cookie_inserter_fn(&addCookieToWebKit);
    if (zrt.env.getNonEmpty(std.heap.c_allocator, "ZAWRA_IMPORT_COOKIES") catch null) |src| {
        defer std.heap.c_allocator.free(src);
        // Validate the env var against the same allowlist as the CLI flag
        // (src/bin/zawra.rs: brave or firefox), logging and continuing on
        // invalid env values rather than passing them through to FFI.
        const trimmed = std.mem.trim(u8, src, " \t\r\n");
        const valid_source = std.ascii.eqlIgnoreCase(trimmed, "brave") or std.ascii.eqlIgnoreCase(trimmed, "firefox");
        if (!valid_source) {
            std.debug.print("[ZAWRA-WPE] Error: unknown --import-cookies source '{s}' (expected brave or firefox)\n", .{trimmed});
        } else {
            var src_buf: [16:0]u8 = undefined;
            @memcpy(src_buf[0..trimmed.len], trimmed);
            src_buf[trimmed.len] = 0;
            // Negative return codes signal failure; non-negative values are
            // the number of cookies inserted.
            const import_rc = sieve_ffi.import_cookies_fn(&src_buf);
            if (import_rc < 0) {
                std.debug.print("[ZAWRA-WPE] Cookie import from '{s}' failed (code {d})\n", .{ trimmed, import_rc });
            }
        }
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
    const new_fn = state.syms.webkit_memory_pressure_settings_new orelse return null;
    const settings = new_fn() orelse return null;
    // WebKit initializes strictThresholdFraction to 0.5 and asserts
    // conservative < strict <= kill; apply higher thresholds before lower ones.
    if (state.syms.webkit_memory_pressure_settings_set_memory_limit) |f| f(settings, memory_limit_mb);
    if (state.syms.webkit_memory_pressure_settings_set_kill_threshold) |f| f(settings, kill);
    if (state.syms.webkit_memory_pressure_settings_set_strict_threshold) |f| f(settings, strict);
    if (state.syms.webkit_memory_pressure_settings_set_conservative_threshold) |f| f(settings, conservative);
    if (state.syms.webkit_memory_pressure_settings_set_poll_interval) |f| f(settings, poll_interval_s);
    return settings;
}

fn attachNetworkSession(maybe_session: ?*anyopaque, owned: bool) void {
    if (state.network_session != null) return;
    const ns = maybe_session orelse return;
    state.network_session = ns;
    state.owns_network_session = owned;
    if (state.syms.webkit_website_data_manager_set_favicons_enabled) |set_fav| {
        if (state.syms.webkit_network_session_get_website_data_manager) |get_wdm| {
            if (get_wdm(ns)) |wdm| {
                set_fav(wdm, 1);
            }
        }
    }
    if (state.syms.webkit_network_session_get_cookie_manager) |get_cm| {
        if (state.syms.webkit_cookie_manager_set_persistent_storage) |set_storage| {
            if (get_cm(ns)) |cm| {
                var cookies_buf: [600]u8 = undefined;
                if (profile_cache.formatProfileSubpath(&cookies_buf, "cookies.txt")) |cookies_z| {
                    var profile_buf: [512]u8 = undefined;
                    profile_cache.makePath(profile_cache.resolveProfileDir(&profile_buf));
                    set_storage(cm, cookies_z.ptr, 0);
                }
            }
        }
    }
    if (state.syms.g_signal_connect_data) |connect_sig| {
        state.download_started_handler_id = connect_sig(ns, "download-started", @ptrCast(&downloads.onDownloadStarted), null, null, 0);
    }
}

fn getOrCreateEphemeralSession() ?*anyopaque {
    if (state.ephemeral_network_session) |ns| return ns;
    const new_ephemeral = state.syms.webkit_network_session_new_ephemeral orelse return null;
    if (state.syms.webkit_network_session_set_memory_pressure_settings) |set_net_mem| {
        if (createMemoryPressureSettings(256, 0.5, 0.75, 1.0, 15.0)) |net_mem| {
            defer if (state.syms.webkit_memory_pressure_settings_free) |free_fn| free_fn(net_mem);
            set_net_mem(net_mem);
        }
    }
    const ns = new_ephemeral() orelse return null;
    if (state.syms.webkit_website_data_manager_set_favicons_enabled) |set_fav| {
        if (state.syms.webkit_network_session_get_website_data_manager) |get_wdm| {
            if (get_wdm(ns)) |wdm| {
                set_fav(wdm, 1);
            }
        }
    }
    state.ephemeral_network_session = ns;
    std.debug.print("[ZAWRA-WPE] Created lazy ephemeral WebKitNetworkSession (256MB memory pressure)\n", .{});
    return ns;
}

pub fn createTabView(tab_id: u32, vp_x: i32, vp_y: i32, vp_w: u32, vp_h: u32) !void {
    return createTabViewEx(tab_id, false, vp_x, vp_y, vp_w, vp_h);
}

pub fn createTabViewEx(tab_id: u32, is_private: bool, vp_x: i32, vp_y: i32, vp_w: u32, vp_h: u32) !void {
    if (!state.initialized) return error.NotInitialized;
    if (tab_id == 0) return error.InvalidTabId;
    if (state.findTabView(tab_id) != null) return;

    var slot: ?*TabWebView = null;
    for (&state.tab_views) |*tv| {
        if (!tv.in_use) {
            slot = tv;
            break;
        }
    }
    const tv = slot orelse return error.TabPoolFull;

    const display = state.wpe_display orelse return error.NotInitialized;
    const view_type_fn = state.syms.webkit_web_view_get_type orelse return error.MissingSymbol;
    const g_object_new_fn = state.syms.g_object_new orelse return error.MissingSymbol;

    if (!state.is_headless_mode) {
        if (state.syms.wpe_toplevel_wayland_set_parent_surface) |set_parent| {
            set_parent(state.parent_surface_handle, state.wl_subcompositor_handle, vp_x, vp_y);
        }
    }

    const view_type = view_type_fn();
    const target_session: ?*anyopaque = if (is_private) getOrCreateEphemeralSession() else state.network_session;
    const created_view = if (target_session) |ns| blk: {
        if (state.web_context) |ctx| {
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
    } else if (state.web_context) |ctx|
        g_object_new_fn(view_type, "display", display, @as([*:0]const u8, "web-context"), ctx, @as(?*anyopaque, null))
    else
        g_object_new_fn(view_type, "display", display, @as(?*anyopaque, null));
    const wv = created_view orelse return error.WebViewCreateFailed;

    if (state.syms.webkit_web_view_get_settings) |get_settings_fn| {
        if (get_settings_fn(wv)) |settings| {
            if (state.syms.webkit_settings_set_user_agent) |set_ua_fn| {
                set_ua_fn(settings, "Mozilla/5.0 (X11; Linux x86_64) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.0 Safari/605.1.15");
            }
            if (state.syms.webkit_settings_set_enable_developer_extras) |set_dev_extras_fn| {
                set_dev_extras_fn(settings, 1);
            }
            if (state.console_debug_enabled) {
                if (state.syms.webkit_settings_set_enable_write_console_messages_to_stdout) |set_console_fn| {
                    set_console_fn(settings, 1);
                }
            }
            if (state.syms.webkit_settings_get_all_features) |get_all_features_fn| {
                if (state.syms.webkit_feature_list_find) |find_feature_fn| {
                    if (state.syms.webkit_settings_set_feature_enabled) |set_feature_enabled_fn| {
                        if (get_all_features_fn()) |features| {
                            defer if (state.syms.webkit_feature_list_unref) |unref_fn| unref_fn(features);
                            const runtime_features = [_][*:0]const u8{
                                "StorageAPI",
                                "StorageAPIEstimate",
                                "FileSystem",
                                "FileSystemHandleSerialization",
                                "FileSystemWritableStream",
                                "AccessHandle",
                                "ServiceWorkers",
                            };
                            for (runtime_features) |feature_id| {
                                if (find_feature_fn(features, feature_id)) |feat| {
                                    set_feature_enabled_fn(settings, feat, 1);
                                } else {
                                    std.debug.print("[ZAWRA-WPE] Runtime WebKitFeature not found: {s}\n", .{std.mem.span(feature_id)});
                                }
                            }
                        }
                    }
                }
            }
        }
    }

    var sig_ids: [16]c_ulong = @splat(0);
    if (state.syms.g_signal_connect_data) |connect_sig| {
        const ud: ?*anyopaque = @ptrFromInt(@as(usize, tab_id));
        sig_ids[0] = connect_sig(wv, "web-process-terminated", @ptrCast(&crash.onWebProcessTerminated), ud, null, 0);
        sig_ids[1] = connect_sig(wv, "load-failed", @ptrCast(&signals.onLoadFailed), ud, null, 0);
        sig_ids[2] = connect_sig(wv, "load-changed", @ptrCast(&signals.onLoadChanged), ud, null, 0);
        sig_ids[3] = connect_sig(wv, "notify::uri", @ptrCast(&signals.onNotifyUri), ud, null, 0);
        sig_ids[4] = connect_sig(wv, "notify::title", @ptrCast(&signals.onNotifyTitle), ud, null, 0);
        sig_ids[5] = connect_sig(wv, "notify::page-icons", @ptrCast(&signals.onNotifyPageIcons), ud, null, 0);
        sig_ids[6] = connect_sig(wv, "create", @ptrCast(&signals.onCreateNewView), ud, null, 0);
        sig_ids[7] = connect_sig(wv, "run-file-chooser", @ptrCast(&portal.onRunFileChooser), ud, null, 0);
        sig_ids[8] = connect_sig(wv, "decide-policy", @ptrCast(&signals.onDecidePolicy), ud, null, 0);
        sig_ids[9] = connect_sig(wv, "authenticate", @ptrCast(&signals.onAuthenticate), ud, null, 0);
        sig_ids[10] = connect_sig(wv, "mouse-target-changed", @ptrCast(&signals.onMouseTargetChanged), ud, null, 0);
        sig_ids[11] = connect_sig(wv, "context-menu", @ptrCast(&signals.onContextMenu), ud, null, 0);
        sig_ids[12] = connect_sig(wv, "permission-request", @ptrCast(&signals.onPermissionRequest), ud, null, 0);
        sig_ids[13] = connect_sig(wv, "load-failed-with-tls-errors", @ptrCast(&signals.onLoadFailedWithTlsErrors), ud, null, 0);
        sig_ids[14] = connect_sig(wv, "enter-fullscreen", @ptrCast(&signals.onEnterFullscreen), ud, null, 0);
        sig_ids[15] = connect_sig(wv, "leave-fullscreen", @ptrCast(&signals.onLeaveFullscreen), ud, null, 0);
    }
    signals.injectUserscriptsIntoView(&state, wv);

    if (!is_private and state.network_session == null) {
        if (state.syms.webkit_web_view_get_network_session) |get_ns| {
            attachNetworkSession(get_ns(wv), false);
        }
    }

    var tab_wpe_view: ?*anyopaque = null;
    var tab_toplevel: ?*anyopaque = null;
    var tab_subsurface: ?*anyopaque = null;
    var tab_child_surface: ?*anyopaque = null;

    if (state.syms.webkit_web_view_get_wpe_view) |f| {
        tab_wpe_view = f(wv);
    }
    if (state.syms.wpe_view_get_toplevel) |f| {
        if (tab_wpe_view) |v| tab_toplevel = f(v);
    }
    if (!state.is_headless_mode) {
        if (state.syms.wpe_toplevel_wayland_get_wl_subsurface) |f| {
            if (tab_toplevel) |top| tab_subsurface = f(top);
        }
        if (state.syms.wpe_toplevel_wayland_get_wl_surface) |f| {
            if (tab_toplevel) |top| tab_child_surface = f(top);
        }
    }

    const safe_w: u32 = if (vp_w > 0) vp_w else 1;
    const safe_h: u32 = if (vp_h > 0) vp_h else 1;

    if (tab_toplevel) |top| {
        if (!state.is_headless_mode) {
            if (state.syms.wpe_toplevel_wayland_set_subsurface_position) |f| {
                f(top, vp_x, vp_y);
            } else if (!builtin.is_test) {
                std.debug.print("[ZAWRA-WPE] createTabWebView: missing symbol wpe_toplevel_wayland_set_subsurface_position\n", .{});
            }
        }
        if (state.syms.wpe_toplevel_resize) |f| {
            f(top, @intCast(@min(safe_w, @as(u32, std.math.maxInt(c_int)))), @intCast(@min(safe_h, @as(u32, std.math.maxInt(c_int)))));
        } else if (!builtin.is_test) {
            std.debug.print("[ZAWRA-WPE] createTabWebView: missing symbol wpe_toplevel_resize\n", .{});
        }
    }
    if (state.is_headless_mode) {
        if (tab_wpe_view) |v| {
            if (state.syms.wpe_view_resized) |resized_view| {
                resized_view(v, @intCast(@min(safe_w, @as(u32, std.math.maxInt(c_int)))), @intCast(@min(safe_h, @as(u32, std.math.maxInt(c_int)))));
            } else if (!builtin.is_test) {
                std.debug.print("[ZAWRA-WPE] createTabWebView: missing symbol wpe_view_resized\n", .{});
            }
        }
    } else {
        if (comptime builtin.os.tag == .linux) {
            wayland_bridge.setChildSurfaceDesync(tab_subsurface);
        }
        state.applyEmptyInputRegionForSurface(tab_child_surface);
    }

    // Keep newly created tab view detached & hidden until explicitly activated.
    if (!state.is_headless_mode) {
        if (tab_wpe_view) |v| {
            if (state.syms.wpe_view_set_visible) |f| f(v, 0);
        }
    }
    state.detachSurfaceBuffer(tab_child_surface);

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

    if (state.active_tab_id == tab_id) {
        setGlobalWebView(wv);
    }

    std.debug.print("[ZAWRA-WPE] Created TabWebView tab_id={d} ({}, {}, {}x{})\n", .{ tab_id, vp_x, vp_y, safe_w, safe_h });
}

fn destroyTabViewSlot(tv: *TabWebView) void {
    if (!tv.in_use) return;
    const closed_id = tv.tab_id;

    // 1. Disconnect all WebKitWebView signals first so no callbacks fire during teardown
    if (state.syms.g_signal_handler_disconnect) |disconnect_sig| {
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
            if (state.syms.wpe_view_focus_out) |f| f(v);
            if (state.syms.wpe_view_unmap) |f| f(v);
            if (state.syms.wpe_view_set_visible) |f| f(v, 0);
        }
        tv.visible = false;
    }
    state.detachSurfaceBuffer(tv.child_surface);

    // 3. Unref WebKitWebView — WPEToplevelWayland owns wl_subsurface and child wl_surface
    // and destroys them in strict LIFO order (wl_subsurface then wl_surface) on dispose.
    state.unrefGObject(tv.web_view);

    tv.* = .{};
    if (state.active_tab_id == closed_id) {
        state.active_tab_id = 0;
        setGlobalWebView(null);
    }
    std.debug.print("[ZAWRA-WPE] Destroyed TabWebView tab_id={d}\n", .{closed_id});
}

pub fn destroyTabView(tab_id: u32) void {
    if (state.findTabView(tab_id)) |tv| {
        destroyTabViewSlot(tv);
    }
}

pub fn setActiveTab(tab_id: u32, show_subsurface: bool, vp_x: i32, vp_y: i32, vp_w: u32, vp_h: u32) void {
    crash.bindActiveTabId(&state.active_tab_id);
    if (vp_w > 0 and vp_h > 0) {
        state.default_vp_x = vp_x;
        state.default_vp_y = vp_y;
        state.default_vp_w = vp_w;
        state.default_vp_h = vp_h;
    }
    state.active_subsurface_allowed = show_subsurface;

    if (!state.initialized) {
        state.active_tab_id = tab_id;
        return;
    }

    for (&state.tab_views) |*other_tv| {
        if (other_tv.in_use and other_tv.tab_id != tab_id and (other_tv.visible or other_tv.tab_id == state.active_tab_id)) {
            state.hideTabView(other_tv);
        }
    }

    state.active_tab_id = tab_id;
    var maybe_tv = state.findTabView(tab_id);
    if (maybe_tv == null and tab_id != 0 and show_subsurface) {
        createTabView(tab_id, state.default_vp_x, state.default_vp_y, state.default_vp_w, state.default_vp_h) catch |err| {
            std.debug.print("[ZAWRA-WPE] Lazy createTabView({d}) failed: {}\n", .{ tab_id, err });
        };
        maybe_tv = state.findTabView(tab_id);
    }

    if (maybe_tv) |tv| {
        setGlobalWebView(tv.web_view);
        const target_w: u32 = if (vp_w > 0) vp_w else state.default_vp_w;
        const target_h: u32 = if (vp_h > 0) vp_h else state.default_vp_h;
        if (tv.toplevel) |top| {
            if (tv.last_x != vp_x or tv.last_y != vp_y) {
                if (!state.is_headless_mode) {
                    if (state.syms.wpe_toplevel_wayland_set_subsurface_position) |f| {
                        f(top, vp_x, vp_y);
                    } else if (!builtin.is_test) {
                        std.debug.print("[ZAWRA-WPE] setActiveTab: missing symbol wpe_toplevel_wayland_set_subsurface_position\n", .{});
                    }
                }
                tv.last_x = vp_x;
                tv.last_y = vp_y;
            }
            if (tv.last_w != target_w or tv.last_h != target_h) {
                if (state.syms.wpe_toplevel_resize) |f| {
                    f(top, @intCast(@min(target_w, @as(u32, std.math.maxInt(c_int)))), @intCast(@min(target_h, @as(u32, std.math.maxInt(c_int)))));
                } else if (!builtin.is_test) {
                    std.debug.print("[ZAWRA-WPE] setActiveTab: missing symbol wpe_toplevel_resize\n", .{});
                }
                if (state.is_headless_mode) {
                    if (tv.wpe_view) |v| {
                        if (state.syms.wpe_view_resized) |resized_view| {
                            resized_view(v, @intCast(@min(target_w, @as(u32, std.math.maxInt(c_int)))), @intCast(@min(target_h, @as(u32, std.math.maxInt(c_int)))));
                        } else if (!builtin.is_test) {
                            std.debug.print("[ZAWRA-WPE] setActiveTab: missing symbol wpe_view_resized\n", .{});
                        }
                    }
                } else {
                    state.applyEmptyInputRegionForSurface(tv.child_surface);
                }
                tv.last_w = target_w;
                tv.last_h = target_h;
            }
        } else if (state.is_headless_mode) {
            tv.last_x = vp_x;
            tv.last_y = vp_y;
            if (tv.last_w != target_w or tv.last_h != target_h) {
                if (tv.wpe_view) |v| {
                    if (state.syms.wpe_view_resized) |resized_view| {
                        resized_view(v, @intCast(@min(target_w, @as(u32, std.math.maxInt(c_int)))), @intCast(@min(target_h, @as(u32, std.math.maxInt(c_int)))));
                    } else if (!builtin.is_test) {
                        std.debug.print("[ZAWRA-WPE] setActiveTab: missing symbol wpe_view_resized\n", .{});
                    }
                }
                tv.last_w = target_w;
                tv.last_h = target_h;
            }
        }
        if (show_subsurface and !tv.pending_first_commit) {
            state.showTabView(tv);
        } else {
            state.hideTabView(tv);
        }
    } else {
        setGlobalWebView(null);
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
    const get_cm = state.syms.webkit_network_session_get_cookie_manager orelse return;
    const add_cookie = state.syms.webkit_cookie_manager_add_cookie orelse return;
    const cookie_new = state.syms.webkit_cookie_new orelse return;
    const cookie_free = state.syms.webkit_cookie_free orelse return;

    const session = state.network_session orelse blk: {
        const get_session = state.syms.webkit_network_session_get_default orelse return;
        break :blk get_session() orelse return;
    };
    const manager = get_cm(session) orelse return;
    const cookie = cookie_new(name, value, domain, path, max_age) orelse return;
    if (state.syms.webkit_cookie_set_secure) |set_sec| set_sec(cookie, is_secure);
    if (state.syms.webkit_cookie_set_http_only) |set_http| set_http(cookie, is_http_only);
    add_cookie(manager, cookie, null, null, null);
    cookie_free(cookie);
}

pub fn deinit() void {
    signals.deinitUserscripts();
    var has_any_tab = false;
    for (&state.tab_views) |*tv| {
        if (tv.in_use) {
            has_any_tab = true;
            break;
        }
    }
    if (!state.initialized and !has_any_tab and state.wpe_display == null and state.web_context == null and state.network_session == null and state.ephemeral_network_session == null) {
        state.wl_display_handle = null;
        state.wl_compositor_handle = null;
        state.wl_subcompositor_handle = null;
        state.parent_surface_handle = null;
        state.owns_web_context = false;
        state.owns_network_session = false;
        state.download_started_handler_id = 0;
        state.is_headless_mode = false;
        state.console_debug_enabled = false;
        resetWebProcessCrashState();
        crash.bindActiveTabId(null);
        signals.bindContext(null);
        portal.bindSymbols(null);
        downloads.bindSymbols(null);
        actions.resetFindState();
        state.syms = .{};
        return;
    }

    // 1. Disconnect global download listener on shared network_session
    if (state.syms.g_signal_handler_disconnect) |disconnect_sig| {
        if (state.network_session) |ns| {
            if (state.download_started_handler_id != 0) {
                disconnect_sig(ns, state.download_started_handler_id);
                state.download_started_handler_id = 0;
            }
        }
    }

    // 2. Destroy every remaining TabWebView in reverse order (LIFO) before tearing down shared context/display
    var idx: usize = state.tab_views.len;
    while (idx > 0) {
        idx -= 1;
        if (state.tab_views[idx].in_use) {
            destroyTabViewSlot(&state.tab_views[idx]);
        }
    }

    // 3. Unref shared WebKitNetworkSession/WebKitWebContext (if owned) and WPEDisplayWayland while wl_display is still alive
    if (state.syms.g_object_unref) |unref_fn| {
        if (state.ephemeral_network_session) |ens| {
            unref_fn(ens);
        }
        if (state.owns_network_session) {
            if (state.network_session) |ns| {
                unref_fn(ns);
            }
        }
        if (state.owns_web_context) {
            if (state.web_context) |ctx| {
                unref_fn(ctx);
            }
        }
        if (state.wpe_display) |disp| {
            unref_fn(disp);
        }
    }

    var i: usize = 0;
    while (i < 16) : (i += 1) {
        if (state.gMainContextIteration(null, 0) == 0) break;
    }

    setGlobalWebView(null);
    state.active_tab_id = 0;
    state.active_subsurface_allowed = false;
    state.wl_display_handle = null;
    state.wl_compositor_handle = null;
    state.wl_subcompositor_handle = null;
    state.parent_surface_handle = null;
    state.wpe_display = null;
    state.web_context = null;
    state.owns_web_context = false;
    state.network_session = null;
    state.owns_network_session = false;
    state.ephemeral_network_session = null;
    state.download_started_handler_id = 0;
    state.wpe_owns_custom_wl_display = false;
    state.initialized = false;
    state.is_headless_mode = false;
    state.console_debug_enabled = false;
    state.active_tab_load_finished = false;
    active_tab_load_finished = false;
    resetWebProcessCrashState();
    crash.bindActiveTabId(null);
    signals.bindContext(null);
    portal.bindSymbols(null);
    downloads.setInlinePdfReadyCallback(null);
    downloads.bindSymbols(null);
    pdf_scheme.deinit();
    pdf_scheme.bindSymbols(null);
    actions.resetFindState();
    state.syms = .{};
}

pub fn pumpEvents() void {
    const start_ns = context.getMonotonicNs();
    const max_budget_ns: i64 = 5_000_000;
    var budget: usize = 0;
    while (state.gMainContextIteration(null, 0) != 0) {
        budget += 1;
        if (budget >= 256) break;
        if (context.getMonotonicNs() - start_ns >= max_budget_ns) break;
    }
    portal.drainCompleted();
    checkSupervisorStatus();
}

pub fn pumpEventsSingle() c_int {
    portal.drainCompleted();
    return state.gMainContextIteration(null, 0);
}

pub fn detachSubsurfaceBuffer() void {
    if (state.is_headless_mode) return;
    if (state.findActiveTabView()) |tv| {
        state.detachSurfaceBuffer(tv.child_surface);
    }
}

fn ensureActiveTabView() ?*TabWebView {
    if (!state.initialized) return null;
    if (state.findActiveTabView()) |tv| return tv;
    const tid: u32 = if (state.active_tab_id != 0) state.active_tab_id else 1;
    state.active_tab_id = tid;
    createTabView(tid, state.default_vp_x, state.default_vp_y, state.default_vp_w, state.default_vp_h) catch |err| {
        std.debug.print("[ZAWRA-WPE] Lazy ensureActiveTabView({d}) failed: {}\n", .{ tid, err });
        return null;
    };
    return state.findTabView(tid);
}

// =============================================================================
// Public wrappers forwarding to wpe/signals.zig, wpe/actions.zig, wpe/input.zig
// =============================================================================

pub fn loadUserscriptsFromDir(dir_path: []const u8) usize {
    return signals.loadUserscriptsFromDir(&state, dir_path);
}

pub fn loadUserscriptsFromProfile() usize {
    return signals.loadUserscriptsFromProfile(&state);
}

pub fn syncPageMetadata() void {
    signals.syncPageMetadata(&state);
}

/// Queries Zawra Sieve for per-page scriptlets (`document_start`, top-frame) and
/// cosmetic element-hiding CSS, replacing any previously registered entries on the
/// active `WebKitUserContentManager`.
pub fn applySieveForUrl(url: []const u8) void {
    actions.applySieveForUrl(&state, url);
}

pub fn loadUrl(url: []const u8) void {
    if ((std.mem.startsWith(u8, url, "zawra://") and !std.mem.startsWith(u8, url, "zawra://pdf")) or std.mem.startsWith(u8, url, "about:")) {
        return;
    }
    state.active_tab_load_finished = false;
    active_tab_load_finished = false;
    const tv = ensureActiveTabView() orelse return;
    actions.loadUrl(&state, tv, url);
}

pub fn reload() void {
    test_reload_count += 1;
    actions.reload(&state);
}

pub fn reloadBypassCache() void {
    test_reload_bypass_count += 1;
    actions.reloadBypassCache(&state);
}

pub fn goBack() void {
    test_back_count += 1;
    actions.goBack(&state);
}

pub fn goForward() void {
    test_forward_count += 1;
    actions.goForward(&state);
}

pub fn canGoBack() bool {
    return actions.canGoBack(&state);
}

pub fn canGoForward() bool {
    return actions.canGoForward(&state);
}

pub fn setDarkMode(enabled: bool) void {
    web_dark_mode = enabled;
    test_dark_mode_calls += 1;
    actions.setDarkMode(&state, enabled);
}

pub fn resolvePermissionRequest(req: ?*anyopaque, allow: bool) callconv(.c) void {
    actions.resolvePermissionRequest(&state, req, allow);
}

pub fn authenticateRequest(req: ?*anyopaque, user: []const u8, pass: []const u8) bool {
    if (builtin.is_test) {
        test_auth_submit_count += 1;
    }
    return actions.authenticateRequest(&state, req, user, pass);
}

pub fn printActivePage() bool {
    if (builtin.is_test) {
        test_print_count += 1;
    }
    return actions.printActivePage(&state);
}

pub fn cancelAuthRequest(req: ?*anyopaque) callconv(.c) void {
    actions.cancelAuthRequest(&state, req);
}

pub fn unrefGObject(ptr: ?*anyopaque) callconv(.c) void {
    state.unrefGObject(ptr);
}

pub fn allowTlsCertificateForHost(host: []const u8, cert_ptr: ?*anyopaque) bool {
    if (host.len == 0) return false;
    test_tls_allow_count += 1;
    return actions.allowTlsCertificateForHost(&state, host, cert_ptr);
}

pub fn setTabMuted(tab_id: u32, muted: bool) void {
    test_mute_toggle_count += 1;
    actions.setTabMuted(&state, tab_id, muted);
}

pub fn downloadUri(uri: []const u8) bool {
    if (uri.len == 0 or actions.hasControlBytes(uri)) return false;
    test_download_uri_count += 1;
    const n = @min(uri.len, test_last_download_uri_buf.len);
    @memcpy(test_last_download_uri_buf[0..n], uri[0..n]);
    test_last_download_uri_len = n;
    return actions.downloadUri(&state, uri);
}

pub fn copySelection() void {
    test_copy_selection_count += 1;
    actions.copySelection(&state);
}

pub fn copyTextToClipboard(text: []const u8) bool {
    if (text.len == 0) return false;
    test_clipboard_copy_count += 1;
    const n = @min(text.len, test_last_clipboard_buf.len);
    @memcpy(test_last_clipboard_buf[0..n], text[0..n]);
    test_last_clipboard_len = n;
    return actions.copyTextToClipboard(text);
}

pub fn openInspector() void {
    test_inspector_open_count += 1;
    actions.openInspector(&state);
}

pub fn getZoomLevel() f64 {
    return actions.getZoomLevel(&state, test_zoom_level);
}

pub fn setZoomLevel(level: f64) void {
    const clamped = @max(ZOOM_MIN, @min(ZOOM_MAX, level));
    test_zoom_level = clamped;
    actions.setZoomLevel(&state, clamped);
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

pub fn findText(query: []const u8) void {
    test_find_search_count += 1;
    actions.findText(&state, query);
}

pub fn findNext() void {
    test_find_next_count += 1;
    actions.findNext(&state);
}

pub fn findPrev() void {
    test_find_prev_count += 1;
    actions.findPrev(&state);
}

pub fn findFinish() void {
    test_find_finish_count += 1;
    actions.findFinish(&state);
}

pub fn resize(width: u32, height: u32) void {
    input.resize(&state, width, height);
}

pub fn setFocus(focused: bool) void {
    input.setFocus(&state, focused);
}

pub fn setSubsurfacePosition(x: i32, y: i32) void {
    input.setSubsurfacePosition(&state, x, y);
}

pub fn setSubsurfaceVisible(visible: bool) void {
    input.setSubsurfaceVisible(&state, visible);
}

pub fn sendPointer(event_type: u32, local_x: f64, local_y: f64, button: u32, p_state: u32) void {
    input.sendPointer(&state, event_type, local_x, local_y, button, p_state);
}

pub fn sendScroll(local_x: f64, local_y: f64, delta_x: f64, delta_y: f64, source: u32, time_ms: u32, is_stop: bool) void {
    input.sendScroll(&state, local_x, local_y, delta_x, delta_y, source, time_ms, is_stop);
}

pub fn sendKey(key: u32, k_state: u32, modifiers: u32) void {
    input.sendKeyboard(&state, key, k_state, modifiers);
}

pub fn sendKeyboard(key: u32, k_state: u32, modifiers: u32) void {
    input.sendKeyboard(&state, key, k_state, modifiers);
}

test {
    _ = @import("webview/symbols.zig");
    _ = @import("webview/portal.zig");
    _ = @import("webview/keymap.zig");
    _ = @import("webview/favicon.zig");
    _ = @import("webview/profile_cache.zig");
    _ = @import("webview/downloads.zig");
    _ = @import("webview/sieve_ffi.zig");
    _ = @import("webview/crash.zig");
    _ = context;
    _ = input;
    _ = actions;
    _ = signals;
}

pub fn resolvePdfSourceUrl(viewer_url: []const u8, out_buf: []u8) ?[]const u8 {
    return pdf_scheme.resolveSourceUrl(viewer_url, out_buf);
}

test {
    _ = pdf_scheme;
}
