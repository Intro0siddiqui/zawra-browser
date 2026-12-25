//! Zawra Browser — Platform-Neutral Input & Keymap Normalizer
//!
//! Pure safe-Rust (`std`-only, zero external crates) normalization layer for
//! keyboard, pointer, and scroll events. Preserves every Linux evdev-to-XKB
//! mapping from `ui/engine/keymap.zig` and coordinate/scroll semantics from
//! `ui/engine/input.zig`.
//!
//! All business logic is 100% safe Rust. `unsafe` is strictly confined to
//! thin C-ABI entry points (`Z_Input_*`) for null-pointer checks and writes.

use std::str;

/// Mozilla/Gecko-style `nsresult` success code (AGENTS.md §5).
pub const NS_OK: i32 = 0;

/// Mozilla/Gecko-style `nsresult` failure code (`0x8000_4005`, AGENTS.md §5).
pub const NS_ERROR_FAILURE: i32 = -2_147_467_259;

/// Maximum UTF-8 byte length stored in [`ZawraNormalizedKey::key_name`].
pub const ZAWRA_KEY_NAME_CAPACITY: usize = 32;

/// WPE touchpad input source constant (`WPE_INPUT_SOURCE_TOUCHPAD`).
pub const WPE_INPUT_SOURCE_TOUCHPAD: u32 = 4;

/// Platform-neutral keyboard modifier bitmask.
#[repr(C)]
#[derive(Copy, Clone, Debug, Default, PartialEq, Eq, Hash)]
pub struct ZawraModifierFlags {
    pub bits: u32,
}

impl ZawraModifierFlags {
    pub const NONE: Self = Self { bits: 0 };
    pub const SHIFT: Self = Self { bits: 1 << 0 };
    pub const CONTROL: Self = Self { bits: 1 << 1 };
    pub const ALT: Self = Self { bits: 1 << 2 };
    pub const META: Self = Self { bits: 1 << 3 };
    pub const CAPS_LOCK: Self = Self { bits: 1 << 4 };
    pub const NUM_LOCK: Self = Self { bits: 1 << 5 };

    /// Returns a flag set constructed from raw bitmask bits.
    #[inline]
    pub const fn from_bits_truncate(bits: u32) -> Self {
        let mask = Self::SHIFT.bits
            | Self::CONTROL.bits
            | Self::ALT.bits
            | Self::META.bits
            | Self::CAPS_LOCK.bits
            | Self::NUM_LOCK.bits;
        Self { bits: bits & mask }
    }

    /// Returns `true` if all bits in `other` are set in `self`.
    #[inline]
    pub const fn contains(self, other: Self) -> bool {
        (self.bits & other.bits) == other.bits
    }

    /// Sets all bits in `other`.
    #[inline]
    pub fn insert(&mut self, other: Self) {
        self.bits |= other.bits;
    }

    /// Clears all bits in `other`.
    #[inline]
    pub fn remove(&mut self, other: Self) {
        self.bits &= !other.bits;
    }

    /// Toggles all bits in `other`.
    #[inline]
    pub fn toggle(&mut self, other: Self) {
        self.bits ^= other.bits;
    }

    /// Returns `true` when Shift is active.
    #[inline]
    pub const fn shift(self) -> bool {
        self.contains(Self::SHIFT)
    }

    /// Returns `true` when Control is active.
    #[inline]
    pub const fn control(self) -> bool {
        self.contains(Self::CONTROL)
    }

    /// Returns `true` when Alt is active.
    #[inline]
    pub const fn alt(self) -> bool {
        self.contains(Self::ALT)
    }

    /// Returns `true` when Meta/Super is active.
    #[inline]
    pub const fn meta(self) -> bool {
        self.contains(Self::META)
    }

    /// Returns `true` when CapsLock is active.
    #[inline]
    pub const fn caps_lock(self) -> bool {
        self.contains(Self::CAPS_LOCK)
    }

    /// Returns `true` when NumLock is active.
    #[inline]
    pub const fn num_lock(self) -> bool {
        self.contains(Self::NUM_LOCK)
    }

    /// Converts legacy Zig shell modifier bit layout (`ui/engine/input.zig`):
    /// bit 0 = Shift, bit 1 = Alt, bit 2 = Control, bit 3 = Meta, bit 4 = CapsLock.
    #[inline]
    pub const fn from_ui_modifiers(raw: u32) -> Self {
        let mut bits = 0u32;
        if (raw & (1 << 0)) != 0 {
            bits |= Self::SHIFT.bits;
        }
        if (raw & (1 << 1)) != 0 {
            bits |= Self::ALT.bits;
        }
        if (raw & (1 << 2)) != 0 {
            bits |= Self::CONTROL.bits;
        }
        if (raw & (1 << 3)) != 0 {
            bits |= Self::META.bits;
        }
        if (raw & (1 << 4)) != 0 {
            bits |= Self::CAPS_LOCK.bits;
        }
        Self { bits }
    }

    /// Converts to WPE modifier bit layout (`ui/engine/input.zig`):
    /// bit 0 = Control, bit 1 = Shift, bit 2 = Alt.
    #[inline]
    pub const fn to_wpe_modifiers(self) -> u32 {
        let mut out = 0u32;
        if self.control() {
            out |= 1 << 0;
        }
        if self.shift() {
            out |= 1 << 1;
        }
        if self.alt() {
            out |= 1 << 2;
        }
        out
    }
}

/// Key transition state.
#[repr(u32)]
#[derive(Copy, Clone, Debug, Default, PartialEq, Eq, Hash)]
pub enum ZawraKeyState {
    #[default]
    Released = 0,
    Pressed = 1,
    Repeat = 2,
}

/// Platform-neutral keyboard event.
#[repr(C)]
#[derive(Copy, Clone, Debug, Default, PartialEq, Eq)]
pub struct ZawraKeyEvent {
    /// Linux evdev keycode (e.g., `30` for `KEY_A`).
    pub key_code: u32,
    pub state: ZawraKeyState,
    pub modifiers: ZawraModifierFlags,
    pub timestamp_ms: u32,
}

/// Pointer event classification.
#[repr(u32)]
#[derive(Copy, Clone, Debug, Default, PartialEq, Eq, Hash)]
pub enum ZawraPointerEventKind {
    #[default]
    Move = 0,
    Down = 1,
    Up = 2,
    Enter = 3,
    Leave = 4,
}

/// Platform-neutral pointer button identifier.
#[repr(u32)]
#[derive(Copy, Clone, Debug, Default, PartialEq, Eq, Hash)]
pub enum ZawraPointerButton {
    #[default]
    None = 0,
    Primary = 1,
    Secondary = 2,
    Middle = 3,
    Back = 4,
    Forward = 5,
}

