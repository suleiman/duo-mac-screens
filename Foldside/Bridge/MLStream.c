// MLStream.c — see MLStream.h.

#include "MLStream.h"

#include <pthread.h>
#include <stdarg.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>

#include <stdatomic.h>

#include <AudioToolbox/AudioToolbox.h>
#include <CoreFoundation/CoreFoundation.h>
#include <CoreMedia/CoreMedia.h>
#include <VideoToolbox/VideoToolbox.h>

#include "Limelight.h"

// ---------------------------------------------------------------------------------------
// Diagnostic log (a bounded text buffer the app can display and copy)

#define LOG_CAP (48 * 1024)
static pthread_mutex_t g_log_lock = PTHREAD_MUTEX_INITIALIZER;
static char g_log[LOG_CAP];
static size_t g_log_len = 0;

static void log_append(const char* text, size_t n) {
	if (n == 0) return;
	if (n > LOG_CAP / 2) {
		text += n - LOG_CAP / 2;
		n = LOG_CAP / 2;
	}
	pthread_mutex_lock(&g_log_lock);
	if (g_log_len + n >= LOG_CAP) {
		// Drop the oldest half (at a line boundary when possible).
		size_t drop = g_log_len / 2;
		while (drop < g_log_len && g_log[drop - 1] != '\n') drop++;
		memmove(g_log, g_log + drop, g_log_len - drop);
		g_log_len -= drop;
	}
	memcpy(g_log + g_log_len, text, n);
	g_log_len += n;
	pthread_mutex_unlock(&g_log_lock);
}

void ml_log_line(const char* line) {
	if (!line) return;
	log_append(line, strlen(line));
	log_append("\n", 1);
}

static void ml_logf(const char* fmt, ...) {
	char buf[1024];
	va_list ap;
	va_start(ap, fmt);
	int n = vsnprintf(buf, sizeof(buf), fmt, ap);
	va_end(ap);
	if (n < 0) return;
	if ((size_t)n >= sizeof(buf)) n = (int)sizeof(buf) - 1;
	log_append(buf, (size_t)n);
}

size_t ml_log_copy(char* buf, size_t cap) {
	if (!buf || cap == 0) return 0;
	pthread_mutex_lock(&g_log_lock);
	size_t n = g_log_len < cap - 1 ? g_log_len : cap - 1;
	memcpy(buf, g_log + (g_log_len - n), n);
	pthread_mutex_unlock(&g_log_lock);
	buf[n] = 0;
	return n;
}

// ---------------------------------------------------------------------------------------
// State shared with moonlight-common-c's (context-free) callbacks

static MLCallbacks g_cb;

static pthread_mutex_t g_frame_lock = PTHREAD_MUTEX_INITIALIZER;
static CVPixelBufferRef g_frame = NULL;
static uint64_t g_frame_gen = 0;

// Decoder state: only touched on moonlight-common-c's decoder thread.
static int g_video_format = 0;
static VTDecompressionSessionRef g_vt = NULL;
static CMVideoFormatDescriptionRef g_fmt = NULL;
static volatile int g_need_idr = 0;
static uint8_t* g_picbuf = NULL;   // concatenated Annex B picture data
static size_t g_picbuf_cap = 0;
static uint8_t* g_avcc = NULL;     // length-prefixed copy for VideoToolbox
static size_t g_avcc_cap = 0;

// ---------------------------------------------------------------------------------------
// Live stats for the on-screen overlay. Cumulative since the current stream started; the
// decode path only bumps relaxed atomics so it is never slowed or blocked. The frame time
// each frame was submitted rides along in the sample buffer's presentation timestamp, so
// the VideoToolbox callback can measure decode time without sharing more state.

static _Atomic uint64_t g_stat_received = 0;
static _Atomic uint64_t g_stat_decoded = 0;
static _Atomic uint64_t g_stat_dropped = 0;
static _Atomic uint64_t g_stat_decode_us = 0;
static int g_stat_last_frame = 0;   // decoder thread only
static _Atomic int g_stat_bitrate_kbps = 0;
static atomic_bool g_streaming = false;

static uint64_t now_us(void) {
	struct timespec ts;
	clock_gettime(CLOCK_MONOTONIC, &ts);
	return (uint64_t)ts.tv_sec * 1000000u + (uint64_t)ts.tv_nsec / 1000u;
}

