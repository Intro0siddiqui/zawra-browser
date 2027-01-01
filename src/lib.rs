// Zawra Browser (2026 Edition)
//
// Architecture:
//   - zrt:        Rust FFI wrapper over z-runtime OS abstraction layer
//   - engine:     Safe-Rust browser engine core (input normalizer + controller)
//   - bridge:     Integration layer that connects the browser engine's networking
//                 and storage to z-net and BrowserDB respectively.
//   - lean_net:   z-net Rust network engine (zero-copy BodyRing I/O)
//   - browserdb:  LSM-tree storage engine (history, cache, cookies, blobs)

/// Safe Rust wrapper over `z-runtime` OS primitives
pub mod zrt;

/// Safe-Rust browser engine core (platform-neutral input + controller policies)
pub mod engine;

/// Engine integration bridge — networking (z-net) + storage (BrowserDB)
pub mod bridge;

// Expose the real engines at crate root for direct use by other modules
pub use browserdb;
pub use lean_net;

// JavaScriptCore zero-copy ArrayBuffer bridge (jsc_glue)
pub mod zero_copy;

/// Native Shield & Adblock engine (Brave adblock)
pub mod shield;

/// Browser cookie importer (Brave / Firefox -> WebKit NetworkStorageSession)
pub mod cookie_importer;

/// Explicit C-ABI error boundary (thread-local where/why + panic firewall)
pub mod ffi_error;

/// Memory-safe WebKit Inspector & automation JSON-RPC router
pub mod inspector;

/// Chrome MV3 extension loader, validator & match-pattern registry
pub mod extensions;
