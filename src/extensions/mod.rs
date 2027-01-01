//! Chrome Manifest V3 (MV3) Extension Foundation — Stage 1.
//!
//! Provides a memory-safe, zero-`unsafe`, zero-regex Rust parser, matcher, and
//! registry for untrusted Chrome MV3 extension manifests:
//!
//! - Strict bounded `manifest.json` parser ([`ExtensionManifest`]) enforcing
//!   `manifest_version == 3`, size/count caps, and path-traversal rejection.
//! - Zero-regex Chrome Match Pattern parser & matcher ([`MatchPattern`]) with
//!   O(n + m) wildcard matching immune to ReDoS.
//! - Deterministic [`ExtensionRegistry`] supporting registration, removal,
//!   URL + `run_at` content script selection, and `summary_json()` inspection.

#![forbid(unsafe_code)]

use std::borrow::Cow;
use std::collections::BTreeMap;
use std::fmt;

use serde_json::{Value, json};

/// Maximum accepted raw `manifest.json` payload size in bytes (256 KiB).
pub const MAX_MANIFEST_BYTES: usize = 256 * 1024;

/// Maximum number of `content_scripts` entries in a single manifest.
pub const MAX_CONTENT_SCRIPTS: usize = 64;

/// Maximum number of match patterns allowed in `matches` or `exclude_matches`.
pub const MAX_MATCH_PATTERNS: usize = 64;

/// Maximum number of entries allowed in `permissions` or `host_permissions`.
pub const MAX_PERMISSIONS: usize = 64;

/// Maximum number of script/stylesheet files allowed per content script entry.
pub const MAX_SCRIPT_FILES: usize = 64;

/// Maximum accepted URL length in bytes when matching against patterns.
pub const MAX_URL_BYTES: usize = 8 * 1024;

/// Maximum accepted match pattern length in bytes.
pub const MAX_PATTERN_BYTES: usize = 2 * 1024;

/// Maximum accepted extension identifier length in bytes.
pub const MAX_EXTENSION_ID_BYTES: usize = 128;

/// Errors returned by MV3 manifest parsing, match pattern compilation, and
/// extension registry operations.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum ExtensionError {
    /// Raw manifest exceeded [`MAX_MANIFEST_BYTES`].
    ManifestTooLarge { len: usize, max: usize },
    /// Raw manifest bytes were not valid UTF-8.
    InvalidUtf8,
    /// Manifest text could not be parsed as valid JSON.
    InvalidJson(String),
    /// Manifest declared a version other than MV3 (`3`).
    UnsupportedManifestVersion(u64),
    /// A required manifest field was absent.
    MissingField(&'static str),
    /// A manifest field had an unexpected JSON type.
    InvalidFieldType {
        field: &'static str,
        expected: &'static str,
    },
    /// A manifest field had a semantically invalid value.
    InvalidFieldValue { field: &'static str, reason: String },
    /// A bounded collection exceeded its configured maximum.
    LimitExceeded {
        field: &'static str,
        count: usize,
        max: usize,
    },
    /// A resource path attempted directory traversal or was otherwise unsafe.
    UnsafePath { field: &'static str, path: String },
    /// A Chrome Match Pattern was malformed or exceeded [`MAX_PATTERN_BYTES`].
    InvalidMatchPattern { pattern: String, reason: String },
    /// An extension ID was empty, malformed, or exceeded [`MAX_EXTENSION_ID_BYTES`].
    InvalidExtensionId(String),
    /// Attempted to register an extension ID that is already present.
    DuplicateExtensionId(String),
}

impl fmt::Display for ExtensionError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::ManifestTooLarge { len, max } => {
                write!(f, "manifest size {len} bytes exceeds limit of {max} bytes")
            }
            Self::InvalidUtf8 => write!(f, "manifest bytes are not valid UTF-8"),
            Self::InvalidJson(msg) => write!(f, "invalid manifest JSON: {msg}"),
            Self::UnsupportedManifestVersion(v) => {
                write!(f, "unsupported manifest_version {v} (only MV3 / 3 is allowed)")
            }
            Self::MissingField(field) => write!(f, "missing required manifest field '{field}'"),
            Self::InvalidFieldType { field, expected } => {
                write!(f, "manifest field '{field}' must be {expected}")
            }
            Self::InvalidFieldValue { field, reason } => {
                write!(f, "invalid manifest field '{field}': {reason}")
            }
            Self::LimitExceeded { field, count, max } => {
                write!(f, "manifest field '{field}' count {count} exceeds limit of {max}")
            }
            Self::UnsafePath { field, path } => {
                write!(f, "unsafe relative path in '{field}': '{path}'")
            }
            Self::InvalidMatchPattern { pattern, reason } => {
                write!(f, "invalid match pattern '{pattern}': {reason}")
            }
            Self::InvalidExtensionId(id) => write!(f, "invalid extension id '{id}'"),
            Self::DuplicateExtensionId(id) => {
                write!(f, "extension id '{id}' is already registered")
            }
        }
    }
}

impl std::error::Error for ExtensionError {}

/// Document injection phase for a content script.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum RunAt {
    DocumentStart,
    DocumentEnd,
    DocumentIdle,
}

