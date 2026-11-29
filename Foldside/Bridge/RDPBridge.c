// RDPBridge.c — FreeRDP 3 session wrapper used by the iOS app.
// See RDPBridge.h for the threading contract.

#include "RDPBridge.h"

#include <stdlib.h>
#include <string.h>
#include <stdio.h>
#include <pthread.h>
#include <time.h>

#include <winpr/synch.h>
#include <winpr/wtypes.h>

#include <freerdp/freerdp.h>
#include <freerdp/client.h>
#include <freerdp/settings.h>
#include <freerdp/constants.h>
#include <freerdp/event.h>
#include <freerdp/graphics.h>
#include <freerdp/input.h>
#include <freerdp/scancode.h>
#include <freerdp/error.h>
#include <freerdp/gdi/gdi.h>
#include <freerdp/codec/color.h>
#include <freerdp/channels/disp.h>
#include <freerdp/client/disp.h>

typedef struct
{
	rdpClientContext common; // must be first: FreeRDP casts rdpContext* <-> this
	RDPBridge* bridge;
} BridgeContext;

typedef struct
{
	rdpPointer pointer; // must be first
	uint8_t* bgra;
} BridgePointer;

struct RDPBridge
{
	RDPCallbacks cb;

	pthread_mutex_t lock;       // context lifetime, input sends, pending requests
	pthread_mutex_t frame_lock; // frame buffer + dirty rect
	pthread_t thread;
	bool thread_started;
	bool running;
	bool connected;

	rdpContext* context;
	HANDLE wake_event; // wakes the network loop for pending requests

	// Owned copies of connection parameters.
	RDPConnectParams params;
	char* host;
	char* username;
	char* password;
	char* domain;
	char* config_dir;
	char* client_name;
	char* gw_host;
	char* gw_username;
	char* gw_password;
	char* gw_domain;

	// Display control (dynamic resolution).
	DispClientContext* disp;
	bool disp_caps_received;
	bool resize_pending;
	int32_t resize_w, resize_h;
	uint32_t resize_scale;
	uint64_t last_resize_ms;

	bool suppress_pending;
	bool suppress_value;

	// Latest frame (private copy of the GDI surface).
	uint8_t* frame;
	int32_t frame_w, frame_h, frame_stride;
	int32_t dirty_x1, dirty_y1, dirty_x2, dirty_y2; // x2/y2 exclusive; empty if x2<=x1
	uint64_t generation;

	int32_t last_mouse_x, last_mouse_y;
};

/* ---------------------------------------------------------------------------------------- */
/* helpers                                                                                   */

static char* dup_or_null(const char* s)
{
	if (!s || !*s)
		return NULL;
	return strdup(s);
}

static void scrub_free(char* s)
{
	if (!s)
		return;
	volatile char* p = s;
	while (*p)
		*p++ = 0;
	free(s);
}

static RDPBridge* bridge_from(rdpContext* context)
{
	return context ? ((BridgeContext*)context)->bridge : NULL;
}

static uint64_t now_ms(void)
{
	struct timespec ts;
	clock_gettime(CLOCK_MONOTONIC, &ts);
	return (uint64_t)ts.tv_sec * 1000u + (uint64_t)ts.tv_nsec / 1000000u;
}

static void emit_state(RDPBridge* b, RDPState state, const char* msg)
{
	if (b->cb.on_state)
		b->cb.on_state(b->cb.userdata, state, msg);
}

static void dirty_union(RDPBridge* b, int32_t x, int32_t y, int32_t w, int32_t h)
{
	if (w <= 0 || h <= 0)
		return;
	int32_t x2 = x + w, y2 = y + h;
	if (x < 0)
		x = 0;
	if (y < 0)
		y = 0;
	if (x2 > b->frame_w)
		x2 = b->frame_w;
	if (y2 > b->frame_h)
		y2 = b->frame_h;
	if (x2 <= x || y2 <= y)
		return;
	if (b->dirty_x2 <= b->dirty_x1 || b->dirty_y2 <= b->dirty_y1)
	{
		b->dirty_x1 = x;
		b->dirty_y1 = y;
		b->dirty_x2 = x2;
		b->dirty_y2 = y2;
		return;
	}
	if (x < b->dirty_x1)
		b->dirty_x1 = x;
	if (y < b->dirty_y1)
		b->dirty_y1 = y;
	if (x2 > b->dirty_x2)
		b->dirty_x2 = x2;
	if (y2 > b->dirty_y2)
		b->dirty_y2 = y2;
}

// Caller holds frame_lock.
static bool frame_realloc(RDPBridge* b, int32_t w, int32_t h)
{
	const int32_t stride = w * 4;
	uint8_t* nf = calloc((size_t)stride, (size_t)h);
	if (!nf)
		return false;
	free(b->frame);
	b->frame = nf;
	b->frame_w = w;
	b->frame_h = h;
	b->frame_stride = stride;
	b->generation++;
	b->dirty_x1 = 0;
	b->dirty_y1 = 0;
	b->dirty_x2 = w;
	b->dirty_y2 = h;
	return true;
}