impl ZawraPointerButton {
    /// Maps a raw WPE or Linux evdev button code into a neutral button enum.
    /// Matches `ui/engine/input.zig` behavior where `button == 0` on Down/Up
    /// defaults to primary button (`1`).
    pub const fn from_raw(raw: u32, default_primary: bool) -> Self {
        match raw {
            0 if default_primary => Self::Primary,
            1 | 272 => Self::Primary,
            2 | 273 => Self::Secondary,
            3 | 274 => Self::Middle,
            4 | 275 => Self::Back,
            5 | 276 => Self::Forward,
            _ => Self::None,
        }
    }

    /// Returns the bit index used inside [`InputState::pressed_buttons`].
    #[inline]
    pub const fn bit(self) -> u32 {
        match self {
            Self::None => 0,
            Self::Primary => 1 << 0,
            Self::Secondary => 1 << 1,
            Self::Middle => 1 << 2,
            Self::Back => 1 << 3,
            Self::Forward => 1 << 4,
        }
    }
}

/// Platform-neutral pointer event.
#[repr(C)]
#[derive(Copy, Clone, Debug, Default, PartialEq)]
pub struct ZawraPointerEvent {
    pub kind: ZawraPointerEventKind,
    pub button: ZawraPointerButton,
    pub x: f64,
    pub y: f64,
    pub modifiers: ZawraModifierFlags,
    pub timestamp_ms: u32,
}

/// Platform-neutral scroll/wheel event.
#[repr(C)]
#[derive(Copy, Clone, Debug, Default, PartialEq)]
pub struct ZawraScrollEvent {
    pub x: f64,
    pub y: f64,
    pub delta_x: f64,
    pub delta_y: f64,
    pub source: u32,
    pub precise_deltas: bool,
    pub is_stop: bool,
    pub timestamp_ms: u32,
}

/// Result of normalizing a raw Linux evdev keycode with active modifiers.
#[repr(C)]
#[derive(Copy, Clone, Debug, PartialEq, Eq)]
pub struct ZawraNormalizedKey {
    /// X11/XKB keysym expected by WPEPlatform keyboard events.
    pub keysym: u32,
    /// X11/Wayland hardware keycode (`evdev + 8`, matching `ui/engine/input.zig`).
    pub hardware_keycode: u32,
    /// Unicode scalar value (`0` when the key is non-printable).
    pub unicode_scalar: u32,
    /// UTF-8 DOM `KeyboardEvent.key` name, NUL-terminated for C callers.
    pub key_name: [u8; ZAWRA_KEY_NAME_CAPACITY],
    /// Number of valid UTF-8 bytes in `key_name` (excluding NUL terminator).
    pub key_name_len: u8,
    /// Whether the key produces printable text.
    pub is_printable: bool,
}

impl Default for ZawraNormalizedKey {
    fn default() -> Self {
        Self {
            keysym: 0,
            hardware_keycode: 0,
            unicode_scalar: 0,
            key_name: [0u8; ZAWRA_KEY_NAME_CAPACITY],
            key_name_len: 0,
            is_printable: false,
        }
    }
}

impl ZawraNormalizedKey {
    /// Returns the DOM key name as a safe UTF-8 string slice.
    pub fn key_name_str(&self) -> &str {
        let len = usize::from(self.key_name_len).min(ZAWRA_KEY_NAME_CAPACITY);
        str::from_utf8(&self.key_name[..len]).unwrap_or("Unidentified")
    }

    /// Returns the Unicode character if printable and valid UTF-32.
    pub fn unicode_char(&self) -> Option<char> {
        if !self.is_printable || self.unicode_scalar == 0 {
            return None;
        }
        char::from_u32(self.unicode_scalar)
    }
}

/// Validation errors returned by [`InputState`] configuration methods.
#[derive(Copy, Clone, Debug, PartialEq, Eq)]
pub enum InputError {
    InvalidDpiScale,
    InvalidCoordinate,
    InvalidViewportSize,
}

/// Stateful, pure safe-Rust input normalizer tracking modifiers, pointer
/// buttons, viewport geometry, and DPI scaling.
#[derive(Clone, Debug, PartialEq)]
pub struct InputState {
    modifiers: ZawraModifierFlags,
    pressed_buttons: u32,
    pointer_x: f64,
    pointer_y: f64,
    pointer_in_viewport: bool,
    dpi_scale: f64,
    viewport_offset_x: f64,
    viewport_offset_y: f64,
    viewport_width: f64,
    viewport_height: f64,
}

impl Default for InputState {
    fn default() -> Self {
        Self::new()
    }
}

impl InputState {
    /// Creates a new default `InputState` with `dpi_scale = 1.0`.
    pub const fn new() -> Self {
        Self {
            modifiers: ZawraModifierFlags::NONE,
            pressed_buttons: 0,
            pointer_x: 0.0,
            pointer_y: 0.0,
            pointer_in_viewport: false,
            dpi_scale: 1.0,
            viewport_offset_x: 0.0,
            viewport_offset_y: 0.0,
            viewport_width: 0.0,
            viewport_height: 0.0,
        }
    }

    /// Returns currently active keyboard modifiers.
    #[inline]
    pub const fn modifiers(&self) -> ZawraModifierFlags {
        self.modifiers
    }

    /// Returns the bitmask of currently pressed pointer buttons.
    #[inline]
    pub const fn pressed_buttons(&self) -> u32 {
        self.pressed_buttons
    }

    /// Returns whether the given pointer button is currently pressed.
    #[inline]
    pub const fn is_button_pressed(&self, button: ZawraPointerButton) -> bool {
        let bit = button.bit();
        bit != 0 && (self.pressed_buttons & bit) != 0
    }

    /// Returns the last translated pointer position inside the web viewport.
    #[inline]
    pub const fn pointer_position(&self) -> (f64, f64) {
        (self.pointer_x, self.pointer_y)
    }

    /// Returns whether the pointer is currently inside the web viewport.
    #[inline]
    pub const fn pointer_in_viewport(&self) -> bool {
        self.pointer_in_viewport
    }

    /// Returns the active DPI scale factor.
    #[inline]
    pub const fn dpi_scale(&self) -> f64 {
        self.dpi_scale
    }

    /// Returns the viewport origin offset `(x, y)` relative to the UI window.
    #[inline]
    pub const fn viewport_offset(&self) -> (f64, f64) {
        (self.viewport_offset_x, self.viewport_offset_y)
    }

    /// Returns the logical viewport dimensions `(width, height)`.
    #[inline]
    pub const fn viewport_size(&self) -> (f64, f64) {
        (self.viewport_width, self.viewport_height)
    }

