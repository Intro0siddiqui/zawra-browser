//! Zawra Browser — Profile Directory & WebProcess Fontconfig Cache Prewarming
//!
//! Resolves profile storage directories and prewarms the WebProcess-private
//! Fontconfig cache in the UIProcess before the sealed WebProcess spawns.

const std = @import("std");
const zrt = @import("zrt");

fn getMonotonicNs() i64 {
    return @intCast(zrt.time.monotonicNs());
}

pub fn makePath(path: []const u8) void {
    zrt.fs.createDirAll(path) catch |err| {
        std.debug.print("[ZAWRA-PROFILE] zrt.fs.createDirAll failed for {s}: {}\n", .{ path, err });
    };
}

pub fn formatTmpFallback(out_buf: []u8, suffix: []const u8, comptime literal_fallback: []const u8) []const u8 {
    const alloc = std.heap.c_allocator;
    const tmp_owned = zrt.dirs.tempDir(alloc) catch null;
    defer if (tmp_owned) |t| alloc.free(t);
    const tmp_base = std.mem.trimEnd(u8, tmp_owned orelse "/tmp", "/\\");
    return std.fmt.bufPrint(out_buf, "{s}/{s}", .{ tmp_base, suffix }) catch literal_fallback;
}

pub fn absolutizeProfilePath(out_buf: []u8, p: []const u8) []const u8 {
    if (p.len > 0 and p[0] == '/')
        return std.fmt.bufPrint(out_buf, "{s}", .{p}) catch formatTmpFallback(out_buf, "zawra-profile", "/tmp/zawra-profile");
    const alloc = std.heap.c_allocator;
    if (zrt.dirs.currentDir(alloc) catch null) |cwd| {
        defer alloc.free(cwd);
        return std.fmt.bufPrint(out_buf, "{s}/{s}", .{ cwd, p }) catch formatTmpFallback(out_buf, "zawra-profile", "/tmp/zawra-profile");
    }
    return std.fmt.bufPrint(out_buf, "{s}", .{p}) catch formatTmpFallback(out_buf, "zawra-profile", "/tmp/zawra-profile");
}

pub fn resolveProfileDir(out_buf: []u8) []const u8 {
    const alloc = std.heap.c_allocator;
    if (zrt.env.getNonEmpty(alloc, "ZAWRA_PROFILE_DIR") catch null) |p| {
        defer alloc.free(p);
        return absolutizeProfilePath(out_buf, p);
    }
    if (zrt.env.getNonEmpty(alloc, "ZAWRA_PROFILE") catch null) |p| {
        defer alloc.free(p);
        return absolutizeProfilePath(out_buf, p);
    }
    if (zrt.env.getNonEmpty(alloc, "HOME") catch null) |h| {
        defer alloc.free(h);
        return std.fmt.bufPrint(out_buf, "{s}/.zawra/profile", .{h}) catch formatTmpFallback(out_buf, "zawra-profile", "/tmp/zawra-profile");
    }
    return formatTmpFallback(out_buf, "zawra-profile", "/tmp/zawra-profile");
}

fn bufPrintZ(buf: []u8, comptime fmt: []const u8, args: anytype) ![:0]u8 {
    if (buf.len == 0) return error.NoSpaceLeft;
    const s = try std.fmt.bufPrint(buf[0 .. buf.len - 1], fmt, args);
    buf[s.len] = 0;
    return buf[0..s.len :0];
}

pub fn formatProfileSubpath(out_buf: []u8, subpath: []const u8) ?[:0]const u8 {
    var profile_buf: [512]u8 = undefined;
    var profile_dir = resolveProfileDir(&profile_buf);
    while (profile_dir.len > 1 and profile_dir[profile_dir.len - 1] == '/') {
        profile_dir = profile_dir[0 .. profile_dir.len - 1];
    }
    return bufPrintZ(out_buf, "{s}/{s}", .{ profile_dir, subpath }) catch null;
}

fn envValueNonEmpty(name: []const u8) bool {
    const alloc = std.heap.c_allocator;
    const v = (zrt.env.getNonEmpty(alloc, name) catch null) orelse return false;
    alloc.free(v);
    return true;
}

