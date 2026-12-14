#include "td_core.h"

#include <math.h>
#include <stdatomic.h>
#include <stdlib.h>
#include <string.h>

#define TD_CHANNELS 2
#define TD_BLOCK 1024

// Each mask slot stores (lap + 1) of the frame it censors, where
// lap = position >> capacity_bits. A slot only censors the frame whose lap
// matches, so stale flags from earlier trips around the ring are ignored and
// nobody ever has to clear the mask.
typedef uint32_t td_mark_t;

struct td_core {
    double sample_rate;
    int64_t capacity;
    int64_t cap_mask;
    int cap_bits;
    float *audio;               // capacity * TD_CHANNELS, interleaved
    _Atomic(td_mark_t) *mask;   // capacity

    _Atomic int64_t write_pos;
    _Atomic int64_t play_pos;
    _Atomic int64_t delay_frames;
    _Atomic int mode;
    _Atomic uint32_t beep_level_bits;
    _Atomic uint32_t beep_freq_bits;
    _Atomic uint32_t output_gain_bits;
    _Atomic bool censoring_enabled;
    _Atomic uint32_t in_peak_bits;
    _Atomic uint32_t out_peak_bits;
    _Atomic uint64_t resyncs;
    _Atomic uint64_t censored_frames;
    _Atomic int64_t flush_to;    // frames below this are dropped (td_core_flush)

    // Owned by the playback thread.
    bool r_started;
    int64_t r_pos;
    int64_t r_played_hi;   // frames below this were already played
    int64_t r_tolerance;   // allowed drift between heads before re-aligning
    float r_gain;          // smoothed programme gain
    float r_beep;          // smoothed beep amplitude
    float r_out_gain;      // smoothed output gain
    float r_step;          // per-frame ramp increment
    double r_phase;
    float r_left[TD_BLOCK];
    float r_right[TD_BLOCK];
};

static inline uint32_t f2u(float f) { uint32_t u; memcpy(&u, &f, sizeof u); return u; }
static inline float u2f(uint32_t u) { float f; memcpy(&f, &u, sizeof f); return f; }

static inline void peak_update(_Atomic uint32_t *slot, float value) {
    uint32_t cur = atomic_load_explicit(slot, memory_order_relaxed);
    while (u2f(cur) < value) {
        if (atomic_compare_exchange_weak_explicit(slot, &cur, f2u(value),
                                                  memory_order_relaxed, memory_order_relaxed)) {
            break;
        }
    }
}

static inline td_mark_t mark_for(const td_core *c, int64_t pos) {
    return (td_mark_t)((uint64_t)(pos >> c->cap_bits) + 1u);
}

td_core *td_core_create(double sample_rate, double capacity_seconds) {
    if (!(sample_rate > 0) || !(capacity_seconds > 0)) return NULL;
    td_core *c = calloc(1, sizeof *c);
    if (!c) return NULL;

    int64_t want = (int64_t)ceil(sample_rate * capacity_seconds);
    int bits = 10;
    while (((int64_t)1 << bits) < want && bits < 30) bits++;
    c->sample_rate = sample_rate;
    c->cap_bits = bits;
    c->capacity = (int64_t)1 << bits;
    c->cap_mask = c->capacity - 1;
    c->audio = calloc((size_t)c->capacity * TD_CHANNELS, sizeof(float));
    c->mask = calloc((size_t)c->capacity, sizeof(td_mark_t));
    if (!c->audio || !c->mask) {
        td_core_destroy(c);
        return NULL;
    }

    atomic_init(&c->write_pos, 0);
    atomic_init(&c->play_pos, 0);
    atomic_init(&c->delay_frames, (int64_t)(sample_rate * 2.0));
    atomic_init(&c->mode, TD_MODE_BEEP);
    atomic_init(&c->beep_level_bits, f2u(0.25f));
    atomic_init(&c->beep_freq_bits, f2u(1000.0f));
    atomic_init(&c->output_gain_bits, f2u(1.0f));
    atomic_init(&c->censoring_enabled, true);
    atomic_init(&c->in_peak_bits, 0);
    atomic_init(&c->out_peak_bits, 0);
    atomic_init(&c->resyncs, 0);
    atomic_init(&c->censored_frames, 0);
    atomic_init(&c->flush_to, 0);

    c->r_tolerance = (int64_t)(sample_rate * 0.15);
    c->r_step = (float)(1.0 / (sample_rate * 0.004)); // 4 ms ramps avoid clicks
    c->r_out_gain = 1.0f;
    return c;
}