    /// Sets the DPI scale factor (must be finite and strictly positive).
    pub fn set_dpi_scale(&mut self, scale: f64) -> Result<(), InputError> {
        if !scale.is_finite() || scale <= 0.0 {
            return Err(InputError::InvalidDpiScale);
        }
        self.dpi_scale = scale;
        Ok(())
    }

    /// Sets the UI chrome offset to the web viewport origin.
    pub fn set_viewport_offset(&mut self, x: f64, y: f64) -> Result<(), InputError> {
        if !x.is_finite() || !y.is_finite() {
            return Err(InputError::InvalidCoordinate);
        }
        self.viewport_offset_x = x;
        self.viewport_offset_y = y;
        Ok(())
    }

    /// Sets the web viewport dimensions (must be finite and non-negative).
    pub fn set_viewport_size(&mut self, width: f64, height: f64) -> Result<(), InputError> {
        if !width.is_finite() || !height.is_finite() || width < 0.0 || height < 0.0 {
            return Err(InputError::InvalidViewportSize);
        }
        self.viewport_width = width;
        self.viewport_height = height;
        Ok(())
    }

    /// Translates window-space coordinates `(window_x, window_y)` into
    /// DPI-scaled web viewport coordinates, optionally clamping to the
    /// viewport bounds.
    pub fn transform_pointer(&self, window_x: f64, window_y: f64, clamp: bool) -> (f64, f64) {
        transform_pointer_coords(
            window_x,
            window_y,
            self.viewport_offset_x,
            self.viewport_offset_y,
            self.viewport_width,
            self.viewport_height,
            self.dpi_scale,
            clamp,
        )
    }

    /// Updates active modifier state for a keyboard event and returns the
    /// normalized key result.
    ///
    /// Lock keys (`CapsLock`, `NumLock`) toggle only on `Pressed` (never on
    /// `Repeat` or `Released`).
    pub fn process_key(&mut self, event: ZawraKeyEvent) -> ZawraNormalizedKey {
        match event.key_code {
            42 | 54 => update_held_modifier(&mut self.modifiers, ZawraModifierFlags::SHIFT, event.state),
            29 | 97 => update_held_modifier(&mut self.modifiers, ZawraModifierFlags::CONTROL, event.state),
            56 | 100 => update_held_modifier(&mut self.modifiers, ZawraModifierFlags::ALT, event.state),
            125 | 126 => update_held_modifier(&mut self.modifiers, ZawraModifierFlags::META, event.state),
            58 => {
                if event.state == ZawraKeyState::Pressed {
                    self.modifiers.toggle(ZawraModifierFlags::CAPS_LOCK);
                }
            }
            69 => {
                if event.state == ZawraKeyState::Pressed {
                    self.modifiers.toggle(ZawraModifierFlags::NUM_LOCK);
                }
            }
            _ => {}
        }

        let effective_mods = ZawraModifierFlags::from_bits_truncate(
            self.modifiers.bits | event.modifiers.bits,
        );
        normalize_evdev_key(event.key_code, effective_mods)
    }

    /// Processes a pointer event, updating button state and translated viewport
    /// coordinates, and returns the normalized event.
    pub fn process_pointer(&mut self, event: ZawraPointerEvent, clamp: bool) -> ZawraPointerEvent {
        let (vx, vy) = self.transform_pointer(event.x, event.y, clamp);
        self.pointer_x = vx;
        self.pointer_y = vy;

        match event.kind {
            ZawraPointerEventKind::Down => {
                let btn = if event.button == ZawraPointerButton::None {
                    ZawraPointerButton::Primary
                } else {
                    event.button
                };
                self.pressed_buttons |= btn.bit();
                ZawraPointerEvent {
                    x: vx,
                    y: vy,
                    button: btn,
                    modifiers: self.modifiers,
                    ..event
                }
            }
            ZawraPointerEventKind::Up => {
                let btn = if event.button == ZawraPointerButton::None {
                    ZawraPointerButton::Primary
                } else {
                    event.button
                };
                self.pressed_buttons &= !btn.bit();
                ZawraPointerEvent {
                    x: vx,
                    y: vy,
                    button: btn,
                    modifiers: self.modifiers,
                    ..event
                }
            }
            ZawraPointerEventKind::Enter => {
                self.pointer_in_viewport = true;
                ZawraPointerEvent {
                    x: vx,
                    y: vy,
                    modifiers: self.modifiers,
                    ..event
                }
            }
            ZawraPointerEventKind::Leave => {
                self.pointer_in_viewport = false;
                ZawraPointerEvent {
                    x: vx,
                    y: vy,
                    modifiers: self.modifiers,
                    ..event
                }
            }
            ZawraPointerEventKind::Move => ZawraPointerEvent {
                x: vx,
                y: vy,
                modifiers: self.modifiers,
                ..event
            },
        }
    }

    /// Translates a scroll event's origin into web viewport space and scales
    /// deltas by the active DPI scale factor.
    pub fn scale_scroll(&self, event: ZawraScrollEvent) -> ZawraScrollEvent {
        scale_scroll_event(
            event,
            self.viewport_offset_x,
            self.viewport_offset_y,
            self.dpi_scale,
        )
    }
}

#[inline]
fn update_held_modifier(
    mods: &mut ZawraModifierFlags,
    flag: ZawraModifierFlags,
    state: ZawraKeyState,
) {
    match state {
        ZawraKeyState::Pressed | ZawraKeyState::Repeat => mods.insert(flag),
        ZawraKeyState::Released => mods.remove(flag),
    }
}

/// Converts a Wayland `wl_fixed_t` (24.8 signed fixed-point) axis value into
/// a WPE scroll delta (negated per `ui/engine/input.zig`).
#[inline]
pub fn wl_fixed_to_scroll_delta(fixed_bits: u32) -> f64 {
    let signed = fixed_bits as i32;
    -(f64::from(signed)) / 256.0
}

/// Pure coordinate transform from UI window coordinates to web viewport
/// coordinates with optional clamping and DPI scaling.
#[allow(clippy::too_many_arguments)]
pub fn transform_pointer_coords(
    window_x: f64,
    window_y: f64,
    offset_x: f64,
    offset_y: f64,
    viewport_w: f64,
    viewport_h: f64,
    dpi_scale: f64,
    clamp: bool,
) -> (f64, f64) {
    let mut lx = (window_x - offset_x) * dpi_scale;
    let mut ly = (window_y - offset_y) * dpi_scale;

    if clamp {
        let max_x = if viewport_w > 0.0 {
            viewport_w * dpi_scale
        } else {
            0.0
        };
        let max_y = if viewport_h > 0.0 {
            viewport_h * dpi_scale
        } else {
            0.0
        };
        lx = lx.clamp(0.0, max_x);
        ly = ly.clamp(0.0, max_y);
    }

    (lx, ly)
}

