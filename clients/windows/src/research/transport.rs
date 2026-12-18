//! Public HTTPS only. Each transaction owns a fresh, synchronous WinHTTP
//! session and one request. No ambient browser cookies or proxy settings.
use super::{MAX_HTML, Page, Problem, Request, Step};
use std::{
    ffi::c_void,
    net::{IpAddr, Ipv4Addr, ToSocketAddrs},
    ptr::{null, null_mut},
};
use windows::{
    Win32::Networking::WinHttp::*,
    core::{PCWSTR, w},
};

const HEADERS: u32 = 32 * 1024;
const DENY: u32 =
    WINHTTP_DISABLE_AUTHENTICATION | WINHTTP_DISABLE_COOKIES | WINHTTP_DISABLE_REDIRECTS | WINHTTP_DISABLE_KEEP_ALIVE;

fn public(ip: IpAddr) -> bool {
    match ip {
        IpAddr::V4(v) => !matches!(
            v.octets(),
            [0 | 10 | 127 | 224..=255, ..]
                | [100, 64..=127, ..]
                | [169, 254, ..]
                | [172, 16..=31, ..]
                | [192, 168, ..]
                | [192, 0, 0 | 2, _]
                | [192, 31, 196, _]
                | [192, 52, 193, _]
                | [192, 88, 99, _]
                | [192, 175, 48, _]
                | [198, 18 | 19, ..]
                | [198, 51, 100, _]
                | [203, 0, 113, _]
        ),
        IpAddr::V6(v) => {
            let [a, b, ..] = v.segments();
            (0x2000..=0x3fff).contains(&a) && !matches!((a, b), (0x2001, 0..=0x1ff | 0xdb8) | (0x2002 | 0x3fff, _))
        }
    }
}

fn pin(answers: impl Iterator<Item = IpAddr>) -> Result<Ipv4Addr, Problem> {
    let mut chosen = None;
    for (i, answer) in answers.enumerate() {
        if i > 63 || !public(answer) {
            return Err(Problem::Unsafe);
        }
        if let IpAddr::V4(ip) = answer
            && chosen.is_none()
        {
            chosen = Some(ip);
        }
    }
    chosen.ok_or(Problem::Network)
}

fn headers(raw: &str) -> Result<Option<usize>, Problem> {
    if raw.contains('\0') {
        return Err(Problem::WrongPage);
    }
    let mut lines = raw.split("\r\n");
    let status = lines.next().ok_or(Problem::WrongPage)?;
    if !status.starts_with("HTTP/") || status.split_ascii_whitespace().nth(1) != Some("200") {
        return Err(Problem::WrongPage);
    }
    let mut length = None;
    let mut html = false;
    let mut encoded = false;
    let mut chunked = false;
    for line in lines {
        if line.is_empty() {
            continue;
        }
        let (name, value) = line.split_once(':').ok_or(Problem::WrongPage)?;
        if name.is_empty()
            || name
                .bytes()
                .any(|c| !c.is_ascii_alphanumeric() && c != b'-' && c != b'_')
        {
            return Err(Problem::WrongPage);
        }
        let value = value.trim().to_ascii_lowercase();
        match name.to_ascii_lowercase().as_str() {
            "content-type" => {
                let mut parts = value.split(';').map(str::trim);
                if html
                    || parts.next() != Some("text/html")
                    || parts.any(|v| !matches!(v, "charset=utf-8" | "charset=\"utf-8\"" | "charset=utf8"))
                {
                    return Err(Problem::Unsupported);
                }
                html = true;
            }
            "content-length" => {
                let n = value.parse::<usize>().map_err(|_| Problem::WrongPage)?;
                if n > MAX_HTML {
                    return Err(Problem::Limit);
                }
                if length.replace(n).is_some() || n == 0 {
                    return Err(Problem::WrongPage);
                }
            }
            "transfer-encoding" => {
                if chunked || value != "chunked" {
                    return Err(Problem::WrongPage);
                }
                chunked = true;
            }
            "content-encoding" => {
                if encoded || value != "identity" {
                    return Err(Problem::Unsupported);
                }
                encoded = true;
            }
            "location"
            | "refresh"
            | "content-disposition"
            | "www-authenticate"
            | "proxy-authenticate"
            | "content-range" => return Err(Problem::Unsafe),
            _ => {}
        }
    }
    if !html || chunked && length.is_some() {
        return Err(Problem::WrongPage);
    }
    Ok(length)
}

