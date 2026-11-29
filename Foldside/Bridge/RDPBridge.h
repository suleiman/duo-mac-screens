// RDPBridge.h — a small, Swift-friendly C facade over FreeRDP 3.
//
// Swift only ever sees this header. FreeRDP types never leak through it, so the
// app code doesn't depend on FreeRDP's (large, frequently changing) headers.
//
// Threading model:
//   * rdp_bridge_connect() spawns a dedicated network thread that owns the
//     FreeRDP instance for the lifetime of the session.
//   * All callbacks are invoked ON THAT NETWORK THREAD. Hop to the main queue
//     before touching UI.
//   * Input functions (mouse/keyboard/resize) may be called from any thread.
//   * rdp_bridge_lock_frame()/unlock_frame() give the render loop a consistent
//     view of the latest frame (a private copy, so it never tears).

#ifndef FOLDSIDE_RDP_BRIDGE_H
#define FOLDSIDE_RDP_BRIDGE_H

#include <stdint.h>
#include <stdbool.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct RDPBridge RDPBridge;

typedef enum {
	RDP_STATE_IDLE = 0,
	RDP_STATE_CONNECTING = 1,
	RDP_STATE_CONNECTED = 2,
	RDP_STATE_DISCONNECTED = 3, // clean disconnect (user or server)
	RDP_STATE_FAILED = 4        // message carries the reason
} RDPState;

typedef enum {
	RDP_CERT_REJECT = 0,
	RDP_CERT_ACCEPT_PERMANENTLY = 1,
	RDP_CERT_ACCEPT_ONCE = 2
} RDPCertDecision;

// Pointer (mouse cursor) button/flag constants — mirror FreeRDP's PTR_FLAGS_*.
enum {
	RDP_PTR_MOVE = 0x0800,
	RDP_PTR_DOWN = 0x8000,
	RDP_PTR_BUTTON1 = 0x1000, // left
	RDP_PTR_BUTTON2 = 0x2000, // right
	RDP_PTR_BUTTON3 = 0x4000, // middle
	RDP_PTR_WHEEL = 0x0200,
	RDP_PTR_HWHEEL = 0x0400,
	RDP_PTR_WHEEL_NEGATIVE = 0x0100,
	RDP_PTR_WHEEL_MASK = 0x01FF
};

typedef struct {
	void* userdata;
	// State changes. `message` may be NULL. Called on the network thread.
	void (*on_state)(void* userdata, RDPState state, const char* message);
	// Remote desktop size changed (initial connect or server/dynamic resize).
	void (*on_resize)(void* userdata, int32_t width, int32_t height);
	// New pixels are available; call rdp_bridge_lock_frame from the render loop.
	void (*on_frame)(void* userdata);
	// Remote cursor shape. bgra == NULL && width == 0 means "hide the cursor";
	// bgra == NULL && width == -1 means "show the system default arrow".
	// `bgra` is premultiplied-free BGRA32, width*4 stride; valid only during the call.
	void (*on_cursor)(void* userdata, const uint8_t* bgra, int32_t width, int32_t height,
	                  int32_t hotspot_x, int32_t hotspot_y);
	// Server moved the cursor (e.g. SetCursorPos on the remote side).
	void (*on_cursor_position)(void* userdata, int32_t x, int32_t y);
	// Certificate trust prompt. BLOCKS the network thread until it returns, so the
	// implementation should wait (e.g. on a semaphore) for the user's answer.
	// `changed` is true when a previously trusted certificate no longer matches.
	RDPCertDecision (*on_verify_certificate)(void* userdata, const char* host, uint16_t port,
	                                         const char* common_name, const char* subject,
	                                         const char* issuer, const char* fingerprint,
	                                         bool changed);
} RDPCallbacks;