impl RunAt {
    /// Returns the canonical Chrome MV3 string name.
    #[must_use]
    pub const fn as_str(self) -> &'static str {
        match self {
            Self::DocumentStart => "document_start",
            Self::DocumentEnd => "document_end",
            Self::DocumentIdle => "document_idle",
        }
    }

    fn parse(raw: &str) -> Result<Self, ExtensionError> {
        match raw {
            "document_start" => Ok(Self::DocumentStart),
            "document_end" => Ok(Self::DocumentEnd),
            "document_idle" => Ok(Self::DocumentIdle),
            other => Err(ExtensionError::InvalidFieldValue {
                field: "content_scripts.run_at",
                reason: format!("expected document_start|document_end|document_idle, got '{other}'"),
            }),
        }
    }
}

/// Optional MV3 `background` section.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct BackgroundConfig {
    /// Safe extension-relative path to the background service worker script.
    pub service_worker: Option<String>,
}

/// Optional MV3 `action` section.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ActionConfig {
    /// Safe extension-relative path to the popup HTML document.
    pub default_popup: Option<String>,
    /// Optional tooltip/title string for the toolbar button.
    pub default_title: Option<String>,
}

/// A parsed MV3 `content_scripts` entry.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ContentScript {
    pub matches: Vec<MatchPattern>,
    pub exclude_matches: Vec<MatchPattern>,
    pub js: Vec<String>,
    pub css: Vec<String>,
    pub run_at: RunAt,
    pub all_frames: bool,
}

/// Parsed and validated Chrome MV3 extension manifest.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ExtensionManifest {
    pub manifest_version: u64,
    pub name: String,
    pub version: String,
    pub description: Option<String>,
    pub permissions: Vec<String>,
    pub host_permissions: Vec<MatchPattern>,
    pub background: Option<BackgroundConfig>,
    pub action: Option<ActionConfig>,
    pub content_scripts: Vec<ContentScript>,
}

impl ExtensionManifest {
    /// Parses and validates an MV3 manifest from raw UTF-8 bytes.
    pub fn parse_bytes(bytes: &[u8]) -> Result<Self, ExtensionError> {
        if bytes.len() > MAX_MANIFEST_BYTES {
            return Err(ExtensionError::ManifestTooLarge {
                len: bytes.len(),
                max: MAX_MANIFEST_BYTES,
            });
        }
        let text = std::str::from_utf8(bytes).map_err(|_| ExtensionError::InvalidUtf8)?;
        Self::parse_json(text)
    }

    /// Parses and validates an MV3 manifest from a JSON string.
    pub fn parse_json(raw: &str) -> Result<Self, ExtensionError> {
        if raw.len() > MAX_MANIFEST_BYTES {
            return Err(ExtensionError::ManifestTooLarge {
                len: raw.len(),
                max: MAX_MANIFEST_BYTES,
            });
        }

        let value: Value =
            serde_json::from_str(raw).map_err(|e| ExtensionError::InvalidJson(e.to_string()))?;
        let root = value.as_object().ok_or(ExtensionError::InvalidFieldType {
            field: "$",
            expected: "a JSON object",
        })?;

        // Enforce manifest_version == 3 strictly.
        let version_val = root
            .get("manifest_version")
            .ok_or(ExtensionError::MissingField("manifest_version"))?;
        let manifest_version = version_val.as_u64().ok_or(ExtensionError::InvalidFieldType {
            field: "manifest_version",
            expected: "an unsigned integer",
        })?;
        if manifest_version != 3 {
            return Err(ExtensionError::UnsupportedManifestVersion(manifest_version));
        }

        let name = read_required_non_empty_string(root, "name")?;
        let version = read_required_non_empty_string(root, "version")?;
        let description = read_optional_string(root, "description")?;

        let permissions = read_bounded_string_array(root, "permissions", MAX_PERMISSIONS)?;
        let raw_host_perms =
            read_bounded_string_array(root, "host_permissions", MAX_PERMISSIONS)?;
        let mut host_permissions = Vec::with_capacity(raw_host_perms.len());
        for pat in raw_host_perms {
            host_permissions.push(MatchPattern::parse(&pat)?);
        }

        let background = match root.get("background") {
            None | Some(Value::Null) => None,
            Some(v) => {
                let obj = v.as_object().ok_or(ExtensionError::InvalidFieldType {
                    field: "background",
                    expected: "a JSON object",
                })?;
                let service_worker = match obj.get("service_worker") {
                    None | Some(Value::Null) => None,
                    Some(sw) => {
                        let s = sw.as_str().ok_or(ExtensionError::InvalidFieldType {
                            field: "background.service_worker",
                            expected: "a string",
                        })?;
                        validate_relative_path("background.service_worker", s)?;
                        Some(s.to_owned())
                    }
                };
                Some(BackgroundConfig { service_worker })
            }
        };

        let action = match root.get("action") {
            None | Some(Value::Null) => None,
            Some(v) => {
                let obj = v.as_object().ok_or(ExtensionError::InvalidFieldType {
                    field: "action",
                    expected: "a JSON object",
                })?;
                let default_popup = match obj.get("default_popup") {
                    None | Some(Value::Null) => None,
                    Some(p) => {
                        let s = p.as_str().ok_or(ExtensionError::InvalidFieldType {
                            field: "action.default_popup",
                            expected: "a string",
                        })?;
                        validate_relative_path("action.default_popup", s)?;
                        Some(s.to_owned())
                    }
                };
                let default_title = read_optional_string(obj, "default_title")?;
                Some(ActionConfig {
                    default_popup,
                    default_title,
                })
            }
        };

        let content_scripts = match root.get("content_scripts") {
            None | Some(Value::Null) => Vec::new(),
            Some(v) => {
                let arr = v.as_array().ok_or(ExtensionError::InvalidFieldType {
                    field: "content_scripts",
                    expected: "an array",
                })?;
                if arr.len() > MAX_CONTENT_SCRIPTS {
                    return Err(ExtensionError::LimitExceeded {
                        field: "content_scripts",
                        count: arr.len(),
                        max: MAX_CONTENT_SCRIPTS,
                    });
                }
                let mut scripts = Vec::with_capacity(arr.len());
                for item in arr {
                    scripts.push(parse_content_script(item)?);
                }
                scripts
            }
        };

        Ok(Self {
            manifest_version,
            name,
            version,
            description,
            permissions,
            host_permissions,
            background,
            action,
            content_scripts,
        })
    }