struct Handle(*mut c_void);
impl Handle {
    fn new(ptr: *mut c_void) -> Result<Self, Problem> {
        if ptr.is_null() {
            return Err(Problem::Network);
        }
        Ok(Self(ptr))
    }
    fn option(&self, what: u32, value: &[u8]) -> Result<(), Problem> {
        // SAFETY: this live, exclusively owned handle is synchronous.
        unsafe { WinHttpSetOption(Some(self.0), what, Some(value)) }.map_err(|_| Problem::Unavailable)
    }
    fn number(&self, what: u32, value: u32) -> Result<(), Problem> {
        self.option(what, &value.to_ne_bytes())
    }
    fn string(&self, raw_headers: bool) -> Result<String, Problem> {
        let mut data = vec![0u16; HEADERS as usize + 1];
        let mut size = (data.len() * 2) as u32;
        // SAFETY: size is in bytes, and the allocation is UTF-16 aligned.
        unsafe {
            if raw_headers {
                WinHttpQueryHeaders(
                    self.0,
                    WINHTTP_QUERY_RAW_HEADERS_CRLF,
                    PCWSTR::null(),
                    Some(data.as_mut_ptr().cast()),
                    &mut size,
                    null_mut(),
                )
            } else {
                WinHttpQueryOption(self.0, WINHTTP_OPTION_URL, Some(data.as_mut_ptr().cast()), &mut size)
            }
        }
        .map_err(|_| Problem::WrongPage)?;
        if size % 2 != 0 || size as usize > data.len() * 2 {
            return Err(Problem::Limit);
        }
        String::from_utf16(&data[..size as usize / 2])
            .map(|s| s.trim_end_matches('\0').to_owned())
            .map_err(|_| Problem::WrongPage)
    }
}

impl Drop for Handle {
    fn drop(&mut self) {
        // SAFETY: each owned handle closes once. Children close first.
        unsafe {
            let _ = WinHttpCloseHandle(self.0);
        }
    }
}

fn session() -> Result<Handle, Problem> {
    // SAFETY: create the session with NO_PROXY. No automatic discovery.
    let session = Handle::new(unsafe {
        WinHttpOpen(
            w!("Skydiving/1.0"),
            WINHTTP_ACCESS_TYPE_NO_PROXY,
            PCWSTR::null(),
            PCWSTR::null(),
            0,
        )
    })?;
    session.number(WINHTTP_OPTION_DISABLE_GLOBAL_POOLING, 1)?;
    session.number(WINHTTP_OPTION_CONNECT_RETRIES, 1)?;
    session.number(
        WINHTTP_OPTION_SECURE_PROTOCOLS,
        WINHTTP_FLAG_SECURE_PROTOCOL_TLS1_2 | WINHTTP_FLAG_SECURE_PROTOCOL_TLS1_3,
    )?;
    session.number(WINHTTP_OPTION_ENABLE_HTTP_PROTOCOL, 0)?;
    unsafe { WinHttpSetTimeouts(session.0, 2000, 3500, 3000, 4500) }.map_err(|_| Problem::Unavailable)?;
    Ok(session)
}

/// Allocate and configure handles only. A request cannot be sent here.
/// The caller retains the session and drops the request before its parent.
fn prepare(session: &Handle, host: &str, path: &str, ip: Ipv4Addr) -> Result<(Handle, Handle), Problem> {
    let wide = |s: &str| s.encode_utf16().chain([0]).collect::<Vec<_>>();
    let host = wide(host);
    let path = wide(path);
    let pinned = wide(&ip.to_string())
        .into_iter()
        .flat_map(u16::to_ne_bytes)
        .collect::<Vec<_>>();
    // SAFETY: the DNS override is numeric only. The original hostname
    // remains the HTTPS authority. Never weaken certificate verification.
    let connection = Handle::new(unsafe { WinHttpConnect(session.0, PCWSTR(host.as_ptr()), 443, 0) })?;
    let request = Handle::new(unsafe {
        WinHttpOpenRequest(
            connection.0,
            w!("GET"),
            PCWSTR(path.as_ptr()),
            w!("HTTP/1.1"),
            PCWSTR::null(),
            null(),
            WINHTTP_FLAG_SECURE | WINHTTP_FLAG_ESCAPE_DISABLE_QUERY,
        )
    })?;
    request.option(WINHTTP_OPTION_RESOLUTION_HOSTNAME, &pinned)?;
    request.number(WINHTTP_OPTION_DISABLE_FEATURE, DENY)?;
    request.number(WINHTTP_OPTION_AUTOLOGON_POLICY, WINHTTP_AUTOLOGON_SECURITY_LEVEL_HIGH)?;
    request.number(WINHTTP_OPTION_REDIRECT_POLICY, WINHTTP_OPTION_REDIRECT_POLICY_NEVER)?;
    request.number(WINHTTP_OPTION_MAX_RESPONSE_HEADER_SIZE, HEADERS)?;
    Ok((connection, request))
}

