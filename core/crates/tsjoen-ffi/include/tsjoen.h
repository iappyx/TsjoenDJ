// Hot-path C interface next to the generated Swift bindings: the engine snapshot, read every
// frame, and bulk audio from the decoder. Layout must match tsjoen-core/src/snapshot.rs;
// tsj_snapshot_size lets the app verify that at launch.
#pragma once
#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#define TSJ_DECKS 4

enum {
    TSJ_PLAYING = 1,
    TSJ_SYNCED = 2,
    TSJ_LEADER = 4,
    TSJ_LOOPING = 8,
    TSJ_KEYLOCK = 16,
    TSJ_LOADING = 32,
    TSJ_SLIP = 64,
    TSJ_GHOST = 128,
    TSJ_VOCALS = 256,
    TSJ_STOPS_SOON = 512,
    TSJ_DRUMS_BASS = 1024,
};

typedef struct {
    int64_t track_id;
    double position, length, sample_rate, velocity;
    double rate, bpm, cue_point, loop_start, loop_end;
    double peak, pre_peak, bass, phase_error;
    uint64_t flags;
} TsjDeck;

typedef struct {
    uint64_t host_time, frames;
    double sample_rate, master_left, master_right, limiter_db, load;
    uint64_t xruns, recorded, samples;
    TsjDeck decks[TSJ_DECKS];
    double mic_level, talkover_db, beat;
    // Stack.
    double stack_beat, stack_origin, stack_bpm;
    uint64_t stack_layers, stack_sounding;
    double stack_peak;
} TsjSnapshot;

size_t tsj_snapshot_size(void);
// Copies the latest engine state. False when the engine has not started yet.
bool tsj_snapshot(TsjSnapshot *out);

typedef struct TsjPcmReader TsjPcmReader;
// Opens a complete working file; NULL when it is damaged or still growing.
TsjPcmReader *tsj_pcm_open(const char *path, uint32_t *sample_rate, uint64_t *frames);
// Interleaved stereo, valid until tsj_pcm_close.
const float *tsj_pcm_samples(const TsjPcmReader *reader);
void tsj_pcm_close(TsjPcmReader *reader);

typedef struct TsjPcmWriter TsjPcmWriter;
// Creates a working file; NULL when that fails.
TsjPcmWriter *tsj_pcm_create(const char *path, uint32_t sample_rate, uint64_t frames);
// Appends interleaved stereo frames.
// False when the disk is full.
bool tsj_pcm_write(TsjPcmWriter *writer, const float *samples, uint64_t frames);
// Marks the file complete and frees the writer.
// False, and not complete, when the disk was full.
bool tsj_pcm_finish(TsjPcmWriter *writer);