    /// Computes a deterministic 16-hex-character identifier from `name@version`
    /// using FNV-1a 64-bit hashing.
    #[must_use]
    pub fn derived_id(&self) -> String {
        let mut hash: u64 = 0xcbf2_9ce4_8422_2325;
        for byte in self
            .name
            .bytes()
            .chain(std::iter::once(b'@'))
            .chain(self.version.bytes())
        {
            hash ^= u64::from(byte);
            hash = hash.wrapping_mul(0x0100_0000_01b3);
        }
        format!("zawra-{hash:016x}")
    }
}

fn read_required_non_empty_string(
    obj: &serde_json::Map<String, Value>,
    field: &'static str,
) -> Result<String, ExtensionError> {
    let val = obj.get(field).ok_or(ExtensionError::MissingField(field))?;
    let s = val.as_str().ok_or(ExtensionError::InvalidFieldType {
        field,
        expected: "a string",
    })?;
    if s.trim().is_empty() {
        return Err(ExtensionError::InvalidFieldValue {
            field,
            reason: "must not be empty".to_owned(),
        });
    }
    if s.contains('\0') {
        return Err(ExtensionError::InvalidFieldValue {
            field,
            reason: "must not contain NUL bytes".to_owned(),
        });
    }
    Ok(s.to_owned())
}

fn read_optional_string(
    obj: &serde_json::Map<String, Value>,
    field: &'static str,
) -> Result<Option<String>, ExtensionError> {
    match obj.get(field) {
        None | Some(Value::Null) => Ok(None),
        Some(v) => {
            let s = v.as_str().ok_or(ExtensionError::InvalidFieldType {
                field,
                expected: "a string",
            })?;
            if s.contains('\0') {
                return Err(ExtensionError::InvalidFieldValue {
                    field,
                    reason: "must not contain NUL bytes".to_owned(),
                });
            }
            Ok(Some(s.to_owned()))
        }
    }
}

fn read_bounded_string_array(
    obj: &serde_json::Map<String, Value>,
    field: &'static str,
    max: usize,
) -> Result<Vec<String>, ExtensionError> {
    match obj.get(field) {
        None | Some(Value::Null) => Ok(Vec::new()),
        Some(v) => {
            let arr = v.as_array().ok_or(ExtensionError::InvalidFieldType {
                field,
                expected: "an array of strings",
            })?;
            if arr.len() > max {
                return Err(ExtensionError::LimitExceeded {
                    field,
                    count: arr.len(),
                    max,
                });
            }
            let mut out = Vec::with_capacity(arr.len());
            for item in arr {
                let s = item.as_str().ok_or(ExtensionError::InvalidFieldType {
                    field,
                    expected: "an array of strings",
                })?;
                if s.contains('\0') {
                    return Err(ExtensionError::InvalidFieldValue {
                        field,
                        reason: "must not contain NUL bytes".to_owned(),
                    });
                }
                out.push(s.to_owned());
            }
            Ok(out)
        }
    }
}

fn parse_content_script(value: &Value) -> Result<ContentScript, ExtensionError> {
    let obj = value.as_object().ok_or(ExtensionError::InvalidFieldType {
        field: "content_scripts[]",
        expected: "a JSON object",
    })?;

    let raw_matches = match obj.get("matches") {
        Some(v) => {
            let arr = v.as_array().ok_or(ExtensionError::InvalidFieldType {
                field: "content_scripts.matches",
                expected: "an array of strings",
            })?;
            if arr.is_empty() {
                return Err(ExtensionError::InvalidFieldValue {
                    field: "content_scripts.matches",
                    reason: "must contain at least one match pattern".to_owned(),
                });
            }
            if arr.len() > MAX_MATCH_PATTERNS {
                return Err(ExtensionError::LimitExceeded {
                    field: "content_scripts.matches",
                    count: arr.len(),
                    max: MAX_MATCH_PATTERNS,
                });
            }
            let mut out = Vec::with_capacity(arr.len());
            for item in arr {
                let s = item.as_str().ok_or(ExtensionError::InvalidFieldType {
                    field: "content_scripts.matches",
                    expected: "an array of strings",
                })?;
                out.push(MatchPattern::parse(s)?);
            }
            out
        }
        None => return Err(ExtensionError::MissingField("content_scripts.matches")),
    };

    let raw_excludes = read_bounded_string_array(obj, "exclude_matches", MAX_MATCH_PATTERNS)?;
    let mut exclude_matches = Vec::with_capacity(raw_excludes.len());
    for pat in raw_excludes {
        exclude_matches.push(MatchPattern::parse(&pat)?);
    }

    let js = read_bounded_string_array(obj, "js", MAX_SCRIPT_FILES)?;
    for path in &js {
        validate_relative_path("content_scripts.js", path)?;
    }

    let css = read_bounded_string_array(obj, "css", MAX_SCRIPT_FILES)?;
    for path in &css {
        validate_relative_path("content_scripts.css", path)?;
    }

    let run_at = match obj.get("run_at") {
        None | Some(Value::Null) => RunAt::DocumentIdle,
        Some(v) => {
            let s = v.as_str().ok_or(ExtensionError::InvalidFieldType {
                field: "content_scripts.run_at",
                expected: "a string",
            })?;
            RunAt::parse(s)?
        }
    };

    let all_frames = match obj.get("all_frames") {
        None | Some(Value::Null) => false,
        Some(v) => v.as_bool().ok_or(ExtensionError::InvalidFieldType {
            field: "content_scripts.all_frames",
            expected: "a boolean",
        })?,
    };

    Ok(ContentScript {
        matches: raw_matches,
        exclude_matches,
        js,
        css,
        run_at,
        all_frames,
    })
}

