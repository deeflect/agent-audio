#include "ring_buffer.h"
#include <math.h>
#include <sched.h>
#include <stdlib.h>
#include <string.h>

int16_t aa_float32_to_pcm16(float sample) {
    if (!isfinite(sample)) return 0;
    if (sample >= 1.0f) return 32767;
    if (sample <= -1.0f) return -32767;
    long v = lrintf(sample * 32767.0f);
    if (v > 32767) v = 32767;
    if (v < -32767) v = -32767;
    return (int16_t)v;
}

aa_spsc_ring *aa_ring_create(size_t capacity_pow2) {
    if (capacity_pow2 < 1024 || (capacity_pow2 & (capacity_pow2 - 1)) != 0) {
        return NULL;
    }
    aa_spsc_ring *ring = (aa_spsc_ring *)calloc(1, sizeof(aa_spsc_ring));
    if (!ring) return NULL;
    ring->storage = (int16_t *)calloc(capacity_pow2, sizeof(int16_t));
    if (!ring->storage) {
        free(ring);
        return NULL;
    }
    ring->capacity = capacity_pow2;
    ring->mask = capacity_pow2 - 1;
    atomic_init(&ring->write_idx, 0);
    atomic_init(&ring->read_idx, 0);
    atomic_init(&ring->dropped_samples, 0);
    atomic_init(&ring->active, false);
    atomic_init(&ring->in_producer, 0);
    atomic_init(&ring->sample_rate, 0);
    atomic_init(&ring->channels, 0);
    atomic_init(&ring->format_changed, false);
    return ring;
}

void aa_ring_destroy(aa_spsc_ring *ring) {
    if (!ring) return;
    free(ring->storage);
    free(ring);
}

void aa_ring_reset(aa_spsc_ring *ring, bool active) {
    if (!ring) return;
    // Dekker store-then-load pair with aa_ring_try_enter_producer:
    // both sides must use seq_cst so ARM64/C11 cannot reorder store(active) past load(in_producer).
    atomic_store_explicit(&ring->active, false, memory_order_seq_cst);
    while (atomic_load_explicit(&ring->in_producer, memory_order_seq_cst) > 0) {
        sched_yield();
    }
    atomic_store_explicit(&ring->write_idx, 0, memory_order_relaxed);
    atomic_store_explicit(&ring->read_idx, 0, memory_order_relaxed);
    atomic_store_explicit(&ring->dropped_samples, 0, memory_order_relaxed);
    atomic_store_explicit(&ring->sample_rate, 0, memory_order_relaxed);
    atomic_store_explicit(&ring->channels, 0, memory_order_relaxed);
    atomic_store_explicit(&ring->format_changed, false, memory_order_relaxed);
    atomic_store_explicit(&ring->active, active, memory_order_seq_cst);
}

void aa_ring_set_active(aa_spsc_ring *ring, bool active) {
    if (!ring) return;
    atomic_store_explicit(&ring->active, active, memory_order_seq_cst);
    if (!active) {
        while (atomic_load_explicit(&ring->in_producer, memory_order_seq_cst) > 0) {
            sched_yield();
        }
    }
}

bool aa_ring_is_active(const aa_spsc_ring *ring) {
    if (!ring) return false;
    return atomic_load_explicit(&ring->active, memory_order_acquire);
}

bool aa_ring_try_enter_producer(aa_spsc_ring *ring) {
    if (!ring) return false;
    atomic_fetch_add_explicit(&ring->in_producer, 1, memory_order_seq_cst);
    if (!atomic_load_explicit(&ring->active, memory_order_seq_cst)) {
        atomic_fetch_sub_explicit(&ring->in_producer, 1, memory_order_release);
        return false;
    }
    return true;
}

void aa_ring_leave_producer(aa_spsc_ring *ring) {
    if (!ring) return;
    atomic_fetch_sub_explicit(&ring->in_producer, 1, memory_order_release);
}

bool aa_ring_check_or_set_format(aa_spsc_ring *ring, int sample_rate, int channels) {
    if (!ring || sample_rate <= 0 || channels <= 0) return false;
    int expected_sr = 0;
    if (atomic_compare_exchange_strong_explicit(
            &ring->sample_rate, &expected_sr, sample_rate,
            memory_order_acq_rel, memory_order_acquire)) {
        atomic_store_explicit(&ring->channels, channels, memory_order_release);
        return true;
    }
    int cur_ch = atomic_load_explicit(&ring->channels, memory_order_acquire);
    if (expected_sr == sample_rate && (cur_ch == 0 || cur_ch == channels)) {
        return true;
    }
    atomic_store_explicit(&ring->format_changed, true, memory_order_release);
    return false;
}

