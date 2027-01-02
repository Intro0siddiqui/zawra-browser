//! Pure-Zig Dev Console state & fixed-capacity ring buffers for Zawra's ZUI Console panel.
//! Stage 2: Live JS REPL (command history + Runtime.evaluate JSON-RPC) + Network Tab.
//! Zero heap allocations, zero external dependencies, ready to be fed by
//! WebChromeClient::addMessageToConsole IPC, Inspector protocol, or shell diagnostics.

const std = @import("std");

pub const MAX_ENTRIES: usize = 256;
pub const MAX_SOURCE_LEN: usize = 96;
pub const MAX_MESSAGE_LEN: usize = 256;
pub const MAX_INPUT_LEN: usize = 256;

pub const MAX_HISTORY: usize = 32;
pub const MAX_REPL_LEN: usize = 256;

pub const MAX_NETWORK_ENTRIES: usize = 128;
pub const MAX_REQ_ID_LEN: usize = 48;
pub const MAX_METHOD_LEN: usize = 12;
pub const MAX_URL_LEN: usize = 256;
pub const MAX_MIME_LEN: usize = 64;
pub const MAX_ERROR_LEN: usize = 128;
pub const MAX_NET_FILTER_LEN: usize = 128;

/// Payload IDs for `zui.types.ActionKind.custom` so dev console actions do not
/// disturb existing `ActionKind` enum ordinals.
pub const ACTION_TOGGLE: u32 = 100;
pub const ACTION_CLOSE: u32 = 101;
pub const ACTION_CLEAR: u32 = 102;
pub const ACTION_FILTER_ALL: u32 = 103;
pub const ACTION_FILTER_ERR: u32 = 104;
pub const ACTION_FILTER_WARN: u32 = 105;
pub const ACTION_FILTER_LOG: u32 = 106;
pub const ACTION_TAB_CONSOLE: u32 = 107;
pub const ACTION_TAB_NETWORK: u32 = 108;
pub const ACTION_CLEAR_NETWORK: u32 = 109;
pub const ACTION_REPL_SUBMIT: u32 = 110;

// Compile-time check: ensure no duplicate Dev Console ZUI action IDs
comptime {
    const ids = [_]u32{
        ACTION_TOGGLE,
        ACTION_CLOSE,
        ACTION_CLEAR,
        ACTION_FILTER_ALL,
        ACTION_FILTER_ERR,
        ACTION_FILTER_WARN,
        ACTION_FILTER_LOG,
        ACTION_TAB_CONSOLE,
        ACTION_TAB_NETWORK,
        ACTION_CLEAR_NETWORK,
        ACTION_REPL_SUBMIT,
    };
    for (ids, 0..) |a, i| {
        for (ids[i + 1 ..]) |b| {
            if (a == b) @compileError("Duplicate Dev Console ACTION_* ID detected");
        }
    }
}


pub const Tab = enum(u8) {
    console = 0,
    network = 1,
};

pub const LogLevel = enum(u8) {
    log = 0,
    info = 1,
    warn = 2,
    err = 3,
    debug = 4,

    pub fn tag(self: LogLevel) []const u8 {
        return switch (self) {
            .log => "LOG",
            .info => "INFO",
            .warn => "WARN",
            .err => "ERR",
            .debug => "DBG",
        };
    }
};

pub const FilterMode = enum(u8) {
    all = 0,
    errors = 1,
    warnings = 2,
    logs = 3,

    pub fn matches(self: FilterMode, level: LogLevel) bool {
        return switch (self) {
            .all => true,
            .errors => level == .err,
            .warnings => level == .warn,
            .logs => level == .log or level == .info or level == .debug,
        };
    }
};

pub const ConsoleEntry = struct {
    level: LogLevel = .log,
    line: u32 = 0,
    source_len: u8 = 0,
    source_buf: [MAX_SOURCE_LEN]u8 = @splat(0),
    msg_len: u16 = 0,
    msg_buf: [MAX_MESSAGE_LEN]u8 = @splat(0),

    pub fn source(self: *const ConsoleEntry) []const u8 {
        return self.source_buf[0..self.source_len];
    }

    pub fn message(self: *const ConsoleEntry) []const u8 {
        return self.msg_buf[0..self.msg_len];
    }
};

pub const ConsoleEntryView = struct {
    level_tag: []const u8,
    source: []const u8,
    message: []const u8,
    is_error: bool,
    is_warn: bool,
};

pub const NetworkState = enum(u8) {
    pending = 0,
    loading = 1,
    finished = 2,
    failed = 3,

    pub fn tag(self: NetworkState) []const u8 {
        return switch (self) {
            .pending => "PEND",
            .loading => "LOAD",
            .finished => "DONE",
            .failed => "FAIL",
        };
    }
};

pub const NetworkEntry = struct {
    request_id_len: u8 = 0,
    request_id_buf: [MAX_REQ_ID_LEN]u8 = @splat(0),
    method_len: u8 = 0,
    method_buf: [MAX_METHOD_LEN]u8 = @splat(0),
    url_len: u16 = 0,
    url_buf: [MAX_URL_LEN]u8 = @splat(0),
    mime_len: u8 = 0,
    mime_buf: [MAX_MIME_LEN]u8 = @splat(0),
    error_len: u8 = 0,
    error_buf: [MAX_ERROR_LEN]u8 = @splat(0),
    status_len: u8 = 0,
    status_buf: [8]u8 = @splat(0),
    status: u16 = 0,
    encoded_bytes: u64 = 0,
    state: NetworkState = .pending,

    pub fn requestId(self: *const NetworkEntry) []const u8 {
        return self.request_id_buf[0..self.request_id_len];
    }

    pub fn method(self: *const NetworkEntry) []const u8 {
        return self.method_buf[0..self.method_len];
    }

    pub fn url(self: *const NetworkEntry) []const u8 {
        return self.url_buf[0..self.url_len];
    }

    pub fn mimeType(self: *const NetworkEntry) []const u8 {
        return self.mime_buf[0..self.mime_len];
    }

    pub fn errorText(self: *const NetworkEntry) []const u8 {
        return self.error_buf[0..self.error_len];
    }

    pub fn statusText(self: *const NetworkEntry) []const u8 {
        return self.status_buf[0..self.status_len];
    }

    fn setStatusText(self: *NetworkEntry) void {
        if (self.status > 0) {
            const s = std.fmt.bufPrint(&self.status_buf, "{d}", .{self.status}) catch {
                self.status_len = 0;
                return;
            };
            self.status_len = @intCast(s.len);
        } else {
            const label = switch (self.state) {
                .failed => "ERR",
                .pending => "...",
                .loading => "...",
                .finished => "OK",
            };
            @memcpy(self.status_buf[0..label.len], label);
            self.status_len = @intCast(label.len);
        }
    }
};

