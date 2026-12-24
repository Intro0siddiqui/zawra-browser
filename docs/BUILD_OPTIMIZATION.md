# Build Optimization Notes

1. **Bump `sccache` max size (currently full at `10 GiB / 10 GiB`):** raising `SCCACHE_CACHE_SIZE` (e.g., to `20G`) prevents evictions when switching branches or touching headers.
2. **Unified builds only for full rebuilds:** `ENABLE_UNIFIED_BUILDS=ON` (with `-j8`) cuts total CPU work dramatically on clean/header-wide rebuilds — just never flip mid-stream since it invalidates `sccache`.
3. **Skip unnecessary `libWPEWebKit-2.0.so` / full target scans:** passing `lib/libWPEWebKit-2.0.so bin/WPENetworkProcess bin/WPEWebProcess` hits `9770` edges; for pure Rust/Zig changes, `cargo build --release` alone only takes `~5–7s`.
4. **Hardware ceiling:** the main bottleneck on uncached TUs (`~9.3 s` avg) is sustained all-core power/thermal throttling (`2.3–2.5 GHz` vs `4.9 GHz` single-core boost), not compiler flags.
5. **Minor log cleanup:** fixing `ninja: warning: premature end of file; recovering` (truncated `.ninja_log`) and removing `-Wno-sfinae-incomplete` won't speed up compiles much, but keeps logs clean.
