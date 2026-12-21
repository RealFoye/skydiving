//! The worker owns the wave device. No callback or global keyboard hook.
use super::*;
use freefall_windows::speech::{self, Failure, Job, Notice, Stage, Trigger};
use std::io::{Read, Write};
use std::os::windows::fs::MetadataExt;
use std::os::windows::process::CommandExt;
use std::path::{Path, PathBuf};
use std::process::Stdio;
use std::sync::{atomic::Ordering, mpsc};
use windows::Win32::Media::Audio::*;
use windows::Win32::System::SystemInformation::{IMAGE_FILE_MACHINE, IMAGE_FILE_MACHINE_ARM64};
use windows::Win32::System::Threading::{GetCurrentProcess, IsWow64Process2};
use windows::Win32::UI::Controls::{EM_REPLACESEL, EM_SETSEL};
use windows::Win32::UI::Input::KeyboardAndMouse::GetAsyncKeyState;

fn native_arm64() -> bool {
    let (mut process, mut native) = (IMAGE_FILE_MACHINE::default(), IMAGE_FILE_MACHINE::default());
    // SAFETY: pseudo-handle for this process and two separate live outputs.
    let detected = unsafe { IsWow64Process2(GetCurrentProcess(), &mut process, Some(&mut native)) };
    detected.is_ok() && native == IMAGE_FILE_MACHINE_ARM64
}

fn helper_path(app: &Path, arm64: bool, available: impl FnOnce(&Path) -> bool) -> PathBuf {
    let arm = app.with_file_name("Speech-arm64.exe");
    if arm64 && available(&arm) {
        arm
    } else {
        app.with_file_name("Speech.exe")
    }
}

fn start_speech(stream: bool) -> Result<std::process::Child, Failure> {
    let app = std::env::current_exe().map_err(|_| Failure::Missing)?;
    let program = helper_path(&app, native_arm64(), |path| {
        const REPARSE_POINT: u32 = 0x400;
        path.symlink_metadata()
            .is_ok_and(|m| m.is_file() && m.file_attributes() & REPARSE_POINT == 0)
    });
    let spawn = |file: &Path| {
        let mut command = Command::new(file);
        if stream {
            command.arg("--stream");
        }
        command
            .creation_flags(0x08000000)
            .stdin(Stdio::piped())
            .stdout(Stdio::piped())
            .stderr(Stdio::null())
            .spawn()
    };
    // Only retry a missing/incompatible optional executable before any audio
    // has been submitted. Never run two decoders for the same stream.
    let fallback = app.with_file_name("Speech.exe");
    match spawn(&program) {
        Ok(child) => Ok(child),
        Err(e) if program != fallback && matches!(e.raw_os_error(), Some(2 | 193 | 216)) => {
            spawn(&fallback).map_err(|_| Failure::Missing)
        }
        Err(_) => Err(Failure::Missing),
    }
}

fn held(trigger: Trigger) -> bool {
    trigger.down(|key| unsafe { GetAsyncKeyState(key as i32) < 0 })
}
fn cancelled(cancel: &AtomicBool) -> bool {
    cancel.load(Ordering::Acquire) || unsafe { GetAsyncKeyState(VK_ESCAPE.0 as i32) < 0 }
}

// The device rotates through short buffers. Only read a buffer after
// WHDR_DONE, or after an explicit reset and successful unprepare.
const BLOCK: usize = speech::RATE * 2 / 10;
const SLOTS: usize = 10;
#[repr(C, align(8))]
struct Slot {
    header: WAVEHDR,
    data: [u8; BLOCK],
}

