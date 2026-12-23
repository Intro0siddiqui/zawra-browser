//! WPE WebKit C-ABI Glue Layer
//!
//! Exposes Zawra's Rust subsystems (z-net networking, BrowserDB storage,
//! Hajr IPC/process/threading primitives, crypto, zero-copy JSC buffers,
//! settings/session persistence, and cookie import) to WPE WebKit and the
//! Zig UI shell over a C-compatible ABI.
//!
//! ## C-ABI Surface
//!
//! ### Initialization & Lifecycle
//! ```c
//! int32_t Z_Init_Subsystems(const char *profile_path);
//! void    Z_Shutdown_Subsystems(void);
//! int32_t Z_Bootstrap(const char *profile_path);
//! void    Z_ProcessShutdown(void);
//! ```
//!
//! ### Storage (BrowserDB)
//! ```c
//! int32_t Z_Storage_Init(const char *profile_path);
//! int32_t Z_IDBStore_Put(const uint8_t *key, size_t key_len, const uint8_t *val, size_t val_len);
//! int32_t Z_IDBStore_Get(const uint8_t *key, size_t key_len, uint8_t **out_ptr, size_t *out_len);
//! int32_t Z_Storage_Stats(ZawraStorageStats *stats);
//! int32_t Z_Storage_Wipe(void);
//! void    Z_Free_Buffer(uint8_t *ptr, size_t len);
//! ```
//!
//! ### Settings, Session Restore & Cookie Import
//! ```c
//! int     Zawra_Setting_Set(const char *key, const char *value);
//! char   *Zawra_Setting_Get(const char *key, size_t *out_len);
//! int     Zawra_Session_Save(const char *urls_tsv);
//! char   *Zawra_Session_Load(size_t *out_len);
//! int32_t Zawra_Import_Cookies_From_Browser(uint32_t browser_id);
//! ```

pub mod init;
pub mod networking;
pub mod storage;
pub mod launcher;
pub mod factory;
pub mod streaming;
pub mod zero_copy_bridge;
pub mod threading;
pub mod crypto;
pub mod settings;
pub mod vault;