void td_core_destroy(td_core *c) {
    if (!c) return;
    free(c->audio);
    free((void *)c->mask);
    free(c);
}

double td_core_sample_rate(const td_core *c) { return c->sample_rate; }
int64_t td_core_capacity(const td_core *c) { return c->capacity; }

void td_core_set_delay_frames(td_core *c, int64_t frames) {
    if (frames < 0) frames = 0;
    if (frames > c->capacity / 2) frames = c->capacity / 2;
    atomic_store_explicit(&c->delay_frames, frames, memory_order_relaxed);
}

int64_t td_core_delay_frames(const td_core *c) {
    return atomic_load_explicit(&((td_core *)c)->delay_frames, memory_order_relaxed);
}

void td_core_set_mode(td_core *c, td_mode mode) {
    atomic_store_explicit(&c->mode, (int)mode, memory_order_relaxed);
}

void td_core_set_beep(td_core *c, float frequency_hz, float level) {
    if (!(frequency_hz > 20.0f)) frequency_hz = 20.0f;
    if (frequency_hz > 8000.0f) frequency_hz = 8000.0f;
    if (!(level >= 0.0f)) level = 0.0f;
    if (level > 1.0f) level = 1.0f;
    atomic_store_explicit(&c->beep_freq_bits, f2u(frequency_hz), memory_order_relaxed);
    atomic_store_explicit(&c->beep_level_bits, f2u(level), memory_order_relaxed);
}

void td_core_set_censoring_enabled(td_core *c, bool enabled) {
    atomic_store_explicit(&c->censoring_enabled, enabled, memory_order_relaxed);
}

void td_core_set_output_gain(td_core *c, float gain) {
    if (!(gain >= 0.0f)) gain = 0.0f;
    if (gain > 1.0f) gain = 1.0f;
    atomic_store_explicit(&c->output_gain_bits, f2u(gain), memory_order_relaxed);
}

// MARK: Capture

/// Locates the first two Float32 channels at or after buffer `first_buffer`
/// that hold at least `frames` frames. Returns how many were found (0-2).
static int find_channels(const AudioBufferList *in, uint32_t first_buffer, uint32_t frames,
                         const float *src[2], uint32_t stride[2]) {
    int found = 0;
    for (UInt32 b = first_buffer; in && b < in->mNumberBuffers && found < 2; b++) {
        const AudioBuffer *buf = &in->mBuffers[b];
        if (!buf->mData || buf->mNumberChannels == 0) continue;
        const uint32_t buf_frames = buf->mDataByteSize / (uint32_t)(sizeof(float) * buf->mNumberChannels);
        if (buf_frames < frames) continue;
        for (UInt32 ch = 0; ch < buf->mNumberChannels && found < 2; ch++) {
            src[found] = (const float *)buf->mData + ch;
            stride[found] = buf->mNumberChannels;
            found++;
        }
    }
    return found;
}

static inline void write_frames(td_core *c, const float *src0, uint32_t stride0,
                                const float *src1, uint32_t stride1, uint32_t frames) {
    int64_t w = atomic_load_explicit(&c->write_pos, memory_order_relaxed);
    float peak = 0.0f;
    for (uint32_t i = 0; i < frames; i++) {
        float l = src0 ? src0[(size_t)i * stride0] : 0.0f;
        float r = src1 ? src1[(size_t)i * stride1] : l;
        size_t idx = (size_t)((w + i) & c->cap_mask) * TD_CHANNELS;
        c->audio[idx] = l;
        c->audio[idx + 1] = r;
        float a = fabsf(l), b = fabsf(r);
        if (a > peak) peak = a;
        if (b > peak) peak = b;
    }
    atomic_store_explicit(&c->write_pos, w + frames, memory_order_release);
    peak_update(&c->in_peak_bits, peak);
}