void ml_stats(MLStreamStats* out) {
	if (!out) return;
	out->frames_received = atomic_load_explicit(&g_stat_received, memory_order_relaxed);
	out->frames_decoded = atomic_load_explicit(&g_stat_decoded, memory_order_relaxed);
	out->frames_dropped = atomic_load_explicit(&g_stat_dropped, memory_order_relaxed);
	out->decode_time_us = atomic_load_explicit(&g_stat_decode_us, memory_order_relaxed);
	out->bitrate_kbps = atomic_load_explicit(&g_stat_bitrate_kbps, memory_order_relaxed);
	out->rtt_ms = 0;
	out->rtt_variance_ms = 0;
	if (atomic_load_explicit(&g_streaming, memory_order_relaxed)) {
		uint32_t rtt = 0, var = 0;
		if (LiGetEstimatedRttInfo(&rtt, &var)) {
			out->rtt_ms = rtt;
			out->rtt_variance_ms = var;
		}
	}
}

CVPixelBufferRef ml_copy_frame(uint64_t* generation) {
	pthread_mutex_lock(&g_frame_lock);
	CVPixelBufferRef f = g_frame ? CVPixelBufferRetain(g_frame) : NULL;
	if (generation) *generation = g_frame_gen;
	pthread_mutex_unlock(&g_frame_lock);
	return f;
}

static void set_frame(CVPixelBufferRef f) {
	pthread_mutex_lock(&g_frame_lock);
	if (g_frame) CVPixelBufferRelease(g_frame);
	g_frame = f ? CVPixelBufferRetain(f) : NULL;
	g_frame_gen++;
	pthread_mutex_unlock(&g_frame_lock);
}

bool ml_hevc_supported(void) { return VTIsHardwareDecodeSupported(kCMVideoCodecType_HEVC); }

const char* ml_stage_name(int stage) { return LiGetStageName(stage); }

static int ensure_cap(uint8_t** buf, size_t* cap, size_t need) {
	if (*cap >= need) return 0;
	size_t n = need + need / 2 + 4096;
	uint8_t* p = realloc(*buf, n);
	if (!p) return -1;
	*buf = p;
	*cap = n;
	return 0;
}

// ---------------------------------------------------------------------------------------
// Annex B helpers

/// Finds the next 00 00 01 / 00 00 00 01 start code at or after `from`. Returns n if none.
static size_t find_start_code(const uint8_t* d, size_t n, size_t from, size_t* sc_len) {
	for (size_t i = from; i + 3 <= n; i++) {
		if (d[i] != 0 || d[i + 1] != 0) continue;
		if (d[i + 2] == 1) {
			*sc_len = 3;
			return i;
		}
		if (i + 4 <= n && d[i + 2] == 0 && d[i + 3] == 1) {
			*sc_len = 4;
			return i;
		}
	}
	*sc_len = 0;
	return n;
}

/// Annex B → 4-byte big-endian length prefixes. Returns the output length (0 on error).
static size_t annexb_to_avcc(const uint8_t* d, size_t n) {
	if (ensure_cap(&g_avcc, &g_avcc_cap, n + n / 3 + 16) != 0) return 0;
	size_t out = 0, sc = 0;
	size_t pos = find_start_code(d, n, 0, &sc);
	if (pos == n) { // no start code: treat everything as one NAL
		pos = 0;
		sc = 0;
	}
	while (pos < n) {
		size_t start = pos + sc;
		size_t next_sc = 0;
		size_t next = find_start_code(d, n, start, &next_sc);
		size_t len = next - start;
		if (len > 0) {
			g_avcc[out++] = (uint8_t)(len >> 24);
			g_avcc[out++] = (uint8_t)(len >> 16);
			g_avcc[out++] = (uint8_t)(len >> 8);
			g_avcc[out++] = (uint8_t)len;
			memcpy(g_avcc + out, d + start, len);
			out += len;
		}
		pos = next;
		sc = next_sc;
	}
	return out;
}

/// Strips a leading start code from a parameter-set buffer.
static const uint8_t* strip_start_code(const uint8_t* d, size_t n, size_t* out_len) {
	size_t sc = 0;
	size_t pos = find_start_code(d, n, 0, &sc);
	if (pos == 0 && sc > 0) {
		*out_len = n - sc;
		return d + sc;
	}
	*out_len = n;
	return d;
}

// ---------------------------------------------------------------------------------------
// VideoToolbox