fn formatTmpWebProcessCacheFallback(out_buf: []u8) []const u8 {
    const alloc = std.heap.c_allocator;
    const tmp_owned = zrt.dirs.tempDir(alloc) catch null;
    defer if (tmp_owned) |t| alloc.free(t);
    const tmp_base = std.mem.trimEnd(u8, tmp_owned orelse "/tmp", "/\\");
    var uid_buf: [64]u8 = undefined;
    const uid_tag = zrt.process.uidOrUserTag(&uid_buf);
    return std.fmt.bufPrint(out_buf, "{s}/zawra-profile-{s}/.zawra-webprocess-cache", .{ tmp_base, uid_tag }) catch "/tmp/zawra-profile/.zawra-webprocess-cache";
}

/// Renderer-private cache root for the WebProcess, mirroring hajr's
/// `resolveWebProcessCacheDir` precedence. The profile-based cases go
/// through `resolveProfileDir` (the Rust launcher exports an absolutized
/// `ZAWRA_PROFILE_DIR`/`ZAWRA_PROFILE`, so both sides agree); without a
/// profile env or `$HOME`, fall back to `$XDG_CACHE_HOME/zawra-webprocess`
/// (idempotent if already suffixed), then a UID-scoped /tmp fallback.
pub fn resolveWebProcessCacheRoot(out_buf: []u8) []const u8 {
    if (envValueNonEmpty("ZAWRA_PROFILE_DIR") or envValueNonEmpty("ZAWRA_PROFILE") or envValueNonEmpty("HOME")) {
        var profile_buf: [std.fs.max_path_bytes]u8 = undefined;
        const profile = resolveProfileDir(&profile_buf);
        const trimmed = std.mem.trimEnd(u8, profile, "/");
        return std.fmt.bufPrint(out_buf, "{s}/.zawra-webprocess-cache", .{trimmed}) catch formatTmpWebProcessCacheFallback(out_buf);
    }
    if (zrt.env.getNonEmpty(std.heap.c_allocator, "XDG_CACHE_HOME") catch null) |xdg| {
        defer std.heap.c_allocator.free(xdg);
        if (xdg.len > 0 and xdg[0] == '/') {
            const trimmed = std.mem.trimEnd(u8, xdg, "/");
            if (std.mem.endsWith(u8, trimmed, "/zawra-webprocess")) {
                return std.fmt.bufPrint(out_buf, "{s}", .{trimmed}) catch formatTmpWebProcessCacheFallback(out_buf);
            }
            return std.fmt.bufPrint(out_buf, "{s}/zawra-webprocess", .{trimmed}) catch formatTmpWebProcessCacheFallback(out_buf);
        }
    }
    return formatTmpWebProcessCacheFallback(out_buf);
}

pub fn isValidFontconfigCacheFilename(name: []const u8) bool {
    if (std.mem.indexOf(u8, name, ".cache-") == null) return false;
    if (std.mem.endsWith(u8, name, ".NEW") or
        std.mem.endsWith(u8, name, ".LCK") or
        std.mem.endsWith(u8, name, ".TMP") or
        std.mem.endsWith(u8, name, ".tmp") or
        std.mem.indexOf(u8, name, ".tmp.") != null)
    {
        return false;
    }
    return true;
}

pub fn webProcessFontconfigCacheIsWarm(fontconfig_dir: []const u8) bool {
    const alloc = std.heap.c_allocator;
    const entries = zrt.fs.readDir(alloc, fontconfig_dir) catch return false;
    defer {
        for (entries) |e| alloc.free(e.name);
        alloc.free(entries);
    }
    for (entries) |entry| {
        if (!isValidFontconfigCacheFilename(entry.name)) continue;
        var path_buf: [std.fs.max_path_bytes]u8 = undefined;
        const path = std.fmt.bufPrint(&path_buf, "{s}/{s}", .{ fontconfig_dir, entry.name }) catch continue;
        var file = zrt.fs.openReadNoFollow(path) catch continue;
        defer zrt.fs.close(&file);
        const st = zrt.fs.statFd(file) catch continue;
        if (st.is_regular and st.size > 0) return true;
    }
    return false;
}