void td_core_write(td_core *c, const AudioBufferList *in, uint32_t first_buffer) {
    if (!c || !in || in->mNumberBuffers <= first_buffer) return;
    const AudioBuffer *first = &in->mBuffers[first_buffer];
    if (first->mNumberChannels == 0 || !first->mData) return;
    uint32_t frames = first->mDataByteSize / (uint32_t)(sizeof(float) * first->mNumberChannels);
    if (frames == 0) return;

    // Locate the first two channels across the buffer list.
    const float *src[2] = {NULL, NULL};
    uint32_t stride[2] = {1, 1};
    find_channels(in, first_buffer, frames, src, stride);
    write_frames(c, src[0], stride[0], src[1], stride[1], frames);
}

void td_core_write_interleaved(td_core *c, const float *samples, uint32_t frames, uint32_t channels) {
    if (!c || !samples || channels == 0 || frames == 0) return;
    write_frames(c, samples, channels, channels > 1 ? samples + 1 : NULL, channels, frames);
}

// MARK: Playback

static void render_block(td_core *c, float *L, float *R, uint32_t n) {
    int64_t w = atomic_load_explicit(&c->write_pos, memory_order_acquire);
    int64_t d = atomic_load_explicit(&c->delay_frames, memory_order_relaxed);
    int64_t target = w - d;

    if (!c->r_started) {
        c->r_started = true;
        c->r_pos = target;
        c->r_played_hi = target;
        c->r_gain = 0.0f;
    } else {
        int64_t drift = c->r_pos - target;
        if (drift > c->r_tolerance || drift < -c->r_tolerance) {
            // Delay changed or the heads drifted apart: jump. Anything before
            // r_played_hi was already heard, so it is rendered as silence
            // instead of being replayed.
            c->r_pos = target;
            atomic_fetch_add_explicit(&c->resyncs, 1, memory_order_relaxed);
        }
    }

    // A flush counts everything captured before it as already played.
    const int64_t flush_to = atomic_load_explicit(&c->flush_to, memory_order_acquire);
    if (flush_to > c->r_played_hi) c->r_played_hi = flush_to;

    const int mode = atomic_load_explicit(&c->mode, memory_order_relaxed);
    const bool censoring = atomic_load_explicit(&c->censoring_enabled, memory_order_relaxed);
    const float beep_level = u2f(atomic_load_explicit(&c->beep_level_bits, memory_order_relaxed));
    const float beep_freq = u2f(atomic_load_explicit(&c->beep_freq_bits, memory_order_relaxed));
    const double dphase = 2.0 * M_PI * beep_freq / c->sample_rate;
    const int64_t oldest = w - c->capacity;
    const float step = c->r_step;

    float gain = c->r_gain, beep = c->r_beep, peak = 0.0f;
    double phase = c->r_phase;
    uint64_t censored = 0;

    for (uint32_t i = 0; i < n; i++) {
        const int64_t pos = c->r_pos + i;
        float l = 0.0f, r = 0.0f;
        bool avail = pos >= 0 && pos < w && pos > oldest && pos >= c->r_played_hi;
        bool hit = false;
        if (avail) {
            const size_t idx = (size_t)(pos & c->cap_mask);
            l = c->audio[idx * TD_CHANNELS];
            r = c->audio[idx * TD_CHANNELS + 1];
            hit = censoring &&
                  atomic_load_explicit(&c->mask[idx], memory_order_relaxed) == mark_for(c, pos);
        }
        const float target_gain = (avail && !hit) ? 1.0f : 0.0f;
        const float target_beep = (hit && mode == TD_MODE_BEEP) ? beep_level : 0.0f;

        if (gain < target_gain) { gain += step; if (gain > target_gain) gain = target_gain; }
        else if (gain > target_gain) { gain -= step; if (gain < target_gain) gain = target_gain; }
        const float beep_step = step * (beep_level > 0.0f ? beep_level : 1.0f);
        if (beep < target_beep) { beep += beep_step; if (beep > target_beep) beep = target_beep; }
        else if (beep > target_beep) { beep -= beep_step; if (beep < target_beep) beep = target_beep; }

        float tone = 0.0f;
        if (beep > 0.0f) {
            tone = beep * (float)sin(phase);
            phase += dphase;
            if (phase > 2.0 * M_PI) phase -= 2.0 * M_PI;
        } else {
            phase = 0.0;
        }
        if (hit) censored++;

        L[i] = l * gain + tone;
        R[i] = r * gain + tone;
        const float a = fabsf(L[i]), b = fabsf(R[i]);
        if (a > peak) peak = a;
        if (b > peak) peak = b;
    }

    c->r_gain = gain;
    c->r_beep = beep;
    c->r_phase = phase;
    c->r_pos += n;
    if (c->r_pos > c->r_played_hi) c->r_played_hi = c->r_pos;
    atomic_store_explicit(&c->play_pos, c->r_pos, memory_order_release);
    if (censored) atomic_fetch_add_explicit(&c->censored_frames, censored, memory_order_relaxed);
    peak_update(&c->out_peak_bits, peak);
}

