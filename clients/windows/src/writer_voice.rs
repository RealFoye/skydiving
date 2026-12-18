//! The worker owns the wave device. No callback or global keyboard hook.
use super::*;
use freefall_windows::speech::{self, Failure, Job, Notice, Stage, Trigger};
use std::io::{Read, Write};
use std::os::windows::process::CommandExt;
use std::process::Stdio;
use std::sync::{atomic::Ordering, mpsc};
use windows::Win32::Media::Audio::*;
use windows::Win32::UI::Controls::{EM_REPLACESEL, EM_SETSEL};
use windows::Win32::UI::Input::KeyboardAndMouse::GetAsyncKeyState;

fn held(trigger: Trigger) -> bool {
    trigger.down(|key| unsafe { GetAsyncKeyState(key as i32) < 0 })
}
fn cancelled(cancel: &AtomicBool) -> bool {
    cancel.load(Ordering::Acquire) || unsafe { GetAsyncKeyState(VK_ESCAPE.0 as i32) < 0 }
}

fn capture(trigger: Trigger, cancel: &AtomicBool, tx: &mpsc::Sender<Notice>) -> Result<Vec<u8>, Failure> {
    if !held(trigger) || cancelled(cancel) {
        return Err(Failure::Cancelled);
    }
    let mut bytes = vec![0u8; speech::RATE * 2 * speech::LIMIT];
    let mut header = Box::new(WAVEHDR {
        lpData: windows::core::PSTR(bytes.as_mut_ptr()),
        dwBufferLength: bytes.len() as _,
        ..Default::default()
    });
    let hdr = std::ptr::from_mut(&mut *header);
    let format = WAVEFORMATEX {
        wFormatTag: WAVE_FORMAT_PCM as _,
        nChannels: 1,
        nSamplesPerSec: speech::RATE as _,
        nAvgBytesPerSec: (speech::RATE * 2) as _,
        nBlockAlign: 2,
        wBitsPerSample: 16,
        cbSize: 0,
    };
    let mut device = HWAVEIN::default();
    let size = size_of::<WAVEHDR>() as u32;
    // SAFETY: no callback. A stable heap header and buffer outlive reset and
    // unprepare. Never access either while they belong to the driver.
    unsafe {
        if waveInOpen(Some(&mut device), WAVE_MAPPER, &format, None, None, CALLBACK_NULL) != 0 {
            return Err(Failure::Device);
        }
        if waveInPrepareHeader(device, hdr, size) != 0 {
            waveInClose(device);
            return Err(Failure::Device);
        }
        let result = if cancelled(cancel) || !held(trigger) {
            Err(Failure::Cancelled)
        } else if waveInAddBuffer(device, hdr, size) != 0 || waveInStart(device) != 0 {
            Err(Failure::Device)
        } else {
            let start = Instant::now();
            let _ = tx.send(Notice::Stage(Stage::Listening));
            while !cancelled(cancel) && held(trigger) && start.elapsed() < Duration::from_secs(speech::LIMIT as u64) {
                std::thread::sleep(Duration::from_millis(12));
            }
            if cancelled(cancel) {
                Err(Failure::Cancelled)
            } else {
                Ok(())
            }
        };
        let reset = waveInReset(device);
        let released = waveInUnprepareHeader(device, hdr, size);
        let closed = waveInClose(device);
        if released != 0 {
            // A broken driver can still have pointers to both allocations.
            std::mem::forget(header);
            std::mem::forget(bytes);
            return Err(Failure::Device);
        }
        result?;
        if reset != 0 || closed != 0 {
            return Err(Failure::Device);
        }
        bytes.truncate(header.dwBytesRecorded as usize);
    }
    if !speech::audible(&bytes) {
        return Err(Failure::Nothing);
    }
    Ok(bytes)
}

// Two anonymous pipes. No model service, console, temporary WAV or command-line content.
pub(super) fn decode(pcm: Vec<u8>, cancel: &AtomicBool) -> Result<String, Failure> {
    let program = std::env::current_exe()
        .map_err(|_| Failure::Missing)?
        .with_file_name("Speech.exe");
    let mut child = Command::new(program)
        .creation_flags(0x08000000)
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .stderr(Stdio::null())
        .spawn()
        .map_err(|_| Failure::Missing)?;
    let mut input = child.stdin.take().unwrap();
    let output = child.stdout.take().unwrap();
    let (tx, rx) = mpsc::channel();
    let start = Instant::now();
    let io = std::thread::Builder::new().spawn(move || {
        let written = input.write_all(&pcm).is_ok();
        drop(input);
        let mut buf = Vec::new();
        let ok = output.take(8001).read_to_end(&mut buf).is_ok();
        let _ = tx.send((written && ok, buf));
    });
    let result = loop {
        if io.is_err() {
            break Err(Failure::Decode);
        }
        if cancel.load(Ordering::Acquire) {
            break Err(Failure::Cancelled);
        }
        if start.elapsed() > speech::DEADLINE {
            break Err(Failure::Timeout);
        }
        match child.try_wait() {
            Ok(Some(exit)) => {
                break match exit.code() {
                    Some(0) => match rx.recv_timeout(Duration::from_secs(1)) {
                        Ok((true, buf)) if buf.len() <= 8000 => speech::transcript(&buf),
                        _ => Err(Failure::Decode),
                    },
                    Some(3) => Err(Failure::Missing),
                    Some(4) => Err(Failure::Nothing),
                    _ => Err(Failure::Decode),
                };
            }
            Err(_) => break Err(Failure::Decode),
            _ => std::thread::sleep(Duration::from_millis(25)),
        }
    };
    if result.is_err() {
        let _ = child.kill();
        let _ = child.wait();
    }
    result
}

