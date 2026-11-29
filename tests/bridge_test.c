// Headless integration test for RDPBridge. Connects to an RDP server, checks that
// frames arrive, exercises input + dynamic resize + suppress-output, then disconnects.
//
//   bridge_test <host> <port> [user] [password] [seconds]
//
// Exit code 0 on success. Used on Linux CI against FreeRDP's sample server, and can
// be pointed at a real Windows PC to smoke-test credentials/NLA from a desktop.

#include "../Foldside/Bridge/RDPBridge.h"

#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>
#include <pthread.h>
#include <stdatomic.h>

static atomic_int g_state = RDP_STATE_IDLE;
static atomic_int g_frames = 0;
static atomic_int g_resizes = 0;
static atomic_int g_cursors = 0;
static atomic_int g_certs = 0;
static int g_w = 0, g_h = 0;

static void on_state(void* ud, RDPState s, const char* msg)
{
	(void)ud;
	static const char* names[] = { "IDLE", "CONNECTING", "CONNECTED", "DISCONNECTED", "FAILED" };
	printf("[state] %s%s%s\n", names[s], msg ? ": " : "", msg ? msg : "");
	fflush(stdout);
	atomic_store(&g_state, s);
}

static void on_resize(void* ud, int32_t w, int32_t h)
{
	(void)ud;
	printf("[resize] %dx%d\n", w, h);
	g_w = w;
	g_h = h;
	atomic_fetch_add(&g_resizes, 1);
}

static void on_frame(void* ud)
{
	(void)ud;
	atomic_fetch_add(&g_frames, 1);
}

static void on_cursor(void* ud, const uint8_t* px, int32_t w, int32_t h, int32_t hx, int32_t hy)
{
	(void)ud;
	(void)px;
	printf("[cursor] %dx%d hot=%d,%d %s\n", w, h, hx, hy, px ? "image" : "null/default");
	atomic_fetch_add(&g_cursors, 1);
}

static void on_cursor_pos(void* ud, int32_t x, int32_t y)
{
	(void)ud;
	printf("[cursor-pos] %d,%d\n", x, y);
}

static RDPCertDecision on_cert(void* ud, const char* host, uint16_t port, const char* cn,
                               const char* subject, const char* issuer, const char* fp,
                               bool changed)
{
	(void)ud;
	printf("[cert] %s:%u cn=%s subject=%s issuer=%s fp=%s changed=%d\n", host, port, cn,
	       subject, issuer, fp, changed);
	atomic_fetch_add(&g_certs, 1);
	return RDP_CERT_ACCEPT_ONCE;
}

static int wait_for(int (*pred)(void), int ms)
{
	for (int i = 0; i < ms / 10; i++)
	{
		if (pred())
			return 1;
		usleep(10000);
	}
	return pred();
}

static int is_connected(void) { return atomic_load(&g_state) == RDP_STATE_CONNECTED; }
static int is_done(void)
{
	const int s = atomic_load(&g_state);
	return s == RDP_STATE_DISCONNECTED || s == RDP_STATE_FAILED;
}
static int has_frames(void) { return atomic_load(&g_frames) > 0; }