static void vt_output(void* refcon, void* src, OSStatus status, VTDecodeInfoFlags flags, CVImageBufferRef image,
                      CMTime pts, CMTime duration) {
	(void)refcon;
	(void)src;
	(void)flags;
	(void)duration;
	if (status != noErr || image == NULL) {
		if (status != noErr) ml_logf("VideoToolbox: decode error %d\n", (int)status);
		g_need_idr = 1;
		return;
	}
	set_frame((CVPixelBufferRef)image);
	atomic_fetch_add_explicit(&g_stat_decoded, 1, memory_order_relaxed);
	// dr_submit stamped the submit time into the PTS (microseconds); measure the round trip.
	if (CMTIME_IS_NUMERIC(pts)) {
		uint64_t submit = (uint64_t)pts.value, now = now_us();
		if (now > submit) atomic_fetch_add_explicit(&g_stat_decode_us, now - submit, memory_order_relaxed);
	}
	if (g_cb.on_frame) g_cb.on_frame(g_cb.userdata);
}

static void vt_destroy(void) {
	if (g_vt) {
		VTDecompressionSessionWaitForAsynchronousFrames(g_vt);
		VTDecompressionSessionInvalidate(g_vt);
		CFRelease(g_vt);
		g_vt = NULL;
	}
}

static int vt_create(void) {
	vt_destroy();
	CFMutableDictionaryRef attrs = CFDictionaryCreateMutable(kCFAllocatorDefault, 0, &kCFTypeDictionaryKeyCallBacks,
	                                                         &kCFTypeDictionaryValueCallBacks);
	int32_t pixfmt = kCVPixelFormatType_32BGRA;
	CFNumberRef num = CFNumberCreate(kCFAllocatorDefault, kCFNumberSInt32Type, &pixfmt);
	CFDictionaryRef iosurface = CFDictionaryCreate(kCFAllocatorDefault, NULL, NULL, 0, &kCFTypeDictionaryKeyCallBacks,
	                                               &kCFTypeDictionaryValueCallBacks);
	CFDictionarySetValue(attrs, kCVPixelBufferPixelFormatTypeKey, num);
	CFDictionarySetValue(attrs, kCVPixelBufferMetalCompatibilityKey, kCFBooleanTrue);
	CFDictionarySetValue(attrs, kCVPixelBufferIOSurfacePropertiesKey, iosurface);

	VTDecompressionOutputCallbackRecord rec = {vt_output, NULL};
	OSStatus st = VTDecompressionSessionCreate(kCFAllocatorDefault, g_fmt, NULL, attrs, &rec, &g_vt);
	CFRelease(num);
	CFRelease(iosurface);
	CFRelease(attrs);
	if (st != noErr) {
		ml_logf("VideoToolbox: VTDecompressionSessionCreate failed: %d\n", (int)st);
		g_vt = NULL;
		return -1;
	}
	VTSessionSetProperty(g_vt, kVTDecompressionPropertyKey_RealTime, kCFBooleanTrue);
	ml_logf("VideoToolbox: decoder ready (%s)\n", (g_video_format & VIDEO_FORMAT_MASK_H265) ? "HEVC" : "H.264");
	return 0;
}

/// Builds a format description from the parameter sets in this decode unit.
static int update_format(PDECODE_UNIT du) {
	enum { MAX_PS = 8 };
	const uint8_t* vps[MAX_PS]; size_t vps_len[MAX_PS]; int nvps = 0;
	const uint8_t* sps[MAX_PS]; size_t sps_len[MAX_PS]; int nsps = 0;
	const uint8_t* pps[MAX_PS]; size_t pps_len[MAX_PS]; int npps = 0;

	for (PLENTRY e = du->bufferList; e; e = e->next) {
		size_t len = 0;
		const uint8_t* p = strip_start_code((const uint8_t*)e->data, (size_t)e->length, &len);
		if (len == 0) continue;
		switch (e->bufferType) {
		case BUFFER_TYPE_VPS: if (nvps < MAX_PS) { vps[nvps] = p; vps_len[nvps++] = len; } break;
		case BUFFER_TYPE_SPS: if (nsps < MAX_PS) { sps[nsps] = p; sps_len[nsps++] = len; } break;
		case BUFFER_TYPE_PPS: if (npps < MAX_PS) { pps[npps] = p; pps_len[npps++] = len; } break;
		default: break;
		}
	}
	if (nsps == 0 && npps == 0 && nvps == 0) return 1; // nothing new

	const uint8_t* sets[3 * MAX_PS];
	size_t sizes[3 * MAX_PS];
	size_t count = 0;
	bool hevc = (g_video_format & VIDEO_FORMAT_MASK_H265) != 0;
	if (hevc) for (int i = 0; i < nvps; i++) { sets[count] = vps[i]; sizes[count++] = vps_len[i]; }
	for (int i = 0; i < nsps; i++) { sets[count] = sps[i]; sizes[count++] = sps_len[i]; }
	for (int i = 0; i < npps; i++) { sets[count] = pps[i]; sizes[count++] = pps_len[i]; }

	CMVideoFormatDescriptionRef fmt = NULL;
	OSStatus st;
	if (hevc) {
		st = CMVideoFormatDescriptionCreateFromHEVCParameterSets(kCFAllocatorDefault, count, sets, sizes, 4, NULL, &fmt);
	} else {
		st = CMVideoFormatDescriptionCreateFromH264ParameterSets(kCFAllocatorDefault, count, sets, sizes, 4, &fmt);
	}
	if (st != noErr || !fmt) {
		ml_logf("VideoToolbox: bad parameter sets (%d, %zu sets)\n", (int)st, count);
		return -1;
	}

	bool reuse = g_vt && VTDecompressionSessionCanAcceptFormatDescription(g_vt, fmt);
	if (g_fmt) CFRelease(g_fmt);
	g_fmt = fmt;
	if (!reuse) return vt_create();
	return 0;
}

