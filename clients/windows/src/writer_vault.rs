//! The save/read/delete target is scoped to a single fixed provider.
//! Never query other accounts. No credential access in the offline self-test.
use freefall_windows::service::Provider;
use windows::Win32::Security::Credentials::*;
use windows::core::{PCWSTR, PWSTR};

fn target(provider: Provider) -> Result<Vec<u16>, ()> {
    if !provider.cloud() {
        return Err(());
    }
    Ok(super::wide(&format!("Skydiving/Writer/{}", provider.label())))
}

pub fn load(provider: Provider) -> Result<String, ()> {
    let name = target(provider)?;
    let mut ptr = std::ptr::null_mut();
    // SAFETY: Windows owns the returned record until CredFree. We copy exactly
    // the stored byte count, never interpret the blob as a terminated string.
    unsafe {
        CredReadW(PCWSTR(name.as_ptr()), CRED_TYPE_GENERIC, None, &mut ptr).map_err(|_| ())?;
        let record = ptr.as_ref().ok_or(())?;
        let result = if (1..=1024).contains(&record.CredentialBlobSize) && !record.CredentialBlob.is_null() {
            String::from_utf8(
                std::slice::from_raw_parts(record.CredentialBlob, record.CredentialBlobSize as usize).to_vec(),
            )
            .map_err(|_| ())
        } else {
            Err(())
        };
        CredFree(ptr.cast());
        result
    }
}

pub fn store(provider: Provider, key: &str) -> Result<(), ()> {
    let mut name = target(provider)?;
    let mut user = super::wide("Skydiving");
    let mut bytes = key.as_bytes().to_vec();
    let record = CREDENTIALW {
        Type: CRED_TYPE_GENERIC,
        TargetName: PWSTR(name.as_mut_ptr()),
        UserName: PWSTR(user.as_mut_ptr()),
        Persist: CRED_PERSIST_LOCAL_MACHINE,
        CredentialBlobSize: bytes.len() as u32,
        CredentialBlob: bytes.as_mut_ptr(),
        ..Default::default()
    };
    // SAFETY: CredWrite copies the record. Buffers remain live for this call.
    let result = unsafe { CredWriteW(&record, 0).map_err(|_| ()) };
    bytes.fill(0);
    result
}

pub fn forget(provider: Provider) -> Result<(), ()> {
    let name = target(provider)?;
    // SAFETY: a fixed account, only after a dedicated user confirmation.
    unsafe { CredDeleteW(PCWSTR(name.as_ptr()), CRED_TYPE_GENERIC, None).map_err(|_| ()) }
}