pub const NetworkEntryView = struct {
    method: []const u8,
    status_text: []const u8,
    url: []const u8,
    mime_type: []const u8,
    state_tag: []const u8,
    encoded_bytes: u64,
    is_error: bool,
    is_pending: bool,
};

pub const DevConsoleState = struct {
    open: bool = false,
    active_tab: Tab = .console,
    filter: FilterMode = .all,
    entries: [MAX_ENTRIES]ConsoleEntry = @splat(.{}),
    /// Next write index into the console ring buffer.
    write_idx: usize = 0,
    /// Number of valid entries stored (<= MAX_ENTRIES).
    count: usize = 0,
    total_errors: u32 = 0,
    total_warnings: u32 = 0,
    total_logs: u32 = 0,
    input_buf: [MAX_INPUT_LEN]u8 = @splat(0),
    input_len: usize = 0,

    // Stage 2: Live JS REPL state
    repl_buf: [MAX_REPL_LEN]u8 = @splat(0),
    repl_len: usize = 0,
    history: [MAX_HISTORY][MAX_REPL_LEN]u8 = @splat(@splat(0)),
    history_lens: [MAX_HISTORY]u16 = @splat(0),
    history_write_idx: usize = 0,
    history_count: usize = 0,
    /// Offset from newest entry (0 = most recent, history_count - 1 = oldest).
    /// null when not navigating history.
    history_cursor: ?usize = null,
    next_eval_id: u32 = 1,
    pending_eval_id: ?u32 = null,

    // Stage 2: Network Tab ring buffer
    network_entries: [MAX_NETWORK_ENTRIES]NetworkEntry = @splat(.{}),
    network_write_idx: usize = 0,
    network_count: usize = 0,
    network_filter_buf: [MAX_NET_FILTER_LEN]u8 = @splat(0),
    network_filter_len: usize = 0,

    pub fn toggle(self: *DevConsoleState) void {
        self.open = !self.open;
    }

    pub fn setOpen(self: *DevConsoleState, open: bool) void {
        self.open = open;
    }

    pub fn setTab(self: *DevConsoleState, tab: Tab) void {
        self.active_tab = tab;
    }

    pub fn setFilter(self: *DevConsoleState, mode: FilterMode) void {
        self.filter = mode;
    }

    pub fn clear(self: *DevConsoleState) void {
        self.write_idx = 0;
        self.count = 0;
        self.total_errors = 0;
        self.total_warnings = 0;
        self.total_logs = 0;
    }

    pub fn clearNetwork(self: *DevConsoleState) void {
        self.network_write_idx = 0;
        self.network_count = 0;
    }

    pub fn getInputText(self: *const DevConsoleState) []const u8 {
        return self.input_buf[0..self.input_len];
    }

    pub fn setInputText(self: *DevConsoleState, text: []const u8) void {
        const n = @min(text.len, self.input_buf.len);
        if (n > 0) @memcpy(self.input_buf[0..n], text[0..n]);
        self.input_len = n;
    }

    pub fn getReplText(self: *const DevConsoleState) []const u8 {
        return self.repl_buf[0..self.repl_len];
    }

    pub fn setReplText(self: *DevConsoleState, text: []const u8) void {
        const n = @min(text.len, self.repl_buf.len);
        if (n > 0) @memcpy(self.repl_buf[0..n], text[0..n]);
        self.repl_len = n;
    }

    pub fn getNetworkFilter(self: *const DevConsoleState) []const u8 {
        return self.network_filter_buf[0..self.network_filter_len];
    }

    pub fn setNetworkFilter(self: *DevConsoleState, text: []const u8) void {
        const n = @min(text.len, self.network_filter_buf.len);
        if (n > 0) @memcpy(self.network_filter_buf[0..n], text[0..n]);
        self.network_filter_len = n;
    }

    pub fn pushHistory(self: *DevConsoleState, expr: []const u8) void {
        const trimmed = std.mem.trim(u8, expr, " \t\r\n");
        if (trimmed.len == 0) return;

        // Avoid duplicating consecutive identical entries.
        if (self.history_count > 0) {
            const last_idx = (self.history_write_idx + MAX_HISTORY - 1) % MAX_HISTORY;
            const last_slice = self.history[last_idx][0..self.history_lens[last_idx]];
            if (std.mem.eql(u8, last_slice, trimmed)) {
                self.history_cursor = null;
                return;
            }
        }

        const n = @min(trimmed.len, MAX_REPL_LEN);
        @memcpy(self.history[self.history_write_idx][0..n], trimmed[0..n]);
        self.history_lens[self.history_write_idx] = @intCast(n);
        self.history_write_idx = (self.history_write_idx + 1) % MAX_HISTORY;
        if (self.history_count < MAX_HISTORY) self.history_count += 1;
        self.history_cursor = null;
    }

    /// Steps backward (older) in REPL command history and copies into `repl_buf`.
    pub fn historyPrev(self: *DevConsoleState) []const u8 {
        if (self.history_count == 0) return self.getReplText();
        const next_cursor: usize = if (self.history_cursor) |cur|
            if (cur + 1 < self.history_count) cur + 1 else cur
        else
            0;
        self.history_cursor = next_cursor;
        const idx = (self.history_write_idx + MAX_HISTORY - 1 - next_cursor) % MAX_HISTORY;
        const entry = self.history[idx][0..self.history_lens[idx]];
        self.setReplText(entry);
        return self.getReplText();
    }

    /// Steps forward (newer) in REPL command history; past newest clears `repl_buf`.
    pub fn historyNext(self: *DevConsoleState) []const u8 {
        if (self.history_cursor) |cur| {
            if (cur == 0) {
                self.history_cursor = null;
                self.repl_len = 0;
                return self.getReplText();
            }
            const next_cursor = cur - 1;
            self.history_cursor = next_cursor;
            const idx = (self.history_write_idx + MAX_HISTORY - 1 - next_cursor) % MAX_HISTORY;
            const entry = self.history[idx][0..self.history_lens[idx]];
            self.setReplText(entry);
            return self.getReplText();
        }
        return self.getReplText();
    }

    /// Formats a JSON-RPC `Runtime.evaluate` request into `buf` with full JSON string escaping.
    /// Increments `next_eval_id`, tracks `pending_eval_id`, and records `expr` in history.
    pub fn formatEvalRequest(self: *DevConsoleState, buf: []u8, expr: []const u8) error{NoSpaceLeft}![]const u8 {
        const id = self.next_eval_id;
        var pos: usize = 0;

        pos = try appendSlice(buf, pos, "{\"id\":");
        var id_tmp: [16]u8 = undefined;
        const id_str = std.fmt.bufPrint(&id_tmp, "{d}", .{id}) catch return error.NoSpaceLeft;
        pos = try appendSlice(buf, pos, id_str);
        pos = try appendSlice(buf, pos, ",\"method\":\"Runtime.evaluate\",\"params\":{\"expression\":\"");
        pos = try appendJsonEscaped(buf, pos, expr);
        pos = try appendSlice(buf, pos, "\",\"returnByValue\":true}}");

        // Advance ID only after formatting succeeds.
        self.next_eval_id = if (id == std.math.maxInt(u32)) 1 else id + 1;
        self.pending_eval_id = id;
        self.pushHistory(expr);

        return buf[0..pos];
    }

    pub fn push(
        self: *DevConsoleState,
        level: LogLevel,
        source_text: []const u8,
        line: u32,
        msg_text: []const u8,
    ) void {
        var entry = ConsoleEntry{
            .level = level,
            .line = line,
        };
        const src_n = @min(source_text.len, MAX_SOURCE_LEN);
        if (src_n > 0) @memcpy(entry.source_buf[0..src_n], source_text[0..src_n]);
        entry.source_len = @intCast(src_n);

        const msg_n = @min(msg_text.len, MAX_MESSAGE_LEN);
        if (msg_n > 0) @memcpy(entry.msg_buf[0..msg_n], msg_text[0..msg_n]);
        entry.msg_len = @intCast(msg_n);

        // Decrement evicted entry counter when overwriting full ring.
        if (self.count == MAX_ENTRIES) {
            const evicted = self.entries[self.write_idx].level;
            switch (evicted) {
                .err => self.total_errors -|= 1,
                .warn => self.total_warnings -|= 1,
                .log, .info, .debug => self.total_logs -|= 1,
            }
        } else {
            self.count += 1;
        }

        self.entries[self.write_idx] = entry;
        self.write_idx = (self.write_idx + 1) % MAX_ENTRIES;

        switch (level) {
            .err => self.total_errors += 1,
            .warn => self.total_warnings += 1,
            .log, .info, .debug => self.total_logs += 1,
        }
    }

    /// Collects the most recent visible entries (oldest -> newest within window)
    /// into `out`, respecting both `self.filter` and optional substring `input_buf`.
    pub fn collectVisible(self: *const DevConsoleState, out: []ConsoleEntryView) usize {
        if (self.count == 0 or out.len == 0) return 0;
        const needle = self.getInputText();

        var found: usize = 0;
        var offset: usize = 0;
        // Walk newest -> oldest to pick the most recent matching rows first.
        while (offset < self.count and found < out.len) : (offset += 1) {
            const idx = (self.write_idx + MAX_ENTRIES - 1 - offset) % MAX_ENTRIES;
            const e = &self.entries[idx];
            if (!self.filter.matches(e.level)) continue;
            if (needle.len > 0) {
                const msg_hit = containsIgnoreCase(e.message(), needle);
                const src_hit = containsIgnoreCase(e.source(), needle);
                if (!msg_hit and !src_hit) continue;
            }
            out[found] = .{
                .level_tag = e.level.tag(),
                .source = e.source(),
                .message = e.message(),
                .is_error = e.level == .err,
                .is_warn = e.level == .warn,
            };
            found += 1;
        }

        // Reverse in place so output renders oldest -> newest (top -> bottom).
        var i: usize = 0;
        while (i < found / 2) : (i += 1) {
            const tmp = out[i];
            out[i] = out[found - 1 - i];
            out[found - 1 - i] = tmp;
        }
        return found;
    }

    pub fn matchesNetworkFilter(self: *const DevConsoleState, entry: *const NetworkEntry) bool {
        const needle = self.getNetworkFilter();
        if (needle.len == 0) return true;
        return containsIgnoreCase(entry.url(), needle) or
            containsIgnoreCase(entry.method(), needle) or
            containsIgnoreCase(entry.mimeType(), needle) or
            containsIgnoreCase(entry.errorText(), needle) or
            containsIgnoreCase(entry.statusText(), needle) or
            containsIgnoreCase(entry.requestId(), needle);
    }

    /// Collects the most recent visible network entries (oldest -> newest within window)
    /// into `out`, respecting `network_filter`.
    pub fn collectVisibleNetwork(self: *const DevConsoleState, out: []NetworkEntryView) usize {
        if (self.network_count == 0 or out.len == 0) return 0;

        var found: usize = 0;
        var offset: usize = 0;
        while (offset < self.network_count and found < out.len) : (offset += 1) {
            const idx = (self.network_write_idx + MAX_NETWORK_ENTRIES - 1 - offset) % MAX_NETWORK_ENTRIES;
            const e = &self.network_entries[idx];
            if (!self.matchesNetworkFilter(e)) continue;
            out[found] = .{
                .method = e.method(),
                .status_text = e.statusText(),
                .url = e.url(),
                .mime_type = e.mimeType(),
                .state_tag = e.state.tag(),
                .encoded_bytes = e.encoded_bytes,
                .is_error = e.state == .failed or e.status >= 400,
                .is_pending = e.state == .pending or e.state == .loading,
            };
            found += 1;
        }

        var i: usize = 0;
        while (i < found / 2) : (i += 1) {
            const tmp = out[i];
            out[i] = out[found - 1 - i];
            out[found - 1 - i] = tmp;
        }
        return found;
    }

    pub fn findNetworkEntry(self: *DevConsoleState, req_id: []const u8) ?*NetworkEntry {
        if (req_id.len == 0 or self.network_count == 0) return null;
        var offset: usize = 0;
        while (offset < self.network_count) : (offset += 1) {
            const idx = (self.network_write_idx + MAX_NETWORK_ENTRIES - 1 - offset) % MAX_NETWORK_ENTRIES;
            if (std.mem.eql(u8, self.network_entries[idx].requestId(), req_id)) {
                return &self.network_entries[idx];
            }
        }
        return null;
    }

    fn findOrCreateNetworkEntry(self: *DevConsoleState, req_id: []const u8) *NetworkEntry {
        if (self.findNetworkEntry(req_id)) |existing| return existing;
        const idx = self.network_write_idx;
        self.network_entries[idx] = .{};
        copyTrunc(&self.network_entries[idx].request_id_buf, &self.network_entries[idx].request_id_len, req_id);
        self.network_write_idx = (self.network_write_idx + 1) % MAX_NETWORK_ENTRIES;
        if (self.network_count < MAX_NETWORK_ENTRIES) self.network_count += 1;
        return &self.network_entries[idx];
    }

    /// Parses a JSON-RPC Inspector response/event with zero heap allocations.
    /// Handles:
    /// - `Runtime.evaluate` responses (result value or exceptionDetails / RPC error)
    /// - `Network.requestWillBeSent`
    /// - `Network.responseReceived`
    /// - `Network.loadingFinished`
    /// - `Network.loadingFailed`
    pub fn handleInspectorResponse(self: *DevConsoleState, json: []const u8) bool {
        var method_buf: [64]u8 = undefined;
        const method_opt = jsonExtractString(json, "method", &method_buf);

        if (method_opt) |method_name| {
            const params_json = jsonExtractObject(json, "params") orelse return false;
            var req_id_buf: [MAX_REQ_ID_LEN]u8 = undefined;
            const req_id = jsonExtractString(params_json, "requestId", &req_id_buf) orelse return false;

            if (std.mem.eql(u8, method_name, "Network.requestWillBeSent")) {
                const entry = self.findOrCreateNetworkEntry(req_id);
                entry.state = .pending;
                if (jsonExtractObject(params_json, "request")) |req_obj| {
                    var m_buf: [MAX_METHOD_LEN]u8 = undefined;
                    if (jsonExtractString(req_obj, "method", &m_buf)) |m| {
                        copyTrunc(&entry.method_buf, &entry.method_len, m);
                    }
                    var u_buf: [MAX_URL_LEN]u8 = undefined;
                    if (jsonExtractString(req_obj, "url", &u_buf)) |u| {
                        copyTrunc16(&entry.url_buf, &entry.url_len, u);
                    }
                }
                entry.setStatusText();
                return true;
            }

            if (std.mem.eql(u8, method_name, "Network.responseReceived")) {
                const entry = self.findOrCreateNetworkEntry(req_id);
                entry.state = .loading;
                if (jsonExtractObject(params_json, "response")) |resp_obj| {
                    if (jsonExtractUint(resp_obj, "status")) |st| {
                        entry.status = @intCast(@min(st, std.math.maxInt(u16)));
                    }
                    var mime_buf: [MAX_MIME_LEN]u8 = undefined;
                    if (jsonExtractString(resp_obj, "mimeType", &mime_buf)) |mime| {
                        copyTrunc(&entry.mime_buf, &entry.mime_len, mime);
                    }
                    var u_buf: [MAX_URL_LEN]u8 = undefined;
                    if (entry.url_len == 0) {
                        if (jsonExtractString(resp_obj, "url", &u_buf)) |u| {
                            copyTrunc16(&entry.url_buf, &entry.url_len, u);
                        }
                    }
                }
                entry.setStatusText();
                return true;
            }

            if (std.mem.eql(u8, method_name, "Network.loadingFinished")) {
                const entry = self.findOrCreateNetworkEntry(req_id);
                entry.state = .finished;
                if (jsonExtractUint(params_json, "encodedDataLength")) |bytes| {
                    entry.encoded_bytes = bytes;
                }
                entry.setStatusText();
                return true;
            }

            if (std.mem.eql(u8, method_name, "Network.loadingFailed")) {
                const entry = self.findOrCreateNetworkEntry(req_id);
                entry.state = .failed;
                var err_buf: [MAX_ERROR_LEN]u8 = undefined;
                if (jsonExtractString(params_json, "errorText", &err_buf)) |et| {
                    copyTrunc(&entry.error_buf, &entry.error_len, et);
                }
                entry.setStatusText();
                return true;
            }

            return false;
        }

        // Otherwise check for JSON-RPC response (`id` + `result` or `error`).
        const resp_id_opt = jsonExtractUint(json, "id");
        if (resp_id_opt) |resp_id| {
            if (self.pending_eval_id) |pid| {
                if (pid == resp_id) self.pending_eval_id = null;
            }
        }

        if (jsonExtractObject(json, "error")) |err_obj| {
            var msg_buf: [MAX_MESSAGE_LEN]u8 = undefined;
            const msg = jsonExtractString(err_obj, "message", &msg_buf) orelse "Inspector RPC error";
            self.push(.err, "repl", 0, msg);
            return true;
        }

        if (jsonExtractObject(json, "result")) |res_obj| {
            if (jsonExtractObject(res_obj, "exceptionDetails")) |exc_det| {
                var msg_buf: [MAX_MESSAGE_LEN]u8 = undefined;
                if (jsonExtractObject(exc_det, "exception")) |exc_obj| {
                    if (jsonExtractString(exc_obj, "description", &msg_buf)) |desc| {
                        self.push(.err, "repl", 0, desc);
                        return true;
                    }
                    if (jsonExtractString(exc_obj, "value", &msg_buf)) |val| {
                        self.push(.err, "repl", 0, val);
                        return true;
                    }
                }
                const txt = jsonExtractString(exc_det, "text", &msg_buf) orelse "Uncaught exception";
                self.push(.err, "repl", 0, txt);
                return true;
            }

            if (jsonExtractObject(res_obj, "result")) |inner| {
                var msg_buf: [MAX_MESSAGE_LEN]u8 = undefined;
                if (jsonExtractRawScalar(inner, "value", &msg_buf)) |val| {
                    self.push(.info, "repl", 0, val);
                    return true;
                }
                if (jsonExtractString(inner, "description", &msg_buf)) |desc| {
                    self.push(.info, "repl", 0, desc);
                    return true;
                }
                if (jsonExtractString(inner, "type", &msg_buf)) |typ| {
                    self.push(.info, "repl", 0, typ);
                    return true;
                }
                self.push(.info, "repl", 0, "undefined");
                return true;
            }
        }

        return false;
    }

    pub fn handleCustomAction(self: *DevConsoleState, payload: u32) bool {
        switch (payload) {
            ACTION_TOGGLE => self.toggle(),
            ACTION_CLOSE => self.setOpen(false),
            ACTION_CLEAR => self.clear(),
            ACTION_FILTER_ALL => self.setFilter(.all),
            ACTION_FILTER_ERR => self.setFilter(.errors),
            ACTION_FILTER_WARN => self.setFilter(.warnings),
            ACTION_FILTER_LOG => self.setFilter(.logs),
            ACTION_TAB_CONSOLE => self.setTab(.console),
            ACTION_TAB_NETWORK => self.setTab(.network),
            ACTION_CLEAR_NETWORK => self.clearNetwork(),
            ACTION_REPL_SUBMIT => {
                const text = self.getReplText();
                if (text.len > 0) self.pushHistory(text);
            },
            else => return false,
        }
        return true;
    }
};

