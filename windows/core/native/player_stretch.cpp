// The player's time stretch (재생 속도: slower, at the same pitch): a thin C interface over Signalsmith
// Stretch, compiled into aftertake_core by build.rs.
//
// The headers are the engine's vendored copies (engine/src/aftertake_engine/_native/signalsmith-stretch and
// signalsmith-linear, MIT). The engine builds its own DLL from them for offline stretching
// (stretch_shim.cpp, `aftertake_stretch_process`, exported with AT_EXPORT); this file is a different unit
// with different names, linked statically, and exports nothing from the library.
//
// `process` is called on the audio thread: it must not allocate. Signalsmith sizes all its buffers in
// `configure` (called from `presetDefault`); the few vectors that grow with the signal (the peak list) reach
// their size while `at_player_stretch_new` runs a warm-up through it.
#include "signalsmith-stretch/signalsmith-stretch.h"

#include <cstdint>
#include <new>
#include <vector>

namespace {

struct PlayerStretch {
    signalsmith::stretch::SignalsmithStretch<float> stretch;
    int channels = 0;
};

// Signalsmith reads `inputs[c][i]` and writes `outputs[c][i]`: a pointer to channel pointers does both.
struct Channels {
    float* const* ptrs;
    float* operator[](int c) const { return ptrs[c]; }
};
struct ConstChannels {
    const float* const* ptrs;
    const float* operator[](int c) const { return ptrs[c]; }
};

}  // namespace

extern "C" {

void* at_player_stretch_new(int channels, float sample_rate) {
    if (channels < 1 || channels > 2 || !(sample_rate > 0.0f)) return nullptr;
    try {
        auto* p = new PlayerStretch();
        p->channels = channels;
        p->stretch.presetDefault(channels, sample_rate);
        // warm-up: noise at half speed through every buffer, so nothing is left to grow on the audio thread
        const int block = 512;
        std::vector<float> in(static_cast<size_t>(block) * channels), out(static_cast<size_t>(block) * channels);
        std::vector<const float*> in_ptrs(channels);
        std::vector<float*> out_ptrs(channels);
        for (int c = 0; c < channels; ++c) {
            in_ptrs[c] = in.data() + static_cast<size_t>(c) * block;
            out_ptrs[c] = out.data() + static_cast<size_t>(c) * block;
        }
        uint32_t seed = 20261214u;
        int rounds = (p->stretch.inputLatency() + p->stretch.outputLatency()) * 4 / block + 8;
        for (int r = 0; r < rounds; ++r) {
            for (auto& v : in) {
                seed = seed * 1664525u + 1013904223u;
                v = static_cast<float>(static_cast<int32_t>(seed) >> 8) / 8388608.0f * 0.5f;
            }
            p->stretch.process(ConstChannels{in_ptrs.data()}, block / 2, Channels{out_ptrs.data()}, block);
        }
        p->stretch.reset();
        return p;
    } catch (...) {
        return nullptr;
    }
}

void at_player_stretch_free(void* handle) {
    delete static_cast<PlayerStretch*>(handle);
}

void at_player_stretch_reset(void* handle) {
    if (handle) static_cast<PlayerStretch*>(handle)->stretch.reset();
}

int at_player_stretch_input_latency(void* handle) {
    return handle ? static_cast<PlayerStretch*>(handle)->stretch.inputLatency() : 0;
}

int at_player_stretch_output_latency(void* handle) {
    return handle ? static_cast<PlayerStretch*>(handle)->stretch.outputLatency() : 0;
}

// `in_frames` frames in become `out_frames` frames out, at the same pitch. Returns 0, or 1 when it could not
// run (the output is then silence).
int at_player_stretch_process(void* handle, const float* const* in, int in_frames, float* const* out, int out_frames) {
    if (!handle || !in || !out || in_frames < 0 || out_frames < 0) return 1;
    auto* p = static_cast<PlayerStretch*>(handle);
    try {
        p->stretch.process(ConstChannels{in}, in_frames, Channels{out}, out_frames);
        return 0;
    } catch (...) {
        for (int c = 0; c < p->channels; ++c) {
            for (int i = 0; i < out_frames; ++i) out[c][i] = 0.0f;
        }
        return 1;
    }
}

}  // extern "C"
