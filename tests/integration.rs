//! Zawra Browser — Integration Tests
//!
//! Tests the glue layer in isolation (no WPE required).
//! Run with: `cargo test`

// ── HTTP header parser tests ──────────────────────────────────────────────────
#[cfg(test)]
mod streaming_tests {
    use zawra_browser::wpe_glue::streaming::parse_http_head;

    const HTTP_200: &[u8] = b"HTTP/1.1 200 OK\r\nContent-Length: 13\r\nContent-Type: text/html\r\n\r\nHello, World!";
    const HTTP_301: &[u8] = b"HTTP/1.1 301 Moved Permanently\r\nLocation: https://new.example.com/\r\n\r\n";
    const HTTP_INCOMPLETE: &[u8] = b"HTTP/1.1 200 OK\r\nContent-Length: 13\r\n";

    #[test]
    fn test_parse_200() {
        let head = parse_http_head(HTTP_200).unwrap();
        assert_eq!(head.status_code, 200);
        assert_eq!(head.content_length, Some(13));
        assert_eq!(head.content_type.as_deref(), Some("text/html"));
        // body should start after \r\n\r\n
        assert_eq!(&HTTP_200[head.header_end..], b"Hello, World!");
    }

    #[test]
    fn test_parse_301_redirect() {
        let head = parse_http_head(HTTP_301).unwrap();
        assert_eq!(head.status_code, 301);
        assert_eq!(head.location.as_deref(), Some("https://new.example.com/"));
    }

    #[test]
    fn test_incomplete_headers_returns_none() {
        assert!(parse_http_head(HTTP_INCOMPLETE).is_none());
    }
}

// ── Storage FFI tests ──────────────────────────────────────────────────────────
#[cfg(test)]
mod storage_tests {
    use std::ffi::CString;
    use std::os::raw::c_char;
    use std::fs;
    use std::path::Path;
    use zawra_browser::wpe_glue::storage::{
        Z_Storage_Init,
        Z_Cookie_Put,
        Z_Cookie_Get,
    };

    #[test]
    fn test_cookie_put_get_ffi() {
        let profile_dir = "./test_profile_shared";
        fs::create_dir_all(profile_dir).unwrap();

        let profile_c = CString::new(profile_dir).unwrap();
        
        unsafe {
            let init_res = Z_Storage_Init(profile_c.as_ptr());
            assert_eq!(init_res, 0); // NS_OK

            let domain_hash_hi = 0x1122334455667788u64;
            let domain_hash_lo = 0x99aabbccddeeff00u64;
            let name = CString::new("session_id").unwrap();
            let value = CString::new("xyz123abc").unwrap();
            let expiry = 1716298800u64;
            let flags = 1u8;

            let path = CString::new("/").unwrap();
            let domain = CString::new("").unwrap();

            let put_res = Z_Cookie_Put(
                domain_hash_hi,
                domain_hash_lo,
                name.as_ptr(),
                value.as_ptr(),
                path.as_ptr(),
                domain.as_ptr(),
                expiry,
                flags,
            );
            assert_eq!(put_res, 0); // NS_OK

            // Retrieve the cookie
            let mut buf = vec![0u8; 128];
            let get_res = Z_Cookie_Get(
                domain_hash_hi,
                domain_hash_lo,
                name.as_ptr(),
                buf.as_mut_ptr() as *mut c_char,
                buf.len(),
            );
            assert_eq!(get_res, 0); // NS_OK

            let retrieved_str = std::ffi::CStr::from_ptr(buf.as_ptr() as *const c_char)
                .to_str()
                .unwrap();
            assert_eq!(retrieved_str, "xyz123abc");
            
            // Try to retrieve a non-existent cookie
            let name_bad = CString::new("non_existent").unwrap();
            let get_res_bad = Z_Cookie_Get(
                domain_hash_hi,
                domain_hash_lo,
                name_bad.as_ptr(),
                buf.as_mut_ptr() as *mut c_char,
                buf.len(),
            );
            assert_ne!(get_res_bad, 0); // Should fail
        }
    }
}

// ── Networking glue modernization tests ───────────────────────────────────────
#[cfg(test)]
mod networking_modernization_tests {
    use std::ffi::CString;
    use std::ptr::null_mut;
    use zawra_browser::wpe_glue::networking::{
        build_http_request, parse_content_type_header,
        Z_Net_CreateChannel, Z_Net_IsPending,
        Z_Net_SetRequestMethod, Z_Net_SetRequestHeader, Z_Net_SetRequestBody,
        Z_Net_GetContentType, Z_Net_GetContentCharset,
    };

    #[test]
    fn test_dynamic_http_methods() {
        for method in &["GET", "POST", "PUT", "DELETE", "HEAD"] {
            let req = build_http_request(method, "/api/data", "example.com", &[], None);
            assert!(req.starts_with(&format!("{} /api/data HTTP/1.1\r\n", method)));
            assert!(req.contains("Host: example.com\r\n"));
            assert!(req.contains("Connection: close\r\n"));
        }

        // Case insensitivity & fallback
        let req_lower = build_http_request("post", "/submit", "example.com", &[], None);
        assert!(req_lower.starts_with("POST /submit HTTP/1.1\r\n"));

        let req_unknown = build_http_request("UNKNOWN", "/test", "example.com", &[], None);
        assert!(req_unknown.starts_with("GET /test HTTP/1.1\r\n"));
    }