size_t aa_ring_push_pcm16(aa_spsc_ring *ring, const int16_t *samples, size_t count) {
    if (!ring || !samples || count == 0) return 0;
    uint64_t w = atomic_load_explicit(&ring->write_idx, memory_order_relaxed);
    uint64_t r = atomic_load_explicit(&ring->read_idx, memory_order_acquire);
    uint64_t used = w - r;
    if (used >= ring->capacity) {
        atomic_fetch_add_explicit(&ring->dropped_samples, count, memory_order_relaxed);
        return 0;
    }
    size_t avail = (size_t)(ring->capacity - used);
    size_t to_write = count < avail ? count : avail;
    if (to_write < count) {
        atomic_fetch_add_explicit(&ring->dropped_samples, count - to_write, memory_order_relaxed);
    }

    size_t start = (size_t)(w & ring->mask);
    size_t first = ring->capacity - start;
    if (first > to_write) first = to_write;
    memcpy(ring->storage + start, samples, first * sizeof(int16_t));
    if (to_write > first) {
        memcpy(ring->storage, samples + first, (to_write - first) * sizeof(int16_t));
    }
    atomic_store_explicit(&ring->write_idx, w + to_write, memory_order_release);
    return to_write;
}

size_t aa_ring_push_float32_interleaved(
    aa_spsc_ring *ring,
    const float *samples,
    size_t frame_count,
    size_t channels
) {
    if (!ring || !samples || frame_count == 0 || channels == 0) return 0;
    uint64_t w = atomic_load_explicit(&ring->write_idx, memory_order_relaxed);
    uint64_t r = atomic_load_explicit(&ring->read_idx, memory_order_acquire);
    uint64_t used = w - r;
    if (used >= ring->capacity) {
        atomic_fetch_add_explicit(&ring->dropped_samples, frame_count * channels, memory_order_relaxed);
        return 0;
    }
    size_t avail_frames = (size_t)((ring->capacity - used) / channels);
    size_t frames_to_write = frame_count < avail_frames ? frame_count : avail_frames;
    if (frames_to_write < frame_count) {
        atomic_fetch_add_explicit(&ring->dropped_samples, (frame_count - frames_to_write) * channels, memory_order_relaxed);
    }
    size_t total_samples = frames_to_write * channels;
    for (size_t i = 0; i < total_samples; i++) {
        ring->storage[(w + i) & ring->mask] = aa_float32_to_pcm16(samples[i]);
    }
    atomic_store_explicit(&ring->write_idx, w + total_samples, memory_order_release);
    return frames_to_write;
}

size_t aa_ring_push_float32_noninterleaved(
    aa_spsc_ring *ring,
    const float *const *channel_ptrs,
    size_t channel_ptr_count,
    size_t frame_count,
    size_t channels
) {
    if (!ring || !channel_ptrs || frame_count == 0 || channels == 0) return 0;
    uint64_t w = atomic_load_explicit(&ring->write_idx, memory_order_relaxed);
    uint64_t r = atomic_load_explicit(&ring->read_idx, memory_order_acquire);
    uint64_t used = w - r;
    if (used >= ring->capacity) {
        atomic_fetch_add_explicit(&ring->dropped_samples, frame_count * channels, memory_order_relaxed);
        return 0;
    }
    size_t avail_frames = (size_t)((ring->capacity - used) / channels);
    size_t frames_to_write = frame_count < avail_frames ? frame_count : avail_frames;
    if (frames_to_write < frame_count) {
        atomic_fetch_add_explicit(&ring->dropped_samples, (frame_count - frames_to_write) * channels, memory_order_relaxed);
    }
    size_t active_ch = channels < channel_ptr_count ? channels : channel_ptr_count;
    size_t out_i = 0;
    for (size_t f = 0; f < frames_to_write; f++) {
        for (size_t c = 0; c < channels; c++) {
            float s = (c < active_ch && channel_ptrs[c] != NULL) ? channel_ptrs[c][f] : 0.0f;
            ring->storage[(w + out_i) & ring->mask] = aa_float32_to_pcm16(s);
            out_i++;
        }
    }
    atomic_store_explicit(&ring->write_idx, w + out_i, memory_order_release);
    return frames_to_write;
}

size_t aa_ring_pop_pcm16(aa_spsc_ring *ring, int16_t *dst, size_t max_count) {
    if (!ring || !dst || max_count == 0) return 0;
    uint64_t r = atomic_load_explicit(&ring->read_idx, memory_order_relaxed);
    uint64_t w = atomic_load_explicit(&ring->write_idx, memory_order_acquire);
    if (w <= r) return 0;
    uint64_t avail = w - r;
    size_t to_read = (size_t)(avail < max_count ? avail : max_count);

    size_t start = (size_t)(r & ring->mask);
    size_t first = ring->capacity - start;
    if (first > to_read) first = to_read;
    memcpy(dst, ring->storage + start, first * sizeof(int16_t));
    if (to_read > first) {
        memcpy(dst + first, ring->storage, (to_read - first) * sizeof(int16_t));
    }
    atomic_store_explicit(&ring->read_idx, r + to_read, memory_order_release);
    return to_read;
}

uint64_t aa_ring_dropped_samples(const aa_spsc_ring *ring) {
    if (!ring) return 0;
    return atomic_load_explicit(&ring->dropped_samples, memory_order_acquire);
}

bool aa_ring_format_changed(const aa_spsc_ring *ring) {
    if (!ring) return false;
    return atomic_load_explicit(&ring->format_changed, memory_order_acquire);
}

int aa_ring_sample_rate(const aa_spsc_ring *ring) {
    if (!ring) return 0;
    return atomic_load_explicit(&ring->sample_rate, memory_order_acquire);
}

int aa_ring_channels(const aa_spsc_ring *ring) {
    if (!ring) return 0;
    return atomic_load_explicit(&ring->channels, memory_order_acquire);
}
