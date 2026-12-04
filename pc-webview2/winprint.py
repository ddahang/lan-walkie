import ctypes, ctypes.wintypes as w, sys, collections
from PIL import Image

u = ctypes.windll.user32
g = ctypes.windll.gdi32
try:
    ctypes.windll.shcore.SetProcessDpiAwareness(2)
except Exception:
    pass
key = sys.argv[1] if len(sys.argv) > 1 else ""
PW_RENDERFULLCONTENT = 2

found = []
@ctypes.WINFUNCTYPE(ctypes.c_bool, w.HWND, w.LPARAM)
def cb(h, l):
    buf = ctypes.create_unicode_buffer(512); u.GetWindowTextW(h, buf, 512)
    cls = ctypes.create_unicode_buffer(128); u.GetClassNameW(h, cls, 128)
    r = w.RECT(); u.GetWindowRect(h, ctypes.byref(r))
    if u.IsWindowVisible(h) and (r.right - r.left) > 100 and key and key in buf.value:
        found.append((h, cls.value, buf.value, r))
    return True
u.EnumWindows(cb, 0)

class BITMAPINFOHEADER(ctypes.Structure):
    _fields_ = [("biSize", w.DWORD), ("biWidth", w.LONG), ("biHeight", w.LONG),
                ("biPlanes", w.WORD), ("biBitCount", w.WORD), ("biCompression", w.DWORD),
                ("biSizeImage", w.DWORD), ("biXPelsPerMeter", w.LONG), ("biYPelsPerMeter", w.LONG),
                ("biClrUsed", w.DWORD), ("biClrImportant", w.DWORD)]

class BITMAPINFO(ctypes.Structure):
    _fields_ = [("bmiHeader", BITMAPINFOHEADER), ("bmiColors", w.DWORD * 3)]

for i, (h, cls, t, r) in enumerate(found):
    W, H = r.right - r.left, r.bottom - r.top
    hdc = u.GetWindowDC(h)
    mdc = g.CreateCompatibleDC(hdc)
    bmi = BITMAPINFO()
    bmi.bmiHeader.biSize = ctypes.sizeof(BITMAPINFOHEADER)
    bmi.bmiHeader.biWidth = W
    bmi.bmiHeader.biHeight = -H
    bmi.bmiHeader.biPlanes = 1
    bmi.bmiHeader.biBitCount = 32
    bmi.bmiHeader.biCompression = 0
    bits = ctypes.c_void_p()
    bmp = g.CreateDIBSection(mdc, ctypes.byref(bmi), 0, ctypes.byref(bits), None, 0)
    g.SelectObject(mdc, bmp)
    ok = u.PrintWindow(h, mdc, PW_RENDERFULLCONTENT)
    buf = ctypes.string_at(bits, W * H * 4)
    img = Image.frombuffer("RGBA", (W, H), buf, "raw", "BGRA", 0, 1).convert("RGB")
    img.save("C:/Users/KANG/AppData/Local/Temp/pw_%d.png" % i)
    colors = collections.Counter(img.getdata())
    total = W * H
    print("WIN[%d]" % i, hex(h), cls, repr(t), W, "x", H, "PrintWindow=", ok)
    print("   top:", [(c, round(n * 100.0 / total, 1)) for c, n in colors.most_common(4)], "distinct:", len(colors))
    g.DeleteObject(bmp); g.DeleteDC(mdc); u.ReleaseDC(h, hdc)