// Copy a rectangle of the GDI primary surface into our private frame.
// Caller holds frame_lock.
static void frame_copy_from_gdi(RDPBridge* b, rdpGdi* gdi, int32_t x, int32_t y, int32_t w,
                                int32_t h)
{
	if (!gdi->primary_buffer || !b->frame)
		return;
	if (x < 0)
	{
		w += x;
		x = 0;
	}
	if (y < 0)
	{
		h += y;
		y = 0;
	}
	if (x + w > b->frame_w)
		w = b->frame_w - x;
	if (y + h > b->frame_h)
		h = b->frame_h - y;
	if (w <= 0 || h <= 0)
		return;
	const size_t row = (size_t)w * 4;
	for (int32_t r = 0; r < h; r++)
	{
		const uint8_t* src = gdi->primary_buffer + (size_t)(y + r) * gdi->stride + (size_t)x * 4;
		uint8_t* dst = b->frame + (size_t)(y + r) * (size_t)b->frame_stride + (size_t)x * 4;
		memcpy(dst, src, row);
	}
	dirty_union(b, x, y, w, h);
}

/* ---------------------------------------------------------------------------------------- */
/* painting                                                                                  */

static BOOL bridge_begin_paint(rdpContext* context)
{
	rdpGdi* gdi = context->gdi;
	if (!gdi || !gdi->primary || !gdi->primary->hdc || !gdi->primary->hdc->hwnd)
		return TRUE;
	HGDI_WND hwnd = gdi->primary->hdc->hwnd;
	hwnd->invalid->null = TRUE;
	hwnd->ninvalid = 0;
	return TRUE;
}

static BOOL bridge_end_paint(rdpContext* context)
{
	RDPBridge* b = bridge_from(context);
	rdpGdi* gdi = context->gdi;
	if (!b || !gdi || !gdi->primary || !gdi->primary->hdc || !gdi->primary->hdc->hwnd)
		return TRUE;

	HGDI_WND hwnd = gdi->primary->hdc->hwnd;
	if (hwnd->invalid->null)
		return TRUE;

	pthread_mutex_lock(&b->frame_lock);
	if (b->frame_w != (int32_t)gdi->width || b->frame_h != (int32_t)gdi->height)
	{
		if (!frame_realloc(b, (int32_t)gdi->width, (int32_t)gdi->height))
		{
			pthread_mutex_unlock(&b->frame_lock);
			return FALSE;
		}
		frame_copy_from_gdi(b, gdi, 0, 0, b->frame_w, b->frame_h);
	}
	else if (hwnd->ninvalid > 0 && hwnd->cinvalid)
	{
		for (INT32 i = 0; i < hwnd->ninvalid; i++)
		{
			const GDI_RGN* r = &hwnd->cinvalid[i];
			frame_copy_from_gdi(b, gdi, r->x, r->y, r->w, r->h);
		}
	}
	else
	{
		const GDI_RGN* r = hwnd->invalid;
		frame_copy_from_gdi(b, gdi, r->x, r->y, r->w, r->h);
	}
	pthread_mutex_unlock(&b->frame_lock);

	if (b->cb.on_frame)
		b->cb.on_frame(b->cb.userdata);
	return TRUE;
}

static BOOL bridge_desktop_resize(rdpContext* context)
{
	RDPBridge* b = bridge_from(context);
	rdpSettings* settings = context->settings;
	const UINT32 w = freerdp_settings_get_uint32(settings, FreeRDP_DesktopWidth);
	const UINT32 h = freerdp_settings_get_uint32(settings, FreeRDP_DesktopHeight);

	if (!gdi_resize(context->gdi, w, h))
		return FALSE;

	pthread_mutex_lock(&b->frame_lock);
	const bool ok = frame_realloc(b, (int32_t)w, (int32_t)h);
	if (ok)
		frame_copy_from_gdi(b, context->gdi, 0, 0, (int32_t)w, (int32_t)h);
	pthread_mutex_unlock(&b->frame_lock);
	if (!ok)
		return FALSE;

	if (b->cb.on_resize)
		b->cb.on_resize(b->cb.userdata, (int32_t)w, (int32_t)h);
	if (b->cb.on_frame)
		b->cb.on_frame(b->cb.userdata);
	return TRUE;
}

/* ---------------------------------------------------------------------------------------- */
/* pointer                                                                                   */

static BOOL bridge_pointer_new(rdpContext* context, rdpPointer* pointer)
{
	BridgePointer* p = (BridgePointer*)pointer;
	if (pointer->width == 0 || pointer->height == 0)
		return TRUE;
	const size_t size = (size_t)pointer->width * pointer->height * 4;
	p->bgra = calloc(1, size);
	if (!p->bgra)
		return FALSE;
	if (!freerdp_image_copy_from_pointer_data(
	        p->bgra, PIXEL_FORMAT_BGRA32, pointer->width * 4, 0, 0, pointer->width,
	        pointer->height, pointer->xorMaskData, pointer->lengthXorMask, pointer->andMaskData,
	        pointer->lengthAndMask, pointer->xorBpp, &context->gdi->palette))
	{
		free(p->bgra);
		p->bgra = NULL;
		return FALSE;
	}
	return TRUE;
}

static void bridge_pointer_free(rdpContext* context, rdpPointer* pointer)
{
	(void)context;
	BridgePointer* p = (BridgePointer*)pointer;
	free(p->bgra);
	p->bgra = NULL;
}

