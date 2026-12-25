//! Zawra Browser — Thin Zig C-ABI Input Bridge
//!
//! Zero-overhead `extern struct` mirrors and fail-loudly Zig wrappers over the
//! Rust input normalizer exported by `src/engine/input.rs` (`include/zawra_ffi.h`).

const std = @import("std");
const builtin = @import("builtin");

fn logErr(comptime fmt: []const u8, args: anytype) void {
    if (!builtin.is_test) {
        std.log.err(fmt, args);
    }
}

/// Mozilla/Gecko-style `nsresult` success code (AGENTS.md §5).
pub const NS_OK: i32 = 0;

/// Mozilla/Gecko-style `nsresult` failure code (`0x8000_4005`, AGENTS.md §5).
pub const NS_ERROR_FAILURE: i32 = -2_147_467_259;

/// Maximum UTF-8 byte length stored in `NormalizedKey.key_name` (including NUL).
pub const ZAWRA_KEY_NAME_CAPACITY: usize = 32;

/// WPE touchpad input source constant (`WPE_INPUT_SOURCE_TOUCHPAD`).
pub const WPE_INPUT_SOURCE_TOUCHPAD: u32 = 4;

/// Modifier bitmask constants matching `ZawraModifierFlags` in `src/engine/input.rs`.
pub const MOD_NONE: u32 = 0;
pub const MOD_SHIFT: u32 = 1 << 0;
pub const MOD_CONTROL: u32 = 1 << 1;
pub const MOD_ALT: u32 = 1 << 2;
pub const MOD_META: u32 = 1 << 3;
pub const MOD_CAPS_LOCK: u32 = 1 << 4;
pub const MOD_NUM_LOCK: u32 = 1 << 5;

const MOD_ALL_MASK: u32 = MOD_SHIFT | MOD_CONTROL | MOD_ALT | MOD_META | MOD_CAPS_LOCK | MOD_NUM_LOCK;

/// Errors returned by the Zig input bridge wrappers.
pub const InputBridgeError = error{
    FfiFailure,
    InvalidScale,
    NullPointer,
};

/// Platform-neutral keyboard modifier bitmask (`ZawraModifierFlags`).
pub const ModifierFlags = extern struct {
    bits: u32 = MOD_NONE,

    pub const none: ModifierFlags = .{ .bits = MOD_NONE };

    pub fn fromBitsTruncate(raw_bits: u32) ModifierFlags {
        return .{ .bits = raw_bits & MOD_ALL_MASK };
    }

    pub fn contains(self: ModifierFlags, other: ModifierFlags) bool {
        return (self.bits & other.bits) == other.bits;
    }

    pub fn insert(self: *ModifierFlags, other: ModifierFlags) void {
        self.bits |= other.bits;
    }

    pub fn remove(self: *ModifierFlags, other: ModifierFlags) void {
        self.bits &= ~other.bits;
    }

    pub fn toggle(self: *ModifierFlags, other: ModifierFlags) void {
        self.bits ^= other.bits;
    }

    pub fn hasShift(self: ModifierFlags) bool {
        return (self.bits & MOD_SHIFT) != 0;
    }

    pub fn hasControl(self: ModifierFlags) bool {
        return (self.bits & MOD_CONTROL) != 0;
    }

    pub fn hasAlt(self: ModifierFlags) bool {
        return (self.bits & MOD_ALT) != 0;
    }

    pub fn hasMeta(self: ModifierFlags) bool {
        return (self.bits & MOD_META) != 0;
    }

    pub fn hasCapsLock(self: ModifierFlags) bool {
        return (self.bits & MOD_CAPS_LOCK) != 0;
    }

    pub fn hasNumLock(self: ModifierFlags) bool {
        return (self.bits & MOD_NUM_LOCK) != 0;
    }

    /// Converts legacy Zig shell modifier bit layout:
    /// bit 0 = Shift, bit 1 = Alt, bit 2 = Control, bit 3 = Meta, bit 4 = CapsLock.
    pub fn fromUiModifiers(raw: u32) ModifierFlags {
        var out_bits: u32 = MOD_NONE;
        if ((raw & (1 << 0)) != 0) out_bits |= MOD_SHIFT;
        if ((raw & (1 << 1)) != 0) out_bits |= MOD_ALT;
        if ((raw & (1 << 2)) != 0) out_bits |= MOD_CONTROL;
        if ((raw & (1 << 3)) != 0) out_bits |= MOD_META;
        if ((raw & (1 << 4)) != 0) out_bits |= MOD_CAPS_LOCK;
        return .{ .bits = out_bits };
    }

    /// Converts to WPE modifier bit layout:
    /// bit 0 = Control, bit 1 = Shift, bit 2 = Alt.
    pub fn toWpeModifiers(self: ModifierFlags) u32 {
        var out_bits: u32 = 0;
        if (self.hasControl()) out_bits |= (1 << 0);
        if (self.hasShift()) out_bits |= (1 << 1);
        if (self.hasAlt()) out_bits |= (1 << 2);
        return out_bits;
    }
};