/// Validates that `path` is a safe extension-relative path with no traversal
/// (`..`), leading `/`, backslashes, drive prefixes, or NUL/control bytes.
fn validate_relative_path(field: &'static str, path: &str) -> Result<(), ExtensionError> {
    let err = || ExtensionError::UnsafePath {
        field,
        path: path.to_owned(),
    };

    if path.is_empty() || path.starts_with('/') || path.contains('\\') || path.contains('%') {
        return Err(err());
    }
    if path.chars().any(|c| c == '\0' || c.is_control()) {
        return Err(err());
    }
    // Reject Windows drive prefixes like "C:foo" or URI schemes like "http://".
    if path.contains(':') {
        return Err(err());
    }
    for segment in path.split('/') {
        if segment.is_empty() || segment == ".." || segment == "." {
            return Err(err());
        }
    }
    Ok(())
}

#[derive(Debug, Clone, PartialEq, Eq)]
enum SchemeMatcher {
    Http,
    Https,
    /// `*` in a Chrome match pattern matches `http` and `https` only.
    HttpOrHttps,
}

#[derive(Debug, Clone, PartialEq, Eq)]
enum HostMatcher {
    /// `*` — matches any non-empty host.
    Any,
    /// `*.example.com` — matches `example.com` and any subdomain `*.example.com`.
    Subdomain(String),
    /// Exact lowercase ASCII hostname.
    Exact(String),
}

/// Compiled, zero-regex Chrome Match Pattern.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct MatchPattern {
    raw: String,
    kind: PatternKind,
}

#[derive(Debug, Clone, PartialEq, Eq)]
enum PatternKind {
    AllUrls,
    Standard {
        scheme: SchemeMatcher,
        host: HostMatcher,
        path: String,
    },
}

impl MatchPattern {
    /// Parses and validates a Chrome Match Pattern string.
    ///
    /// Supported forms:
    /// - `<all_urls>`
    /// - `<scheme>://<host><path>` where `<scheme>` is `http`, `https`, or `*`,
    ///   `<host>` is `*`, `*.domain`, or an exact hostname, and `<path>` starts with `/`.
    pub fn parse(raw: &str) -> Result<Self, ExtensionError> {
        let invalid = |reason: &str| ExtensionError::InvalidMatchPattern {
            pattern: raw.to_owned(),
            reason: reason.to_owned(),
        };

        if raw.is_empty() {
            return Err(invalid("pattern must not be empty"));
        }
        if raw.len() > MAX_PATTERN_BYTES {
            return Err(invalid("pattern exceeds maximum length"));
        }
        if raw.chars().any(|c| c == '\0' || c.is_control() || c.is_whitespace()) {
            return Err(invalid("pattern contains invalid whitespace or control character"));
        }

        if raw == "<all_urls>" {
            return Ok(Self {
                raw: raw.to_owned(),
                kind: PatternKind::AllUrls,
            });
        }

        let (scheme_str, rest) = raw
            .split_once("://")
            .ok_or_else(|| invalid("missing '://' separator"))?;

        let scheme = match scheme_str.to_ascii_lowercase().as_str() {
            "http" => SchemeMatcher::Http,
            "https" => SchemeMatcher::Https,
            "*" => SchemeMatcher::HttpOrHttps,
            _ => return Err(invalid("unsupported scheme (expected http, https, or *)")),
        };

        let slash_idx = rest
            .find('/')
            .ok_or_else(|| invalid("missing path starting with '/'"))?;
        let host_raw = &rest[..slash_idx];
        let path_raw = &rest[slash_idx..];

        if host_raw.is_empty() {
            return Err(invalid("host must not be empty"));
        }

        let host = if host_raw == "*" {
            HostMatcher::Any
        } else if let Some(domain) = host_raw.strip_prefix("*.") {
            if domain.is_empty()
                || domain.contains('*')
                || domain.starts_with('.')
                || domain.ends_with('.')
                || domain.contains("..")
                || domain.contains(':')
            {
                return Err(invalid("malformed wildcard host"));
            }
            HostMatcher::Subdomain(domain.to_ascii_lowercase())
        } else {
            if host_raw.contains('*') || host_raw.contains(':') || host_raw.starts_with('.') {
                return Err(invalid("malformed host"));
            }
            HostMatcher::Exact(host_raw.to_ascii_lowercase())
        };

        if !path_raw.starts_with('/') {
            return Err(invalid("path must start with '/'"));
        }

        Ok(Self {
            raw: raw.to_owned(),
            kind: PatternKind::Standard {
                scheme,
                host,
                path: path_raw.to_owned(),
            },
        })
    }