static BOOL bridge_pointer_set(rdpContext* context, rdpPointer* pointer)
{
	RDPBridge* b = bridge_from(context);
	BridgePointer* p = (BridgePointer*)pointer;
	if (b && b->cb.on_cursor)
	{
		if (p->bgra)
			b->cb.on_cursor(b->cb.userdata, p->bgra, (int32_t)pointer->width,
			                (int32_t)pointer->height, (int32_t)pointer->xPos,
			                (int32_t)pointer->yPos);
		else
			b->cb.on_cursor(b->cb.userdata, NULL, 0, 0, 0, 0);
	}
	return TRUE;
}

static BOOL bridge_pointer_set_null(rdpContext* context)
{
	RDPBridge* b = bridge_from(context);
	if (b && b->cb.on_cursor)
		b->cb.on_cursor(b->cb.userdata, NULL, 0, 0, 0, 0);
	return TRUE;
}

static BOOL bridge_pointer_set_default(rdpContext* context)
{
	RDPBridge* b = bridge_from(context);
	if (b && b->cb.on_cursor)
		b->cb.on_cursor(b->cb.userdata, NULL, -1, -1, 0, 0);
	return TRUE;
}

static BOOL bridge_pointer_set_position(rdpContext* context, UINT32 x, UINT32 y)
{
	RDPBridge* b = bridge_from(context);
	if (b)
	{
		b->last_mouse_x = (int32_t)x;
		b->last_mouse_y = (int32_t)y;
		if (b->cb.on_cursor_position)
			b->cb.on_cursor_position(b->cb.userdata, (int32_t)x, (int32_t)y);
	}
	return TRUE;
}

static BOOL bridge_register_pointer(rdpGraphics* graphics)
{
	rdpPointer pointer = { 0 };
	pointer.size = sizeof(BridgePointer);
	pointer.New = bridge_pointer_new;
	pointer.Free = bridge_pointer_free;
	pointer.Set = bridge_pointer_set;
	pointer.SetNull = bridge_pointer_set_null;
	pointer.SetDefault = bridge_pointer_set_default;
	pointer.SetPosition = bridge_pointer_set_position;
	graphics_register_pointer(graphics, &pointer);
	return TRUE;
}

/* ---------------------------------------------------------------------------------------- */
/* display control channel                                                                   */

static UINT bridge_disp_caps(DispClientContext* disp, UINT32 maxNumMonitors, UINT32 factorA,
                             UINT32 factorB)
{
	(void)maxNumMonitors;
	(void)factorA;
	(void)factorB;
	RDPBridge* b = (RDPBridge*)disp->custom;
	if (b)
	{
		pthread_mutex_lock(&b->lock);
		b->disp_caps_received = true;
		pthread_mutex_unlock(&b->lock);
		if (b->wake_event)
			(void)SetEvent(b->wake_event);
	}
	return CHANNEL_RC_OK;
}

static void bridge_on_channel_connected(void* ctx, const ChannelConnectedEventArgs* e)
{
	rdpContext* context = (rdpContext*)ctx;
	RDPBridge* b = bridge_from(context);
	if (b && strcmp(e->name, DISP_DVC_CHANNEL_NAME) == 0)
	{
		DispClientContext* disp = (DispClientContext*)e->pInterface;
		disp->custom = b;
		disp->DisplayControlCaps = bridge_disp_caps;
		pthread_mutex_lock(&b->lock);
		b->disp = disp;
		pthread_mutex_unlock(&b->lock);
		return;
	}
	freerdp_client_OnChannelConnectedEventHandler(ctx, e);
}

static void bridge_on_channel_disconnected(void* ctx, const ChannelDisconnectedEventArgs* e)
{
	rdpContext* context = (rdpContext*)ctx;
	RDPBridge* b = bridge_from(context);
	if (b && strcmp(e->name, DISP_DVC_CHANNEL_NAME) == 0)
	{
		pthread_mutex_lock(&b->lock);
		b->disp = NULL;
		b->disp_caps_received = false;
		pthread_mutex_unlock(&b->lock);
		return;
	}
	freerdp_client_OnChannelDisconnectedEventHandler(ctx, e);
}

static uint32_t clamp_u32(uint32_t v, uint32_t lo, uint32_t hi)
{
	return v < lo ? lo : (v > hi ? hi : v);
}

static uint32_t device_scale_for(uint32_t desktop_scale)
{
	if (desktop_scale >= 180)
		return 180;
	if (desktop_scale >= 140)
		return 140;
	return 100;
}

