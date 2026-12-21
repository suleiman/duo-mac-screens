"""Foldside helper for the Windows PC.

1. Window focus: tells Foldside where the window under a point is, so the app can zoom to
   just that window. The phone sends a point in stream pixels; the helper maps it onto the
   primary monitor (the one Sunshine streams), finds the top-level window there and returns
   its bounds, again in stream pixels. It never clicks, types or moves anything.
2. Sending files to the phone: Explorer's "Send to > Foldside (iPhone)" copies files into an
   outbox; a connected phone downloads them into its Files app, and the outbox copy is then
   deleted. Folders are sent as .zip files. Only files in the outbox are ever served.
3. Clipboard: on request the phone can read the PC's clipboard text (pull on tap, text only,
   length-capped). It never writes the clipboard or reads anything but text.

    pythonw foldside_helper.py --host 100.x.y.z [--port 48500]   # serve
    pythonw foldside_helper.py --send FILE [FILE ...]            # queue files for the phone

Bind it to the PC's Tailscale address so only devices on your tailnet can reach it.
"""
import argparse
import ctypes
import json
import os
import re
import shutil
import sys
import tempfile
import uuid
from ctypes import wintypes
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import parse_qs, urlparse

VERSION = 3

OUTBOX = os.path.join(os.environ.get("LOCALAPPDATA", os.path.expanduser("~")), "FoldsideHelper", "Outbox")
FILE_ID = re.compile(r"^[0-9a-f]{32}$")

user32 = ctypes.WinDLL("user32", use_last_error=True)
dwmapi = ctypes.WinDLL("dwmapi")
kernel32 = ctypes.WinDLL("kernel32", use_last_error=True)

# Physical pixels everywhere, whatever the display scaling.
user32.SetProcessDpiAwarenessContext(ctypes.c_void_p(-4))  # PER_MONITOR_AWARE_V2


class RECT(ctypes.Structure):
    _fields_ = [("left", wintypes.LONG), ("top", wintypes.LONG),
                ("right", wintypes.LONG), ("bottom", wintypes.LONG)]


class MONITORINFO(ctypes.Structure):
    _fields_ = [("cbSize", wintypes.DWORD), ("rcMonitor", RECT),
                ("rcWork", RECT), ("dwFlags", wintypes.DWORD)]


user32.WindowFromPoint.argtypes = [wintypes.POINT]
user32.WindowFromPoint.restype = wintypes.HWND
user32.GetAncestor.argtypes = [wintypes.HWND, wintypes.UINT]
user32.GetAncestor.restype = wintypes.HWND
user32.MonitorFromPoint.argtypes = [wintypes.POINT, wintypes.DWORD]
user32.MonitorFromPoint.restype = wintypes.HMONITOR
user32.GetMonitorInfoW.argtypes = [wintypes.HMONITOR, ctypes.POINTER(MONITORINFO)]
user32.GetWindowRect.argtypes = [wintypes.HWND, ctypes.POINTER(RECT)]
user32.GetClassNameW.argtypes = [wintypes.HWND, wintypes.LPWSTR, ctypes.c_int]
user32.GetWindowTextW.argtypes = [wintypes.HWND, wintypes.LPWSTR, ctypes.c_int]
user32.IsZoomed.argtypes = [wintypes.HWND]
dwmapi.DwmGetWindowAttribute.argtypes = [wintypes.HWND, wintypes.DWORD, ctypes.c_void_p, wintypes.DWORD]

user32.OpenClipboard.argtypes = [wintypes.HWND]
user32.OpenClipboard.restype = wintypes.BOOL
user32.CloseClipboard.restype = wintypes.BOOL
user32.IsClipboardFormatAvailable.argtypes = [wintypes.UINT]
user32.IsClipboardFormatAvailable.restype = wintypes.BOOL
user32.GetClipboardData.argtypes = [wintypes.UINT]
user32.GetClipboardData.restype = wintypes.HANDLE
kernel32.GlobalLock.argtypes = [wintypes.HANDLE]
kernel32.GlobalLock.restype = wintypes.LPVOID
kernel32.GlobalUnlock.argtypes = [wintypes.HANDLE]
kernel32.GlobalSize.argtypes = [wintypes.HANDLE]
kernel32.GlobalSize.restype = ctypes.c_size_t