/// Platform-neutral scroll/wheel event (`ZawraScrollEvent`).
pub const ScrollEvent = extern struct {
    x: f64 = 0.0,
    y: f64 = 0.0,
    delta_x: f64 = 0.0,
    delta_y: f64 = 0.0,
    source: u32 = 0,
    precise_deltas: bool = false,
    is_stop: bool = false,
    timestamp_ms: u32 = 0,
};

/// Result of normalizing a raw Linux evdev keycode (`ZawraNormalizedKey`).
pub const NormalizedKey = extern struct {
    keysym: u32 = 0,
    hardware_keycode: u32 = 0,
    unicode_scalar: u32 = 0,
    key_name: [ZAWRA_KEY_NAME_CAPACITY]u8 = std.mem.zeroes([ZAWRA_KEY_NAME_CAPACITY]u8),
    key_name_len: u8 = 0,
    is_printable: bool = false,

    /// Returns the DOM key name safely clamped to `ZAWRA_KEY_NAME_CAPACITY`
    /// and stopping early if a NUL terminator is present.
    pub fn nameSlice(self: *const NormalizedKey) []const u8 {
        const clamped_len: usize = @min(@as(usize, self.key_name_len), ZAWRA_KEY_NAME_CAPACITY);
        const bounded = self.key_name[0..clamped_len];
        const nul_idx = std.mem.indexOfScalar(u8, bounded, 0) orelse clamped_len;
        return bounded[0..nul_idx];
    }
};

/// Transformed pointer coordinates in DPI-scaled web viewport space.
pub const PointerPoint = struct {
    x: f64,
    y: f64,
};

/// Viewport geometry and DPI transform configuration.
pub const ViewportTransform = struct {
    offset_x: f64 = 0.0,
    offset_y: f64 = 0.0,
    width: f64 = 0.0,
    height: f64 = 0.0,
    dpi_scale: f64 = 1.0,
    clamp: bool = true,

    /// Validates that `dpi_scale` is finite and strictly positive and that all
    /// offsets and dimensions are finite (with non-negative viewport size).
    pub fn validate(self: ViewportTransform) InputBridgeError!void {
        if (!std.math.isFinite(self.dpi_scale) or self.dpi_scale <= 0.0) {
            logErr(
                "[ZAWRA-INPUT] ViewportTransform.validate: invalid dpi_scale={d}",
                .{self.dpi_scale},
            );
            return InputBridgeError.InvalidScale;
        }
        if (!std.math.isFinite(self.offset_x) or !std.math.isFinite(self.offset_y) or
            !std.math.isFinite(self.width) or !std.math.isFinite(self.height) or
            self.width < 0.0 or self.height < 0.0)
        {
            logErr(
                "[ZAWRA-INPUT] ViewportTransform.validate: invalid geometry offset=({d},{d}) size=({d},{d})",
                .{ self.offset_x, self.offset_y, self.width, self.height },
            );
            return InputBridgeError.FfiFailure;
        }
    }
};

// ---------------------------------------------------------------------------
// C-ABI Bindings (include/zawra_ffi.h / src/engine/input.rs)
// ---------------------------------------------------------------------------

pub extern "c" fn Z_Input_NormalizeEvdevKey(
    evdev_code: u32,
    modifiers: ModifierFlags,
    out_key: ?*NormalizedKey,
) i32;

pub extern "c" fn Z_Input_TransformPointer(
    window_x: f64,
    window_y: f64,
    offset_x: f64,
    offset_y: f64,
    viewport_w: f64,
    viewport_h: f64,
    dpi_scale: f64,
    clamp: bool,
    out_x: ?*f64,
    out_y: ?*f64,
) i32;

pub extern "c" fn Z_Input_ScaleScroll(
    scroll_in: ?*const ScrollEvent,
    offset_x: f64,
    offset_y: f64,
    dpi_scale: f64,
    scroll_out: ?*ScrollEvent,
) i32;

// ---------------------------------------------------------------------------
// Ergonomic Fail-Loudly Zig Wrappers
// ---------------------------------------------------------------------------