fn copyTrunc(dst: []u8, dst_len: *u8, src: []const u8) void {
    const n = @min(src.len, dst.len);
    if (n > 0) @memcpy(dst[0..n], src[0..n]);
    dst_len.* = @intCast(n);
}

fn copyTrunc16(dst: []u8, dst_len: *u16, src: []const u8) void {
    const n = @min(src.len, dst.len);
    if (n > 0) @memcpy(dst[0..n], src[0..n]);
    dst_len.* = @intCast(n);
}

fn appendSlice(buf: []u8, pos: usize, s: []const u8) error{NoSpaceLeft}!usize {
    if (pos + s.len > buf.len) return error.NoSpaceLeft;
    @memcpy(buf[pos .. pos + s.len], s);
    return pos + s.len;
}

fn appendJsonEscaped(buf: []u8, start_pos: usize, s: []const u8) error{NoSpaceLeft}!usize {
    var pos = start_pos;
    for (s) |c| {
        const esc: ?[]const u8 = switch (c) {
            '"' => "\\\"",
            '\\' => "\\\\",
            '\n' => "\\n",
            '\r' => "\\r",
            '\t' => "\\t",
            0x08 => "\\b",
            0x0C => "\\f",
            else => null,
        };
        if (esc) |e| {
            pos = try appendSlice(buf, pos, e);
        } else if (c < 0x20) {
            const hex = "0123456789abcdef";
            const u = [_]u8{ '\\', 'u', '0', '0', hex[c >> 4], hex[c & 0x0F] };
            pos = try appendSlice(buf, pos, &u);
        } else {
            if (pos + 1 > buf.len) return error.NoSpaceLeft;
            buf[pos] = c;
            pos += 1;
        }
    }
    return pos;
}