static int dr_setup(int videoFormat, int width, int height, int redrawRate, void* context, int drFlags) {
	(void)context;
	(void)drFlags;
	g_video_format = videoFormat;
	g_need_idr = 0;
	ml_logf("Video: %dx%d @ %d fps, format 0x%x\n", width, height, redrawRate, videoFormat);
	if (g_cb.on_video_size) g_cb.on_video_size(g_cb.userdata, width, height);
	return 0;
}

static void dr_cleanup(void) {
	vt_destroy();
	if (g_fmt) {
		CFRelease(g_fmt);
		g_fmt = NULL;
	}
	free(g_picbuf);
	g_picbuf = NULL;
	g_picbuf_cap = 0;
	free(g_avcc);
	g_avcc = NULL;
	g_avcc_cap = 0;
}

static int dr_submit(PDECODE_UNIT du) {
	// Every decode unit is one received frame; a jump in frame numbers means the network
	// (or FEC) couldn't recover the ones in between.
	atomic_fetch_add_explicit(&g_stat_received, 1, memory_order_relaxed);
	if (g_stat_last_frame != 0 && du->frameNumber > g_stat_last_frame + 1) {
		atomic_fetch_add_explicit(&g_stat_dropped, (uint64_t)(du->frameNumber - g_stat_last_frame - 1),
		                          memory_order_relaxed);
	}
	g_stat_last_frame = du->frameNumber;

	if (update_format(du) < 0) return DR_NEED_IDR;
	if (!g_vt || !g_fmt) return DR_NEED_IDR;
	if (g_need_idr) {
		if (du->frameType != FRAME_TYPE_IDR) return DR_NEED_IDR;
		g_need_idr = 0;
	}

	size_t total = 0;
	for (PLENTRY e = du->bufferList; e; e = e->next) {
		if (e->bufferType == BUFFER_TYPE_PICDATA) total += (size_t)e->length;
	}
	if (total == 0) return DR_OK;
	if (ensure_cap(&g_picbuf, &g_picbuf_cap, total) != 0) return DR_NEED_IDR;
	size_t off = 0;
	for (PLENTRY e = du->bufferList; e; e = e->next) {
		if (e->bufferType != BUFFER_TYPE_PICDATA) continue;
		memcpy(g_picbuf + off, e->data, (size_t)e->length);
		off += (size_t)e->length;
	}
	size_t len = annexb_to_avcc(g_picbuf, total);
	if (len == 0) return DR_NEED_IDR;

	CMBlockBufferRef bb = NULL;
	OSStatus st = CMBlockBufferCreateWithMemoryBlock(kCFAllocatorDefault, NULL, len, kCFAllocatorDefault, NULL, 0, len,
	                                                 kCMBlockBufferAssureMemoryNowFlag, &bb);
	if (st != noErr) return DR_NEED_IDR;
	st = CMBlockBufferReplaceDataBytes(g_avcc, bb, 0, len);
	if (st != noErr) {
		CFRelease(bb);
		return DR_NEED_IDR;
	}
	CMSampleBufferRef sb = NULL;
	const size_t sample_sizes[1] = {len};
	// Carry the submit time (microseconds) in the PTS so vt_output can measure decode time.
	CMSampleTimingInfo timing = {
	    .duration = kCMTimeInvalid,
	    .presentationTimeStamp = CMTimeMake((int64_t)now_us(), 1000000),
	    .decodeTimeStamp = kCMTimeInvalid,
	};
	st = CMSampleBufferCreateReady(kCFAllocatorDefault, bb, g_fmt, 1, 1, &timing, 1, sample_sizes, &sb);
	CFRelease(bb);
	if (st != noErr) return DR_NEED_IDR;

	VTDecodeInfoFlags info = 0;
	st = VTDecompressionSessionDecodeFrame(g_vt, sb, 0, NULL, &info);
	CFRelease(sb);
	if (st != noErr) {
		ml_logf("VideoToolbox: DecodeFrame failed: %d\n", (int)st);
		if (st == kVTInvalidSessionErr) vt_destroy(); // e.g. after the app was backgrounded
		g_need_idr = 1;
		return DR_NEED_IDR;
	}
	return DR_OK;
}