    /// Returns the original pattern string.
    #[must_use]
    pub fn as_str(&self) -> &str {
        &self.raw
    }

    /// Returns `true` if `url` matches this pattern.
    ///
    /// Returns `false` for malformed URLs, unsupported schemes, or URLs longer
    /// than [`MAX_URL_BYTES`].
    #[must_use]
    pub fn matches_url(&self, url: &str) -> bool {
        let Some((scheme, host, path)) = parse_url_parts(url) else {
            return false;
        };

        match &self.kind {
            PatternKind::AllUrls => matches!(scheme, "http" | "https" | "ftp" | "file"),
            PatternKind::Standard {
                scheme: pat_scheme,
                host: pat_host,
                path: pat_path,
            } => {
                let scheme_ok = match pat_scheme {
                    SchemeMatcher::Http => scheme == "http",
                    SchemeMatcher::Https => scheme == "https",
                    SchemeMatcher::HttpOrHttps => scheme == "http" || scheme == "https",
                };
                if !scheme_ok || host.is_empty() {
                    return false;
                }

                let host_ok = match pat_host {
                    HostMatcher::Any => true,
                    HostMatcher::Exact(exact) => host.eq_ignore_ascii_case(exact),
                    HostMatcher::Subdomain(domain) => {
                        if host.eq_ignore_ascii_case(domain) {
                            true
                        } else if host.len() > domain.len() + 1 {
                            let boundary = host.len() - domain.len() - 1;
                            host.as_bytes()[boundary] == b'.'
                                && host[boundary + 1..].eq_ignore_ascii_case(domain)
                        } else {
                            false
                        }
                    }
                };
                if !host_ok {
                    return false;
                }

                wildcard_match(pat_path.as_bytes(), path.as_bytes())
            }
        }
    }
}

/// Parses `(scheme, host, path_with_query)` from a URL with bounded length and
/// zero regex. Strips `#fragment` before returning the path.
fn parse_url_parts(url: &str) -> Option<(&str, &str, Cow<'_, str>)> {
    if url.is_empty() || url.len() > MAX_URL_BYTES {
        return None;
    }
    if url.bytes().any(|b| b == 0 || b < 0x20 || b == 0x7f) {
        return None;
    }

    // Strip fragment per Chrome match pattern semantics.
    let without_fragment = url.split_once('#').map_or(url, |(before, _)| before);

    let (scheme_raw, after_scheme) = without_fragment.split_once("://")?;
    let scheme = match scheme_raw {
        s if s.eq_ignore_ascii_case("http") => "http",
        s if s.eq_ignore_ascii_case("https") => "https",
        s if s.eq_ignore_ascii_case("ftp") => "ftp",
        s if s.eq_ignore_ascii_case("file") => "file",
        _ => return None,
    };

    if scheme == "file" {
        return Some((scheme, "", Cow::Borrowed(after_scheme)));
    }

    // Authority ends at the first '/', '?', '\\', or end of string.
    let auth_end = after_scheme
        .find(['/', '?', '\\'])
        .unwrap_or(after_scheme.len());
    let authority = &after_scheme[..auth_end];
    let path = if auth_end < after_scheme.len() {
        let rest = &after_scheme[auth_end..];
        if rest.starts_with('\\') {
            return None;
        }
        if rest.starts_with('?') {
            // Preserve query string on query-only URLs (e.g. "https://example.com?a=1" -> "/?a=1").
            return Some((
                scheme,
                strip_userinfo_and_port(authority)?,
                Cow::Owned(format!("/{rest}")),
            ));
        }
        Cow::Borrowed(rest)
    } else {
        Cow::Borrowed("/")
    };

    let host = strip_userinfo_and_port(authority)?;
    if host.is_empty() {
        return None;
    }
    Some((scheme, host, path))
}

fn strip_userinfo_and_port(authority: &str) -> Option<&str> {
    let host_port = authority.rsplit_once('@').map_or(authority, |(_, hp)| hp);
    if host_port.is_empty() {
        return None;
    }
    if host_port.starts_with('[') {
        let end = host_port.find(']')?;
        Some(&host_port[..=end])
    } else {
        Some(host_port.split_once(':').map_or(host_port, |(h, _)| h))
    }
}

/// Linear-time O(n + m), O(1)-space wildcard matcher supporting `*`.
fn wildcard_match(pattern: &[u8], text: &[u8]) -> bool {
    let (mut pi, mut ti) = (0usize, 0usize);
    let mut star_idx: Option<usize> = None;
    let mut match_idx: usize = 0;

    while ti < text.len() {
        if pi < pattern.len() && pattern[pi] == text[ti] {
            pi += 1;
            ti += 1;
        } else if pi < pattern.len() && pattern[pi] == b'*' {
            star_idx = Some(pi);
            match_idx = ti;
            pi += 1;
        } else if let Some(s) = star_idx {
            pi = s + 1;
            match_idx += 1;
            ti = match_idx;
        } else {
            return false;
        }
    }

    while pi < pattern.len() && pattern[pi] == b'*' {
        pi += 1;
    }
    pi == pattern.len()
}

/// A content script selected for injection into a matching page URL.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct MatchedContentScript<'a> {
    pub extension_id: &'a str,
    pub js: &'a [String],
    pub css: &'a [String],
    pub run_at: RunAt,
    pub all_frames: bool,
}

/// Registry of parsed and validated Chrome MV3 extensions.
#[derive(Debug, Default, Clone)]
pub struct ExtensionRegistry {
    extensions: BTreeMap<String, ExtensionManifest>,
}

