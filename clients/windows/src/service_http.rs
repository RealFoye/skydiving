//! Synchronous WinHTTP runs in the private writer or the window task worker, never the UI thread.
use crate::service::{Problem, Setup, payload, response};
use std::ffi::c_void;
use std::ptr::{null, null_mut};
use windows::Win32::Networking::WinHttp::*;
use windows::core::{PCWSTR, w};

struct Handle(*mut c_void);
impl Handle {
    fn new(handle: *mut c_void) -> Result<Self, Problem> {
        if handle.is_null() {
            Err(Problem::Network)
        } else {
            Ok(Self(handle))
        }
    }
}

impl Drop for Handle {
    fn drop(&mut self) {
        // SAFETY: each synchronous handle has one owner and children drop first.
        unsafe {
            let _ = WinHttpCloseHandle(self.0);
        }
    }
}

pub(super) fn post(setup: &Setup, instruction: &str) -> Result<String, Problem> {
    request(setup, payload(setup, instruction))
}

pub(super) fn request(setup: &Setup, data: Vec<u8>) -> Result<String, Problem> {
    setup.validate()?;
    let (host, port, path) = setup.provider.endpoint().ok_or(Problem::Invalid)?;
    let wide = |s: &str| s.encode_utf16().chain([0]).collect::<Vec<_>>();
    let host = wide(host);
    let path = wide(path);
    let flags = if setup.provider.cloud() {
        WINHTTP_FLAG_SECURE
    } else {
        WINHTTP_OPEN_REQUEST_FLAGS(0)
    };
    let network = |_| {
        if setup.provider.cloud() {
            Problem::Network
        } else {
            Problem::Local
        }
    };
    if data.len() > 3_100_000 {
        return Err(Problem::Invalid);
    }
    let mut headers = "Content-Type: application/json\r\nAccept: application/json\r\n".to_owned();
    if setup.provider.cloud() {
        headers.push_str(&format!("Authorization: Bearer {}\r\n", setup.key));
    }
    let headers: Vec<u16> = headers.encode_utf16().collect();
    // SAFETY: all buffers live through the synchronous calls, data lengths are
    // bounded before use. Only compiled host/path pairs are reachable. Use
    // the OS certificate checks. Do not forward credentials on redirects.
    unsafe {
        let session = Handle::new(WinHttpOpen(
            w!("Skydiving/18"),
            WINHTTP_ACCESS_TYPE_NO_PROXY,
            PCWSTR::null(),
            PCWSTR::null(),
            0,
        ))?;
        WinHttpSetTimeouts(session.0, 4000, 6000, 9000, 42000).map_err(network)?;
        let connection = Handle::new(WinHttpConnect(session.0, PCWSTR(host.as_ptr()), port, 0))?;
        let request = Handle::new(WinHttpOpenRequest(
            connection.0,
            w!("POST"),
            PCWSTR(path.as_ptr()),
            PCWSTR::null(),
            PCWSTR::null(),
            null(),
            flags,
        ))?;
        let disable = WINHTTP_DISABLE_COOKIES | WINHTTP_DISABLE_REDIRECTS | WINHTTP_DISABLE_AUTHENTICATION;
        WinHttpSetOption(
            Some(request.0),
            WINHTTP_OPTION_DISABLE_FEATURE,
            Some(&disable.to_ne_bytes()),
        )
        .map_err(network)?;
        WinHttpSendRequest(
            request.0,
            Some(&headers),
            Some(data.as_ptr().cast()),
            data.len() as u32,
            data.len() as u32,
            0,
        )
        .map_err(network)?;
        WinHttpReceiveResponse(request.0, null_mut()).map_err(network)?;
        let mut status = 0u32;
        let mut size = 4;
        WinHttpQueryHeaders(
            request.0,
            WINHTTP_QUERY_STATUS_CODE | WINHTTP_QUERY_FLAG_NUMBER,
            PCWSTR::null(),
            Some((&raw mut status).cast()),
            &mut size,
            null_mut(),
        )
        .map_err(network)?;
        if status != 200 {
            return response(status, &[]);
        }
        let mut result = Vec::new();
        let mut block = [0u8; 8192];
        loop {
            let mut count = 0u32;
            WinHttpReadData(request.0, block.as_mut_ptr().cast(), block.len() as u32, &mut count).map_err(network)?;
            if count == 0 {
                break;
            }
            if result.len() + count as usize > 512 * 1024 {
                return Err(Problem::Incomplete);
            }
            result.extend_from_slice(&block[..count as usize]);
        }
        response(status, &result)
    }
}