/// Pure scroll event transform translating origin and scaling deltas by DPI.
pub fn scale_scroll_event(
    event: ZawraScrollEvent,
    offset_x: f64,
    offset_y: f64,
    dpi_scale: f64,
) -> ZawraScrollEvent {
    ZawraScrollEvent {
        x: (event.x - offset_x) * dpi_scale,
        y: (event.y - offset_y) * dpi_scale,
        delta_x: event.delta_x * dpi_scale,
        delta_y: event.delta_y * dpi_scale,
        ..event
    }
}

/// Translates a Linux evdev keycode (plus active `shift` modifier) to an
/// X11/XKB keysym, preserving every mapping in `ui/engine/keymap.zig`.
pub const fn evdev_to_keysym(key: u32, shift: bool) -> u32 {
    evdev_to_keysym_with_locks(key, shift, false)
}

/// Translates a Linux evdev keycode with both Shift and CapsLock state.
///
/// CapsLock affects only letters `A-Z`/`a-z` (XOR with Shift). Number row,
/// punctuation, and `Tab` follow Shift only.
pub const fn evdev_to_keysym_with_locks(key: u32, shift: bool, caps_lock: bool) -> u32 {
    // 1. Special & Navigation Keys
    match key {
        // Return / Enter
        28 => return 0xff0d, // KEY_ENTER -> XK_Return
        96 => return 0xff8d, // KEY_KPENTER -> XK_KP_Enter
        // Backspace
        14 => return 0xff08, // KEY_BACKSPACE -> XK_BackSpace
        // Tab
        15 => return if shift { 0xfe20 } else { 0xff09 }, // KEY_TAB -> XK_ISO_Left_Tab / XK_Tab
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
        42 => return 0xffe1,  // KEY_LEFTSHIFT -> XK_Shift_L
        54 => return 0xffe2,  // KEY_RIGHTSHIFT -> XK_Shift_R
        29 => return 0xffe3,  // KEY_LEFTCTRL -> XK_Control_L
        97 => return 0xffe4,  // KEY_RIGHTCTRL -> XK_Control_R
        56 => return 0xffe9,  // KEY_LEFTALT -> XK_Alt_L
        100 => return 0xffea, // KEY_RIGHTALT -> XK_Alt_R
        125 => return 0xffeb, // KEY_LEFTMETA -> XK_Super_L
        126 => return 0xffec, // KEY_RIGHTMETA -> XK_Super_R
        58 => return 0xffe5,  // KEY_CAPSLOCK -> XK_Caps_Lock
        69 => return 0xff7f,  // KEY_NUMLOCK -> XK_Num_Lock
        // Keypad numbers & operations
        82 => return 0xffb0,  // KEY_KP0 -> XK_KP_0
        79 => return 0xffb1,  // KEY_KP1 -> XK_KP_1
        80 => return 0xffb2,  // KEY_KP2 -> XK_KP_2
        81 => return 0xffb3,  // KEY_KP3 -> XK_KP_3
        75 => return 0xffb4,  // KEY_KP4 -> XK_KP_4
        76 => return 0xffb5,  // KEY_KP5 -> XK_KP_5
        77 => return 0xffb6,  // KEY_KP6 -> XK_KP_6
        71 => return 0xffb7,  // KEY_KP7 -> XK_KP_7
        72 => return 0xffb8,  // KEY_KP8 -> XK_KP_8
        73 => return 0xffb9,  // KEY_KP9 -> XK_KP_9
        83 => return 0xffae,  // KEY_KPDOT -> XK_KP_Decimal
        98 => return 0xffaf,  // KEY_KPSLASH -> XK_KP_Divide
        55 => return 0xffaa,  // KEY_KPASTERISK -> XK_KP_Multiply
        74 => return 0xffad,  // KEY_KPMINUS -> XK_KP_Subtract
        78 => return 0xffab,  // KEY_KPPLUS -> XK_KP_Add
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
        _ => {}
    }

    // 2. Letters A-Z / a-z (Shift XOR CapsLock)
    let letter: u32 = match key {
        16 => b'q' as u32,
        17 => b'w' as u32,
        18 => b'e' as u32,
        19 => b'r' as u32,
        20 => b't' as u32,
        21 => b'y' as u32,
        22 => b'u' as u32,
        23 => b'i' as u32,
        24 => b'o' as u32,
        25 => b'p' as u32,
        30 => b'a' as u32,
        31 => b's' as u32,
        32 => b'd' as u32,
        33 => b'f' as u32,
        34 => b'g' as u32,
        35 => b'h' as u32,
        36 => b'j' as u32,
        37 => b'k' as u32,
        38 => b'l' as u32,
        44 => b'z' as u32,
        45 => b'x' as u32,
        46 => b'c' as u32,
        47 => b'v' as u32,
        48 => b'b' as u32,
        49 => b'n' as u32,
        50 => b'm' as u32,
        _ => 0,
    };
    if letter != 0 {
        return if shift ^ caps_lock {
            letter - 32
        } else {
            letter
        };
    }

    // 3. Number row (1..0) and punctuation (Shift only, unaffected by CapsLock)
    let sym: u32 = if !shift {
        match key {
            2 => b'1' as u32,
            3 => b'2' as u32,
            4 => b'3' as u32,
            5 => b'4' as u32,
            6 => b'5' as u32,
            7 => b'6' as u32,
            8 => b'7' as u32,
            9 => b'8' as u32,
            10 => b'9' as u32,
            11 => b'0' as u32,
            12 => b'-' as u32,
            13 => b'=' as u32,
            26 => b'[' as u32,
            27 => b']' as u32,
            43 => b'\\' as u32,
            39 => b';' as u32,
            40 => b'\'' as u32,
            41 => b'`' as u32,
            51 => b',' as u32,
            52 => b'.' as u32,
            53 => b'/' as u32,
            86 => b'<' as u32, // KEY_102ND (ISO)
            _ => 0,
        }
    } else {
        match key {
            2 => b'!' as u32,
            3 => b'@' as u32,
            4 => b'#' as u32,
            5 => b'$' as u32,
            6 => b'%' as u32,
            7 => b'^' as u32,
            8 => b'&' as u32,
            9 => b'*' as u32,
            10 => b'(' as u32,
            11 => b')' as u32,
            12 => b'_' as u32,
            13 => b'+' as u32,
            26 => b'{' as u32,
            27 => b'}' as u32,
            43 => b'|' as u32,
            39 => b':' as u32,
            40 => b'"' as u32,
            41 => b'~' as u32,
            51 => b'<' as u32,
            52 => b'>' as u32,
            53 => b'?' as u32,
            86 => b'>' as u32, // KEY_102ND (ISO shifted)
            _ => 0,
        }
    };
    if sym != 0 {
        return sym;
    }

    // 4. Fallback: if already an ASCII or keysym value
    if key >= 32 && key <= 126 {
        return key;
    }
    if key >= 0xff00 {
        return key;
    }

    0
}

