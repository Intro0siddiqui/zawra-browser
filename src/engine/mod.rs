//! Safe-Rust browser engine core (platform-neutral input normalization and
//! browser controller policies) with thin C-ABI shims exported via `cbindgen`.

pub mod controller;
pub mod input;
pub mod net_helpers;
