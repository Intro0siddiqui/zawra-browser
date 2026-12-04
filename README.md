# Zawra Browser

> **Active development lives on the [`development`](https://github.com/Intro0siddiqui/zawra-browser/tree/development) branch.**

Zawra is a custom, performance-focused browser combining a Rust core, Zig UI shell (`ui/`), and WPE WebKit rendering with modular systems backends:

- **[z-net](https://github.com/Intro0siddiqui/z-net)** — Networking engine (HTTP/1.1, HTTP/2, HTTP/3, QUIC, BoringSSL)
- **[z-graphics](https://github.com/Intro0siddiqui/z-graphics)** — Cross-platform Zig RHI (Vulkan/Wayland + DMA-BUF, Metal, D3D12)
- **[hajr](https://github.com/Intro0siddiqui/hajr)** — Process boundary and sandboxing layer (Landlock, seccomp-BPF, shared-memory IPC)
- **[zawradb](https://github.com/Intro0siddiqui/zawradb)** — Embedded Rust storage engine for browser history and state

## Getting Started

Switch to the `development` branch to view and build the current codebase:

```sh
git clone -b development https://github.com/Intro0siddiqui/zawra-browser.git
cd zawra-browser
cargo build --release
```

## License

See [LICENSE](LICENSE) for details.