fn write_key_name(out: &mut ZawraNormalizedKey, name: &str) {
    let bytes = name.as_bytes();
    let max_len = ZAWRA_KEY_NAME_CAPACITY - 1;
    let copy_len = bytes.len().min(max_len);
    out.key_name = [0u8; ZAWRA_KEY_NAME_CAPACITY];
    out.key_name[..copy_len].copy_from_slice(&bytes[..copy_len]);
    out.key_name[copy_len] = 0;
    out.key_name_len = copy_len as u8;
}

fn write_unicode_key_name(out: &mut ZawraNormalizedKey, ch: char) {
    let mut buf = [0u8; 4];
    let s = ch.encode_utf8(&mut buf);
    write_key_name(out, s);
}

fn keysym_to_dom_name(keysym: u32) -> Option<&'static str> {
    let name = match keysym {
        0xff0d | 0xff8d | 0xff0a => "Enter",
        0xff08 => "Backspace",
        0xff09 | 0xfe20 => "Tab",
        0xff1b => "Escape",
        0xffff => "Delete",
        0xff63 => "Insert",
        0xff51 => "ArrowLeft",
        0xff52 => "ArrowUp",
        0xff53 => "ArrowRight",
        0xff54 => "ArrowDown",
        0xff50 => "Home",
        0xff57 => "End",
        0xff55 => "PageUp",
        0xff56 => "PageDown",
        0xffe1 | 0xffe2 => "Shift",
        0xffe3 | 0xffe4 => "Control",
        0xffe9 | 0xffea => "Alt",
        0xffeb | 0xffec => "Meta",
        0xffe5 => "CapsLock",
        0xff7f => "NumLock",
        0xffbe => "F1",
        0xffbf => "F2",
        0xffc0 => "F3",
        0xffc1 => "F4",
        0xffc2 => "F5",
        0xffc3 => "F6",
        0xffc4 => "F7",
        0xffc5 => "F8",
        0xffc6 => "F9",
        0xffc7 => "F10",
        0xffc8 => "F11",
        0xffc9 => "F12",
        _ => return None,
    };
    Some(name)
}

fn keypad_keysym_to_char(keysym: u32, num_lock: bool) -> Option<char> {
    match keysym {
        0xffaf => Some('/'),
        0xffaa => Some('*'),
        0xffad => Some('-'),
        0xffab => Some('+'),
        0xffbd => Some('='),
        0xffb0 if num_lock => Some('0'),
        0xffb1 if num_lock => Some('1'),
        0xffb2 if num_lock => Some('2'),
        0xffb3 if num_lock => Some('3'),
        0xffb4 if num_lock => Some('4'),
        0xffb5 if num_lock => Some('5'),
        0xffb6 if num_lock => Some('6'),
        0xffb7 if num_lock => Some('7'),
        0xffb8 if num_lock => Some('8'),
        0xffb9 if num_lock => Some('9'),
        0xffae if num_lock => Some('.'),
        _ => None,
    }
}

fn keypad_nav_dom_name(keysym: u32) -> Option<&'static str> {
    match keysym {
        0xffb0 => Some("Insert"),
        0xffb1 => Some("End"),
        0xffb2 => Some("ArrowDown"),
        0xffb3 => Some("PageDown"),
        0xffb4 => Some("ArrowLeft"),
        0xffb5 => Some("Clear"),
        0xffb6 => Some("ArrowRight"),
        0xffb7 => Some("Home"),
        0xffb8 => Some("ArrowUp"),
        0xffb9 => Some("PageUp"),
        0xffae => Some("Delete"),
        _ => None,
    }
}

/// Normalizes a Linux evdev keycode with active modifiers into a
/// platform-neutral [`ZawraNormalizedKey`].
pub fn normalize_evdev_key(key: u32, modifiers: ZawraModifierFlags) -> ZawraNormalizedKey {
    let keysym = evdev_to_keysym_with_locks(key, modifiers.shift(), modifiers.caps_lock());
    let mut out = ZawraNormalizedKey {
        keysym,
        hardware_keycode: key.saturating_add(8),
        unicode_scalar: 0,
        key_name: [0u8; ZAWRA_KEY_NAME_CAPACITY],
        key_name_len: 0,
        is_printable: false,
    };

    if (0x0020..=0x007e).contains(&keysym) {
        if let Some(ch) = char::from_u32(keysym) {
            out.unicode_scalar = keysym;
            out.is_printable = true;
            write_unicode_key_name(&mut out, ch);
            return out;
        }
    }

    if let Some(ch) = keypad_keysym_to_char(keysym, modifiers.num_lock()) {
        out.unicode_scalar = ch as u32;
        out.is_printable = true;
        write_unicode_key_name(&mut out, ch);
        return out;
    }

    if let Some(nav_name) = keypad_nav_dom_name(keysym) {
        write_key_name(&mut out, nav_name);
        return out;
    }

    if let Some(dom_name) = keysym_to_dom_name(keysym) {
        write_key_name(&mut out, dom_name);
        return out;
    }

    write_key_name(&mut out, "Unidentified");
    out
}

// ---------------------------------------------------------------------------
// Thin C-ABI Exports (ready for cbindgen & Zig @cImport)
// ---------------------------------------------------------------------------

/// Normalizes a Linux evdev keycode into `out`.
///
/// # Safety
/// `out` must be a valid, non-null, properly aligned pointer to writable
/// memory for `ZawraNormalizedKey`.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn Z_Input_NormalizeEvdevKey(
    evdev_code: u32,
    modifiers: ZawraModifierFlags,
    out: *mut ZawraNormalizedKey,
) -> i32 {
    if out.is_null() {
        eprintln!(
            "[ZAWRA-INPUT] Z_Input_NormalizeEvdevKey: null out pointer (evdev_code={}, mods=0x{:x})",
            evdev_code, modifiers.bits
        );
        return NS_ERROR_FAILURE;
    }

    let normalized = normalize_evdev_key(evdev_code, modifiers);
    // SAFETY: `out` was verified non-null above, and the caller guarantees
    // it points to valid, aligned writable memory for `ZawraNormalizedKey`.
    unsafe {
        out.write(normalized);
    }
    NS_OK
}