GA_ROOT = 2
MONITOR_DEFAULTTOPRIMARY = 1
DWMWA_EXTENDED_FRAME_BOUNDS = 9
CF_UNICODETEXT = 13
# The phone only pulls text on demand; cap it so a huge clipboard can't make an enormous reply.
CLIPBOARD_MAX_CHARS = 256 * 1024
# The desktop and taskbar are not "windows" to zoom to.
SHELL_CLASSES = {"Progman", "WorkerW", "Shell_TrayWnd", "Shell_SecondaryTrayWnd"}


def primary_monitor():
    info = MONITORINFO()
    info.cbSize = ctypes.sizeof(MONITORINFO)
    hmon = user32.MonitorFromPoint(wintypes.POINT(0, 0), MONITOR_DEFAULTTOPRIMARY)
    user32.GetMonitorInfoW(hmon, ctypes.byref(info))
    return info.rcMonitor


def window_rect(hwnd):
    r = RECT()
    # Visible bounds without the invisible resize border Windows 10/11 adds.
    if dwmapi.DwmGetWindowAttribute(hwnd, DWMWA_EXTENDED_FRAME_BOUNDS, ctypes.byref(r), ctypes.sizeof(r)) != 0:
        user32.GetWindowRect(hwnd, ctypes.byref(r))
    return r


def text(fn, hwnd):
    buf = ctypes.create_unicode_buffer(256)
    fn(hwnd, buf, 256)
    return buf.value


def window_at(sx, sy, sw, sh):
    mon = primary_monitor()
    mw, mh = mon.right - mon.left, mon.bottom - mon.top
    x = mon.left + int(sx * mw / sw)
    y = mon.top + int(sy * mh / sh)
    hwnd = user32.WindowFromPoint(wintypes.POINT(x, y))
    if not hwnd:
        return None
    root = user32.GetAncestor(hwnd, GA_ROOT) or hwnd
    cls = text(user32.GetClassNameW, root)
    if cls in SHELL_CLASSES:
        return None
    r = window_rect(root)
    # Clip to the monitor and convert back to stream pixels.
    left, top = max(r.left, mon.left), max(r.top, mon.top)
    right, bottom = min(r.right, mon.right), min(r.bottom, mon.bottom)
    if right - left < 40 or bottom - top < 40:
        return None
    fx, fy = sw / mw, sh / mh
    return {
        "x": round((left - mon.left) * fx, 1),
        "y": round((top - mon.top) * fy, 1),
        "w": round((right - left) * fx, 1),
        "h": round((bottom - top) * fy, 1),
        "title": text(user32.GetWindowTextW, root),
        "maximized": bool(user32.IsZoomed(root)),
    }


def read_clipboard():
    """The PC's clipboard as text, or None when it's empty or not text. Length is capped so a
    huge clipboard can't produce an enormous reply; a clipboard held by another app reads as
    None rather than raising."""
    if not user32.IsClipboardFormatAvailable(CF_UNICODETEXT):
        return None
    if not user32.OpenClipboard(None):
        return None
    try:
        handle = user32.GetClipboardData(CF_UNICODETEXT)
        if not handle:
            return None
        ptr = kernel32.GlobalLock(handle)
        if not ptr:
            return None
        try:
            chars = kernel32.GlobalSize(handle) // ctypes.sizeof(ctypes.c_wchar)
            if chars > CLIPBOARD_MAX_CHARS:
                # Read only the capped prefix rather than the whole (possibly huge) buffer.
                text = ctypes.wstring_at(ptr, CLIPBOARD_MAX_CHARS)
            else:
                text = ctypes.c_wchar_p(ptr).value or ""
        finally:
            kernel32.GlobalUnlock(handle)
    finally:
        user32.CloseClipboard()
    # A capped read stops mid-string; drop anything past a NUL so we never return junk.
    text = text.split("\x00", 1)[0]
    return text or None


# Outbox layout: OUTBOX/<32 hex id>/<file name>, one file per id.