typedef struct {
	const char* host;
	uint16_t port;           // 0 => 3389
	const char* username;    // may be NULL/empty
	const char* password;    // may be NULL/empty
	const char* domain;      // may be NULL/empty
	int32_t width;           // initial desktop size in pixels (even numbers work best)
	int32_t height;
	uint32_t scale_percent;  // remote DPI scaling: 100, 125, 150, 175, 200... (0 => 100)
	bool dynamic_resolution; // follow the client view size via the Display Control channel
	bool prefer_quality;     // false => favour bandwidth (no wallpaper/animations)
	bool admin_session;      // connect to the console/admin session
	const char* config_dir;  // where FreeRDP keeps known_hosts etc. (app support dir)
	const char* client_name; // shown on the Windows side (Task Manager > Users)
	const char* gateway_host; // RD Gateway, NULL/empty => direct connection
	uint16_t gateway_port;   // 0 => 443
	const char* gateway_username; // NULL/empty => reuse session credentials
	const char* gateway_password;
	const char* gateway_domain;
	bool h264;               // advertise H.264 (AVC420 + AVC444) in the graphics pipeline;
	                         // decoded in hardware by VideoToolbox on iOS
} RDPConnectParams;

typedef struct {
	const uint8_t* pixels; // BGRA32 top-left origin
	int32_t width;
	int32_t height;
	int32_t stride;        // bytes per row
	// Region that changed since the last lock (empty when w == 0 || h == 0).
	int32_t dirty_x, dirty_y, dirty_w, dirty_h;
	uint64_t generation;   // bumps when the framebuffer is reallocated (resize)
} RDPFrame;

RDPBridge* rdp_bridge_new(RDPCallbacks callbacks);
// Disconnects (if needed), joins the network thread, frees everything.
void rdp_bridge_free(RDPBridge* bridge);

// Starts connecting on a background thread. Returns false if a session is
// already running or the parameters are invalid.
bool rdp_bridge_connect(RDPBridge* bridge, const RDPConnectParams* params);
// Asks the session to end. Non-blocking; on_state(DISCONNECTED) follows.
void rdp_bridge_disconnect(RDPBridge* bridge);

// Mouse: flags are RDP_PTR_* values; x/y in remote desktop pixels.
void rdp_bridge_send_mouse(RDPBridge* bridge, uint16_t flags, int32_t x, int32_t y);
// Convenience: positive delta scrolls up/left. One "notch" is 120.
void rdp_bridge_send_wheel(RDPBridge* bridge, int32_t delta, bool horizontal, int32_t x, int32_t y);
// Keyboard by PC/AT set-1 scancode. Extended keys have bit 0x100 set
// (e.g. Right Ctrl = 0x11D, Left Win = 0x15B).
void rdp_bridge_send_scancode(RDPBridge* bridge, uint32_t scancode, bool down);
// Keyboard by UTF-16 code unit (layout-independent text entry).
void rdp_bridge_send_unicode(RDPBridge* bridge, uint16_t code_unit, bool down);
// Sends Ctrl+Alt+Del as a proper secure-attention sequence.
void rdp_bridge_send_ctrl_alt_del(RDPBridge* bridge);
// Requests a new remote resolution (Display Control channel). No-op if the
// server doesn't support it. Width is rounded to an even number.
void rdp_bridge_request_resize(RDPBridge* bridge, int32_t width, int32_t height,
                               uint32_t scale_percent);
// Pauses or resumes server graphics updates (e.g. app went to background).
void rdp_bridge_set_suppress_output(RDPBridge* bridge, bool suppress);

// Render-loop access to the latest frame. Returns false if no frame exists yet.
// On success the caller MUST call rdp_bridge_unlock_frame. Clears the dirty rect.
bool rdp_bridge_lock_frame(RDPBridge* bridge, RDPFrame* out_frame);
void rdp_bridge_unlock_frame(RDPBridge* bridge);

bool rdp_bridge_is_connected(RDPBridge* bridge);

#ifdef __cplusplus
}
#endif

#endif