// Runs on the network thread.
static void process_pending(RDPBridge* b)
{
	pthread_mutex_lock(&b->lock);
	rdpContext* context = b->context;

	if (b->suppress_pending && context && b->connected)
	{
		b->suppress_pending = false;
		const bool suppress = b->suppress_value;
		const UINT32 w = freerdp_settings_get_uint32(context->settings, FreeRDP_DesktopWidth);
		const UINT32 h = freerdp_settings_get_uint32(context->settings, FreeRDP_DesktopHeight);
		RECTANGLE_16 area = { 0, 0, (UINT16)w, (UINT16)h };
		if (context->update && context->update->SuppressOutput)
			(void)context->update->SuppressOutput(context, suppress ? 0 : 1,
			                                      suppress ? NULL : &area);
	}

	if (b->resize_pending && b->disp && b->disp_caps_received && b->connected)
	{
		// Windows gets unhappy when hammered with layout changes; space them out.
		const uint64_t now = now_ms();
		if (now - b->last_resize_ms >= 250)
		{
			b->resize_pending = false;
			b->last_resize_ms = now;
			DISPLAY_CONTROL_MONITOR_LAYOUT layout = { 0 };
			layout.Flags = DISPLAY_CONTROL_MONITOR_PRIMARY;
			layout.Width = clamp_u32((uint32_t)b->resize_w & ~1u, 200, 8192);
			layout.Height = clamp_u32((uint32_t)b->resize_h, 200, 8192);
			layout.Orientation = 0; // landscape — we only change the pixel size
			layout.DesktopScaleFactor = clamp_u32(b->resize_scale ? b->resize_scale : 100, 100, 500);
			layout.DeviceScaleFactor = device_scale_for(layout.DesktopScaleFactor);
			const UINT32 curW = freerdp_settings_get_uint32(context->settings, FreeRDP_DesktopWidth);
			const UINT32 curH = freerdp_settings_get_uint32(context->settings, FreeRDP_DesktopHeight);
			const UINT32 curS = freerdp_settings_get_uint32(context->settings, FreeRDP_DesktopScaleFactor);
			if (layout.Width != curW || layout.Height != curH ||
			    layout.DesktopScaleFactor != curS)
			{
				(void)freerdp_settings_set_uint32(context->settings, FreeRDP_DesktopScaleFactor,
				                                  layout.DesktopScaleFactor);
				(void)freerdp_settings_set_uint32(context->settings, FreeRDP_DeviceScaleFactor,
				                                  layout.DeviceScaleFactor);
				(void)b->disp->SendMonitorLayout(b->disp, 1, &layout);
			}
		}
	}
	pthread_mutex_unlock(&b->lock);
}

/* ---------------------------------------------------------------------------------------- */
/* instance callbacks                                                                        */

static BOOL bridge_pre_connect(freerdp* instance)
{
	rdpContext* context = instance->context;
	rdpSettings* settings = context->settings;

	if (!freerdp_settings_set_uint32(settings, FreeRDP_OsMajorType, OSMAJORTYPE_IOS))
		return FALSE;
	if (!freerdp_settings_set_uint32(settings, FreeRDP_OsMinorType, OSMINORTYPE_UNSPECIFIED))
		return FALSE;

	if (PubSub_SubscribeChannelConnected(context->pubSub, bridge_on_channel_connected) < 0)
		return FALSE;
	if (PubSub_SubscribeChannelDisconnected(context->pubSub, bridge_on_channel_disconnected) < 0)
		return FALSE;
	return TRUE;
}

static BOOL bridge_post_connect(freerdp* instance)
{
	rdpContext* context = instance->context;
	RDPBridge* b = bridge_from(context);

	if (!gdi_init(instance, PIXEL_FORMAT_BGRA32))
		return FALSE;
	if (!bridge_register_pointer(context->graphics))
		return FALSE;

	context->update->BeginPaint = bridge_begin_paint;
	context->update->EndPaint = bridge_end_paint;
	context->update->DesktopResize = bridge_desktop_resize;

	rdpGdi* gdi = context->gdi;
	pthread_mutex_lock(&b->frame_lock);
	const bool ok = frame_realloc(b, (int32_t)gdi->width, (int32_t)gdi->height);
	pthread_mutex_unlock(&b->frame_lock);
	if (!ok)
		return FALSE;

	pthread_mutex_lock(&b->lock);
	b->connected = true;
	pthread_mutex_unlock(&b->lock);

	if (b->cb.on_resize)
		b->cb.on_resize(b->cb.userdata, (int32_t)gdi->width, (int32_t)gdi->height);
	emit_state(b, RDP_STATE_CONNECTED, NULL);
	return TRUE;
}

static void bridge_post_disconnect(freerdp* instance)
{
	if (!instance || !instance->context)
		return;
	rdpContext* context = instance->context;
	RDPBridge* b = bridge_from(context);
	if (b)
	{
		pthread_mutex_lock(&b->lock);
		b->connected = false;
		b->disp = NULL;
		b->disp_caps_received = false;
		pthread_mutex_unlock(&b->lock);
	}
	PubSub_UnsubscribeChannelConnected(context->pubSub, bridge_on_channel_connected);
	PubSub_UnsubscribeChannelDisconnected(context->pubSub, bridge_on_channel_disconnected);
	gdi_free(instance);
}

// Credentials are supplied up front; if the server still asks (e.g. wrong
// password on a retry) we answer with what we have rather than blocking.
static BOOL bridge_authenticate_ex(freerdp* instance, char** username, char** password,
                                   char** domain, rdp_auth_reason reason)
{
	(void)instance;
	(void)reason;
	if (!*username)
		*username = strdup("");
	if (!*password)
		*password = strdup("");
	if (!*domain)
		*domain = strdup("");
	return (*username && *password && *domain) ? TRUE : FALSE;
}

static DWORD map_decision(RDPCertDecision d)
{
	switch (d)
	{
		case RDP_CERT_ACCEPT_PERMANENTLY:
			return 1;
		case RDP_CERT_ACCEPT_ONCE:
			return 2;
		default:
			return 0;
	}
}

static DWORD bridge_verify_certificate_ex(freerdp* instance, const char* host, UINT16 port,
                                          const char* common_name, const char* subject,
                                          const char* issuer, const char* fingerprint,
                                          DWORD flags)
{
	(void)flags;
	RDPBridge* b = bridge_from(instance->context);
	if (!b || !b->cb.on_verify_certificate)
		return 0;
	return map_decision(b->cb.on_verify_certificate(b->cb.userdata, host, port, common_name,
	                                                subject, issuer, fingerprint, false));
}