// ---------------------------------------------------------------------------------------
// Connection listener

static void cl_stage_starting(int stage) { ml_logf("Starting %s...\n", LiGetStageName(stage)); }
static void cl_stage_complete(int stage) { ml_logf("%s done\n", LiGetStageName(stage)); }

static void cl_stage_failed(int stage, int error) {
	ml_logf("%s failed: error %d\n", LiGetStageName(stage), error);
	unsigned int ports = LiGetPortFlagsFromStage(stage);
	if (ports) {
		char buf[128];
		LiStringifyPortFlags(ports, ", ", buf, sizeof(buf));
		ml_logf("Check that these ports reach the PC: %s\n", buf);
	}
	if (g_cb.on_stage_failed) g_cb.on_stage_failed(g_cb.userdata, LiGetStageName(stage), error);
}

static void cl_started(void) {
	ml_log_line("Stream started");
	if (g_cb.on_started) g_cb.on_started(g_cb.userdata);
}

static void cl_terminated(int error) {
	ml_logf("Stream ended: %d\n", error);
	if (g_cb.on_terminated) g_cb.on_terminated(g_cb.userdata, error);
}

static void cl_log(const char* fmt, ...) {
	char buf[1024];
	va_list ap;
	va_start(ap, fmt);
	int n = vsnprintf(buf, sizeof(buf), fmt, ap);
	va_end(ap);
	if (n < 0) return;
	if ((size_t)n >= sizeof(buf)) n = (int)sizeof(buf) - 1;
	log_append(buf, (size_t)n);
}

static void cl_status(int status) {
	if (g_cb.on_poor_connection) g_cb.on_poor_connection(g_cb.userdata, status == CONN_STATUS_POOR);
}

// ---------------------------------------------------------------------------------------
// Audio: Opus packets → 16-bit PCM (Core Audio's Opus decoder) → a lock-free ring → RemoteIO.
// The decoder runs on moonlight-common-c's audio thread; the ring is read on the render thread.

#define AUDIO_RATE 48000
#define AUDIO_CH 2
#define RING_FRAMES (AUDIO_RATE / 2)        // 500 ms of room
#define PRIME_FRAMES (AUDIO_RATE * 30 / 1000) // start (and restart after a gap) with 30 ms buffered
#define TARGET_FRAMES (AUDIO_RATE * 40 / 1000)
#define MAX_LAG_FRAMES (AUDIO_RATE * 120 / 1000) // beyond this, skip ahead to stay in sync with video
#define MAX_PACKET_FRAMES 2880                    // 60 ms, the longest Opus frame

static int16_t g_ring[RING_FRAMES * AUDIO_CH];
static _Atomic size_t g_ring_w; // frames written (producer only)
static _Atomic size_t g_ring_r; // frames read (render thread only)
static bool g_primed;           // render thread only
static AudioConverterRef g_aconv = NULL;
static AudioUnit g_aunit = NULL;
static int g_audio_spf = 240;
static bool g_audio_ok = false;
static bool g_audio_warned = false;
static _Atomic bool g_audio_muted; // set from the app, read on the render thread

static const OSStatus kOpusFeedDone = 'fdon';

typedef struct {
	const void* data;
	UInt32 len;
	bool used;
	AudioStreamPacketDescription desc;
} opus_packet;