/// Translates window-space pointer coordinates `(window_x, window_y)` into
/// DPI-scaled web viewport coordinates `(out_x, out_y)`.
///
/// # Safety
/// `out_x` and `out_y` must be valid, non-null, properly aligned pointers to
/// writable `f64` storage.
#[unsafe(no_mangle)]
#[allow(clippy::too_many_arguments)]
pub unsafe extern "C" fn Z_Input_TransformPointer(
    window_x: f64,
    window_y: f64,
    offset_x: f64,
    offset_y: f64,
    viewport_w: f64,
    viewport_h: f64,
    dpi_scale: f64,
    clamp: bool,
    out_x: *mut f64,
    out_y: *mut f64,
) -> i32 {
    if out_x.is_null() || out_y.is_null() {
        eprintln!(
            "[ZAWRA-INPUT] Z_Input_TransformPointer: null output pointer (out_x_null={}, out_y_null={})",
            out_x.is_null(),
            out_y.is_null()
        );
        return NS_ERROR_FAILURE;
    }
    if !dpi_scale.is_finite() || dpi_scale <= 0.0 {
        eprintln!(
            "[ZAWRA-INPUT] Z_Input_TransformPointer: invalid dpi_scale={dpi_scale}"
        );
        return NS_ERROR_FAILURE;
    }
    if !window_x.is_finite()
        || !window_y.is_finite()
        || !offset_x.is_finite()
        || !offset_y.is_finite()
        || !viewport_w.is_finite()
        || !viewport_h.is_finite()
    {
        eprintln!(
            "[ZAWRA-INPUT] Z_Input_TransformPointer: non-finite coordinate/viewport input \
             (win=({window_x},{window_y}), off=({offset_x},{offset_y}), vp=({viewport_w},{viewport_h}))"
        );
        return NS_ERROR_FAILURE;
    }

    let (vx, vy) = transform_pointer_coords(
        window_x,
        window_y,
        offset_x,
        offset_y,
        viewport_w,
        viewport_h,
        dpi_scale,
        clamp,
    );
    // SAFETY: `out_x` and `out_y` were verified non-null above, and the caller
    // guarantees valid, aligned writable `f64` storage.
    unsafe {
        out_x.write(vx);
        out_y.write(vy);
    }
    NS_OK
}

/// Translates and DPI-scales a [`ZawraScrollEvent`] into `out`.
///
/// # Safety
/// `scroll` must be a valid, non-null, properly aligned pointer to readable
/// `ZawraScrollEvent` memory, and `out` must be a valid, non-null, properly
/// aligned pointer to writable `ZawraScrollEvent` memory.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn Z_Input_ScaleScroll(
    scroll: *const ZawraScrollEvent,
    offset_x: f64,
    offset_y: f64,
    dpi_scale: f64,
    out: *mut ZawraScrollEvent,
) -> i32 {
    if scroll.is_null() || out.is_null() {
        eprintln!(
            "[ZAWRA-INPUT] Z_Input_ScaleScroll: null pointer (scroll_null={}, out_null={})",
            scroll.is_null(),
            out.is_null()
        );
        return NS_ERROR_FAILURE;
    }
    if !dpi_scale.is_finite() || dpi_scale <= 0.0 {
        eprintln!("[ZAWRA-INPUT] Z_Input_ScaleScroll: invalid dpi_scale={dpi_scale}");
        return NS_ERROR_FAILURE;
    }
    if !offset_x.is_finite() || !offset_y.is_finite() {
        eprintln!(
            "[ZAWRA-INPUT] Z_Input_ScaleScroll: non-finite offset=({offset_x},{offset_y})"
        );
        return NS_ERROR_FAILURE;
    }

    // SAFETY: `scroll` was verified non-null above and is guaranteed by the
    // caller to be readable and aligned.
    let ev = unsafe { scroll.read() };
    if !ev.x.is_finite() || !ev.y.is_finite() || !ev.delta_x.is_finite() || !ev.delta_y.is_finite() {
        eprintln!(
            "[ZAWRA-INPUT] Z_Input_ScaleScroll: non-finite scroll event values \
             (pos=({},{}), delta=({},{}))",
            ev.x, ev.y, ev.delta_x, ev.delta_y
        );
        return NS_ERROR_FAILURE;
    }

    let scaled = scale_scroll_event(ev, offset_x, offset_y, dpi_scale);
    // SAFETY: `out` was verified non-null above and is guaranteed by the
    // caller to be writable and aligned.
    unsafe {
        out.write(scaled);
    }
    NS_OK
}