fn capture(
    trigger: Trigger,
    cancel: &AtomicBool,
    tx: &mpsc::Sender<Notice>,
    stream: &Decoder,
) -> Result<Vec<u8>, Failure> {
    if !held(trigger) || cancelled(cancel) {
        return Err(Failure::Cancelled);
    }
    let mut slots: Box<[Slot]> = (0..SLOTS)
        .map(|_| Slot {
            header: WAVEHDR::default(),
            data: [0; BLOCK],
        })
        .collect();
    let mut pcm = Vec::with_capacity(speech::RATE * 2 * speech::LIMIT);
    let mut push = |chunk: &[u8]| -> Result<(), Failure> {
        if chunk.len() % 2 != 0 || pcm.len() + chunk.len() > speech::RATE * 2 * speech::LIMIT {
            return Err(Failure::Timeout);
        }
        if !chunk.is_empty() {
            pcm.extend_from_slice(chunk);
            stream.send(chunk);
        }
        Ok(())
    };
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
    let mut prepared = 0;
    let mut next = 0;
    // SAFETY: no callback. Slots never move, and we reclaim every prepared
    // header before dropping storage. Unreleased memory stays with the driver.
    unsafe {
        if waveInOpen(Some(&mut device), WAVE_MAPPER, &format, None, None, CALLBACK_NULL) != 0 {
            return Err(Failure::Device);
        }
        let base = slots.as_mut_ptr();
        let result = (|| {
            for i in 0..SLOTS {
                let slot = base.add(i);
                let hdr = std::ptr::addr_of_mut!((*slot).header);
                (*hdr).lpData = windows::core::PSTR(std::ptr::addr_of_mut!((*slot).data).cast());
                (*hdr).dwBufferLength = BLOCK as _;
                if waveInPrepareHeader(device, hdr, size) != 0 {
                    return Err(Failure::Device);
                }
                prepared += 1;
                if waveInAddBuffer(device, hdr, size) != 0 {
                    return Err(Failure::Device);
                }
            }
            if cancelled(cancel) || !held(trigger) {
                return Err(Failure::Cancelled);
            }
            if waveInStart(device) != 0 {
                return Err(Failure::Device);
            }
            let start = Instant::now();
            let _ = tx.send(Notice::Stage(Stage::Listening));
            while held(trigger) && !cancelled(cancel) {
                if start.elapsed() >= Duration::from_secs(speech::LIMIT as u64) {
                    return Err(Failure::Timeout);
                }
                let slot = base.add(next);
                let hdr = std::ptr::addr_of_mut!((*slot).header);
                // Slot is 8-aligned. dwFlags sits at offset 24 on x64.
                let flags = std::ptr::addr_of!((*hdr).dwFlags).read_volatile();
                if flags & WHDR_DONE == 0 {
                    std::thread::sleep(Duration::from_millis(10));
                    continue;
                }
                if (*hdr).dwBytesRecorded as usize != BLOCK {
                    return Err(Failure::Device);
                }
                push(&(*slot).data)?;
                (*hdr).dwBytesRecorded = 0;
                if waveInAddBuffer(device, hdr, size) != 0 {
                    return Err(Failure::Device);
                }
                next = (next + 1) % SLOTS;
            }
            if cancelled(cancel) {
                Err(Failure::Cancelled)
            } else {
                Ok(())
            }
        })();
        let reset = waveInReset(device);
        let mut released = true;
        for i in 0..prepared {
            released &= waveInUnprepareHeader(device, std::ptr::addr_of_mut!((*base.add(i)).header), size) == 0;
        }
        let closed = waveInClose(device);
        if !released {
            std::mem::forget(slots);
            return Err(Failure::Device);
        }
        result?;
        if reset != 0 || closed != 0 {
            return Err(Failure::Device);
        }
    }
    for i in 0..SLOTS {
        let slot = &slots[(next + i) % SLOTS];
        push(
            slot.data
                .get(..slot.header.dwBytesRecorded as usize)
                .ok_or(Failure::Device)?,
        )?;
    }
    if !speech::audible(&pcm) {
        return Err(Failure::Nothing);
    }
    Ok(pcm)
}

// Pipe IO must not stall the device thread. At most LIMIT seconds of PCM
// can be queued. Dropping a recording closes both pipes and reaps the helper.
struct Decoder {
    child: std::process::Child,
    input: Option<mpsc::Sender<Vec<u8>>>,
    written: mpsc::Receiver<bool>,
    output: mpsc::Receiver<Result<String, Failure>>,
}

impl Drop for Decoder {
    fn drop(&mut self) {
        self.input.take();
        if self.child.try_wait().ok().flatten().is_none() {
            let _ = self.child.kill();
            let _ = self.child.wait();
        }
    }
}

