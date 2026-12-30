// MLStream.h — Swift-facing C glue around moonlight-common-c.
//
// moonlight-common-c owns the RTSP/control/video/input streams; this layer adds
// the VideoToolbox decoder (H.264/HEVC → BGRA CVPixelBuffers for Metal), audio playback
// (Opus decoded by Core Audio, played through a RemoteIO unit), a log
// ring the app can show, and C callbacks with a userdata pointer.
//
// Threading:
//   * ml_stream_start() blocks until the stream is up or has failed. Call it off
//     the main thread. ml_stream_stop() also blocks; same rule.
//   * Callbacks arrive on moonlight-common-c's threads. Hop to the main queue
//     before touching UI.
//   * Input (Li* functions from Limelight.h) may be sent from any thread.
//   * moonlight-common-c is a process-wide singleton: one stream at a time.

#ifndef FOLDSIDE_ML_STREAM_H
#define FOLDSIDE_ML_STREAM_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>
#include <CoreVideo/CoreVideo.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct {
	void* userdata;
	/// A connection stage failed (stage name, moonlight-common-c error code).
	void (*on_stage_failed)(void* userdata, const char* stage_name, int error);
	/// The stream is fully up.
	void (*on_started)(void* userdata);
	/// The stream ended on its own (0 = host ended it gracefully).
	void (*on_terminated)(void* userdata, int error);
	/// Video size negotiated with the host.
	void (*on_video_size)(void* userdata, int width, int height);
	/// A new decoded frame is available via ml_copy_frame().
	void (*on_frame)(void* userdata);
	/// Network quality changed (true = poor).
	void (*on_poor_connection)(void* userdata, bool poor);
} MLCallbacks;

typedef struct {
	const char* address;          // host name or IP literal
	const char* app_version;      // serverinfo <appversion>
	const char* gfe_version;      // serverinfo <GfeVersion> (may be NULL)
	const char* rtsp_session_url; // launch/resume <sessionUrl0> (may be NULL)
	int server_codec_mode_support;// serverinfo <ServerCodecModeSupport>
	int width, height, fps;
	int bitrate_kbps;
	bool allow_hevc;
	bool play_audio;              // decode the PC's sound and play it on this phone
	uint8_t remote_input_key[16];
	uint8_t remote_input_iv[16];
} MLStreamParams;

/// Live counters for the on-screen stats overlay. All totals are cumulative since the
/// current stream started, so the caller derives rates by comparing two samples a second
/// apart. Filled by ml_stats(); the decode path only bumps relaxed atomics, never locks.
typedef struct {
	uint64_t frames_received;   // decode units handed to the decoder
	uint64_t frames_decoded;    // frames VideoToolbox produced
	uint64_t frames_dropped;    // frames lost before the decoder (gaps in frame numbers)
	uint64_t decode_time_us;    // total time VideoToolbox spent decoding, across all frames
	uint32_t rtt_ms;            // estimated round-trip time to the PC (0 if unavailable)
	uint32_t rtt_variance_ms;   // its variance (0 if unavailable)
	int bitrate_kbps;           // the stream's configured bitrate
} MLStreamStats;

/// Starts streaming. Returns 0 on success; on failure on_stage_failed has been called.
int ml_stream_start(const MLStreamParams* params, MLCallbacks callbacks);

/// Stops the stream (safe to call when nothing is running). Blocks.
void ml_stream_stop(void);

/// Makes a pending ml_stream_start() give up as soon as possible.
void ml_stream_interrupt(void);

/// Latest decoded frame (BGRA, Metal compatible) or NULL. `generation` grows with each frame.
CVPixelBufferRef ml_copy_frame(uint64_t* generation) CF_RETURNS_RETAINED;

/// Fills `out` with the latest streaming stats (safe to call from any thread while a
/// stream is up). Reads lock-free counters; RTT comes from moonlight-common-c.
void ml_stats(MLStreamStats* out);

/// Silences the PC's sound on this phone without stopping it (the stream keeps decoding, so it
/// stays in step with the picture). Used while Dictate is listening through the phone's speaker.
void ml_audio_set_muted(bool muted);

/// True if this device can decode HEVC in hardware.
bool ml_hevc_supported(void);

/// Human-readable meaning of a moonlight-common-c error/stage code.
const char* ml_stage_name(int stage);

/// Appends one line to the diagnostic log.
void ml_log_line(const char* line);

/// Copies the diagnostic log (NUL-terminated, truncated to `cap`). Returns bytes copied.
size_t ml_log_copy(char* buf, size_t cap);

#ifdef __cplusplus
}
#endif

#endif