// ---------------------------------------------------------------------------
// Unit Tests
// ---------------------------------------------------------------------------

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn evdev_to_keysym_matches_keymap_zig() {
        // Letters
        assert_eq!(evdev_to_keysym(30, false), b'a' as u32);
        assert_eq!(evdev_to_keysym(30, true), b'A' as u32);
        assert_eq!(evdev_to_keysym(44, false), b'z' as u32);
        assert_eq!(evdev_to_keysym(44, true), b'Z' as u32);
        assert_eq!(evdev_to_keysym(16, false), b'q' as u32);
        assert_eq!(evdev_to_keysym(50, true), b'M' as u32);

        // Digits & shifted symbols
        assert_eq!(evdev_to_keysym(2, false), b'1' as u32);
        assert_eq!(evdev_to_keysym(2, true), b'!' as u32);
        assert_eq!(evdev_to_keysym(11, false), b'0' as u32);
        assert_eq!(evdev_to_keysym(11, true), b')' as u32);

        // Punctuation & ISO KEY_102ND
        assert_eq!(evdev_to_keysym(12, false), b'-' as u32);
        assert_eq!(evdev_to_keysym(12, true), b'_' as u32);
        assert_eq!(evdev_to_keysym(26, false), b'[' as u32);
        assert_eq!(evdev_to_keysym(26, true), b'{' as u32);
        assert_eq!(evdev_to_keysym(86, false), b'<' as u32);
        assert_eq!(evdev_to_keysym(86, true), b'>' as u32);
        assert_eq!(evdev_to_keysym(57, false), b' ' as u32);

        // Return, Backspace, Tab, Linefeed, Escape, Delete, Insert
        assert_eq!(evdev_to_keysym(28, false), 0xff0d);
        assert_eq!(evdev_to_keysym(96, false), 0xff8d);
        assert_eq!(evdev_to_keysym(101, false), 0xff0a);
        assert_eq!(evdev_to_keysym(14, false), 0xff08);
        assert_eq!(evdev_to_keysym(15, false), 0xff09);
        assert_eq!(evdev_to_keysym(15, true), 0xfe20);
        assert_eq!(evdev_to_keysym(111, false), 0xffff);
        assert_eq!(evdev_to_keysym(110, false), 0xff63);
        assert_eq!(evdev_to_keysym(1, false), 0xff1b);

        // Navigation
        assert_eq!(evdev_to_keysym(105, false), 0xff51);
        assert_eq!(evdev_to_keysym(103, false), 0xff52);
        assert_eq!(evdev_to_keysym(106, false), 0xff53);
        assert_eq!(evdev_to_keysym(108, false), 0xff54);
        assert_eq!(evdev_to_keysym(102, false), 0xff50);
        assert_eq!(evdev_to_keysym(107, false), 0xff57);
        assert_eq!(evdev_to_keysym(104, false), 0xff55);
        assert_eq!(evdev_to_keysym(109, false), 0xff56);

        // Keypad
        assert_eq!(evdev_to_keysym(82, false), 0xffb0);
        assert_eq!(evdev_to_keysym(73, false), 0xffb9);
        assert_eq!(evdev_to_keysym(83, false), 0xffae);
        assert_eq!(evdev_to_keysym(98, false), 0xffaf);
        assert_eq!(evdev_to_keysym(55, false), 0xffaa);
        assert_eq!(evdev_to_keysym(74, false), 0xffad);
        assert_eq!(evdev_to_keysym(78, false), 0xffab);
        assert_eq!(evdev_to_keysym(117, false), 0xffbd);

        // Modifiers & Function Keys
        assert_eq!(evdev_to_keysym(42, false), 0xffe1);
        assert_eq!(evdev_to_keysym(54, false), 0xffe2);
        assert_eq!(evdev_to_keysym(29, false), 0xffe3);
        assert_eq!(evdev_to_keysym(97, false), 0xffe4);
        assert_eq!(evdev_to_keysym(56, false), 0xffe9);
        assert_eq!(evdev_to_keysym(100, false), 0xffea);
        assert_eq!(evdev_to_keysym(125, false), 0xffeb);
        assert_eq!(evdev_to_keysym(126, false), 0xffec);
        assert_eq!(evdev_to_keysym(58, false), 0xffe5);
        assert_eq!(evdev_to_keysym(69, false), 0xff7f);
        assert_eq!(evdev_to_keysym(59, false), 0xffbe);
        assert_eq!(evdev_to_keysym(87, false), 0xffc8);
        assert_eq!(evdev_to_keysym(88, false), 0xffc9);

        // Fallback passthrough & unknown
        assert_eq!(evdev_to_keysym(0xfffe, false), 0xfffe);
        assert_eq!(evdev_to_keysym(0, false), 0);
        assert_eq!(evdev_to_keysym(250, false), 0);
    }

    #[test]
    fn shift_and_capslock_xor_on_letters_only() {
        let mut mods = ZawraModifierFlags::NONE;
        let a_plain = normalize_evdev_key(30, mods);
        assert_eq!(a_plain.keysym, b'a' as u32);
        assert_eq!(a_plain.hardware_keycode, 38);
        assert_eq!(a_plain.key_name_str(), "a");
        assert!(a_plain.is_printable);
        assert_eq!(a_plain.unicode_char(), Some('a'));

        mods.insert(ZawraModifierFlags::CAPS_LOCK);
        let a_caps = normalize_evdev_key(30, mods);
        assert_eq!(a_caps.keysym, b'A' as u32);
        assert_eq!(a_caps.key_name_str(), "A");

        // Digits are unaffected by CapsLock alone
        let one_caps = normalize_evdev_key(2, mods);
        assert_eq!(one_caps.keysym, b'1' as u32);
        assert_eq!(one_caps.key_name_str(), "1");

        // Shift + CapsLock cancels out for letters, still shifts digits
        mods.insert(ZawraModifierFlags::SHIFT);
        let a_both = normalize_evdev_key(30, mods);
        assert_eq!(a_both.keysym, b'a' as u32);
        assert_eq!(a_both.key_name_str(), "a");

        let one_both = normalize_evdev_key(2, mods);
        assert_eq!(one_both.keysym, b'!' as u32);
        assert_eq!(one_both.key_name_str(), "!");
    }

    #[test]
    fn numlock_controls_keypad_printability() {
        let k0_off = normalize_evdev_key(82, ZawraModifierFlags::NONE);
        assert_eq!(k0_off.keysym, 0xffb0);
        assert!(!k0_off.is_printable);
        assert_eq!(k0_off.unicode_scalar, 0);
        assert_eq!(k0_off.key_name_str(), "Insert");

        let k0_on = normalize_evdev_key(82, ZawraModifierFlags::NUM_LOCK);
        assert_eq!(k0_on.keysym, 0xffb0);
        assert!(k0_on.is_printable);
        assert_eq!(k0_on.unicode_char(), Some('0'));
        assert_eq!(k0_on.key_name_str(), "0");

        let kp_plus = normalize_evdev_key(78, ZawraModifierFlags::NONE);
        assert!(kp_plus.is_printable);
        assert_eq!(kp_plus.key_name_str(), "+");
    }

    #[test]
    fn modifier_state_tracking_and_lock_toggle() {
        let mut state = InputState::new();

        // Press & release Shift
        state.process_key(ZawraKeyEvent {
            key_code: 42,
            state: ZawraKeyState::Pressed,
            ..Default::default()
        });
        assert!(state.modifiers().shift());
        let shifted = state.process_key(ZawraKeyEvent {
            key_code: 30,
            state: ZawraKeyState::Pressed,
            ..Default::default()
        });
        assert_eq!(shifted.key_name_str(), "A");

        state.process_key(ZawraKeyEvent {
            key_code: 42,
            state: ZawraKeyState::Released,
            ..Default::default()
        });
        assert!(!state.modifiers().shift());

        // CapsLock toggles on Pressed, not Repeat or Released
        state.process_key(ZawraKeyEvent {
            key_code: 58,
            state: ZawraKeyState::Pressed,
            ..Default::default()
        });
        assert!(state.modifiers().caps_lock());
        state.process_key(ZawraKeyEvent {
            key_code: 58,
            state: ZawraKeyState::Repeat,
            ..Default::default()
        });
        assert!(state.modifiers().caps_lock());
        state.process_key(ZawraKeyEvent {
            key_code: 58,
            state: ZawraKeyState::Released,
            ..Default::default()
        });
        assert!(state.modifiers().caps_lock());
        state.process_key(ZawraKeyEvent {
            key_code: 58,
            state: ZawraKeyState::Pressed,
            ..Default::default()
        });
        assert!(!state.modifiers().caps_lock());

        // Verify legacy shell <-> WPE modifier conversions
        let from_ui = ZawraModifierFlags::from_ui_modifiers((1 << 0) | (1 << 2));
        assert!(from_ui.shift() && from_ui.control() && !from_ui.alt());
        assert_eq!(from_ui.to_wpe_modifiers(), (1 << 0) | (1 << 1));
    }

    #[test]
    fn viewport_coordinate_translation_clamping_and_dpi() {
        let mut state = InputState::new();
        assert_eq!(state.set_viewport_offset(12.0, 48.0), Ok(()));
        assert_eq!(state.set_viewport_size(1280.0, 720.0), Ok(()));
        assert_eq!(state.set_dpi_scale(2.0), Ok(()));

        // Inside viewport
        assert_eq!(state.transform_pointer(112.0, 148.0, true), (200.0, 200.0));
        // Outside top-left chrome -> unclamped negative vs clamped to (0, 0)
        assert_eq!(state.transform_pointer(2.0, 18.0, false), (-20.0, -60.0));
        assert_eq!(state.transform_pointer(2.0, 18.0, true), (0.0, 0.0));
        // Outside bottom-right -> clamped to scaled viewport max
        assert_eq!(state.transform_pointer(5000.0, 5000.0, true), (2560.0, 1440.0));

        // Invalid config rejected
        assert_eq!(state.set_dpi_scale(0.0), Err(InputError::InvalidDpiScale));
        assert_eq!(state.set_dpi_scale(-1.0), Err(InputError::InvalidDpiScale));
        assert_eq!(state.set_dpi_scale(f64::NAN), Err(InputError::InvalidDpiScale));
        assert_eq!(
            state.set_viewport_offset(f64::INFINITY, 0.0),
            Err(InputError::InvalidCoordinate)
        );
        assert_eq!(
            state.set_viewport_size(-10.0, 100.0),
            Err(InputError::InvalidViewportSize)
        );
    }

    #[test]
    fn pointer_buttons_enter_leave_and_scroll_scaling() {
        let mut state = InputState::new();
        state.set_viewport_offset(10.0, 40.0).unwrap();
        state.set_viewport_size(800.0, 600.0).unwrap();
        state.set_dpi_scale(1.5).unwrap();

        state.process_pointer(
            ZawraPointerEvent {
                kind: ZawraPointerEventKind::Enter,
                x: 20.0,
                y: 50.0,
                ..Default::default()
            },
            true,
        );
        assert!(state.pointer_in_viewport());
        assert_eq!(state.pointer_position(), (15.0, 15.0));

        let down = state.process_pointer(
            ZawraPointerEvent {
                kind: ZawraPointerEventKind::Down,
                button: ZawraPointerButton::None, // defaults to Primary
                x: 30.0,
                y: 60.0,
                ..Default::default()
            },
            true,
        );
        assert_eq!(down.button, ZawraPointerButton::Primary);
        assert!(state.is_button_pressed(ZawraPointerButton::Primary));

        state.process_pointer(
            ZawraPointerEvent {
                kind: ZawraPointerEventKind::Up,
                button: ZawraPointerButton::Primary,
                x: 30.0,
                y: 60.0,
                ..Default::default()
            },
            true,
        );
        assert!(!state.is_button_pressed(ZawraPointerButton::Primary));

        // Wayland wl_fixed_t negation check (2560 == +10.0 -> -10.0)
        assert_eq!(wl_fixed_to_scroll_delta(2560), -10.0);
        assert_eq!(wl_fixed_to_scroll_delta((-512i32) as u32), 2.0);

        let scaled = state.scale_scroll(ZawraScrollEvent {
            x: 110.0,
            y: 140.0,
            delta_x: -4.0,
            delta_y: 10.0,
            source: WPE_INPUT_SOURCE_TOUCHPAD,
            precise_deltas: true,
            is_stop: false,
            timestamp_ms: 42,
        });
        assert_eq!(scaled.x, 150.0);
        assert_eq!(scaled.y, 150.0);
        assert_eq!(scaled.delta_x, -6.0);
        assert_eq!(scaled.delta_y, 15.0);
        assert_eq!(scaled.source, WPE_INPUT_SOURCE_TOUCHPAD);
    }

    #[test]
    fn ffi_exports_reject_null_and_invalid_inputs() {
        // SAFETY: Passing null pointers is explicitly tested and safely rejected.
        unsafe {
            assert_eq!(
                Z_Input_NormalizeEvdevKey(30, ZawraModifierFlags::NONE, std::ptr::null_mut()),
                NS_ERROR_FAILURE
            );

            let mut out_key = ZawraNormalizedKey::default();
            assert_eq!(
                Z_Input_NormalizeEvdevKey(30, ZawraModifierFlags::SHIFT, &mut out_key),
                NS_OK
            );
            assert_eq!(out_key.keysym, b'A' as u32);
            assert_eq!(out_key.key_name_str(), "A");

            let mut out_x = 0.0;
            let mut out_y = 0.0;
            assert_eq!(
                Z_Input_TransformPointer(
                    10.0,
                    20.0,
                    0.0,
                    0.0,
                    100.0,
                    100.0,
                    1.0,
                    true,
                    std::ptr::null_mut(),
                    &mut out_y
                ),
                NS_ERROR_FAILURE
            );
            assert_eq!(
                Z_Input_TransformPointer(
                    10.0,
                    20.0,
                    0.0,
                    0.0,
                    100.0,
                    100.0,
                    0.0,
                    true,
                    &mut out_x,
                    &mut out_y
                ),
                NS_ERROR_FAILURE
            );
            assert_eq!(
                Z_Input_TransformPointer(
                    20.0,
                    60.0,
                    10.0,
                    40.0,
                    800.0,
                    600.0,
                    2.0,
                    true,
                    &mut out_x,
                    &mut out_y
                ),
                NS_OK
            );
            assert_eq!((out_x, out_y), (20.0, 40.0));

            let scroll = ZawraScrollEvent {
                x: 20.0,
                y: 50.0,
                delta_x: 1.0,
                delta_y: -2.0,
                source: 0,
                precise_deltas: true,
                is_stop: false,
                timestamp_ms: 100,
            };
            let mut out_scroll = ZawraScrollEvent::default();
            assert_eq!(
                Z_Input_ScaleScroll(std::ptr::null(), 0.0, 0.0, 1.0, &mut out_scroll),
                NS_ERROR_FAILURE
            );
            assert_eq!(
                Z_Input_ScaleScroll(&scroll, 0.0, 0.0, 1.0, std::ptr::null_mut()),
                NS_ERROR_FAILURE
            );
            assert_eq!(
                Z_Input_ScaleScroll(&scroll, 0.0, 0.0, -1.0, &mut out_scroll),
                NS_ERROR_FAILURE
            );
            assert_eq!(
                Z_Input_ScaleScroll(&scroll, 10.0, 30.0, 2.0, &mut out_scroll),
                NS_OK
            );
            assert_eq!((out_scroll.x, out_scroll.y), (20.0, 40.0));
            assert_eq!((out_scroll.delta_x, out_scroll.delta_y), (2.0, -4.0));
        }
    }
}
