#ifndef AGENT_AUDIO_RING_BUFFER_H
#define AGENT_AUDIO_RING_BUFFER_H

#include <stdatomic.h>
#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

typedef struct {
    int16_t *storage;
    size_t capacity;       // must be power of two
    size_t mask;
    atomic_uint_fast64_t write_idx;
    atomic_uint_fast64_t read_idx;
    atomic_uint_fast64_t dropped_samples;
    atomic_bool active;
    atomic_int in_producer;
    atomic_int sample_rate;
    atomic_int channels;
    atomic_bool format_changed;
} aa_spsc_ring;

aa_spsc_ring *aa_ring_create(size_t capacity_pow2);
void aa_ring_destroy(aa_spsc_ring *ring);
void aa_ring_reset(aa_spsc_ring *ring, bool active);
void aa_ring_set_active(aa_spsc_ring *ring, bool active);
bool aa_ring_is_active(const aa_spsc_ring *ring);
bool aa_ring_try_enter_producer(aa_spsc_ring *ring);
void aa_ring_leave_producer(aa_spsc_ring *ring);

// Real-time producer API: wait-free, zero allocations, zero locks.
bool aa_ring_check_or_set_format(aa_spsc_ring *ring, int sample_rate, int channels);
size_t aa_ring_push_pcm16(aa_spsc_ring *ring, const int16_t *samples, size_t count);
size_t aa_ring_push_float32_interleaved(
    aa_spsc_ring *ring,
    const float *samples,
    size_t frame_count,
    size_t channels
);
size_t aa_ring_push_float32_noninterleaved(
    aa_spsc_ring *ring,
    const float *const *channel_ptrs,
    size_t channel_ptr_count,
    size_t frame_count,
    size_t channels
);
int16_t aa_float32_to_pcm16(float sample);

// Consumer API (called from writer queue).
size_t aa_ring_pop_pcm16(aa_spsc_ring *ring, int16_t *dst, size_t max_count);
uint64_t aa_ring_dropped_samples(const aa_spsc_ring *ring);
bool aa_ring_format_changed(const aa_spsc_ring *ring);
int aa_ring_sample_rate(const aa_spsc_ring *ring);
int aa_ring_channels(const aa_spsc_ring *ring);

#endif