impl ExtensionRegistry {
    /// Creates an empty extension registry.
    #[must_use]
    pub fn new() -> Self {
        Self {
            extensions: BTreeMap::new(),
        }
    }

    /// Registers a parsed MV3 extension under an explicit identifier.
    pub fn register(
        &mut self,
        id: impl Into<String>,
        manifest: ExtensionManifest,
    ) -> Result<(), ExtensionError> {
        let id = id.into();
        validate_extension_id(&id)?;
        if self.extensions.contains_key(&id) {
            return Err(ExtensionError::DuplicateExtensionId(id));
        }
        self.extensions.insert(id, manifest);
        Ok(())
    }

    /// Registers a parsed MV3 extension using its deterministic derived ID.
    pub fn register_with_derived_id(
        &mut self,
        manifest: ExtensionManifest,
    ) -> Result<String, ExtensionError> {
        let id = manifest.derived_id();
        self.register(id.clone(), manifest)?;
        Ok(id)
    }

    /// Removes and returns the manifest associated with `id`, if present.
    pub fn unregister(&mut self, id: &str) -> Option<ExtensionManifest> {
        self.extensions.remove(id)
    }

    /// Looks up a registered extension manifest by ID.
    #[must_use]
    pub fn get(&self, id: &str) -> Option<&ExtensionManifest> {
        self.extensions.get(id)
    }

    /// Returns the number of registered extensions.
    #[must_use]
    pub fn len(&self) -> usize {
        self.extensions.len()
    }

    /// Returns `true` if no extensions are registered.
    #[must_use]
    pub fn is_empty(&self) -> bool {
        self.extensions.is_empty()
    }

    /// Returns all content scripts whose `run_at` phase equals `run_at`,
    /// where `url` matches at least one `matches` pattern and does **not**
    /// match any `exclude_matches` pattern.
    #[must_use]
    pub fn matching_content_scripts(
        &self,
        url: &str,
        run_at: RunAt,
    ) -> Vec<MatchedContentScript<'_>> {
        let mut out = Vec::new();
        for (ext_id, manifest) in &self.extensions {
            for script in &manifest.content_scripts {
                if script.run_at != run_at {
                    continue;
                }
                let included = script.matches.iter().any(|p| p.matches_url(url));
                if !included {
                    continue;
                }
                let excluded = script.exclude_matches.iter().any(|p| p.matches_url(url));
                if excluded {
                    continue;
                }
                out.push(MatchedContentScript {
                    extension_id: ext_id.as_str(),
                    js: &script.js,
                    css: &script.css,
                    run_at: script.run_at,
                    all_frames: script.all_frames,
                });
            }
        }
        out
    }

    /// Produces a structured JSON summary for UI and DevTools inspection.
    #[must_use]
    pub fn summary_json(&self) -> Value {
        let items: Vec<Value> = self
            .extensions
            .iter()
            .map(|(id, m)| {
                let host_perms: Vec<&str> =
                    m.host_permissions.iter().map(MatchPattern::as_str).collect();
                json!({
                    "id": id,
                    "manifest_version": m.manifest_version,
                    "name": m.name,
                    "version": m.version,
                    "description": m.description,
                    "permissions": m.permissions,
                    "host_permissions": host_perms,
                    "service_worker": m.background.as_ref().and_then(|b| b.service_worker.as_deref()),
                    "default_popup": m.action.as_ref().and_then(|a| a.default_popup.as_deref()),
                    "default_title": m.action.as_ref().and_then(|a| a.default_title.as_deref()),
                    "content_script_count": m.content_scripts.len(),
                })
            })
            .collect();

        json!({
            "count": items.len(),
            "extensions": items,
        })
    }
}