/// Normalizes a Linux evdev keycode with active modifiers via Rust FFI.
pub fn normalizeEvdevKey(
    evdev_code: u32,
    modifiers: ModifierFlags,
) InputBridgeError!NormalizedKey {
    var out_key: NormalizedKey = .{};
    const rc = Z_Input_NormalizeEvdevKey(evdev_code, modifiers, &out_key);
    if (rc != NS_OK) {
        logErr(
            "[ZAWRA-INPUT] Z_Input_NormalizeEvdevKey failed: rc=0x{x} evdev_code={d} mods=0x{x}",
            .{ @as(u32, @bitCast(rc)), evdev_code, modifiers.bits },
        );
        return InputBridgeError.FfiFailure;
    }
    return out_key;
}

/// Translates window-space pointer coordinates into DPI-scaled viewport space.
pub fn transformPointer(
    window_x: f64,
    window_y: f64,
    viewport: ViewportTransform,
) InputBridgeError!PointerPoint {
    try viewport.validate();
    var out_x: f64 = 0.0;
    var out_y: f64 = 0.0;
    const rc = Z_Input_TransformPointer(
        window_x,
        window_y,
        viewport.offset_x,
        viewport.offset_y,
        viewport.width,
        viewport.height,
        viewport.dpi_scale,
        viewport.clamp,
        &out_x,
        &out_y,
    );
    if (rc != NS_OK) {
        logErr(
            "[ZAWRA-INPUT] Z_Input_TransformPointer failed: rc=0x{x} win=({d},{d}) offset=({d},{d}) size=({d},{d}) dpi={d} clamp={}",
            .{
                @as(u32, @bitCast(rc)),
                window_x,
                window_y,
                viewport.offset_x,
                viewport.offset_y,
                viewport.width,
                viewport.height,
                viewport.dpi_scale,
                viewport.clamp,
            },
        );
        return InputBridgeError.FfiFailure;
    }
    return .{ .x = out_x, .y = out_y };
}