static DWORD bridge_verify_changed_certificate_ex(freerdp* instance, const char* host,
                                                  UINT16 port, const char* common_name,
                                                  const char* subject, const char* issuer,
                                                  const char* fingerprint,
                                                  const char* old_subject,
                                                  const char* old_issuer,
                                                  const char* old_fingerprint, DWORD flags)
{
	(void)old_subject;
	(void)old_issuer;
	(void)old_fingerprint;
	(void)flags;
	RDPBridge* b = bridge_from(instance->context);
	if (!b || !b->cb.on_verify_certificate)
		return 0;
	return map_decision(b->cb.on_verify_certificate(b->cb.userdata, host, port, common_name,
	                                                subject, issuer, fingerprint, true));
}

static BOOL bridge_client_new(freerdp* instance, rdpContext* context)
{
	(void)context;
	instance->PreConnect = bridge_pre_connect;
	instance->PostConnect = bridge_post_connect;
	instance->PostDisconnect = bridge_post_disconnect;
	instance->AuthenticateEx = bridge_authenticate_ex;
	instance->VerifyCertificateEx = bridge_verify_certificate_ex;
	instance->VerifyChangedCertificateEx = bridge_verify_changed_certificate_ex;
	return TRUE;
}

static void bridge_client_free(freerdp* instance, rdpContext* context)
{
	(void)instance;
	(void)context;
}

/* ---------------------------------------------------------------------------------------- */
/* settings                                                                                  */

#define SET_STR(key, val)                                              \
	do                                                                 \
	{                                                                  \
		if ((val) && !freerdp_settings_set_string(settings, key, val)) \
			return false;                                              \
	} while (0)
#define SET_BOOL(key, val)                                   \
	do                                                       \
	{                                                        \
		if (!freerdp_settings_set_bool(settings, key, val)) \
			return false;                                    \
	} while (0)
#define SET_U32(key, val)                                      \
	do                                                         \
	{                                                          \
		if (!freerdp_settings_set_uint32(settings, key, val)) \
			return false;                                      \
	} while (0)

static bool apply_settings(RDPBridge* b, rdpSettings* settings)
{
	const RDPConnectParams* p = &b->params;

	SET_STR(FreeRDP_ServerHostname, b->host);
	SET_U32(FreeRDP_ServerPort, p->port ? p->port : 3389);
	SET_STR(FreeRDP_Username, b->username);
	SET_STR(FreeRDP_Password, b->password);
	SET_STR(FreeRDP_Domain, b->domain);
	SET_STR(FreeRDP_ConfigPath, b->config_dir);
	SET_STR(FreeRDP_ClientHostname, b->client_name);

	const uint32_t w = clamp_u32((uint32_t)p->width & ~1u, 200, 8192);
	const uint32_t h = clamp_u32((uint32_t)p->height, 200, 8192);
	SET_U32(FreeRDP_DesktopWidth, w);
	SET_U32(FreeRDP_DesktopHeight, h);
	SET_U32(FreeRDP_ColorDepth, 32);

	const uint32_t scale = clamp_u32(p->scale_percent ? p->scale_percent : 100, 100, 500);
	SET_U32(FreeRDP_DesktopScaleFactor, scale);
	SET_U32(FreeRDP_DeviceScaleFactor, device_scale_for(scale));

	SET_BOOL(FreeRDP_SoftwareGdi, TRUE);
	SET_BOOL(FreeRDP_SupportGraphicsPipeline, TRUE);
	SET_BOOL(FreeRDP_GfxProgressive, TRUE);
	SET_BOOL(FreeRDP_RemoteFxCodec, TRUE);
	// H.264 is decoded by VideoToolbox (hardware) in the iOS build. FreeRDP only probes
	// for a decoder at runtime with dynamically loaded backends, so the app exposes a
	// per-connection switch as the fallback. AVC444 keeps text sharp (full chroma).
	SET_BOOL(FreeRDP_GfxH264, p->h264 ? TRUE : FALSE);
	SET_BOOL(FreeRDP_GfxAVC444, p->h264 ? TRUE : FALSE);
	SET_BOOL(FreeRDP_GfxAVC444v2, p->h264 ? TRUE : FALSE);

	SET_BOOL(FreeRDP_SupportDisplayControl, p->dynamic_resolution ? TRUE : FALSE);
	SET_BOOL(FreeRDP_DynamicResolutionUpdate, p->dynamic_resolution ? TRUE : FALSE);
	SET_BOOL(FreeRDP_SupportDynamicChannels, TRUE);

	SET_BOOL(FreeRDP_FastPathInput, TRUE);
	SET_BOOL(FreeRDP_UnicodeInput, TRUE);
	SET_BOOL(FreeRDP_AutoReconnectionEnabled, TRUE);
	SET_BOOL(FreeRDP_CertificateCallbackPreferPEM, FALSE);
	SET_BOOL(FreeRDP_ConsoleSession, p->admin_session ? TRUE : FALSE);

	SET_BOOL(FreeRDP_NetworkAutoDetect, TRUE);
	SET_U32(FreeRDP_ConnectionType, CONNECTION_TYPE_AUTODETECT);
	if (p->prefer_quality)
	{
		SET_BOOL(FreeRDP_AllowFontSmoothing, TRUE);
		SET_BOOL(FreeRDP_AllowDesktopComposition, TRUE);
	}
	else
	{
		SET_BOOL(FreeRDP_DisableWallpaper, TRUE);
		SET_BOOL(FreeRDP_DisableFullWindowDrag, TRUE);
		SET_BOOL(FreeRDP_DisableMenuAnims, TRUE);
		SET_BOOL(FreeRDP_AllowFontSmoothing, TRUE);
	}

	if (b->gw_host)
	{
		SET_BOOL(FreeRDP_GatewayEnabled, TRUE);
		SET_STR(FreeRDP_GatewayHostname, b->gw_host);
		SET_U32(FreeRDP_GatewayPort, p->gateway_port ? p->gateway_port : 443);
		SET_BOOL(FreeRDP_GatewayHttpTransport, TRUE);
		SET_BOOL(FreeRDP_GatewayRpcTransport, TRUE);
		if (b->gw_username)
		{
			SET_BOOL(FreeRDP_GatewayUseSameCredentials, FALSE);
			SET_STR(FreeRDP_GatewayUsername, b->gw_username);
			SET_STR(FreeRDP_GatewayPassword, b->gw_password);
			SET_STR(FreeRDP_GatewayDomain, b->gw_domain);
		}
		else
		{
			SET_BOOL(FreeRDP_GatewayUseSameCredentials, TRUE);
		}
	}
	return true;
}