int main(int argc, char** argv)
{
	if (argc < 3)
	{
		fprintf(stderr, "usage: %s host port [user] [pass] [seconds]\n", argv[0]);
		return 2;
	}
	const int seconds = argc > 5 ? atoi(argv[5]) : 3;

	RDPCallbacks cb = { 0 };
	cb.on_state = on_state;
	cb.on_resize = on_resize;
	cb.on_frame = on_frame;
	cb.on_cursor = on_cursor;
	cb.on_cursor_position = on_cursor_pos;
	cb.on_verify_certificate = on_cert;

	RDPBridge* b = rdp_bridge_new(cb);
	if (!b)
		return 3;

	char cfg[] = "/tmp/foldside-test-XXXXXX";
	if (!mkdtemp(cfg))
		return 3;

	RDPConnectParams p = { 0 };
	p.host = argv[1];
	p.port = (uint16_t)atoi(argv[2]);
	p.username = argc > 3 ? argv[3] : "test";
	p.password = argc > 4 ? argv[4] : "test";
	p.width = 1180;
	p.height = 820;
	p.scale_percent = 150;
	p.dynamic_resolution = true;
	p.prefer_quality = true;
	p.config_dir = cfg;
	p.client_name = "Foldside-Test";
	p.h264 = true; // must be harmless when the build has no H.264 backend (Linux CI)

	if (!rdp_bridge_connect(b, &p))
	{
		fprintf(stderr, "connect() refused\n");
		return 4;
	}
	// Second connect while running must be refused.
	if (rdp_bridge_connect(b, &p))
	{
		fprintf(stderr, "double connect was accepted\n");
		return 4;
	}

	if (!wait_for(is_connected, 15000))
	{
		fprintf(stderr, "did not connect\n");
		rdp_bridge_free(b);
		return 5;
	}
	if (!wait_for(has_frames, 5000))
	{
		fprintf(stderr, "no frames received\n");
		rdp_bridge_free(b);
		return 6;
	}

	RDPFrame f;
	if (!rdp_bridge_lock_frame(b, &f))
	{
		fprintf(stderr, "lock_frame failed\n");
		return 7;
	}
	unsigned long long sum = 0;
	for (int y = 0; y < f.height; y += 7)
		for (int x = 0; x < f.width; x += 7)
			sum += f.pixels[(size_t)y * f.stride + (size_t)x * 4 + 1];
	printf("[frame] %dx%d stride=%d dirty=%d,%d %dx%d gen=%llu checksum=%llu\n", f.width,
	       f.height, f.stride, f.dirty_x, f.dirty_y, f.dirty_w, f.dirty_h,
	       (unsigned long long)f.generation, sum);
	rdp_bridge_unlock_frame(b);

	// Input smoke test: move, click, scroll, type, special keys.
	rdp_bridge_send_mouse(b, RDP_PTR_MOVE, 100, 100);
	rdp_bridge_send_mouse(b, RDP_PTR_DOWN | RDP_PTR_BUTTON1, 100, 100);
	rdp_bridge_send_mouse(b, RDP_PTR_BUTTON1, 100, 100);
	rdp_bridge_send_mouse(b, RDP_PTR_MOVE, 99999, -5); // clamped
	rdp_bridge_send_wheel(b, -360, false, 50, 50);
	rdp_bridge_send_wheel(b, 120, true, 50, 50);
	const char* text = "Hi!";
	for (const char* c = text; *c; c++)
	{
		rdp_bridge_send_unicode(b, (uint16_t)*c, true);
		rdp_bridge_send_unicode(b, (uint16_t)*c, false);
	}
	rdp_bridge_send_scancode(b, 0x15B, true); // Win
	rdp_bridge_send_scancode(b, 0x15B, false);
	rdp_bridge_send_ctrl_alt_del(b);

	rdp_bridge_request_resize(b, 820, 1180, 175);
	rdp_bridge_set_suppress_output(b, true);
	usleep(200000);
	rdp_bridge_set_suppress_output(b, false);

	const int before = atomic_load(&g_frames);
	sleep((unsigned)seconds);
	const int after = atomic_load(&g_frames);
	printf("[stats] frames=%d (+%d during idle) resizes=%d cursors=%d certs=%d connected=%d\n",
	       after, after - before, atomic_load(&g_resizes), atomic_load(&g_cursors),
	       atomic_load(&g_certs), rdp_bridge_is_connected(b));

	if (!is_connected())
	{
		fprintf(stderr, "session dropped during input test\n");
		rdp_bridge_free(b);
		return 8;
	}

	rdp_bridge_disconnect(b);
	if (!wait_for(is_done, 10000))
	{
		fprintf(stderr, "disconnect timed out\n");
		return 9;
	}
	rdp_bridge_free(b);
	printf("[ok] bridge test passed\n");
	return 0;
}