def queue_files(paths):
    os.makedirs(OUTBOX, exist_ok=True)
    for path in paths:
        path = os.path.abspath(path)
        item = os.path.join(OUTBOX, uuid.uuid4().hex)
        os.makedirs(item)
        # Written as .partial and renamed, so the phone never sees a half-copied file.
        if os.path.isdir(path):
            base = os.path.basename(path.rstrip("\\/")) or "Folder"
            dest = os.path.join(item, base + ".zip")
            with tempfile.TemporaryDirectory() as tmp:
                made = shutil.make_archive(os.path.join(tmp, base), "zip", path)
                shutil.move(made, dest + ".partial")
        elif os.path.isfile(path):
            dest = os.path.join(item, os.path.basename(path))
            shutil.copy2(path, dest + ".partial")
        else:
            os.rmdir(item)
            continue
        os.replace(dest + ".partial", dest)


def outbox_entry(file_id):
    if not FILE_ID.match(file_id):
        return None
    item = os.path.join(OUTBOX, file_id)
    try:
        names = [n for n in os.listdir(item) if not n.endswith(".partial")]
    except OSError:
        return None
    if len(names) != 1:
        return None
    return os.path.join(item, names[0])


def outbox_list():
    try:
        ids = os.listdir(OUTBOX)
    except OSError:
        return []
    files = []
    for file_id in ids:
        path = outbox_entry(file_id)
        if path:
            st = os.stat(path)
            files.append({"id": file_id, "name": os.path.basename(path), "size": st.st_size,
                          "queued": os.path.getmtime(os.path.dirname(path))})
    files.sort(key=lambda f: f["queued"])
    return files


class Handler(BaseHTTPRequestHandler):
    server_version = "FoldsideHelper/%d" % VERSION

    def do_GET(self):
        url = urlparse(self.path)
        q = {k: v[0] for k, v in parse_qs(url.query).items()}
        try:
            if url.path == "/health":
                self.reply(200, {"ok": True, "version": VERSION})
            elif url.path == "/files":
                self.reply(200, {"files": outbox_list()})
            elif url.path.startswith("/files/"):
                path = outbox_entry(url.path[len("/files/"):])
                if not path:
                    self.reply(404, {"error": "not found"})
                    return
                self.send_file(path)
            elif url.path == "/clipboard":
                self.reply(200, {"text": read_clipboard()})
            elif url.path == "/window-at":
                sx, sy = float(q["sx"]), float(q["sy"])
                sw, sh = float(q["sw"]), float(q["sh"])
                if sw <= 0 or sh <= 0:
                    raise ValueError("bad stream size")
                self.reply(200, {"window": window_at(sx, sy, sw, sh)})
            else:
                self.reply(404, {"error": "not found"})
        except (KeyError, ValueError) as e:
            self.reply(400, {"error": str(e)})

    def do_DELETE(self):
        url = urlparse(self.path)
        file_id = url.path[len("/files/"):] if url.path.startswith("/files/") else ""
        if not outbox_entry(file_id):
            self.reply(404, {"error": "not found"})
            return
        shutil.rmtree(os.path.join(OUTBOX, file_id), ignore_errors=True)
        self.reply(200, {"ok": True})

    def send_file(self, path):
        size = os.path.getsize(path)
        self.send_response(200)
        self.send_header("Content-Type", "application/octet-stream")
        self.send_header("Content-Length", str(size))
        self.send_header("Cache-Control", "no-store")
        self.end_headers()
        with open(path, "rb") as f:
            shutil.copyfileobj(f, self.wfile, 1 << 20)

    def reply(self, code, obj):
        body = json.dumps(obj).encode()
        self.send_response(code)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        self.send_header("Cache-Control", "no-store")
        self.end_headers()
        self.wfile.write(body)

    def log_message(self, *args):
        pass


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--host", help="address to listen on (the PC's Tailscale IP)")
    ap.add_argument("--port", type=int, default=48500)
    ap.add_argument("--send", nargs="+", metavar="FILE", help="queue files for the phone and exit")
    a = ap.parse_args()
    if a.send:
        queue_files(a.send)
        return 0
    if not a.host:
        ap.error("--host is required unless --send is given")
    ThreadingHTTPServer((a.host, a.port), Handler).serve_forever()


if __name__ == "__main__":
    sys.exit(main())