impl Decoder {
    fn new(notices: &mpsc::Sender<Notice>) -> Result<Self, Failure> {
        let mut child = start_speech(true)?;
        let mut stdin = child.stdin.take().ok_or(Failure::Decode)?;
        let stdout = child.stdout.take().ok_or(Failure::Decode)?;
        let (input, audio) = mpsc::channel::<Vec<u8>>();
        let (write_result, written) = mpsc::channel();
        let (decoded, output) = mpsc::channel();
        let this = Self {
            child,
            input: Some(input),
            written,
            output,
        };
        std::thread::Builder::new()
            .name("speech-input".into())
            .spawn(move || {
                let ok = audio.iter().all(|part| stdin.write_all(&part).is_ok());
                drop(stdin);
                let _ = write_result.send(ok);
            })
            .map_err(|_| Failure::Device)?;
        let tx = notices.clone();
        std::thread::Builder::new()
            .name("speech-preview".into())
            .spawn(move || {
                let result = speech::read_stream(std::io::BufReader::new(stdout), |s| {
                    let _ = tx.send(Notice::Partial(s));
                });
                let _ = decoded.send(result);
            })
            .map_err(|_| Failure::Device)?;
        Ok(this)
    }

    fn send(&self, bytes: &[u8]) {
        if let Some(tx) = &self.input {
            let _ = tx.send(bytes.to_vec());
        }
    }

    fn finish(mut self, bytes: Vec<u8>, cancel: &AtomicBool) -> Result<String, Failure> {
        self.input.take();
        let start = Instant::now();
        loop {
            if cancelled(cancel) {
                return Err(Failure::Cancelled);
            }
            if start.elapsed() > speech::DEADLINE {
                return Err(Failure::Timeout);
            }
            if let Some(exit) = self.child.try_wait().map_err(|_| Failure::Decode)? {
                return match exit.code() {
                    Some(0) if self.written.recv_timeout(Duration::from_secs(1)) == Ok(true) => self
                        .output
                        .recv_timeout(Duration::from_secs(1))
                        .map_err(|_| Failure::Decode)?,
                    // The original helper explicitly rejects extra arguments.
                    // Only that version may retry locally in one-shot mode.
                    Some(2) => decode(bytes, cancel),
                    Some(3) => Err(Failure::Missing),
                    Some(4) => Err(Failure::Nothing),
                    _ => Err(Failure::Decode),
                };
            }
            std::thread::sleep(Duration::from_millis(15));
        }
    }
}

// Two anonymous pipes. No model service, console, temporary WAV or command-line content.
pub(super) fn decode(pcm: Vec<u8>, cancel: &AtomicBool) -> Result<String, Failure> {
    let mut child = start_speech(false)?;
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
        Stage::Review => tr("即将执行 · Esc 取消", "Sending · Esc cancels"),
    }
}