static OSStatus opus_feed(AudioConverterRef conv, UInt32* io_packets, AudioBufferList* io_data,
                          AudioStreamPacketDescription** out_desc, void* user) {
	opus_packet* p = user;
	if (p->used) {
		*io_packets = 0;
		return kOpusFeedDone;
	}
	p->used = true;
	io_data->mNumberBuffers = 1;
	io_data->mBuffers[0].mData = (void*)p->data;
	io_data->mBuffers[0].mDataByteSize = p->len;
	io_data->mBuffers[0].mNumberChannels = AUDIO_CH;
	*io_packets = 1;
	if (out_desc) {
		p->desc.mStartOffset = 0;
		p->desc.mVariableFramesInPacket = 0;
		p->desc.mDataByteSize = p->len;
		*out_desc = &p->desc;
	}
	return noErr;
}

static void ring_write(const int16_t* pcm, size_t frames) {
	size_t w = atomic_load_explicit(&g_ring_w, memory_order_relaxed);
	size_t r = atomic_load_explicit(&g_ring_r, memory_order_acquire);
	if (w - r + frames > RING_FRAMES) return; // playback stalled; drop rather than overwrite
	size_t at = w % RING_FRAMES;
	size_t first = frames < RING_FRAMES - at ? frames : RING_FRAMES - at;
	if (pcm) {
		memcpy(&g_ring[at * AUDIO_CH], pcm, first * AUDIO_CH * sizeof(int16_t));
		memcpy(g_ring, pcm + first * AUDIO_CH, (frames - first) * AUDIO_CH * sizeof(int16_t));
	} else {
		memset(&g_ring[at * AUDIO_CH], 0, first * AUDIO_CH * sizeof(int16_t));
		memset(g_ring, 0, (frames - first) * AUDIO_CH * sizeof(int16_t));
	}
	atomic_store_explicit(&g_ring_w, w + frames, memory_order_release);
}

static OSStatus audio_render(void* ref, AudioUnitRenderActionFlags* flags, const AudioTimeStamp* ts, UInt32 bus,
                             UInt32 nframes, AudioBufferList* io) {
	int16_t* out = io->mBuffers[0].mData;
	size_t r = atomic_load_explicit(&g_ring_r, memory_order_relaxed);
	size_t w = atomic_load_explicit(&g_ring_w, memory_order_acquire);
	size_t avail = w - r;
	if (!g_primed) {
		if (avail < PRIME_FRAMES) {
			memset(out, 0, nframes * AUDIO_CH * sizeof(int16_t));
			*flags |= kAudioUnitRenderAction_OutputIsSilence;
			return noErr;
		}
		g_primed = true;
	}
	if (avail > MAX_LAG_FRAMES) {
		r = w - TARGET_FRAMES;
		avail = TARGET_FRAMES;
	}
	size_t n = avail < nframes ? avail : nframes;
	size_t at = r % RING_FRAMES;
	size_t first = n < RING_FRAMES - at ? n : RING_FRAMES - at;
	memcpy(out, &g_ring[at * AUDIO_CH], first * AUDIO_CH * sizeof(int16_t));
	memcpy(out + first * AUDIO_CH, g_ring, (n - first) * AUDIO_CH * sizeof(int16_t));
	if (n < nframes) {
		memset(out + n * AUDIO_CH, 0, (nframes - n) * AUDIO_CH * sizeof(int16_t));
		g_primed = false; // ran dry: buffer a little again before resuming
	}
	atomic_store_explicit(&g_ring_r, r + n, memory_order_release);
	if (atomic_load_explicit(&g_audio_muted, memory_order_relaxed)) {
		// Keep draining the ring so the sound is still in step when it comes back.
		memset(out, 0, nframes * AUDIO_CH * sizeof(int16_t));
		*flags |= kAudioUnitRenderAction_OutputIsSilence;
	}
	return noErr;
}

void ml_audio_set_muted(bool muted) { atomic_store_explicit(&g_audio_muted, muted, memory_order_relaxed); }

static void audio_teardown(void) {
	if (g_aunit) {
		AudioOutputUnitStop(g_aunit);
		AudioUnitUninitialize(g_aunit);
		AudioComponentInstanceDispose(g_aunit);
		g_aunit = NULL;
	}
	if (g_aconv) {
		AudioConverterDispose(g_aconv);
		g_aconv = NULL;
	}
	g_audio_ok = false;
}

