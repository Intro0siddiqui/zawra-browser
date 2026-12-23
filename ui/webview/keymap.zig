//! Zawra Browser — Evdev Keycode to XKB/WPE Keysym Translation
//!
//! Maps Linux evdev keycodes (plus shift modifier) to X11/XKB keysyms expected
//! by WPEPlatform keyboard events.

const std = @import("std");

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
            return letter; // 'a'..'z'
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
    try std.testing.expectEqual(@as(u32, 0xfe20), evdevToKeysym(15, true)); // XK_ISO_Left_Tab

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
    try std.testing.expectEqual(@as(u32, 0xff1b), evdevToKeysym(1, false)); // XK_Escape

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