fn containsIgnoreCase(haystack: []const u8, needle: []const u8) bool {
    if (needle.len == 0) return true;
    if (needle.len > haystack.len) return false;
    var i: usize = 0;
    while (i + needle.len <= haystack.len) : (i += 1) {
        var matched = true;
        var j: usize = 0;
        while (j < needle.len) : (j += 1) {
            if (std.ascii.toLower(haystack[i + j]) != std.ascii.toLower(needle[j])) {
                matched = false;
                break;
            }
        }
        if (matched) return true;
    }
    return false;
}

// ============================================================================
// Minimal Zero-Alloc JSON Field Readers (top-level keys of given object slice)
// ============================================================================

fn skipWs(s: []const u8, start: usize) usize {
    var i = start;
    while (i < s.len) : (i += 1) {
        switch (s[i]) {
            ' ', '\t', '\r', '\n' => {},
            else => break,
        }
    }
    return i;
}

fn skipJsonString(s: []const u8, start: usize) ?usize {
    if (start >= s.len or s[start] != '"') return null;
    var i = start + 1;
    while (i < s.len) : (i += 1) {
        if (s[i] == '\\') {
            i += 1;
            continue;
        }
        if (s[i] == '"') return i + 1;
    }
    return null;
}

fn skipJsonValue(s: []const u8, start: usize) ?usize {
    const i = skipWs(s, start);
    if (i >= s.len) return null;
    switch (s[i]) {
        '"' => return skipJsonString(s, i),
        '{', '[' => {
            const close_ch: u8 = if (s[i] == '{') '}' else ']';
            var depth: usize = 1;
            var j = i + 1;
            while (j < s.len and depth > 0) {
                if (s[j] == '"') {
                    j = skipJsonString(s, j) orelse return null;
                    continue;
                }
                if (s[j] == s[i]) depth += 1;
                if (s[j] == close_ch) depth -= 1;
                j += 1;
            }
            return if (depth == 0) j else null;
        },
        else => {
            var j = i;
            while (j < s.len) : (j += 1) {
                switch (s[j]) {
                    ',', '}', ']', ' ', '\t', '\r', '\n' => break,
                    else => {},
                }
            }
            return j;
        },
    }
}

