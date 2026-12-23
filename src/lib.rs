// Zawra Browser (2026 Edition)
//
// Architecture:
//   - zrt:        Rust FFI wrapper over z-runtime OS abstraction layer
//   - engine:     Safe-Rust browser engine core (input normalizer + controller)
//   - wpe_glue:   Integration layer that replaces WPE's networking and
//                 storage with z-net and BrowserDB respectively.
//   - lean_net:   z-net Rust network engine (zero-copy BodyRing I/O)
//   - browserdb:  LSM-tree storage engine (history, cache, cookies, blobs)

/// Safe Rust wrapper over `z-runtime` OS primitives
pub mod zrt;

/// Safe-Rust browser engine core (platform-neutral input + controller policies)
pub mod engine;

/// WPE integration glue — networking bypass (z-net) + storage bypass (BrowserDB)
pub mod wpe_glue;

// Expose the real engines at crate root for direct use by other modules
pub use browserdb;
pub use lean_net;

// JavaScriptCore zero-copy ArrayBuffer bridge (jsc_glue)
pub mod zero_copy;

/// Native Shield & Adblock engine (Brave adblock)
pub mod shield;

/// Browser cookie importer (Brave / Firefox -> WebKit NetworkStorageSession)
pub mod cookie_importer;