// Never fails the stream: without working audio the picture still matters more.
static int ar_init(int audio_configuration, const POPUS_MULTISTREAM_CONFIGURATION cfg, void* context, int flags) {
	g_audio_ok = false;
	g_audio_warned = false;
	g_primed = false;
	atomic_store(&g_ring_w, 0);
	atomic_store(&g_ring_r, 0);
	if (cfg->channelCount != AUDIO_CH || cfg->streams != 1 || cfg->sampleRate != AUDIO_RATE) {
		ml_logf("Audio: unsupported layout (%d ch, %d streams, %d Hz); no sound on this phone\n", cfg->channelCount,
		        cfg->streams, cfg->sampleRate);
		return 0;
	}
	g_audio_spf = cfg->samplesPerFrame > 0 ? cfg->samplesPerFrame : 240;

	AudioStreamBasicDescription opus = {0};
	opus.mSampleRate = AUDIO_RATE;
	opus.mFormatID = kAudioFormatOpus;
	opus.mChannelsPerFrame = AUDIO_CH;
	opus.mFramesPerPacket = (UInt32)g_audio_spf;

	AudioStreamBasicDescription pcm = {0};
	pcm.mSampleRate = AUDIO_RATE;
	pcm.mFormatID = kAudioFormatLinearPCM;
	pcm.mFormatFlags = kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsPacked;
	pcm.mChannelsPerFrame = AUDIO_CH;
	pcm.mBitsPerChannel = 16;
	pcm.mBytesPerFrame = AUDIO_CH * sizeof(int16_t);
	pcm.mFramesPerPacket = 1;
	pcm.mBytesPerPacket = pcm.mBytesPerFrame;

	OSStatus st = AudioConverterNew(&opus, &pcm, &g_aconv);
	if (st != noErr) {
		ml_logf("Audio: Opus decoder unavailable (%d); no sound on this phone\n", (int)st);
		g_aconv = NULL;
		return 0;
	}

	AudioComponentDescription d = {kAudioUnitType_Output, kAudioUnitSubType_RemoteIO, kAudioUnitManufacturer_Apple, 0, 0};
	AudioComponent comp = AudioComponentFindNext(NULL, &d);
	st = comp ? AudioComponentInstanceNew(comp, &g_aunit) : -1;
	if (st == noErr)
		st = AudioUnitSetProperty(g_aunit, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Input, 0, &pcm, sizeof(pcm));
	if (st == noErr) {
		AURenderCallbackStruct cb = {audio_render, NULL};
		st = AudioUnitSetProperty(g_aunit, kAudioUnitProperty_SetRenderCallback, kAudioUnitScope_Input, 0, &cb, sizeof(cb));
	}
	if (st == noErr) st = AudioUnitInitialize(g_aunit);
	if (st != noErr) {
		ml_logf("Audio: output unit failed (%d); no sound on this phone\n", (int)st);
		if (g_aunit) {
			AudioComponentInstanceDispose(g_aunit);
			g_aunit = NULL;
		}
		audio_teardown();
		return 0;
	}
	g_audio_ok = true;
	ml_logf("Audio: playing on this phone (Opus %d Hz, %d ch, %d samples per packet)\n", cfg->sampleRate,
	        cfg->channelCount, g_audio_spf);
	return 0;
}

static void ar_start(void) {
	if (!g_audio_ok) return;
	OSStatus st = AudioOutputUnitStart(g_aunit);
	if (st != noErr) ml_logf("Audio: output unit didn't start (%d)\n", (int)st);
}

static void ar_stop(void) {
	if (g_aunit) AudioOutputUnitStop(g_aunit);
}

static void ar_cleanup(void) { audio_teardown(); }

static void ar_decode(char* data, int length) {
	if (!g_audio_ok) return;
	if (!data || length <= 0) {
		// A lost packet: keep time with a packet of silence.
		ring_write(NULL, (size_t)g_audio_spf);
		return;
	}
	int16_t pcm[MAX_PACKET_FRAMES * AUDIO_CH];
	opus_packet p = {data, (UInt32)length, false, {0}};
	AudioBufferList out;
	out.mNumberBuffers = 1;
	out.mBuffers[0].mNumberChannels = AUDIO_CH;
	out.mBuffers[0].mDataByteSize = sizeof(pcm);
	out.mBuffers[0].mData = pcm;
	UInt32 frames = MAX_PACKET_FRAMES;
	OSStatus st = AudioConverterFillComplexBuffer(g_aconv, opus_feed, &p, &frames, &out, NULL);
	if (st != noErr && st != kOpusFeedDone && !g_audio_warned) {
		g_audio_warned = true;
		ml_logf("Audio: decode error %d\n", (int)st);
	}
	if (frames > 0) ring_write(pcm, frames);
}