/* ---------------------------------------------------------------------------------------- */
/* network thread                                                                            */

static const char* describe_error(rdpContext* context)
{
	const UINT32 code = freerdp_get_last_error(context);
	switch (code)
	{
		case FREERDP_ERROR_AUTHENTICATION_FAILED:
		case FREERDP_ERROR_CONNECT_LOGON_FAILURE:
		case FREERDP_ERROR_CONNECT_WRONG_PASSWORD:
			return "The user name or password is incorrect.";
		case FREERDP_ERROR_CONNECT_ACCOUNT_LOCKED_OUT:
			return "This account is locked out.";
		case FREERDP_ERROR_CONNECT_ACCOUNT_DISABLED:
			return "This account is disabled.";
		case FREERDP_ERROR_CONNECT_PASSWORD_EXPIRED:
		case FREERDP_ERROR_CONNECT_PASSWORD_MUST_CHANGE:
			return "The password has expired. Change it on the PC first.";
		case FREERDP_ERROR_DNS_NAME_NOT_FOUND:
			return "Couldn't find that computer name. Check the address.";
		case FREERDP_ERROR_CONNECT_TRANSPORT_FAILED:
		case FREERDP_ERROR_CONNECT_FAILED:
			return "Couldn't reach the PC. Make sure it's on, Remote Desktop is enabled, and "
			       "port 3389 is reachable from this network.";
		case FREERDP_ERROR_TLS_CONNECT_FAILED:
			return "The secure connection failed (TLS).";
		case FREERDP_ERROR_CONNECT_CANCELLED:
			return "Connection cancelled.";
		default:
			break;
	}
	const char* s = freerdp_get_last_error_string(code);
	return (s && *s) ? s : "The connection failed.";
}

static void* network_thread(void* arg)
{
	RDPBridge* b = (RDPBridge*)arg;

	RDP_CLIENT_ENTRY_POINTS ep = { 0 };
	ep.Version = RDP_CLIENT_INTERFACE_VERSION;
	ep.Size = sizeof(RDP_CLIENT_ENTRY_POINTS_V1);
	ep.ContextSize = sizeof(BridgeContext);
	ep.ClientNew = bridge_client_new;
	ep.ClientFree = bridge_client_free;

	emit_state(b, RDP_STATE_CONNECTING, NULL);

	rdpContext* context = freerdp_client_context_new(&ep);
	if (!context)
	{
		emit_state(b, RDP_STATE_FAILED, "Out of memory creating the session.");
		goto out_nocontext;
	}
	((BridgeContext*)context)->bridge = b;

	if (!apply_settings(b, context->settings))
	{
		emit_state(b, RDP_STATE_FAILED, "Invalid connection settings.");
		goto out;
	}

	pthread_mutex_lock(&b->lock);
	b->context = context;
	pthread_mutex_unlock(&b->lock);

	if (freerdp_client_start(context) != 0)
	{
		emit_state(b, RDP_STATE_FAILED, "Couldn't start the session.");
		goto out;
	}

	if (!freerdp_connect(context->instance))
	{
		const UINT32 code = freerdp_get_last_error(context);
		if (code == FREERDP_ERROR_CONNECT_CANCELLED)
			emit_state(b, RDP_STATE_DISCONNECTED, NULL);
		else
			emit_state(b, RDP_STATE_FAILED, describe_error(context));
		(void)freerdp_client_stop(context);
		goto out;
	}

	bool failed = false;
	while (!freerdp_shall_disconnect_context(context))
	{
		HANDLE handles[MAXIMUM_WAIT_OBJECTS] = { 0 };
		DWORD count = freerdp_get_event_handles(context, handles, ARRAYSIZE(handles) - 1);
		if (count == 0)
		{
			failed = true;
			break;
		}
		handles[count++] = b->wake_event;

		const DWORD status = WaitForMultipleObjects(count, handles, FALSE, 250);
		if (status == WAIT_FAILED)
		{
			failed = true;
			break;
		}
		(void)ResetEvent(b->wake_event);
		process_pending(b);

		if (!freerdp_check_event_handles(context))
		{
			if (client_auto_reconnect(context->instance))
				continue;
			if (freerdp_get_last_error(context) != FREERDP_ERROR_SUCCESS)
				failed = true;
			break;
		}
	}

	const UINT32 last = freerdp_get_last_error(context);
	char reason[256] = { 0 };
	if (failed && last != FREERDP_ERROR_CONNECT_CANCELLED)
		snprintf(reason, sizeof(reason), "%s", describe_error(context));

	(void)freerdp_disconnect(context->instance);
	(void)freerdp_client_stop(context);

	if (reason[0])
		emit_state(b, RDP_STATE_FAILED, reason);
	else
		emit_state(b, RDP_STATE_DISCONNECTED, NULL);

out:
	pthread_mutex_lock(&b->lock);
	b->context = NULL;
	b->connected = false;
	b->disp = NULL;
	pthread_mutex_unlock(&b->lock);
	freerdp_client_context_free(context);

out_nocontext:
	pthread_mutex_lock(&b->lock);
	b->running = false;
	pthread_mutex_unlock(&b->lock);
	return NULL;
}

