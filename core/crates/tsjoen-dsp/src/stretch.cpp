// C interface to Signalsmith Stretch for interleaved stereo.
#include "signalsmith-stretch/signalsmith-stretch.h"

namespace {
struct Channel {
    float *data;
    float &operator[](int i) const { return data[i * 2]; }
};
struct Stereo {
    float *data;
    Channel operator[](int c) const { return {data + c}; }
};
using Stretch = signalsmith::stretch::SignalsmithStretch<float>;
} // namespace

extern "C" {
void *tsj_stretch_new(float sample_rate) {
    // A fixed seed keeps renders repeatable. Split computation spreads the FFT work over blocks.
    auto *s = new Stretch(1);
    s->presetDefault(2, sample_rate, true);
    return s;
}
void tsj_stretch_free(void *p) { delete static_cast<Stretch *>(p); }
void tsj_stretch_reset(void *p) { static_cast<Stretch *>(p)->reset(); }
int tsj_stretch_input_latency(const void *p) { return static_cast<const Stretch *>(p)->inputLatency(); }
int tsj_stretch_output_latency(const void *p) { return static_cast<const Stretch *>(p)->outputLatency(); }
int tsj_stretch_preroll(const void *p) {
    auto *s = static_cast<const Stretch *>(p);
    return s->blockSamples() + s->intervalSamples();
}
void tsj_stretch_transpose(void *p, float semitones, float tonality_limit) {
    static_cast<Stretch *>(p)->setTransposeSemitones(semitones, tonality_limit);
}
void tsj_stretch_seek(void *p, const float *in, int frames, double rate) {
    static_cast<Stretch *>(p)->seek(Stereo{const_cast<float *>(in)}, frames, rate);
}
void tsj_stretch_process(void *p, const float *in, int in_frames, float *out, int out_frames) {
    static_cast<Stretch *>(p)->process(Stereo{const_cast<float *>(in)}, in_frames, Stereo{out}, out_frames);
}
}