pub(super) fn reply_line(automatic: bool) -> &'static str {
    if automatic {
        tr("即将回答 · Esc 取消", "Replying · Esc cancels")
    } else {
        tr("需手动核对", "Check reply first")
    }
}
impl Window {
    // Keep admission separate from opening a device, including for offline
    // tests of a held hotkey while a task needs a reply.
    pub(super) fn prepare_voice(&mut self, pressed: impl FnOnce() -> bool) -> bool {
        if self.scope.open
            || self.desktop.parallel()
            || self.recording
            || (self.settings && !self.folded)
            || self.voice.is_some()
            || !pressed()
        {
            return false;
        }
        // A folded settings page used to disable the visible microphone.
        // Leave the hidden form intact. Never submit keys from that form.
        if self.settings {
            self.page(false);
        }
        if self.editor.busy() {
            self.stop();
        }
        self.steer_voice = self.steer_voice_ticket();
        if self.steering_in_progress() && self.steer_voice.is_none() {
            self.status(tr(
                "请等待原任务停止后，再按住说话。",
                "Wait for the old task to stop before dictating.",
            ));
            return false;
        }
        if self.steer_voice.is_some() && (self.folded || unsafe { GetForegroundWindow() } != self.h) {
            self.steer_voice = None;
            self.end_desktop();
            return false;
        }
        if self.desktop.busy() && self.steer_voice.is_none() {
            // A global hotkey still fires with the Talk button hidden.
            // The pending reply belongs only to its own task and ticket.
            if !self.desktop.interrupt_for_voice() {
                self.status(tr(
                    "请在答框输入或用「按住回答」。快捷键不会代你回答。",
                    "Type or use Hold to reply. The shortcut cannot answer a question.",
                ));
                return false;
            }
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
        true
    }

    pub(super) fn begin_voice(&mut self, trigger: Trigger) {
        if !self.prepare_voice(|| held(trigger)) {
            return;
        }
        self.start_voice(trigger);
    }

    /// Called only on a fresh mouse press on the question's own button.
    pub(super) fn begin_reply_voice(&mut self) {
        if held(Trigger::Button) && self.prepare_reply_voice() {
            self.start_voice(Trigger::Button);
        }
    }

    fn start_voice(&mut self, trigger: Trigger) {
        self.clear_mark();
        self.voice = Job::start(text(self.speech_field()), move |cancel, tx| {
            let stream = Decoder::new(tx)?;
            let pcm = capture(trigger, cancel, tx, &stream)?;
            if cancelled(cancel) {
                return Err(Failure::Cancelled);
            }
            let _ = tx.send(Notice::Stage(Stage::Decoding));
            stream.finish(pcm, cancel)
        })
        .ok();
        if self.voice.is_none() {
            self.finish_voice(Err(Failure::Device));
            return;
        }
        self.caption.begin_for(self.reply_voice.is_some());
        unsafe {
            let _ = SetTimer(Some(self.h), 2, 16, None);
        }
        self.attach_caption();
        self.status(line(Stage::Opening));
        self.refresh();
    }

    fn speech_field(&self) -> HWND {
        self.child(if self.steer_voice.is_some() || self.reply_voice.is_some() {
            desk::steer::DELTA
        } else {
            REQUEST
        })
    }

    fn attach_caption(&self) {
        self.caption.attach(if self.folded {
            self.float.handle()
        } else {
            self.speech_field()
        });
    }

    pub(super) fn caption_action(&mut self, id: usize, ticket: isize) {
        if !self.caption.current(ticket) || self.voice.is_none() {
            return;
        }
        if id == caption::CANCEL {
            if self.reply_voice.is_some() {
                self.finish_voice(Err(Failure::Cancelled));
            } else {
                self.cancel_current();
            }
        } else if id == caption::EDIT {
            if let Some(words) = self.voice.as_mut().and_then(Job::accept) {
                let in_task = self.steer_voice.is_some() || self.reply_voice.is_some();
                self.finish_voice(Ok(words));
                if !in_task {
                    self.fold(false);
                }
            }
        }
    }

    pub(super) fn collect_voice(&mut self) {
        if self.voice.is_none() {
            return;
        }
        if self.reply_voice.is_some() {
            if !self.reply_live() {
                self.finish_voice(Err(Failure::Changed));
                return;
            }
            if let Some((action, ticket)) = self.caption.reply_interrupt() {
                self.caption_action(action, ticket);
                return;
            }
        }
        // A correction belongs only to this foreground review. Check before
        // placing the topmost window and before consuming a queued partial.
        if self.steer_voice.is_some()
            && (self.steer_voice != self.steer_voice_ticket() || unsafe { GetForegroundWindow() } != self.h)
        {
            self.end_desktop();
            return;
        }
        // The explicit self-test uses hidden windows and never polls real input.
        if unsafe {
            (IsWindowVisible(self.h).as_bool() || IsWindowVisible(self.float.handle()).as_bool())
                && GetAsyncKeyState(VK_ESCAPE.0 as i32) < 0
        } {
            self.reply_escape(true);
            return;
        }
        self.attach_caption();
        if self.reply_voice.is_some()
            && self
                .caption
                .reply_elapsed(None)
                .is_some_and(|time| time < speech::PREVIEW)
        {
            return;
        }
        if let Some(note) = self.voice.as_mut().and_then(Job::poll) {
            match note {
                Notice::Stage(stage) => {
                    self.status(line(stage));
                    self.caption.update(stage, None);
                    self.update_float();
                }
                Notice::Partial(words) => self.caption.update(Stage::Listening, Some(words)),
                Notice::Review(words) => {
                    if self.reply_voice.is_some() {
                        let automatic = self.can_preview_answer(&words);
                        self.status(reply_line(automatic));
                        self.caption.review_reply(words, automatic);
                    } else {
                        self.status(line(Stage::Review));
                        self.caption.update(Stage::Review, Some(words));
                    }
                    self.update_float();
                }
                Notice::Done(r) => self.complete_dictation(r),
            }
        }
    }

    /// Act on a dictated request as if its button were pressed: the desktop
    /// task on the desktop page, a draft on the writing page.
    pub(super) fn complete_dictation(&mut self, result: Result<String, Failure>) {
        self.complete_dictation_with(result, Self::action);
    }

    pub(super) fn complete_dictation_with(
        &mut self,
        result: Result<String, Failure>,
        dispatch: impl FnOnce(&mut Self, usize),
    ) {
        if self.reply_voice.is_some() {
            self.finish_spoken_reply(result, true);
            return;
        }
        // Esc during the short preview and corrections must never run a task.
        if !self.finish_voice(result) {
            return;
        }
        self.float_note = None;
        let line = text(self.child(REQUEST));
        let open = freefall_windows::desktop::route::spoken_window_request(&line);
        if open && !self.desktop.open {
            // change_panel swaps the writer and desktop input fields.
            self.change_panel();
            set(self.child(REQUEST), &line);
        }
        if open && self.folded {
            // Launch review is owned by the foreground window. Never silently
            // lose that review or send the request to the document writer.
            self.fold(false);
        }
        dispatch(self, if self.desktop.open { REVIEW } else { GENERATE });
        if self.folded && !self.desktop.busy() && !self.editor.busy() {
            self.float_note = Some(tr("请打开查看", "Open for details"));
            self.refresh();
        }
    }

    pub(super) fn close_voice(&mut self) -> Option<Job> {
        unsafe {
            let _ = KillTimer(Some(self.h), 2);
        }
        self.caption.clear();
        self.voice.take()
    }

    /// True when a request (not a correction or reply) was placed in its field.
    pub(super) fn finish_voice(&mut self, mut result: Result<String, Failure>) -> bool {
        if self.reply_voice.is_some() {
            self.finish_spoken_reply(result, false);
            return false;
        }
        let field = self.speech_field();
        let ticket = self.steer_voice.take();
        if let Some(job) = self.close_voice() {
            if result.is_ok() && job.original != text(field) {
                result = Err(Failure::Changed);
            }
        }
        if ticket.is_some()
            && (ticket != self.steer_voice_ticket()
                || result
                    .as_ref()
                    .is_ok_and(|s| s.chars().count() > 1800 || !freefall_windows::desktop::clean(s)))
        {
            result = Err(Failure::Changed);
        }
        let placed = result.is_ok() && ticket.is_none();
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
                        "已填入识别结果。Ctrl+Z 可撤销。",
                        "Dictation entered. Ctrl+Z undoes it.",
                    ),
                    tr("请打开查看", "Open for details"),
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
                    match f {
                        Failure::Cancelled => tr("已取消", "Cancelled"),
                        Failure::Device => tr("麦克风不可用", "Mic unavailable"),
                        Failure::Missing => tr("缺少语音组件", "Missing speech files"),
                        Failure::Nothing => tr("没听清，请按住说话", "Hold and speak"),
                        Failure::Timeout => tr("识别超时", "Speech timeout"),
                        Failure::Decode => tr("语音识别失败", "Speech failed"),
                        Failure::Changed => tr("输入已修改", "Input changed"),
                    },
                )
            }
        };
        if ticket.is_none() {
            self.float_note = Some(short);
        }
        self.status(msg);
        self.refresh();
        placed
    }
}

#[cfg(test)]
mod helper_tests {
    use super::*;

    #[test]
    fn prefer_only_the_native_sibling_and_keep_existing_installations_working() {
        let app = Path::new(r"local build\Skydiving.exe");
        let ordinary = app.with_file_name("Speech.exe");
        let arm = app.with_file_name("Speech-arm64.exe");
        assert_eq!(helper_path(app, false, |_| panic!("unexpected ARM probe")), ordinary);
        assert_eq!(helper_path(app, true, |_| false), ordinary);
        assert_eq!(helper_path(app, true, |p| p == arm), arm);
    }

    #[test]
    fn report_native_architecture_for_offline_build_checks() {
        let native = native_arm64();
        if cfg!(target_arch = "aarch64") {
            assert!(native);
        }
        let selected = helper_path(Path::new("Skydiving.exe"), native, |_| true);
        assert_eq!(
            selected,
            Path::new(if native { "Speech-arm64.exe" } else { "Speech.exe" })
        );
        println!(
            "Speech helper on this host with both variants installed: {}",
            selected.display()
        );
    }
}