/* ---------------------------------------------------------------------------------------- */
/* public API                                                                                */

RDPBridge* rdp_bridge_new(RDPCallbacks callbacks)
{
	RDPBridge* b = calloc(1, sizeof(RDPBridge));
	if (!b)
		return NULL;
	b->cb = callbacks;
	pthread_mutex_init(&b->lock, NULL);
	pthread_mutex_init(&b->frame_lock, NULL);
	b->wake_event = CreateEventA(NULL, TRUE, FALSE, NULL);
	if (!b->wake_event)
	{
		pthread_mutex_destroy(&b->lock);
		pthread_mutex_destroy(&b->frame_lock);
		free(b);
		return NULL;
	}
	return b;
}

static void free_params(RDPBridge* b)
{
	free(b->host);
	free(b->username);
	scrub_free(b->password);
	free(b->domain);
	free(b->config_dir);
	free(b->client_name);
	free(b->gw_host);
	free(b->gw_username);
	scrub_free(b->gw_password);
	free(b->gw_domain);
	b->host = b->username = b->password = b->domain = NULL;
	b->config_dir = b->client_name = NULL;
	b->gw_host = b->gw_username = b->gw_password = b->gw_domain = NULL;
}

void rdp_bridge_free(RDPBridge* b)
{
	if (!b)
		return;
	rdp_bridge_disconnect(b);
	if (b->thread_started)
	{
		pthread_join(b->thread, NULL);
		b->thread_started = false;
	}
	free_params(b);
	free(b->frame);
	(void)CloseHandle(b->wake_event);
	pthread_mutex_destroy(&b->lock);
	pthread_mutex_destroy(&b->frame_lock);
	free(b);
}

bool rdp_bridge_connect(RDPBridge* b, const RDPConnectParams* p)
{
	if (!b || !p || !p->host || !*p->host)
		return false;

	pthread_mutex_lock(&b->lock);
	if (b->running)
	{
		pthread_mutex_unlock(&b->lock);
		return false;
	}
	pthread_mutex_unlock(&b->lock);

	if (b->thread_started)
	{
		pthread_join(b->thread, NULL); // reap a previous, finished session
		b->thread_started = false;
	}

	free_params(b);
	b->params = *p;
	b->host = dup_or_null(p->host);
	b->username = dup_or_null(p->username);
	b->password = dup_or_null(p->password);
	b->domain = dup_or_null(p->domain);
	b->config_dir = dup_or_null(p->config_dir);
	b->client_name = dup_or_null(p->client_name);
	b->gw_host = dup_or_null(p->gateway_host);
	b->gw_username = dup_or_null(p->gateway_username);
	b->gw_password = dup_or_null(p->gateway_password);
	b->gw_domain = dup_or_null(p->gateway_domain);
	// Don't keep dangling caller pointers around.
	b->params.host = b->params.username = b->params.password = b->params.domain = NULL;
	b->params.config_dir = b->params.client_name = NULL;
	b->params.gateway_host = b->params.gateway_username = NULL;
	b->params.gateway_password = b->params.gateway_domain = NULL;

	b->resize_pending = false;
	b->suppress_pending = false;
	b->last_resize_ms = 0;

	pthread_mutex_lock(&b->lock);
	b->running = true;
	pthread_mutex_unlock(&b->lock);

	pthread_attr_t attr;
	pthread_attr_init(&attr);
	pthread_attr_setstacksize(&attr, 4 * 1024 * 1024);
	const int rc = pthread_create(&b->thread, &attr, network_thread, b);
	pthread_attr_destroy(&attr);
	if (rc != 0)
	{
		pthread_mutex_lock(&b->lock);
		b->running = false;
		pthread_mutex_unlock(&b->lock);
		return false;
	}
	b->thread_started = true;
	return true;
}

void rdp_bridge_disconnect(RDPBridge* b)
{
	if (!b)
		return;
	pthread_mutex_lock(&b->lock);
	if (b->context)
		(void)freerdp_abort_connect_context(b->context);
	pthread_mutex_unlock(&b->lock);
	(void)SetEvent(b->wake_event);
}

bool rdp_bridge_is_connected(RDPBridge* b)
{
	if (!b)
		return false;
	pthread_mutex_lock(&b->lock);
	const bool c = b->connected;
	pthread_mutex_unlock(&b->lock);
	return c;
}