// ---------------------------------------------------------------------------------------

int ml_stream_start(const MLStreamParams* p, MLCallbacks callbacks) {
	g_cb = callbacks;
	set_frame(NULL);

	atomic_store_explicit(&g_stat_received, 0, memory_order_relaxed);
	atomic_store_explicit(&g_stat_decoded, 0, memory_order_relaxed);
	atomic_store_explicit(&g_stat_dropped, 0, memory_order_relaxed);
	atomic_store_explicit(&g_stat_decode_us, 0, memory_order_relaxed);
	g_stat_last_frame = 0;
	atomic_store_explicit(&g_stat_bitrate_kbps, p->bitrate_kbps, memory_order_relaxed);
	atomic_store_explicit(&g_streaming, true, memory_order_relaxed);

	SERVER_INFORMATION si;
	LiInitializeServerInformation(&si);
	si.address = p->address;
	si.serverInfoAppVersion = p->app_version;
	si.serverInfoGfeVersion = p->gfe_version;
	si.rtspSessionUrl = p->rtsp_session_url;
	si.serverCodecModeSupport = p->server_codec_mode_support;

	STREAM_CONFIGURATION sc;
	LiInitializeStreamConfiguration(&sc);
	sc.width = p->width;
	sc.height = p->height;
	sc.fps = p->fps;
	sc.bitrate = p->bitrate_kbps;
	sc.packetSize = 1392;              // capped automatically for remote/Tailscale paths
	sc.streamingRemotely = STREAM_CFG_AUTO;
	sc.audioConfiguration = AUDIO_CONFIGURATION_STEREO;
	sc.supportedVideoFormats = VIDEO_FORMAT_H264;
	if (p->allow_hevc && ml_hevc_supported()) sc.supportedVideoFormats |= VIDEO_FORMAT_H265;
	sc.clientRefreshRateX100 = p->fps * 100;
	sc.colorSpace = COLORSPACE_REC_709;
	sc.colorRange = COLOR_RANGE_LIMITED;
	sc.encryptionFlags = ENCFLG_AUDIO;
	memcpy(sc.remoteInputAesKey, p->remote_input_key, 16);
	memcpy(sc.remoteInputAesIv, p->remote_input_iv, 16);

	CONNECTION_LISTENER_CALLBACKS cl;
	LiInitializeConnectionCallbacks(&cl);
	cl.stageStarting = cl_stage_starting;
	cl.stageComplete = cl_stage_complete;
	cl.stageFailed = cl_stage_failed;
	cl.connectionStarted = cl_started;
	cl.connectionTerminated = cl_terminated;
	cl.logMessage = cl_log;
	cl.connectionStatusUpdate = cl_status;

	DECODER_RENDERER_CALLBACKS dr;
	LiInitializeVideoCallbacks(&dr);
	dr.setup = dr_setup;
	dr.cleanup = dr_cleanup;
	dr.submitDecodeUnit = dr_submit;
	dr.capabilities = 0;

	AUDIO_RENDERER_CALLBACKS ar;
	LiInitializeAudioCallbacks(&ar);
	ar.init = ar_init;
	ar.start = ar_start;
	ar.stop = ar_stop;
	ar.cleanup = ar_cleanup;
	ar.decodeAndPlaySample = ar_decode;
	ar.capabilities = CAPABILITY_SUPPORTS_ARBITRARY_AUDIO_DURATION;

	ml_logf("Connecting to %s (app version %s, codecs 0x%x, %dx%d@%d, %d kbps, sound on %s)\n", p->address,
	        p->app_version ? p->app_version : "?", p->server_codec_mode_support, p->width, p->height, p->fps,
	        p->bitrate_kbps, p->play_audio ? "phone" : "PC");
	// Without audio callbacks moonlight-common-c uses its no-op renderer and the phone stays silent.
	return LiStartConnection(&si, &sc, &cl, &dr, p->play_audio ? &ar : NULL, NULL, 0, NULL, 0);
}

void ml_stream_stop(void) {
	atomic_store_explicit(&g_streaming, false, memory_order_relaxed);
	LiStopConnection();
}

void ml_stream_interrupt(void) { LiInterruptConnection(); }
