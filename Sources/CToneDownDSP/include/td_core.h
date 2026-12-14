// td_core — ToneDown's real-time audio core.
//
// A stereo delay line shared by three parties:
//
//   * the capture IOProc writes tapped system audio at the write head,
//   * the playback IOProc renders audio `delay` frames behind the write head,
//     replacing any frames flagged in the censor mask with a beep or silence,
//     and can mix in a second, undelayed input (apps that bypass the filter),
//   * the speech analysis thread reads captured audio and flags frames that
//     contain profanity *before* the playback head reaches them.
//
// All positions are absolute frame counts since the core was created. The
// capture and playback paths are wait-free and allocation-free.

#ifndef TD_CORE_H
#define TD_CORE_H

#include <stdbool.h>
#include <stdint.h>
#include <CoreAudio/CoreAudioTypes.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct td_core td_core;

typedef enum {
    TD_MODE_SILENCE = 0,
    TD_MODE_BEEP = 1,
} td_mode;

/// Creates a core. `capacity_seconds` is rounded up to a power-of-two frame
/// count and bounds the maximum usable delay. Returns NULL on failure.
td_core *td_core_create(double sample_rate, double capacity_seconds);
void td_core_destroy(td_core *core);

double td_core_sample_rate(const td_core *core);
int64_t td_core_capacity(const td_core *core);

// MARK: Configuration (any thread)

/// Playback delay. Clamped to [0, capacity / 2].
void td_core_set_delay_frames(td_core *core, int64_t frames);
int64_t td_core_delay_frames(const td_core *core);
void td_core_set_mode(td_core *core, td_mode mode);
/// Beep tone. `level` is linear peak amplitude (0...1).
void td_core_set_beep(td_core *core, float frequency_hz, float level);
/// When false, the censor mask is ignored (audio passes through delayed).
void td_core_set_censoring_enabled(td_core *core, bool enabled);
/// Linear gain applied to everything rendered (delayed and direct audio),
/// ramped to avoid zipper noise. Clamped to [0, 1]. Default 1.
void td_core_set_output_gain(td_core *core, float gain);

// MARK: Capture (real-time thread)

/// Appends Float32 audio from a Core Audio buffer list (interleaved or not),
/// starting at buffer `first_buffer` (earlier buffers are ignored). The frame
/// count is derived from that buffer. Channels beyond two are ignored; mono
/// input is duplicated.
void td_core_write(td_core *core, const AudioBufferList *input, uint32_t first_buffer);
/// Appends interleaved Float32 audio with `channels` channels.
void td_core_write_interleaved(td_core *core, const float *samples, uint32_t frames, uint32_t channels);

// MARK: Playback (real-time thread)

/// Renders into a Float32 Core Audio buffer list. Channel 0 receives left,
/// channel 1 right, further channels silence; a mono device gets a downmix.
void td_core_render(td_core *core, AudioBufferList *output);
/// Like td_core_render, and also mixes the first two channels found from
/// buffer `direct_buffer` of `input` straight into the output, without delay
/// or censoring. Used for apps that bypass ToneDown but still play through it.
void td_core_render_mixing(td_core *core, AudioBufferList *output, const AudioBufferList *input,
                           uint32_t direct_buffer);
/// Renders interleaved Float32 audio with `channels` channels.
void td_core_render_interleaved(td_core *core, float *samples, uint32_t frames, uint32_t channels);

// MARK: Analysis (any non-real-time thread)

int64_t td_core_write_position(const td_core *core);
/// Position of the next frame the playback path will render.
int64_t td_core_play_position(const td_core *core);
/// Copies a mono downmix of frames [start, start + count) into `dst`.
/// Returns the number of frames copied (fewer when the write head is reached),
/// or -1 if `start` has already been overwritten.
int64_t td_core_read_mono(const td_core *core, int64_t start, float *dst, int64_t count);
/// Flags frames [start, end) for censoring. Frames that have already been
/// played cannot be censored; the number of such frames is returned.
int64_t td_core_mark(td_core *core, int64_t start, int64_t end);
/// Clears censoring for frames [start, end) that haven't been played yet.
/// Must be called from the same thread as td_core_mark.
void td_core_unmark(td_core *core, int64_t start, int64_t end);
/// Drops everything captured so far that hasn't played yet: the output goes
/// silent until audio captured after this call reaches the playback head.
/// Used when an app leaves the delayed path mid-playback, so its buffered
/// sound isn't heard again after its live sound. Any thread.
void td_core_flush(td_core *core);

// MARK: Meters & diagnostics

/// Peak absolute sample since the previous call (then resets).
float td_core_take_input_peak(td_core *core);
float td_core_take_output_peak(td_core *core);
/// Times the playback head had to re-align with the write head.
uint64_t td_core_resync_count(const td_core *core);
/// Total frames rendered while the censor was engaged.
uint64_t td_core_censored_frames(const td_core *core);

#ifdef __cplusplus
}
#endif

#endif /* TD_CORE_H */