/// Finds the start index of the value for a top-level `key` inside JSON object `obj`.
fn jsonFindValueStart(obj: []const u8, key: []const u8) ?usize {
    var i = skipWs(obj, 0);
    if (i >= obj.len or obj[i] != '{') return null;
    i += 1;
    while (i < obj.len) {
        i = skipWs(obj, i);
        if (i >= obj.len or obj[i] == '}') return null;
        if (obj[i] == ',') {
            i += 1;
            continue;
        }
        if (obj[i] != '"') return null;
        const k_end = skipJsonString(obj, i) orelse return null;
        const k_slice = obj[i + 1 .. k_end - 1];
        i = skipWs(obj, k_end);
        if (i >= obj.len or obj[i] != ':') return null;
        const val_start = skipWs(obj, i + 1);
        if (std.mem.eql(u8, k_slice, key)) return val_start;
        i = skipJsonValue(obj, val_start) orelse return null;
    }
    return null;
}

fn jsonExtractObject(obj: []const u8, key: []const u8) ?[]const u8 {
    const vs = jsonFindValueStart(obj, key) orelse return null;
    if (vs >= obj.len or obj[vs] != '{') return null;
    const ve = skipJsonValue(obj, vs) orelse return null;
    return obj[vs..ve];
}

fn unescapeJsonString(raw: []const u8, out: []u8) []const u8 {
    var o: usize = 0;
    var i: usize = 0;
    while (i < raw.len and o < out.len) : (i += 1) {
        if (raw[i] == '\\' and i + 1 < raw.len) {
            i += 1;
            const ch: u8 = switch (raw[i]) {
                '"' => '"',
                '\\' => '\\',
                '/' => '/',
                'n' => '\n',
                'r' => '\r',
                't' => '\t',
                'b' => 0x08,
                'f' => 0x0C,
                'u' => blk: {
                    if (i + 4 < raw.len) {
                        const code = std.fmt.parseInt(u16, raw[i + 1 .. i + 5], 16) catch break :blk '?';
                        i += 4;
                        break :blk if (code < 0x80) @intCast(code) else '?';
                    }
                    break :blk '?';
                },
                else => raw[i],
            };
            out[o] = ch;
            o += 1;
        } else {
            out[o] = raw[i];
            o += 1;
        }
    }
    return out[0..o];
}

