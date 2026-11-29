// MLStream.c — see MLStream.h.

#include "MLStream.h"

#include <pthread.h>
#include <stdarg.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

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
	(void)pts;
	(void)duration;
	if (status != noErr || image == NULL) {
		if (status != noErr) ml_logf("VideoToolbox: decode error %d\n", (int)status);
		g_need_idr = 1;
		return;
	}
	set_frame((CVPixelBufferRef)image);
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
	st = CMSampleBufferCreateReady(kCFAllocatorDefault, bb, g_fmt, 1, 0, NULL, 1, sample_sizes, &sb);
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

int ml_stream_start(const MLStreamParams* p, MLCallbacks callbacks) {
	g_cb = callbacks;
	set_frame(NULL);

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

	ml_logf("Connecting to %s (app version %s, codecs 0x%x, %dx%d@%d, %d kbps)\n", p->address,
	        p->app_version ? p->app_version : "?", p->server_codec_mode_support, p->width, p->height, p->fps,
	        p->bitrate_kbps);
	// Audio uses moonlight-common-c's built-in no-op renderer; sound keeps playing on the PC.
	return LiStartConnection(&si, &sc, &cl, &dr, NULL, NULL, 0, NULL, 0);
}

void ml_stream_stop(void) { LiStopConnection(); }

void ml_stream_interrupt(void) { LiInterruptConnection(); }