pub(super) fn get(spec: &Request, step: &Step<'_>) -> Result<Page, Problem> {
    step.check()?;
    // FQDN with a trailing dot prevents a private search suffix. Check
    // every answer, and do not allow WinHTTP a second DNS lookup by name.
    let fqdn = format!("{}.", spec.target.host);
    let ip = pin((fqdn.as_str(), 443)
        .to_socket_addrs()
        .map_err(|_| Problem::Network)?
        .map(|a| a.ip()))?;
    step.check()?;
    let session = session()?;
    let (_connection, request) = prepare(&session, &spec.target.host, &spec.path(), ip)?;
    if request.string(false)? != spec.url() {
        return Err(Problem::Unbound);
    }
    let outgoing = "Accept: text/html\r\nAccept-Encoding: identity\r\nCache-Control: no-store\r\n"
        .encode_utf16()
        .collect::<Vec<_>>();
    step.claim()?;
    // SAFETY: all buffers stay alive until their synchronous calls return.
    // No data uploads, no retry on failure, no auth or certificate prompts.
    unsafe {
        WinHttpSendRequest(request.0, Some(&outgoing), None, 0, 0, 0).map_err(|_| Problem::Network)?;
        step.check()?;
        WinHttpReceiveResponse(request.0, null_mut()).map_err(|_| Problem::Network)?;
    }
    step.check()?;
    let url = request.string(false)?;
    if url != spec.url() {
        return Err(Problem::Unbound);
    }
    let length = headers(&request.string(true)?)?;
    let mut bytes = Vec::new();
    let mut block = [0u8; 8192];
    loop {
        step.check()?;
        let mut n = 0u32;
        unsafe { WinHttpReadData(request.0, block.as_mut_ptr().cast(), block.len() as u32, &mut n) }
            .map_err(|_| Problem::Network)?;
        if n == 0 {
            break;
        }
        if bytes.len() + n as usize > MAX_HTML {
            return Err(Problem::Limit);
        }
        bytes.extend_from_slice(&block[..n as usize]);
    }
    if bytes.is_empty() || length.is_some_and(|n| bytes.len() != n) {
        return Err(Problem::WrongPage);
    }
    let body = String::from_utf8(bytes).map_err(|_| Problem::Unsupported)?;
    Ok(Page {
        request: spec.clone(),
        url,
        body,
    })
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn anonymous_session_options_are_supported_without_connecting_to_any_host() {
        // Creates only a configuration handle. No authority, connection,
        // DNS, certificate, socket or HTTP request is involved.
        let _local = session().expect("WinHTTP session options");
    }
    #[test]
    fn unsent_request_pins_a_reserved_fixture_without_resolving_or_sending() {
        // No call to get(), ToSocketAddrs or WinHttpSendRequest. Work
        // solely with the local configuration of unsent WinHTTP handles.
        let session = session().unwrap();
        let (_parent, request) = prepare(
            &session,
            "fixture.invalid",
            "/s?wd=%E7%81%AB%20X%2B",
            Ipv4Addr::new(192, 0, 2, 7),
        )
        .unwrap();
        assert_eq!(
            request.string(false).unwrap(),
            "https://fixture.invalid/s?wd=%E7%81%AB%20X%2B"
        );
    }
    #[test]
    fn every_resolved_address_must_be_public_and_the_pin_must_be_v4() {
        let v4 = "8.8.8.8".parse().unwrap();
        let v6 = "2606:4700:4700::1111".parse().unwrap();
        assert_eq!(pin([v6, v4].into_iter()).unwrap().to_string(), "8.8.8.8");
        assert!(pin([v6].into_iter()).is_err());
        for private in [
            "127.0.0.1",
            "192.168.0.1",
            "10.99.0.2",
            "0.0.0.0",
            "169.254.169.254",
            "172.31.5.9",
            "100.64.0.1",
            "198.18.0.1",
            "192.0.2.1",
            "203.0.113.10",
            "224.1.2.3",
            "240.0.0.1",
            "::",
            "::1",
            "::ffff:127.0.0.1",
            "64:ff9b::1",
            "2001:db8::1",
            "fe80::1",
            "fc00::1",
        ] {
            assert_eq!(
                pin([v4, private.parse().unwrap()].into_iter()),
                Err(Problem::Unsafe),
                "{private}"
            );
        }
    }
    #[test]
    fn downloads_redirects_auth_compression_and_unbounded_payloads_fail_closed() {
        let head = "HTTP/1.1 200 OK\r\nContent-Type: text/html; charset=UTF-8\r\n";
        assert_eq!(headers(&format!("{head}Content-Length: 123\r\n")), Ok(Some(123)));
        assert_eq!(headers(&format!("{head}Transfer-Encoding: chunked\r\n")), Ok(None));
        for extra in [
            "Content-Disposition: attachment",
            "Content-Encoding: gzip",
            "Content-Range: bytes=0-1",
            "Refresh: 1",
            "Location: https://www.baidu.com",
            "WWW-Authenticate: Basic",
            "Content-Type: text/html",
            "Content-Length: 999999",
            "Content-Length: 4\r\nContent-Length: 4",
            "Transfer-Encoding: chunked\r\nContent-Length: 1",
            "Content-Length: -3",
        ] {
            assert!(headers(&format!("{head}{extra}\r\n")).is_err(), "{extra}");
        }
        for bad in ["302 Found", "401 Unauthorized", "429 Too Many Requests", "500 Error"] {
            assert!(headers(&head.replace("200 OK", bad)).is_err());
        }
        assert!(headers(&head.replace("UTF-8", "GBK")).is_err());
        assert!(headers(&head.replace("text/html", "application/javascript")).is_err());
        assert!(headers("HTTP/1.1 200 OK\r\n").is_err());
    }
}