fn jsonExtractString(obj: []const u8, key: []const u8, out: []u8) ?[]const u8 {
    const vs = jsonFindValueStart(obj, key) orelse return null;
    if (vs >= obj.len or obj[vs] != '"') return null;
    const ve = skipJsonString(obj, vs) orelse return null;
    return unescapeJsonString(obj[vs + 1 .. ve - 1], out);
}

fn jsonExtractUint(obj: []const u8, key: []const u8) ?u64 {
    const vs = jsonFindValueStart(obj, key) orelse return null;
    var j = vs;
    while (j < obj.len and (obj[j] >= '0' and obj[j] <= '9')) : (j += 1) {}
    if (j == vs) return null;
    return std.fmt.parseInt(u64, obj[vs..j], 10) catch null;
}

fn jsonExtractRawScalar(obj: []const u8, key: []const u8, out: []u8) ?[]const u8 {
    const vs = jsonFindValueStart(obj, key) orelse return null;
    if (vs >= obj.len) return null;
    if (obj[vs] == '"') {
        const ve = skipJsonString(obj, vs) orelse return null;
        return unescapeJsonString(obj[vs + 1 .. ve - 1], out);
    }
    if (obj[vs] == '{' or obj[vs] == '[') return null;
    const ve = skipJsonValue(obj, vs) orelse return null;
    const slice = obj[vs..ve];
    const n = @min(slice.len, out.len);
    if (n > 0) @memcpy(out[0..n], slice[0..n]);
    return out[0..n];
}

// ============================================================================
// Unit Tests
// ============================================================================

test "DevConsoleState push, filter, substring search, and clear" {
    var cs = DevConsoleState{};
    try std.testing.expect(!cs.open);
    cs.toggle();
    try std.testing.expect(cs.open);

    cs.push(.log, "app.js", 12, "Player initialized");
    cs.push(.warn, "yt.js", 44, "Preload generate_204 unused");
    cs.push(.err, "sabr.js", 98, "Unexpected EOF on segment");

    try std.testing.expectEqual(@as(usize, 3), cs.count);
    try std.testing.expectEqual(@as(u32, 1), cs.total_errors);
    try std.testing.expectEqual(@as(u32, 1), cs.total_warnings);
    try std.testing.expectEqual(@as(u32, 1), cs.total_logs);

    var views: [8]ConsoleEntryView = undefined;
    const all_n = cs.collectVisible(&views);
    try std.testing.expectEqual(@as(usize, 3), all_n);
    try std.testing.expectEqualStrings("LOG", views[0].level_tag);
    try std.testing.expectEqualStrings("ERR", views[2].level_tag);

    try std.testing.expect(cs.handleCustomAction(ACTION_FILTER_ERR));
    const err_n = cs.collectVisible(&views);
    try std.testing.expectEqual(@as(usize, 1), err_n);
    try std.testing.expectEqualStrings("Unexpected EOF on segment", views[0].message);

    try std.testing.expect(cs.handleCustomAction(ACTION_FILTER_ALL));
    cs.setInputText("PRELOAD");
    const sub_n = cs.collectVisible(&views);
    try std.testing.expectEqual(@as(usize, 1), sub_n);
    try std.testing.expectEqualStrings("WARN", views[0].level_tag);

    try std.testing.expect(cs.handleCustomAction(ACTION_CLEAR));
    try std.testing.expectEqual(@as(usize, 0), cs.count);
    try std.testing.expectEqual(@as(u32, 0), cs.total_errors);
}