/// Adds the direct input and applies the output gain to a rendered block.
static void finish_block(td_core *c, float *L, float *R, uint32_t n, const float *direct[2],
                         const uint32_t direct_stride[2], int direct_channels, uint32_t offset) {
    if (direct_channels > 0) {
        for (uint32_t i = 0; i < n; i++) {
            const float l = direct[0][(size_t)(offset + i) * direct_stride[0]];
            const float r = direct_channels > 1 ? direct[1][(size_t)(offset + i) * direct_stride[1]] : l;
            L[i] += l;
            R[i] += r;
        }
    }
    const float target = u2f(atomic_load_explicit(&c->output_gain_bits, memory_order_relaxed));
    float gain = c->r_out_gain;
    if (gain == 1.0f && target == 1.0f) return;
    const float step = c->r_step * 0.25f;  // 16 ms ramps for volume changes
    for (uint32_t i = 0; i < n; i++) {
        if (gain < target) { gain += step; if (gain > target) gain = target; }
        else if (gain > target) { gain -= step; if (gain < target) gain = target; }
        L[i] *= gain;
        R[i] *= gain;
    }
    c->r_out_gain = gain;
}

void td_core_render(td_core *c, AudioBufferList *out) {
    td_core_render_mixing(c, out, NULL, 0);
}

void td_core_render_mixing(td_core *c, AudioBufferList *out, const AudioBufferList *in, uint32_t direct_buffer) {
    if (!c || !out || out->mNumberBuffers == 0) return;
    const AudioBuffer *first = &out->mBuffers[0];
    if (first->mNumberChannels == 0 || !first->mData) return;
    const uint32_t frames = first->mDataByteSize / (uint32_t)(sizeof(float) * first->mNumberChannels);

    uint32_t total_channels = 0;
    for (UInt32 b = 0; b < out->mNumberBuffers; b++) total_channels += out->mBuffers[b].mNumberChannels;

    const float *direct[2] = {NULL, NULL};
    uint32_t direct_stride[2] = {1, 1};
    const int direct_channels = in ? find_channels(in, direct_buffer, frames, direct, direct_stride) : 0;

    uint32_t done = 0;
    while (done < frames) {
        const uint32_t n = (frames - done) < TD_BLOCK ? (frames - done) : TD_BLOCK;
        render_block(c, c->r_left, c->r_right, n);
        finish_block(c, c->r_left, c->r_right, n, direct, direct_stride, direct_channels, done);
        uint32_t global_ch = 0;
        for (UInt32 b = 0; b < out->mNumberBuffers; b++) {
            AudioBuffer *buf = &out->mBuffers[b];
            const uint32_t nch = buf->mNumberChannels;
            if (!buf->mData || nch == 0) continue;
            const uint32_t buf_frames = buf->mDataByteSize / (uint32_t)(sizeof(float) * nch);
            float *dst = (float *)buf->mData;
            for (uint32_t ch = 0; ch < nch; ch++, global_ch++) {
                for (uint32_t i = 0; i < n && done + i < buf_frames; i++) {
                    float s;
                    if (total_channels == 1) s = 0.5f * (c->r_left[i] + c->r_right[i]);
                    else if (global_ch == 0) s = c->r_left[i];
                    else if (global_ch == 1) s = c->r_right[i];
                    else s = 0.0f;
                    dst[(size_t)(done + i) * nch + ch] = s;
                }
            }
        }
        done += n;
    }
}

