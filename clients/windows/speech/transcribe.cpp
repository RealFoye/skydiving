// One bounded utterance over anonymous pipes. No microphone, file output,
// user-provided arguments, plugins, remote requests or transcription logs.
#include "whisper.h"
#include <algorithm>
#include <array>
#include <cmath>
#include <cstdint>
#include <cstdio>
#include <filesystem>
#include <fstream>
#include <memory>
#include <string>
#include <thread>
#include <vector>
#ifdef _WIN32
#define NOMINMAX
#include <windows.h>
#include <io.h>
#include <fcntl.h>
#endif

int main(int argc, char **argv) {
    if (argc != 1) return 2;
#ifdef _WIN32
    _setmode(_fileno(stdin), _O_BINARY);
    _setmode(_fileno(stdout), _O_BINARY);
    std::array<wchar_t,32768> name{};
    auto length = GetModuleFileNameW(nullptr, name.data(), name.size());
    if (!length || length >= name.size()) return 3;
    const auto exe = std::filesystem::path(name.data());
#else
    const auto exe = std::filesystem::canonical(argv[0]);
#endif
    constexpr size_t rate = 16000;
    std::vector<int16_t> wave(rate * 30 + 1);
    size_t n = fread(wave.data(), sizeof(int16_t), wave.size(), stdin);
    if (ferror(stdin) || n < rate / 4 || n >= wave.size()) return 4;
    std::vector<float> audio;
    audio.reserve(n + rate);
    double energy = 0;
    for (size_t i=0;i<n;i++) {
        const float sample = wave[i] / 32768.0f;
        energy += sample*sample;
        audio.push_back(sample);
    }
    if (energy / n < 0.000001) return 4;
    audio.resize(std::max(n + rate / 4, rate * 2), 0.0f);
    const auto folder=exe.parent_path();
    const auto file="ggml-small-q5_1.bin";
    constexpr int bytes=190085487;
    std::ifstream model(folder / file,std::ios::binary|std::ios::ate);
    if (!model || model.tellg() != bytes) return 3;
    std::vector<char> data(bytes);
    model.seekg(0);
    if (!model.read(data.data(),data.size())) return 3;
    whisper_log_set([](ggml_log_level,const char*,void*) {}, nullptr);
    auto opts=whisper_context_default_params();
    opts.use_gpu=false;
    std::unique_ptr<whisper_context, decltype(&whisper_free)> ctx(
        whisper_init_from_buffer_with_params(data.data(),data.size(),opts),whisper_free);
    if (!ctx) return 3;
    std::vector<char>().swap(data);
    auto p=whisper_full_default_params(WHISPER_SAMPLING_GREEDY);
    p.n_threads=std::clamp(std::thread::hardware_concurrency(),1u,6u);
    p.language="zh";
    p.translate=false;
    p.no_context=true;
    // Use an encoder window matched to a short command plus generous margins.
    // Longer dictation retains Whisper's full 30 second context.
    p.audio_ctx=std::min(1500, std::max(512, int(n / 320) + 224));
    p.no_timestamps=true;
    p.print_progress=p.print_realtime=p.print_special=p.print_timestamps=false;
    p.suppress_nst=true;
    p.temperature_inc=0;
    p.initial_prompt="电脑上的中文语音指令。窗口、输入框、文档、搜索、邮件、会议、活动通知。请使用简体中文和标点。";
    if (whisper_full(ctx.get(),p,audio.data(),int(audio.size()))) return 5;
    std::string text;
    for(int i=0;i<whisper_full_n_segments(ctx.get());++i) {
        if(whisper_full_get_segment_no_speech_prob(ctx.get(),i)>0.78f) continue;
        text+=whisper_full_get_segment_text(ctx.get(),i);
    }
    if(text.empty()||text.size()>8000) return 4;
    return fwrite(text.data(),1,text.size(),stdout)==text.size()?0:5;
}