/// Translates a scroll event origin and scales deltas by `viewport.dpi_scale`.
pub fn scaleScroll(
    scroll_in: ScrollEvent,
    viewport: ViewportTransform,
) InputBridgeError!ScrollEvent {
    try viewport.validate();
    var scroll_out: ScrollEvent = .{};
    const rc = Z_Input_ScaleScroll(
        &scroll_in,
        viewport.offset_x,
        viewport.offset_y,
        viewport.dpi_scale,
        &scroll_out,
    );
    if (rc != NS_OK) {
        logErr(
            "[ZAWRA-INPUT] Z_Input_ScaleScroll failed: rc=0x{x} pos=({d},{d}) delta=({d},{d}) offset=({d},{d}) dpi={d}",
            .{
                @as(u32, @bitCast(rc)),
                scroll_in.x,
                scroll_in.y,
                scroll_in.delta_x,
                scroll_in.delta_y,
                viewport.offset_x,
                viewport.offset_y,
                viewport.dpi_scale,
            },
        );
        return InputBridgeError.FfiFailure;
    }
    return scroll_out;
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

test "C-ABI struct layout matches zawra_ffi.h and input.rs" {
    // ZawraModifierFlags
    try std.testing.expectEqual(@as(usize, 4), @sizeOf(ModifierFlags));
    try std.testing.expectEqual(@as(usize, 4), @alignOf(ModifierFlags));
    try std.testing.expectEqual(@as(usize, 0), @offsetOf(ModifierFlags, "bits"));

    // ZawraScrollEvent
    try std.testing.expectEqual(@as(usize, 48), @sizeOf(ScrollEvent));
    try std.testing.expectEqual(@as(usize, 8), @alignOf(ScrollEvent));
    try std.testing.expectEqual(@as(usize, 0), @offsetOf(ScrollEvent, "x"));
    try std.testing.expectEqual(@as(usize, 8), @offsetOf(ScrollEvent, "y"));
    try std.testing.expectEqual(@as(usize, 16), @offsetOf(ScrollEvent, "delta_x"));
    try std.testing.expectEqual(@as(usize, 24), @offsetOf(ScrollEvent, "delta_y"));
    try std.testing.expectEqual(@as(usize, 32), @offsetOf(ScrollEvent, "source"));
    try std.testing.expectEqual(@as(usize, 36), @offsetOf(ScrollEvent, "precise_deltas"));
    try std.testing.expectEqual(@as(usize, 37), @offsetOf(ScrollEvent, "is_stop"));
    try std.testing.expectEqual(@as(usize, 40), @offsetOf(ScrollEvent, "timestamp_ms"));

    // ZawraNormalizedKey
    try std.testing.expectEqual(@as(usize, 48), @sizeOf(NormalizedKey));
    try std.testing.expectEqual(@as(usize, 4), @alignOf(NormalizedKey));
    try std.testing.expectEqual(@as(usize, 0), @offsetOf(NormalizedKey, "keysym"));
    try std.testing.expectEqual(@as(usize, 4), @offsetOf(NormalizedKey, "hardware_keycode"));
    try std.testing.expectEqual(@as(usize, 8), @offsetOf(NormalizedKey, "unicode_scalar"));
    try std.testing.expectEqual(@as(usize, 12), @offsetOf(NormalizedKey, "key_name"));
    try std.testing.expectEqual(@as(usize, 44), @offsetOf(NormalizedKey, "key_name_len"));
    try std.testing.expectEqual(@as(usize, 45), @offsetOf(NormalizedKey, "is_printable"));
}

test "ModifierFlags bitmask helpers and shell/WPE conversions" {
    var mods = ModifierFlags.fromBitsTruncate(MOD_SHIFT | MOD_CONTROL | 0xffff_0000);
    try std.testing.expectEqual(MOD_SHIFT | MOD_CONTROL, mods.bits);
    try std.testing.expect(mods.hasShift());
    try std.testing.expect(mods.hasControl());
    try std.testing.expect(!mods.hasAlt());
    try std.testing.expect(!mods.hasMeta());
    try std.testing.expect(!mods.hasCapsLock());
    try std.testing.expect(!mods.hasNumLock());

    mods.insert(.{ .bits = MOD_ALT | MOD_CAPS_LOCK });
    try std.testing.expect(mods.contains(.{ .bits = MOD_SHIFT | MOD_ALT | MOD_CAPS_LOCK }));

    mods.toggle(.{ .bits = MOD_CAPS_LOCK });
    try std.testing.expect(!mods.hasCapsLock());

    mods.remove(.{ .bits = MOD_ALT });
    try std.testing.expect(!mods.hasAlt());

    // Legacy shell layout (Shift=bit0, Alt=bit1, Control=bit2)
    // -> neutral -> WPE layout (Control=bit0, Shift=bit1, Alt=bit2)
    const from_ui = ModifierFlags.fromUiModifiers((1 << 0) | (1 << 2));
    try std.testing.expect(from_ui.hasShift());
    try std.testing.expect(from_ui.hasControl());
    try std.testing.expect(!from_ui.hasAlt());
    try std.testing.expectEqual(@as(u32, (1 << 0) | (1 << 1)), from_ui.toWpeModifiers());
}

test "NormalizedKey.nameSlice bounds and NUL safety" {
    var key: NormalizedKey = .{};
    try std.testing.expectEqualStrings("", key.nameSlice());

    const enter = "Enter";
    @memcpy(key.key_name[0..enter.len], enter);
    key.key_name_len = @intCast(enter.len);
    try std.testing.expectEqualStrings("Enter", key.nameSlice());

    // Embedded NUL terminates early
    key.key_name[2] = 0;
    try std.testing.expectEqualStrings("En", key.nameSlice());

    // Oversized key_name_len safely clamped to ZAWRA_KEY_NAME_CAPACITY
    @memset(&key.key_name, 'X');
    key.key_name_len = 255;
    try std.testing.expectEqual(ZAWRA_KEY_NAME_CAPACITY, key.nameSlice().len);
}

test "ViewportTransform validation rejects invalid scale and geometry" {
    const valid = ViewportTransform{
        .offset_x = 12.0,
        .offset_y = 48.0,
        .width = 1280.0,
        .height = 720.0,
        .dpi_scale = 2.0,
        .clamp = true,
    };
    try valid.validate();

    const zero_scale = ViewportTransform{ .dpi_scale = 0.0 };
    try std.testing.expectError(InputBridgeError.InvalidScale, zero_scale.validate());

    const neg_scale = ViewportTransform{ .dpi_scale = -1.5 };
    try std.testing.expectError(InputBridgeError.InvalidScale, neg_scale.validate());

    const nan_scale = ViewportTransform{ .dpi_scale = std.math.nan(f64) };
    try std.testing.expectError(InputBridgeError.InvalidScale, nan_scale.validate());

    const inf_scale = ViewportTransform{ .dpi_scale = std.math.inf(f64) };
    try std.testing.expectError(InputBridgeError.InvalidScale, inf_scale.validate());

    const neg_width = ViewportTransform{ .width = -1.0 };
    try std.testing.expectError(InputBridgeError.FfiFailure, neg_width.validate());

    const inf_offset = ViewportTransform{ .offset_x = std.math.inf(f64) };
    try std.testing.expectError(InputBridgeError.FfiFailure, inf_offset.validate());
}

test "FFI roundtrip with Rust libzawra_input" {
    // 1. Key normalization: evdev KEY_A (30) plain, Shift, CapsLock, and NumLock keypad
    const key_a = try normalizeEvdevKey(30, ModifierFlags.none);
    try std.testing.expectEqual(@as(u32, 'a'), key_a.keysym);
    try std.testing.expectEqual(@as(u32, 38), key_a.hardware_keycode);
    try std.testing.expectEqual(@as(u32, 'a'), key_a.unicode_scalar);
    try std.testing.expect(key_a.is_printable);
    try std.testing.expectEqualStrings("a", key_a.nameSlice());

    const key_shift_a = try normalizeEvdevKey(30, .{ .bits = MOD_SHIFT });
    try std.testing.expectEqual(@as(u32, 'A'), key_shift_a.keysym);
    try std.testing.expectEqualStrings("A", key_shift_a.nameSlice());

    const key_caps_shift_a = try normalizeEvdevKey(30, .{ .bits = MOD_SHIFT | MOD_CAPS_LOCK });
    try std.testing.expectEqual(@as(u32, 'a'), key_caps_shift_a.keysym);
    try std.testing.expectEqualStrings("a", key_caps_shift_a.nameSlice());

    const key_kp0_off = try normalizeEvdevKey(82, ModifierFlags.none);
    try std.testing.expect(!key_kp0_off.is_printable);
    try std.testing.expectEqualStrings("Insert", key_kp0_off.nameSlice());

    const key_kp0_on = try normalizeEvdevKey(82, .{ .bits = MOD_NUM_LOCK });
    try std.testing.expect(key_kp0_on.is_printable);
    try std.testing.expectEqualStrings("0", key_kp0_on.nameSlice());

    // 2. Pointer transform with DPI scaling and clamping
    const vp = ViewportTransform{
        .offset_x = 10.0,
        .offset_y = 40.0,
        .width = 800.0,
        .height = 600.0,
        .dpi_scale = 2.0,
        .clamp = true,
    };
    const pt = try transformPointer(20.0, 60.0, vp);
    try std.testing.expectEqual(@as(f64, 20.0), pt.x);
    try std.testing.expectEqual(@as(f64, 40.0), pt.y);

    const clamped = try transformPointer(5000.0, 5000.0, vp);
    try std.testing.expectEqual(@as(f64, 1600.0), clamped.x);
    try std.testing.expectEqual(@as(f64, 1200.0), clamped.y);

    // 3. Scroll scaling
    const scroll_in = ScrollEvent{
        .x = 20.0,
        .y = 50.0,
        .delta_x = 1.5,
        .delta_y = -2.5,
        .source = WPE_INPUT_SOURCE_TOUCHPAD,
        .precise_deltas = true,
        .is_stop = true,
        .timestamp_ms = 1234,
    };
    const scroll_out = try scaleScroll(scroll_in, vp);
    try std.testing.expectEqual(@as(f64, 20.0), scroll_out.x);
    try std.testing.expectEqual(@as(f64, 20.0), scroll_out.y);
    try std.testing.expectEqual(@as(f64, 3.0), scroll_out.delta_x);
    try std.testing.expectEqual(@as(f64, -5.0), scroll_out.delta_y);
    try std.testing.expectEqual(WPE_INPUT_SOURCE_TOUCHPAD, scroll_out.source);
    try std.testing.expect(scroll_out.precise_deltas);
    try std.testing.expect(scroll_out.is_stop);
    try std.testing.expectEqual(@as(u32, 1234), scroll_out.timestamp_ms);

    // 4. Direct C-ABI null-pointer rejection checks
    try std.testing.expectEqual(NS_ERROR_FAILURE, Z_Input_NormalizeEvdevKey(30, ModifierFlags.none, null));
    var out_x: f64 = 0.0;
    var out_y: f64 = 0.0;
    try std.testing.expectEqual(
        NS_ERROR_FAILURE,
        Z_Input_TransformPointer(10.0, 20.0, 0.0, 0.0, 100.0, 100.0, 1.0, true, null, &out_y),
    );
    try std.testing.expectEqual(
        NS_ERROR_FAILURE,
        Z_Input_TransformPointer(10.0, 20.0, 0.0, 0.0, 100.0, 100.0, 0.0, true, &out_x, &out_y),
    );
    var scroll_tmp: ScrollEvent = .{};
    try std.testing.expectEqual(
        NS_ERROR_FAILURE,
        Z_Input_ScaleScroll(null, 0.0, 0.0, 1.0, &scroll_tmp),
    );
}