fn validate_extension_id(id: &str) -> Result<(), ExtensionError> {
    if id.is_empty() || id.len() > MAX_EXTENSION_ID_BYTES {
        return Err(ExtensionError::InvalidExtensionId(id.to_owned()));
    }
    if !id
        .bytes()
        .all(|b| b.is_ascii_alphanumeric() || b == b'-' || b == b'_' || b == b'.')
    {
        return Err(ExtensionError::InvalidExtensionId(id.to_owned()));
    }
    if id.contains("..") {
        return Err(ExtensionError::InvalidExtensionId(id.to_owned()));
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    fn valid_mv3_json() -> &'static str {
        r#"{
            "manifest_version": 3,
            "name": "Zawra Reader Helper",
            "version": "1.2.3",
            "description": "Highlights articles safely",
            "permissions": ["storage", "activeTab"],
            "host_permissions": ["https://*.example.com/*"],
            "background": {
                "service_worker": "bg/service_worker.js"
            },
            "action": {
                "default_popup": "ui/popup.html",
                "default_title": "Reader Helper"
            },
            "content_scripts": [
                {
                    "matches": ["https://*.example.com/articles/*"],
                    "exclude_matches": ["https://admin.example.com/*"],
                    "js": ["scripts/content.js"],
                    "css": ["styles/reader.css"],
                    "run_at": "document_end",
                    "all_frames": true
                },
                {
                    "matches": ["<all_urls>"],
                    "js": ["scripts/idle.js"]
                }
            ]
        }"#
    }

    #[test]
    fn parses_valid_mv3_manifest() {
        let m = ExtensionManifest::parse_json(valid_mv3_json()).expect("valid MV3 manifest");
        assert_eq!(m.manifest_version, 3);
        assert_eq!(m.name, "Zawra Reader Helper");
        assert_eq!(m.version, "1.2.3");
        assert_eq!(m.description.as_deref(), Some("Highlights articles safely"));
        assert_eq!(m.permissions, vec!["storage", "activeTab"]);
        assert_eq!(m.host_permissions.len(), 1);
        assert_eq!(
            m.background.as_ref().and_then(|b| b.service_worker.as_deref()),
            Some("bg/service_worker.js")
        );
        assert_eq!(
            m.action.as_ref().and_then(|a| a.default_popup.as_deref()),
            Some("ui/popup.html")
        );
        assert_eq!(
            m.action.as_ref().and_then(|a| a.default_title.as_deref()),
            Some("Reader Helper")
        );
        assert_eq!(m.content_scripts.len(), 2);
        assert_eq!(m.content_scripts[0].run_at, RunAt::DocumentEnd);
        assert!(m.content_scripts[0].all_frames);
        assert_eq!(m.content_scripts[1].run_at, RunAt::DocumentIdle);
        assert!(!m.content_scripts[1].all_frames);
    }

    #[test]
    fn rejects_mv2_manifest() {
        let mv2 = r#"{
            "manifest_version": 2,
            "name": "Legacy",
            "version": "1.0.0"
        }"#;
        let err = ExtensionManifest::parse_json(mv2).expect_err("MV2 must be rejected");
        assert_eq!(err, ExtensionError::UnsupportedManifestVersion(2));
    }

    #[test]
    fn rejects_oversized_manifest() {
        let oversized = " ".repeat(MAX_MANIFEST_BYTES + 1);
        let err =
            ExtensionManifest::parse_json(&oversized).expect_err("oversized manifest must fail");
        assert_eq!(
            err,
            ExtensionError::ManifestTooLarge {
                len: MAX_MANIFEST_BYTES + 1,
                max: MAX_MANIFEST_BYTES,
            }
        );
    }

    #[test]
    fn rejects_path_traversal_and_absolute_paths() {
        let cases = [
            ("background", r#"{"service_worker": "../evil.js"}"#),
            ("background", r#"{"service_worker": "/etc/passwd"}"#),
            ("action", r#"{"default_popup": "ui/../../secret.html"}"#),
            ("action", r#"{"default_popup": "popup.html\u0000.png"}"#),
        ];

        for (section, obj_json) in cases {
            let manifest = format!(
                r#"{{"manifest_version": 3, "name": "Bad", "version": "1.0", "{section}": {obj_json}}}"#
            );
            let err = ExtensionManifest::parse_json(&manifest)
                .expect_err(&format!("must reject {obj_json}"));
            assert!(
                matches!(err, ExtensionError::UnsafePath { .. }),
                "expected UnsafePath, got {err:?}"
            );
        }

        let bad_cs = r#"{
            "manifest_version": 3,
            "name": "BadCS",
            "version": "1.0",
            "content_scripts": [{
                "matches": ["https://example.com/*"],
                "js": ["../evil.js"]
            }]
        }"#;
        assert!(matches!(
            ExtensionManifest::parse_json(bad_cs),
            Err(ExtensionError::UnsafePath { .. })
        ));

        let bad_css = r#"{
            "manifest_version": 3,
            "name": "BadCSS",
            "version": "1.0",
            "content_scripts": [{
                "matches": ["https://example.com/*"],
                "css": ["/etc/passwd"]
            }]
        }"#;
        assert!(matches!(
            ExtensionManifest::parse_json(bad_css),
            Err(ExtensionError::UnsafePath { .. })
        ));
    }

    #[test]
    fn enforces_collection_bounds() {
        let too_many_perms: Vec<String> = (0..=MAX_PERMISSIONS)
            .map(|i| format!(r#""perm{i}""#))
            .collect();
        let manifest = format!(
            r#"{{"manifest_version": 3, "name": "Many", "version": "1.0", "permissions": [{}]}}"#,
            too_many_perms.join(",")
        );
        assert!(matches!(
            ExtensionManifest::parse_json(&manifest),
            Err(ExtensionError::LimitExceeded {
                field: "permissions",
                ..
            })
        ));
    }

    #[test]
    fn match_pattern_all_urls_and_schemes() {
        let all = MatchPattern::parse("<all_urls>").unwrap();
        assert!(all.matches_url("https://example.com/a"));
        assert!(all.matches_url("http://example.com:8080/b?c=1#frag"));
        assert!(all.matches_url("file:///tmp/index.html"));
        assert!(!all.matches_url("javascript:alert(1)"));
        assert!(!all.matches_url("chrome://settings"));
        assert!(!all.matches_url("data:text/html,hi"));

        let http_only = MatchPattern::parse("http://example.com/*").unwrap();
        assert!(http_only.matches_url("http://example.com/foo"));
        assert!(!http_only.matches_url("https://example.com/foo"));

        let any_http = MatchPattern::parse("*://example.com/exact").unwrap();
        assert!(any_http.matches_url("http://example.com/exact"));
        assert!(any_http.matches_url("https://example.com/exact"));
        assert!(any_http.matches_url("https://example.com/exact#section"));
        assert!(!any_http.matches_url("https://example.com/exact/more"));
        assert!(!any_http.matches_url("ftp://example.com/exact"));
    }

    #[test]
    fn match_pattern_subdomain_wildcard_boundaries() {
        let pat = MatchPattern::parse("https://*.example.com/foo/*").unwrap();
        assert!(pat.matches_url("https://example.com/foo/bar"));
        assert!(pat.matches_url("https://sub.example.com/foo/bar/baz"));
        assert!(pat.matches_url("https://a.b.example.com/foo/"));
        assert!(!pat.matches_url("https://notexample.com/foo/bar"));
        assert!(!pat.matches_url("https://example.com/bar/baz"));

        let any_host = MatchPattern::parse("https://*/").unwrap();
        assert!(any_host.matches_url("https://anything.test"));
        assert!(any_host.matches_url("https://anything.test/"));
        assert!(!any_host.matches_url("https://anything.test/other"));
    }

    #[test]
    fn match_pattern_rejects_malformed_and_overlong_urls() {
        assert!(MatchPattern::parse("").is_err());
        assert!(MatchPattern::parse("javascript://*/*").is_err());
        assert!(MatchPattern::parse("https://example.com").is_err());
        assert!(MatchPattern::parse("https://a.*.example.com/*").is_err());
        assert!(MatchPattern::parse("https://*example.com/*").is_err());
        assert!(MatchPattern::parse("https:///path").is_err());

        let pat = MatchPattern::parse("<all_urls>").unwrap();
        let overlong = format!("https://example.com/{}", "a".repeat(MAX_URL_BYTES));
        assert!(!pat.matches_url(&overlong));
    }

    #[test]
    fn registry_filters_run_at_and_exclude_matches_precedence() {
        let mut reg = ExtensionRegistry::new();
        let manifest = ExtensionManifest::parse_json(valid_mv3_json()).unwrap();
        let id = reg.register_with_derived_id(manifest).unwrap();
        assert_eq!(reg.len(), 1);
        assert!(!reg.is_empty());
        assert!(reg.get(&id).is_some());

        // Matches document_end script on www.example.com/articles/42
        let end_hits =
            reg.matching_content_scripts("https://www.example.com/articles/42", RunAt::DocumentEnd);
        assert_eq!(end_hits.len(), 1);
        assert_eq!(end_hits[0].extension_id, id);
        assert_eq!(end_hits[0].js, &["scripts/content.js"]);
        assert_eq!(end_hits[0].css, &["styles/reader.css"]);

        // Excluded by https://admin.example.com/*
        let admin_hits = reg.matching_content_scripts(
            "https://admin.example.com/articles/42",
            RunAt::DocumentEnd,
        );
        assert!(admin_hits.is_empty());

        // document_start returns none
        let start_hits = reg
            .matching_content_scripts("https://www.example.com/articles/42", RunAt::DocumentStart);
        assert!(start_hits.is_empty());

        // document_idle matches <all_urls>
        let idle_hits =
            reg.matching_content_scripts("https://other.site/page", RunAt::DocumentIdle);
        assert_eq!(idle_hits.len(), 1);
        assert_eq!(idle_hits[0].js, &["scripts/idle.js"]);

        let summary = reg.summary_json();
        assert_eq!(summary["count"], 1);
        assert_eq!(summary["extensions"][0]["id"], id);
        assert_eq!(summary["extensions"][0]["content_script_count"], 2);

        // Duplicate registration rejected
        let dup = ExtensionManifest::parse_json(valid_mv3_json()).unwrap();
        assert!(matches!(
            reg.register(&id, dup),
            Err(ExtensionError::DuplicateExtensionId(_))
        ));

        assert!(reg.unregister(&id).is_some());
        assert!(reg.is_empty());
    }

    #[test]
    fn rejects_backslash_authority_confusion() {
        let good = MatchPattern::parse("https://good.com/*").unwrap();
        assert!(!good.matches_url(r"https://evil.com\@good.com/"));
        assert!(!good.matches_url(r"https://evil.com\good.com/path"));
        assert_eq!(parse_url_parts(r"https://evil.com\@good.com/"), None);
    }

    #[test]
    fn rejects_percent_encoded_path_traversal() {
        let manifest = r#"{
            "manifest_version": 3,
            "name": "PctTraversal",
            "version": "1.0",
            "background": { "service_worker": "%2e%2e%2fevil.js" }
        }"#;
        let err = ExtensionManifest::parse_json(manifest)
            .expect_err("percent-encoded traversal must be rejected");
        assert!(matches!(err, ExtensionError::UnsafePath { .. }), "{err:?}");

        assert!(matches!(
            validate_relative_path("content_scripts.js", "scripts/%2e%2e/x.js"),
            Err(ExtensionError::UnsafePath { .. })
        ));
    }

    #[test]
    fn preserves_query_on_query_only_urls() {
        let parts = parse_url_parts("https://example.com?admin=1").unwrap();
        assert_eq!(parts.0, "https");
        assert_eq!(parts.1, "example.com");
        assert_eq!(parts.2.as_ref(), "/?admin=1");

        let admin_pat = MatchPattern::parse("https://example.com/*admin=1*").unwrap();
        assert!(admin_pat.matches_url("https://example.com?admin=1"));

        let root_exact = MatchPattern::parse("https://example.com/").unwrap();
        assert!(!root_exact.matches_url("https://example.com?admin=1"));
    }

    #[test]
    fn rejects_nul_in_action_default_title() {
        let manifest = r#"{
            "manifest_version": 3,
            "name": "NulTitle",
            "version": "1.0",
            "action": { "default_title": "Good\u0000Evil" }
        }"#;
        let err = ExtensionManifest::parse_json(manifest)
            .expect_err("NUL in default_title must be rejected");
        assert!(
            matches!(err, ExtensionError::InvalidFieldValue { field: "default_title", .. }),
            "{err:?}"
        );
    }
}