void td_core_render_interleaved(td_core *c, float *samples, uint32_t frames, uint32_t channels) {
    if (!c || !samples || channels == 0) return;
    uint32_t done = 0;
    while (done < frames) {
        const uint32_t n = (frames - done) < TD_BLOCK ? (frames - done) : TD_BLOCK;
        render_block(c, c->r_left, c->r_right, n);
        finish_block(c, c->r_left, c->r_right, n, NULL, NULL, 0, done);
        for (uint32_t i = 0; i < n; i++) {
            float *frame = samples + (size_t)(done + i) * channels;
            if (channels == 1) {
                frame[0] = 0.5f * (c->r_left[i] + c->r_right[i]);
            } else {
                frame[0] = c->r_left[i];
                frame[1] = c->r_right[i];
                for (uint32_t ch = 2; ch < channels; ch++) frame[ch] = 0.0f;
            }
        }
        done += n;
    }
}

// MARK: Analysis

int64_t td_core_write_position(const td_core *c) {
    return atomic_load_explicit(&((td_core *)c)->write_pos, memory_order_acquire);
}

int64_t td_core_play_position(const td_core *c) {
    return atomic_load_explicit(&((td_core *)c)->play_pos, memory_order_acquire);
}

int64_t td_core_read_mono(const td_core *c, int64_t start, float *dst, int64_t count) {
    td_core *core = (td_core *)c;
    const int64_t w = atomic_load_explicit(&core->write_pos, memory_order_acquire);
    // Keep a safety margin so the writer can't lap us mid-copy.
    const int64_t margin = core->capacity / 8;
    if (start < 0 || start < w - core->capacity + margin) return -1;
    int64_t n = w - start;
    if (n > count) n = count;
    if (n <= 0) return 0;
    for (int64_t i = 0; i < n; i++) {
        const size_t idx = (size_t)((start + i) & core->cap_mask) * TD_CHANNELS;
        dst[i] = 0.5f * (core->audio[idx] + core->audio[idx + 1]);
    }
    const int64_t w2 = atomic_load_explicit(&core->write_pos, memory_order_acquire);
    if (start < w2 - core->capacity) return -1;
    return n;
}

int64_t td_core_mark(td_core *c, int64_t start, int64_t end) {
    if (!c || end <= start) return 0;
    const int64_t p = atomic_load_explicit(&c->play_pos, memory_order_acquire);
    int64_t missed = 0;
    int64_t lo = start;
    if (lo < p) {
        missed = (end < p ? end : p) - lo;
        lo = p;
    }
    if (lo < 0) lo = 0;
    int64_t hi = end;
    // Never reach far enough ahead to alias a frame that hasn't been played.
    if (hi > p + c->capacity - 1) hi = p + c->capacity - 1;
    for (int64_t pos = lo; pos < hi; pos++) {
        atomic_store_explicit(&c->mask[pos & c->cap_mask], mark_for(c, pos), memory_order_relaxed);
    }
    return missed;
}

void td_core_unmark(td_core *c, int64_t start, int64_t end) {
    if (!c || end <= start) return;
    const int64_t p = atomic_load_explicit(&c->play_pos, memory_order_acquire);
    int64_t lo = start < p ? p : start;
    int64_t hi = end;
    if (hi > p + c->capacity - 1) hi = p + c->capacity - 1;
    for (int64_t pos = lo; pos < hi; pos++) {
        // Only clear the flag if it belongs to this lap.
        td_mark_t expected = mark_for(c, pos);
        atomic_compare_exchange_strong_explicit(&c->mask[pos & c->cap_mask], &expected, 0,
                                                memory_order_relaxed, memory_order_relaxed);
    }
}

void td_core_flush(td_core *c) {
    if (!c) return;
    const int64_t w = atomic_load_explicit(&c->write_pos, memory_order_acquire);
    int64_t current = atomic_load_explicit(&c->flush_to, memory_order_relaxed);
    while (current < w && !atomic_compare_exchange_weak_explicit(&c->flush_to, &current, w,
                                                                 memory_order_release, memory_order_relaxed)) {
    }
}

// MARK: Meters

float td_core_take_input_peak(td_core *c) {
    return u2f(atomic_exchange_explicit(&c->in_peak_bits, 0, memory_order_relaxed));
}

float td_core_take_output_peak(td_core *c) {
    return u2f(atomic_exchange_explicit(&c->out_peak_bits, 0, memory_order_relaxed));
}

uint64_t td_core_resync_count(const td_core *c) {
    return atomic_load_explicit(&((td_core *)c)->resyncs, memory_order_relaxed);
}

uint64_t td_core_censored_frames(const td_core *c) {
    return atomic_load_explicit(&((td_core *)c)->censored_frames, memory_order_relaxed);
}