/// Copy *.cache-* files from a Fontconfig cachedir into the private dir.
/// Used when FcInit read-hit a populated system cache (/var/cache) and
/// therefore never wrote the private cache — the sealed WebProcess is
/// Landlocked out of /var/cache and would rebuild it cold anyway.
pub fn copyFontconfigCacheFiles(src_dir: []const u8, dst_dir: []const u8) usize {
    const alloc = std.heap.c_allocator;
    const entries = zrt.fs.readDir(alloc, src_dir) catch return 0;
    defer {
        for (entries) |e| alloc.free(e.name);
        alloc.free(entries);
    }
    var copied: usize = 0;
    for (entries) |entry| {
        if (!isValidFontconfigCacheFilename(entry.name)) continue;
        var src_buf: [std.fs.max_path_bytes]u8 = undefined;
        const src_path = std.fmt.bufPrint(&src_buf, "{s}/{s}", .{ src_dir, entry.name }) catch continue;
        var dst_buf: [std.fs.max_path_bytes]u8 = undefined;
        const dst_path = std.fmt.bufPrint(&dst_buf, "{s}/{s}", .{ dst_dir, entry.name }) catch continue;

        const st = zrt.fs.statPath(src_path) catch continue;
        if (!st.is_regular or st.size == 0) continue;

        zrt.fs.atomicCopyFile(src_path, dst_path) catch continue;
        copied += 1;
    }
    return copied;
}

/// Build the WebProcess-private Fontconfig cache in the UIProcess when it
/// is cold, so the WebProcess (spawned lazily on first load and sealed
/// away from the shared font caches) does not pay the cold Fontconfig
/// build on its main thread during first layout/paint, stalling the
/// rendering updates that deliver rAF/ResizeObserver/IntersectionObserver
/// callbacks. Best-effort: every failure logs one line and startup
/// continues.
pub fn prewarmWebProcessFontconfigCache() void {
    const alloc = std.heap.c_allocator;
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = resolveWebProcessCacheRoot(&root_buf);

    var fc_dir_buf: [std.fs.max_path_bytes]u8 = undefined;
    const fc_dir = std.fmt.bufPrint(&fc_dir_buf, "{s}/fontconfig", .{root}) catch {
        std.debug.print("[ZAWRA-SHELL] fontconfig prewarm failed: cache path too long\n", .{});
        return;
    };
    if (webProcessFontconfigCacheIsWarm(fc_dir)) return;

    makePath(root);
    zrt.fs.chmodOwnerOnly(root, true) catch |err| {
        std.debug.print("[ZAWRA-PROFILE] zrt.fs.chmodOwnerOnly failed for {s}: {}\n", .{ root, err });
    };

    const prev_xdg = zrt.env.getNonEmpty(alloc, "XDG_CACHE_HOME") catch null;
    defer if (prev_xdg) |p| alloc.free(p);

    const t0_ns = getMonotonicNs();
    var scoped_xdg = zrt.env.ScopedEnv.init(alloc, "XDG_CACHE_HOME", root) catch {
        std.debug.print("[ZAWRA-SHELL] fontconfig prewarm failed: set XDG_CACHE_HOME failed\n", .{});
        return;
    };
    defer scoped_xdg.deinit();

    zrt.font_cache.prewarm();

    const elapsed_ms: i64 = @divTrunc(@max(0, getMonotonicNs() - t0_ns), 1_000_000);
    if (!webProcessFontconfigCacheIsWarm(fc_dir)) {
        // FcInit read-hit a populated system cache and wrote nothing here.
        // Copy an existing system/shared cache into the private dir instead.
        makePath(fc_dir);
        _ = copyFontconfigCacheFiles("/var/cache/fontconfig", fc_dir);
        if (!webProcessFontconfigCacheIsWarm(fc_dir)) {
            if (prev_xdg) |p| {
                var shared_buf: [std.fs.max_path_bytes]u8 = undefined;
                if (std.fmt.bufPrint(&shared_buf, "{s}/fontconfig", .{p})) |shared| {
                    _ = copyFontconfigCacheFiles(shared, fc_dir);
                } else |_| {}
            } else if (zrt.env.getNonEmpty(alloc, "HOME") catch null) |home| {
                defer alloc.free(home);
                var shared_buf: [std.fs.max_path_bytes]u8 = undefined;
                if (std.fmt.bufPrint(&shared_buf, "{s}/.cache/fontconfig", .{home})) |shared| {
                    _ = copyFontconfigCacheFiles(shared, fc_dir);
                } else |_| {}
            }
        }
    }
    if (!webProcessFontconfigCacheIsWarm(fc_dir)) {
        std.debug.print("[ZAWRA-SHELL] fontconfig prewarm failed: cache still cold after FcInit ({s})\n", .{root});
        return;
    }
    std.debug.print("[ZAWRA-SHELL] WebProcess fontconfig cache prewarmed in {d}ms ({s})\n", .{ elapsed_ms, root });
}