pub(super) fn line(stage: Stage) -> &'static str {
    match stage {
        Stage::Opening => tr("正在打开麦克风…", "Opening mic…"),
        Stage::Listening => tr("正在听 · 松开结束", "Listening · release"),
        Stage::Decoding => tr("正在本机识别…", "Transcribing…"),
    }
}
impl Window {
    pub(super) fn begin_voice(&mut self, trigger: Trigger) {
        if self.recording || self.settings || self.voice.is_some() || !held(trigger) {
            return;
        }
        if self.editor.busy() {
            self.stop();
        }
        if self.desktop.busy() {
            self.end_desktop();
            let earlier = text(self.child(HELP));
            set(
                self.child(HELP),
                &format!(
                    "{}\r\n{}",
                    tr(
                        "已中断。已提交的操作无法撤销，请核对后再开始。",
                        "Interrupted. Check prior actions before restarting."
                    ),
                    earlier
                ),
            );
        }
        self.clear_mark();
        self.voice = Job::start(text(self.child(REQUEST)), move |cancel, tx| {
            let pcm = capture(trigger, cancel, tx)?;
            if cancelled(cancel) {
                return Err(Failure::Cancelled);
            }
            let _ = tx.send(Notice::Stage(Stage::Decoding));
            decode(pcm, cancel)
        })
        .ok();
        if self.voice.is_none() {
            self.finish_voice(Err(Failure::Device));
            return;
        }
        self.status(line(Stage::Opening));
        self.refresh();
    }

    pub(super) fn collect_voice(&mut self) {
        if let Some(note) = self.voice.as_mut().and_then(Job::poll) {
            match note {
                Notice::Stage(stage) => {
                    self.status(line(stage));
                    self.update_float();
                }
                Notice::Done(r) => self.finish_voice(r),
            }
        }
    }

    pub(super) fn finish_voice(&mut self, mut result: Result<String, Failure>) {
        let field = self.child(REQUEST);
        if let Some(job) = self.voice.take() {
            if result.is_ok() && job.original != text(field) {
                result = Err(Failure::Changed);
            }
        }
        let (msg, short) = match result {
            Ok(s) => {
                let buf = wide(&s);
                unsafe {
                    SendMessageW(field, EM_SETSEL, Some(WPARAM(0)), Some(LPARAM(-1)));
                    SendMessageW(
                        field,
                        EM_REPLACESEL,
                        Some(WPARAM(1)),
                        Some(LPARAM(buf.as_ptr() as isize)),
                    );
                }
                if text(field) != s {
                    return self.finish_voice(Err(Failure::Decode));
                }
                (
                    tr(
                        "已填入中文，请校对后再操作。Ctrl+Z 可撤销。",
                        "Review the request before acting. Ctrl+Z undoes dictation.",
                    ),
                    tr("请打开校对", "Open to review"),
                )
            }
            Err(f) => {
                let msg = match f {
                    Failure::Device => tr(
                        "麦克风不可用。请检查设备和 Windows 麦克风隐私设置。",
                        "Check your microphone and Windows microphone privacy settings.",
                    ),
                    Failure::Missing => tr(
                        "缺少本地语音文件。请完整解压试用包。",
                        "Speech files missing. Extract the complete package.",
                    ),
                    Failure::Nothing => tr(
                        "没听清。看到正在听后再说，松开结束。",
                        "No clear speech. Wait for Listening, speak, then release.",
                    ),
                    Failure::Timeout => tr("语音识别超时，请缩短指令。", "Speech timed out. Try a shorter phrase."),
                    Failure::Cancelled => tr("语音已取消。", "Voice cancelled."),
                    Failure::Decode => tr("识别失败，请重试或打字。", "Recognition failed. Retry or type."),
                    Failure::Changed => tr(
                        "你正在修改输入，已保留手写的内容。",
                        "Request changed. Kept your edits.",
                    ),
                };
                (
                    msg,
                    if f == Failure::Cancelled {
                        tr("已取消", "Cancelled")
                    } else {
                        tr("请打开查看", "Open for details")
                    },
                )
            }
        };
        self.float_note = Some(short);
        self.status(msg);
        self.refresh();
    }
}