void rdp_bridge_send_mouse(RDPBridge* b, uint16_t flags, int32_t x, int32_t y)
{
	if (!b)
		return;
	pthread_mutex_lock(&b->lock);
	if (b->connected && b->context)
	{
		const int32_t maxX = b->frame_w > 0 ? b->frame_w - 1 : 0;
		const int32_t maxY = b->frame_h > 0 ? b->frame_h - 1 : 0;
		if (x < 0)
			x = 0;
		if (y < 0)
			y = 0;
		if (x > maxX)
			x = maxX;
		if (y > maxY)
			y = maxY;
		b->last_mouse_x = x;
		b->last_mouse_y = y;
		(void)freerdp_input_send_mouse_event(b->context->input, flags, (UINT16)x, (UINT16)y);
	}
	pthread_mutex_unlock(&b->lock);
}

void rdp_bridge_send_wheel(RDPBridge* b, int32_t delta, bool horizontal, int32_t x, int32_t y)
{
	if (!b || delta == 0)
		return;
	// The wire format is a 9-bit two's-complement rotation; split big deltas.
	while (delta != 0)
	{
		int32_t step = delta;
		if (step > 255)
			step = 255;
		if (step < -255)
			step = -255;
		// RDP's horizontal wheel uses the opposite sign convention.
		const int32_t wire = horizontal ? -step : step;
		uint16_t flags = horizontal ? RDP_PTR_HWHEEL : RDP_PTR_WHEEL;
		flags |= (uint16_t)((uint32_t)wire & RDP_PTR_WHEEL_MASK);
		rdp_bridge_send_mouse(b, flags, x, y);
		delta -= step;
	}
}

void rdp_bridge_send_scancode(RDPBridge* b, uint32_t scancode, bool down)
{
	if (!b)
		return;
	pthread_mutex_lock(&b->lock);
	if (b->connected && b->context)
	{
		if (scancode == RDP_SCANCODE_PAUSE)
		{
			if (down)
				(void)freerdp_input_send_keyboard_pause_event(b->context->input);
		}
		else
		{
			(void)freerdp_input_send_keyboard_event_ex(b->context->input, down ? TRUE : FALSE,
			                                           FALSE, scancode);
		}
	}
	pthread_mutex_unlock(&b->lock);
}

void rdp_bridge_send_unicode(RDPBridge* b, uint16_t code_unit, bool down)
{
	if (!b)
		return;
	pthread_mutex_lock(&b->lock);
	if (b->connected && b->context)
		(void)freerdp_input_send_unicode_keyboard_event(
		    b->context->input, down ? 0 : KBD_FLAGS_RELEASE, code_unit);
	pthread_mutex_unlock(&b->lock);
}

void rdp_bridge_send_ctrl_alt_del(RDPBridge* b)
{
	rdp_bridge_send_scancode(b, RDP_SCANCODE_LCONTROL, true);
	rdp_bridge_send_scancode(b, RDP_SCANCODE_LMENU, true);
	rdp_bridge_send_scancode(b, RDP_SCANCODE_DELETE, true);
	rdp_bridge_send_scancode(b, RDP_SCANCODE_DELETE, false);
	rdp_bridge_send_scancode(b, RDP_SCANCODE_LMENU, false);
	rdp_bridge_send_scancode(b, RDP_SCANCODE_LCONTROL, false);
}

void rdp_bridge_request_resize(RDPBridge* b, int32_t width, int32_t height,
                               uint32_t scale_percent)
{
	if (!b || width <= 0 || height <= 0)
		return;
	pthread_mutex_lock(&b->lock);
	b->resize_pending = true;
	b->resize_w = width;
	b->resize_h = height;
	b->resize_scale = scale_percent;
	pthread_mutex_unlock(&b->lock);
	(void)SetEvent(b->wake_event);
}

void rdp_bridge_set_suppress_output(RDPBridge* b, bool suppress)
{
	if (!b)
		return;
	pthread_mutex_lock(&b->lock);
	b->suppress_pending = true;
	b->suppress_value = suppress;
	pthread_mutex_unlock(&b->lock);
	(void)SetEvent(b->wake_event);
}

bool rdp_bridge_lock_frame(RDPBridge* b, RDPFrame* out)
{
	if (!b || !out)
		return false;
	pthread_mutex_lock(&b->frame_lock);
	if (!b->frame)
	{
		pthread_mutex_unlock(&b->frame_lock);
		return false;
	}
	out->pixels = b->frame;
	out->width = b->frame_w;
	out->height = b->frame_h;
	out->stride = b->frame_stride;
	out->generation = b->generation;
	if (b->dirty_x2 > b->dirty_x1 && b->dirty_y2 > b->dirty_y1)
	{
		out->dirty_x = b->dirty_x1;
		out->dirty_y = b->dirty_y1;
		out->dirty_w = b->dirty_x2 - b->dirty_x1;
		out->dirty_h = b->dirty_y2 - b->dirty_y1;
	}
	else
	{
		out->dirty_x = out->dirty_y = out->dirty_w = out->dirty_h = 0;
	}
	b->dirty_x1 = b->dirty_y1 = b->dirty_x2 = b->dirty_y2 = 0;
	return true; // frame_lock stays held until rdp_bridge_unlock_frame
}

void rdp_bridge_unlock_frame(RDPBridge* b)
{
	if (b)
		pthread_mutex_unlock(&b->frame_lock);
}
