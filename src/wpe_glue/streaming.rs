//! HTTP/1.1 Response Header Parsing
//!
//! Parses leading HTTP/1.1 status lines and response headers from a raw byte
//! buffer to expose status code, Content-Length, Content-Type, Location, and
//! the body byte offset past `\r\n\r\n`.

// ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━
// HTTP/1.1 Response Parser
// ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━

/// Parsed summary of an HTTP/1.1 response header block.
#[derive(Debug, Default)]
pub struct HttpResponseHead {
    pub status_code: u16,
    pub content_length: Option<usize>,
    pub content_type: Option<String>,
    pub location: Option<String>, // for redirects
    pub header_end: usize,        // byte offset where headers end (past \r\n\r\n)
}

/// Parse the leading HTTP/1.1 status line + headers from a raw byte slice.
///
/// Returns `None` if the header block is incomplete (not all bytes received yet).
pub fn parse_http_head(buf: &[u8]) -> Option<HttpResponseHead> {
    // Locate \r\n\r\n
    let header_end = buf.windows(4).position(|w| w == b"\r\n\r\n")? + 4;
    let header_block = std::str::from_utf8(&buf[..header_end]).ok()?;

    let mut lines = header_block.lines();

    // Parse status line: "HTTP/1.1 200 OK"
    let status_line = lines.next()?;
    let status_code: u16 = status_line.split_whitespace().nth(1)?.parse().ok()?;

    let mut result = HttpResponseHead {
        status_code,
        header_end,
        ..Default::default()
    };

    for line in lines {
        let line = line.trim();
        if line.is_empty() {
            break;
        }
        if let Some(colon) = line.find(':') {
            let name = line[..colon].trim().to_ascii_lowercase();
            let value = line[colon + 1..].trim();
            match name.as_str() {
                "content-length" => {
                    result.content_length = value.parse().ok();
                }
                "content-type" => {
                    result.content_type = Some(value.to_string());
                }
                "location" => {
                    result.location = Some(value.to_string());
                }
                _ => {}
            }
        }
    }

    Some(result)
}
