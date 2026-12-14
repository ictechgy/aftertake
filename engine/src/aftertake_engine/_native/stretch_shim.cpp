#include "signalsmith-stretch/signalsmith-stretch.h"

#include <algorithm>
#include <vector>

namespace {

template <typename Sample = float>
class ChannelBuffer {
    Sample** ptrs_;

public:
    explicit ChannelBuffer(Sample** ptrs) : ptrs_(ptrs) {}

    struct View {
        Sample* data;
        Sample& operator[](int i) { return data[i]; }
        const Sample& operator[](int i) const { return data[i]; }
    };

    View operator[](int c) { return View{ptrs_[c]}; }
    const View operator[](int c) const { return View{ptrs_[c]}; }
};

}  // namespace

// The one function the engine calls. MSVC exports nothing from a DLL unless told to; elsewhere it is
// visible by default, and stays so if the library is ever built with hidden visibility.
#if defined(_WIN32)
#define AT_EXPORT __declspec(dllexport)
#else
#define AT_EXPORT __attribute__((visibility("default")))
#endif

extern "C" {

AT_EXPORT int aftertake_stretch_process(
    const float* in_interleaved,
    int in_frames,
    int channels,
    float sample_rate,
    float semis,
    float time_factor,
    int keep_formant,
    float formant_base_hz,
    float* out_interleaved,
    int out_frames
) {
    if (!in_interleaved || !out_interleaved || in_frames <= 0 || out_frames <= 0 || channels <= 0 || sample_rate <= 0.0f) {
        return 1;
    }
    if (time_factor <= 0.0f) {
        return 2;
    }
    signalsmith::stretch::SignalsmithStretch<float> stretch;
    stretch.presetDefault(channels, sample_rate);
    stretch.setTransposeSemitones(semis, 0.0f);
    if (keep_formant) {
        stretch.setFormantFactor(1.0f, true);
        if (formant_base_hz > 0.0f) {
            stretch.setFormantBase(formant_base_hz / sample_rate);
        }
    } else {
        stretch.setFormantFactor(1.0f, false);
    }

    int in_lat = stretch.inputLatency();
    int out_lat = stretch.outputLatency();
    int padded_in = in_frames + in_lat;
    int padded_out = out_frames + out_lat;

    std::vector<std::vector<float>> in_ch(channels, std::vector<float>(padded_in, 0.0f));
    std::vector<std::vector<float>> out_ch(channels, std::vector<float>(padded_out, 0.0f));
    std::vector<float*> in_ptrs(channels), in_proc_ptrs(channels), out_ptrs(channels), flush_ptrs(channels);

    for (int c = 0; c < channels; ++c) {
        for (int i = 0; i < in_frames; ++i) {
            in_ch[c][i] = in_interleaved[static_cast<size_t>(i) * channels + c];
        }
        in_ptrs[c] = in_ch[c].data();
        in_proc_ptrs[c] = in_ch[c].data() + in_lat;
        out_ptrs[c] = out_ch[c].data();
        flush_ptrs[c] = out_ch[c].data() + out_frames;
    }

    ChannelBuffer<float> seek_buf(in_ptrs.data());
    ChannelBuffer<float> proc_in(in_proc_ptrs.data());
    ChannelBuffer<float> proc_out(out_ptrs.data());
    ChannelBuffer<float> flush_out(flush_ptrs.data());

    stretch.seek(seek_buf, in_lat, time_factor);
    stretch.process(proc_in, in_frames, proc_out, out_frames);
    stretch.flush(flush_out, out_lat);

    for (int i = 0; i < out_frames; ++i) {
        for (int c = 0; c < channels; ++c) {
            out_interleaved[static_cast<size_t>(i) * channels + c] = out_ch[c][i + out_lat];
        }
    }
    return 0;
}

}  // extern "C"