test "DevConsoleState ring buffer evicts oldest and keeps counts accurate" {
    var cs = DevConsoleState{};
    var i: usize = 0;
    while (i < MAX_ENTRIES + 5) : (i += 1) {
        cs.push(if (i < 5) .err else .log, "src.js", @intCast(i), "msg");
    }
    try std.testing.expectEqual(MAX_ENTRIES, cs.count);
    try std.testing.expectEqual(@as(u32, 0), cs.total_errors);
    try std.testing.expectEqual(@as(u32, MAX_ENTRIES), cs.total_logs);
}

test "DevConsoleState tab switching and clearNetwork action" {
    var cs = DevConsoleState{};
    try std.testing.expectEqual(Tab.console, cs.active_tab);

    try std.testing.expect(cs.handleCustomAction(ACTION_TAB_NETWORK));
    try std.testing.expectEqual(Tab.network, cs.active_tab);

    try std.testing.expect(cs.handleInspectorResponse(
        "{\"method\":\"Network.requestWillBeSent\",\"params\":{\"requestId\":\"r1\",\"request\":{\"method\":\"GET\",\"url\":\"https://example.com/a.js\"}}}",
    ));
    try std.testing.expectEqual(@as(usize, 1), cs.network_count);

    try std.testing.expect(cs.handleCustomAction(ACTION_CLEAR_NETWORK));
    try std.testing.expectEqual(@as(usize, 0), cs.network_count);

    try std.testing.expect(cs.handleCustomAction(ACTION_TAB_CONSOLE));
    try std.testing.expectEqual(Tab.console, cs.active_tab);
    cs.setTab(.network);
    try std.testing.expectEqual(Tab.network, cs.active_tab);
}

test "DevConsoleState formatEvalRequest escapes JSON strings and increments id" {
    var cs = DevConsoleState{};
    var buf: [512]u8 = undefined;

    const req1 = try cs.formatEvalRequest(&buf, "console.log(\"hi\\there\n\")");
    try std.testing.expectEqualStrings(
        "{\"id\":1,\"method\":\"Runtime.evaluate\",\"params\":{\"expression\":\"console.log(\\\"hi\\\\there\\n\\\")\",\"returnByValue\":true}}",
        req1,
    );
    try std.testing.expectEqual(@as(?u32, 1), cs.pending_eval_id);
    try std.testing.expectEqual(@as(u32, 2), cs.next_eval_id);

    const req2 = try cs.formatEvalRequest(&buf, "1\t+\r2\x01");
    try std.testing.expectEqualStrings(
        "{\"id\":2,\"method\":\"Runtime.evaluate\",\"params\":{\"expression\":\"1\\t+\\r2\\u0001\",\"returnByValue\":true}}",
        req2,
    );
    try std.testing.expectEqual(@as(?u32, 2), cs.pending_eval_id);
    try std.testing.expectEqual(@as(u32, 3), cs.next_eval_id);

    var tiny: [16]u8 = undefined;
    try std.testing.expectError(error.NoSpaceLeft, cs.formatEvalRequest(&tiny, "1+1"));
}

test "DevConsoleState handleInspectorResponse ingests Runtime.evaluate results and exceptions" {
    var cs = DevConsoleState{};
    cs.pending_eval_id = 1;

    // Scalar numeric result
    try std.testing.expect(cs.handleInspectorResponse(
        "{\"id\":1,\"result\":{\"result\":{\"type\":\"number\",\"value\":42}}}",
    ));
    try std.testing.expectEqual(@as(?u32, null), cs.pending_eval_id);
    try std.testing.expectEqual(@as(usize, 1), cs.count);
    try std.testing.expectEqual(LogLevel.info, cs.entries[0].level);
    try std.testing.expectEqualStrings("42", cs.entries[0].message());
    try std.testing.expectEqualStrings("repl", cs.entries[0].source());

    // String result with escape
    try std.testing.expect(cs.handleInspectorResponse(
        "{\"id\":2,\"result\":{\"result\":{\"type\":\"string\",\"value\":\"hello \\\"world\\\"\"}}}",
    ));
    try std.testing.expectEqualStrings("hello \"world\"", cs.entries[1].message());

    // Exception details
    try std.testing.expect(cs.handleInspectorResponse(
        "{\"id\":3,\"result\":{\"result\":{\"type\":\"object\"},\"exceptionDetails\":{\"text\":\"Uncaught\",\"exception\":{\"description\":\"ReferenceError: foo is not defined\"}}}}",
    ));
    try std.testing.expectEqual(LogLevel.err, cs.entries[2].level);
    try std.testing.expectEqualStrings("ReferenceError: foo is not defined", cs.entries[2].message());
    try std.testing.expectEqual(@as(u32, 1), cs.total_errors);

    // Unrecognized message returns false
    try std.testing.expect(!cs.handleInspectorResponse("{\"method\":\"Unknown.event\",\"params\":{}}"));
}