    #[test]
    fn test_request_headers_and_body_serialization() {
        let headers = vec![
            ("Authorization".to_string(), "Bearer token123".to_string()),
            ("X-Custom-Header".to_string(), "CustomValue".to_string()),
        ];
        let req = build_http_request("POST", "/upload", "api.example.com", &headers, Some(42));
        assert!(req.starts_with("POST /upload HTTP/1.1\r\n"));
        assert!(req.contains("Authorization: Bearer token123\r\n"));
        assert!(req.contains("X-Custom-Header: CustomValue\r\n"));
        assert!(req.contains("Content-Length: 42\r\n"));
        assert!(req.ends_with("\r\n\r\n"));
    }

    #[test]
    fn test_parse_content_type_and_charset() {
        let (mime, charset) = parse_content_type_header("text/html; charset=UTF-8");
        assert_eq!(mime, "text/html");
        assert_eq!(charset.as_deref(), Some("UTF-8"));

        let (mime, charset) = parse_content_type_header("application/json; charset=\"iso-8859-1\"");
        assert_eq!(mime, "application/json");
        assert_eq!(charset.as_deref(), Some("iso-8859-1"));

        let (mime, charset) = parse_content_type_header("image/png");
        assert_eq!(mime, "image/png");
        assert_eq!(charset, None);

        let (mime, charset) = parse_content_type_header("text/plain; format=flowed; charset=us-ascii");
        assert_eq!(mime, "text/plain");
        assert_eq!(charset.as_deref(), Some("us-ascii"));
    }

    #[test]
    fn test_channel_ffi_lifecycle_and_pending_state() {
        unsafe {
            // Null safety checks
            let mut pending = false;
            assert_ne!(Z_Net_IsPending(null_mut(), &mut pending), 0);

            // Channel creation with invalid / valid URL
            let invalid_chan = Z_Net_CreateChannel(null_mut());
            assert!(invalid_chan.is_null());

            // Check Content-Type & Charset parsing helper via FFI
            let _url = CString::new("https://example.com/test").unwrap();
            // Note: Z_Net_CreateChannel requires net_connect which may return null if engine not initialised.
            // Let's test the helper APIs when channel is created or null
            let method = CString::new("POST").unwrap();
            let header_name = CString::new("X-Test").unwrap();
            let header_val = CString::new("Val").unwrap();
            assert_ne!(Z_Net_SetRequestMethod(null_mut(), method.as_ptr()), 0);
            assert_ne!(Z_Net_SetRequestHeader(null_mut(), header_name.as_ptr(), header_val.as_ptr()), 0);
            assert_ne!(Z_Net_SetRequestBody(null_mut(), [1, 2, 3].as_ptr(), 3), 0);

            let mut out_ct: *const std::os::raw::c_char = null_mut();
            assert_ne!(Z_Net_GetContentType(null_mut(), &mut out_ct), 0);
            let mut out_cs: *const std::os::raw::c_char = null_mut();
            assert_ne!(Z_Net_GetContentCharset(null_mut(), &mut out_cs), 0);
        }
    }

    #[test]
    fn test_shield_network_blocking_integration() {
        use zawra_browser::shield::ZawraShield;

        let shield = ZawraShield::global();
        let ad_url = CString::new("https://googleads.g.doubleclick.net/pagead/ads").unwrap();

        unsafe {
            let blocked_before = shield.blocked_count();
            let chan = Z_Net_CreateChannel(ad_url.as_ptr());
            // Must return NULL because Shield blocked the ad request early
            assert!(chan.is_null(), "Ad channel should be aborted early by Zawra Shield");
            let blocked_after = shield.blocked_count();
            assert!(blocked_after > blocked_before, "Blocked count must increment");
        }
    }
}

// ── Subsystem lifecycle tests ─────────────────────────────────────────────────
#[cfg(test)]
mod lifecycle_tests {
    use std::ffi::CString;
    use std::fs;
    use std::path::Path;
    use zawra_browser::wpe_glue::init::Z_Shutdown_Subsystems;
    use zawra_browser::wpe_glue::storage::{Z_Storage_Flush, Z_Storage_Init};

    #[test]
    fn test_storage_flush_and_subsystems_shutdown() {
        let profile_dir = "./test_profile_shared";
        fs::create_dir_all(profile_dir).unwrap();

        let profile_c = CString::new(profile_dir).unwrap();
        unsafe {
            let init_res = Z_Storage_Init(profile_c.as_ptr());
            assert_eq!(init_res, 0); // NS_OK

            // Flush storage to disk
            let flush_res = Z_Storage_Flush();
            assert_eq!(flush_res, 0); // NS_OK

            // Shutdown subsystems
            Z_Shutdown_Subsystems();
        }
    }
}
