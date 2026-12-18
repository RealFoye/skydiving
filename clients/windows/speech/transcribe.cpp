// One bounded utterance over anonymous pipes. No microphone, file output,
// command-line content, plugins, remote requests or transcription logs.
#include "whisper.h"
#include <algorithm>
#include <atomic>
#include <array>
#include <condition_variable>
#include <cstdint>
#include <cstdio>
#include <filesystem>
#include <fstream>
#include <memory>
#include <mutex>
#include <string>
#include <thread>
#include <vector>
#ifdef _WIN32
#define NOMINMAX
#include <windows.h>
#include <io.h>
#include <fcntl.h>
#endif

namespace {
constexpr size_t rate = 16000;
constexpr size_t limit = rate * 30;
constexpr size_t interval = rate * 640 / 1000;

int decode(whisper_context *ctx, const std::vector<int16_t> &wave, std::string &text, std::atomic_bool *preview = nullptr) {
    const auto n = wave.size();
    if (n < rate / 4 || n > limit) return 4;
    std::vector<float> audio;
    audio.reserve(n + rate);
    double energy = 0;
    for (const auto value : wave) {
        const float sample = value / 32768.0f;
        energy += sample * sample;
        audio.push_back(sample);
    }
    if (energy / n < 0.000001) return 4;
    audio.resize(std::max(n + rate / 4, rate * 2), 0.0f);
    auto p = whisper_full_default_params(WHISPER_SAMPLING_GREEDY);
    p.n_threads = std::clamp(std::thread::hardware_concurrency(), 1u, 6u);
    p.language = "zh";
    p.translate = false;
    p.no_context = true;
    // Short tentative windows save work. The final pass keeps the original
    // full-utterance padding and decoding settings for compatibility.
    p.audio_ctx = preview ? std::min(1500, std::max(256, int(n / 320) + 128))
                          : std::min(1500, std::max(512, int(n / 320) + 224));
    if (preview) {
        p.single_segment = true;
        p.max_tokens = static_cast<int>(n * 9 / rate) + 5;
        p.abort_callback = [](void *flag) { return static_cast<std::atomic_bool *>(flag)->load(); };
        p.abort_callback_user_data = preview;
    }
    p.no_timestamps = true;
    p.print_progress = p.print_realtime = p.print_special = p.print_timestamps = false;
    p.suppress_nst = true;
    p.temperature_inc = 0;
    p.initial_prompt = "电脑上的中文语音指令。窗口、输入框、文档、搜索、邮件、会议、活动通知。请使用简体中文和标点。";
    if (whisper_full(ctx, p, audio.data(), int(audio.size()))) return 5;
    for (int i = 0; i < whisper_full_n_segments(ctx); ++i) {
        if (whisper_full_get_segment_no_speech_prob(ctx, i) > 0.78f) continue;
        text += whisper_full_get_segment_text(ctx, i);
    }
    return text.empty() || text.size() > 8000 ? 4 : 0;
}

bool emit(const std::string &text, bool final) {
    std::string line = final ? "{\"final\":\"" : "{\"partial\":\"";
    for (const unsigned char ch : text) {
        if (ch == '"' || ch == '\\') line += '\\';
        if (ch < 32) {
            if (ch != '\n' && ch != '\r') return false;
            line += ' ';
        } else {
            line += static_cast<char>(ch);
        }
    }
    line += "\"}\n";
    return fwrite(line.data(), 1, line.size(), stdout) == line.size() && fflush(stdout) == 0;
}

// Drain the pipe even while Whisper is busy. Coalesce updates instead of
// queueing decodes on a slow CPU. Every preview replaces the whole hypothesis.
// Only a clean EOF can produce a final, always from the complete recording.
struct Input {
    std::mutex lock;
    std::condition_variable changed;
    std::vector<int16_t> wave;
    std::atomic_bool done{false};
    bool bad = false;

    void read() {
        std::array<int16_t, rate / 25> block{};
        for (;;) {
            const size_t bytes = fread(block.data(), 1, sizeof(block), stdin);
            std::lock_guard<std::mutex> guard(lock);
            bad = ferror(stdin) || bytes % 2 != 0 || wave.size() + bytes / 2 > limit;
            if (!bad) wave.insert(wave.end(), block.begin(), block.begin() + bytes / 2);
            done = bad || feof(stdin);
            changed.notify_one();
            if (done) return;
        }
    }
};

int run(whisper_context *ctx, bool stream) {
    Input input;
    input.wave.reserve(limit);
    std::thread reader([&] { input.read(); });
    size_t next = interval;
    bool writable = true;
    std::string last;
    for (;;) {
        std::unique_lock<std::mutex> guard(input.lock);
        input.changed.wait(guard, [&] {
            return input.done || (stream && writable && input.wave.size() >= next);
        });
        if (input.done) break;
        auto snapshot = input.wave;
        next = snapshot.size() + interval;
        guard.unlock();

        std::string partial;
        if (decode(ctx, snapshot, partial, &input.done) == 0 && partial != last) {
            // Reject hallucinated repetition on very short fragments. Do not
            // rewrite or truncate the final text using a preview heuristic.
            if (partial.size() > 24 + snapshot.size() * 40 / rate) continue;
            guard.lock();
            bool ended = input.done;
            guard.unlock();
            if (!ended) writable = emit(partial, false);
            last = std::move(partial);
        }
    }
    reader.join();
    if (input.bad) return 4;
    if (!writable) return 5;
    std::string final;
    const int result = decode(ctx, input.wave, final);
    if (result) return result;
    if (stream) return emit(final, true) ? 0 : 5;
    return fwrite(final.data(), 1, final.size(), stdout) == final.size() ? 0 : 5;
}
} // namespace

int main(int argc, char **argv) {
    const bool stream = argc == 2 && std::string(argv[1]) == "--stream";
    if (argc != 1 && !stream) return 2;
#ifdef _WIN32
    _setmode(_fileno(stdin), _O_BINARY);
    _setmode(_fileno(stdout), _O_BINARY);
    std::array<wchar_t, 32768> name{};
    const auto length = GetModuleFileNameW(nullptr, name.data(), name.size());
    if (!length || length >= name.size()) return 3;
    const auto exe = std::filesystem::path(name.data());
#else
    const auto exe = std::filesystem::canonical(argv[0]);
#endif
    constexpr int bytes = 190085487;
    std::ifstream model(exe.parent_path() / "ggml-small-q5_1.bin", std::ios::binary | std::ios::ate);
    if (!model || model.tellg() != bytes) return 3;
    std::vector<char> data(bytes);
    model.seekg(0);
    if (!model.read(data.data(), data.size())) return 3;
    whisper_log_set([](ggml_log_level, const char *, void *) {}, nullptr);
    auto opts = whisper_context_default_params();
    opts.use_gpu = false;
    std::unique_ptr<whisper_context, decltype(&whisper_free)> ctx(
        whisper_init_from_buffer_with_params(data.data(), data.size(), opts), whisper_free);
    if (!ctx) return 3;
    std::vector<char>().swap(data);
    return run(ctx.get(), stream);
}