test "DevConsoleState Network lifecycle and substring filtering" {
    var cs = DevConsoleState{};

    // requestWillBeSent -> responseReceived -> loadingFinished
    try std.testing.expect(cs.handleInspectorResponse(
        "{\"method\":\"Network.requestWillBeSent\",\"params\":{\"requestId\":\"10\",\"request\":{\"method\":\"GET\",\"url\":\"https://cdn.example.com/app.js\"}}}",
    ));
    {
        const e = cs.findNetworkEntry("10").?;
        try std.testing.expectEqual(NetworkState.pending, e.state);
        try std.testing.expectEqualStrings("GET", e.method());
        try std.testing.expectEqualStrings("https://cdn.example.com/app.js", e.url());
    }

    try std.testing.expect(cs.handleInspectorResponse(
        "{\"method\":\"Network.responseReceived\",\"params\":{\"requestId\":\"10\",\"response\":{\"status\":200,\"mimeType\":\"application/javascript\"}}}",
    ));
    {
        const e = cs.findNetworkEntry("10").?;
        try std.testing.expectEqual(NetworkState.loading, e.state);
        try std.testing.expectEqual(@as(u16, 200), e.status);
        try std.testing.expectEqualStrings("200", e.statusText());
        try std.testing.expectEqualStrings("application/javascript", e.mimeType());
    }

    try std.testing.expect(cs.handleInspectorResponse(
        "{\"method\":\"Network.loadingFinished\",\"params\":{\"requestId\":\"10\",\"encodedDataLength\":12345}}",
    ));
    {
        const e = cs.findNetworkEntry("10").?;
        try std.testing.expectEqual(NetworkState.finished, e.state);
        try std.testing.expectEqual(@as(u64, 12345), e.encoded_bytes);
    }

    // requestWillBeSent -> loadingFailed
    try std.testing.expect(cs.handleInspectorResponse(
        "{\"method\":\"Network.requestWillBeSent\",\"params\":{\"requestId\":\"11\",\"request\":{\"method\":\"POST\",\"url\":\"https://api.example.com/submit\"}}}",
    ));
    try std.testing.expect(cs.handleInspectorResponse(
        "{\"method\":\"Network.loadingFailed\",\"params\":{\"requestId\":\"11\",\"errorText\":\"net::ERR_CONNECTION_REFUSED\"}}",
    ));
    {
        const e = cs.findNetworkEntry("11").?;
        try std.testing.expectEqual(NetworkState.failed, e.state);
        try std.testing.expectEqualStrings("net::ERR_CONNECTION_REFUSED", e.errorText());
        try std.testing.expectEqualStrings("ERR", e.statusText());
    }

    var net_views: [8]NetworkEntryView = undefined;
    try std.testing.expectEqual(@as(usize, 2), cs.collectVisibleNetwork(&net_views));
    try std.testing.expectEqualStrings("GET", net_views[0].method);
    try std.testing.expectEqualStrings("DONE", net_views[0].state_tag);
    try std.testing.expectEqualStrings("POST", net_views[1].method);
    try std.testing.expectEqualStrings("FAIL", net_views[1].state_tag);
    try std.testing.expect(net_views[1].is_error);

    cs.setNetworkFilter("api.example");
    try std.testing.expectEqual(@as(usize, 1), cs.collectVisibleNetwork(&net_views));
    try std.testing.expectEqualStrings("POST", net_views[0].method);

    cs.setNetworkFilter("javascript");
    try std.testing.expectEqual(@as(usize, 1), cs.collectVisibleNetwork(&net_views));
    try std.testing.expectEqualStrings("200", net_views[0].status_text);
}

test "DevConsoleState network ring buffer wrap-around" {
    var cs = DevConsoleState{};
    var req_buf: [256]u8 = undefined;
    var i: usize = 0;
    while (i < MAX_NETWORK_ENTRIES + 10) : (i += 1) {
        const msg = try std.fmt.bufPrint(
            &req_buf,
            "{{\"method\":\"Network.requestWillBeSent\",\"params\":{{\"requestId\":\"req-{d}\",\"request\":{{\"method\":\"GET\",\"url\":\"https://example.com/{d}\"}}}}}}",
            .{ i, i },
        );
        try std.testing.expect(cs.handleInspectorResponse(msg));
    }

    try std.testing.expectEqual(MAX_NETWORK_ENTRIES, cs.network_count);
    try std.testing.expect(cs.findNetworkEntry("req-0") == null);
    try std.testing.expect(cs.findNetworkEntry("req-9") == null);
    try std.testing.expect(cs.findNetworkEntry("req-10") != null);
    try std.testing.expect(cs.findNetworkEntry("req-137") != null);
}

test "DevConsoleState REPL command history navigation and wrap-around" {
    var cs = DevConsoleState{};
    cs.pushHistory("1+1");
    cs.pushHistory("1+1"); // duplicate consecutive ignored
    cs.pushHistory("document.title");
    cs.pushHistory("window.location.href");
    try std.testing.expectEqual(@as(usize, 3), cs.history_count);

    try std.testing.expectEqualStrings("window.location.href", cs.historyPrev());
    try std.testing.expectEqualStrings("document.title", cs.historyPrev());
    try std.testing.expectEqualStrings("1+1", cs.historyPrev());
    try std.testing.expectEqualStrings("1+1", cs.historyPrev()); // clamped at oldest

    try std.testing.expectEqualStrings("document.title", cs.historyNext());
    try std.testing.expectEqualStrings("window.location.href", cs.historyNext());
    try std.testing.expectEqualStrings("", cs.historyNext()); // past newest clears

    // Wrap-around past MAX_HISTORY
    var tmp: [32]u8 = undefined;
    var i: usize = 0;
    while (i < MAX_HISTORY + 5) : (i += 1) {
        const expr = try std.fmt.bufPrint(&tmp, "cmd_{d}", .{i});
        cs.pushHistory(expr);
    }
    try std.testing.expectEqual(MAX_HISTORY, cs.history_count);
    try std.testing.expectEqualStrings("cmd_36", cs.historyPrev());
}
