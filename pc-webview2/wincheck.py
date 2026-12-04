import ctypes, ctypes.wintypes as w, sys, collections
from PIL import ImageGrab

u = ctypes.windll.user32
key = sys.argv[1] if len(sys.argv) > 1 else ""

found = []
@ctypes.WINFUNCTYPE(ctypes.c_bool, w.HWND, w.LPARAM)
def cb(h, l):
    buf = ctypes.create_unicode_buffer(512); u.GetWindowTextW(h, buf, 512)
    cls = ctypes.create_unicode_buffer(128); u.GetClassNameW(h, cls, 128)
    r = w.RECT(); u.GetWindowRect(h, ctypes.byref(r))
    if r.left >= 0 and (r.bottom - r.top) > 100 and u.IsWindowVisible(h):
        if (key and key in buf.value) or (not key and ('对讲机' in buf.value or 'demo' in cls.value.lower() or 'WebView' in cls.value)):
            found.append((h, cls.value, buf.value, r))
    return True
u.EnumWindows(cb, 0)

img = ImageGrab.grab()
print("screen", img.size)
for i, (h, cls, t, r) in enumerate(found):
    crop = img.crop((max(r.left,0), max(r.top,0), min(r.right, img.size[0]), min(r.bottom, img.size[1])))
    colors = collections.Counter(crop.convert("RGB").getdata())
    top = colors.most_common(4)
    total = crop.size[0]*crop.size[1]
    print("WIN[%d]" % i, hex(h), cls, repr(t[:40]), "size", crop.size)
    print("   top colors:", [(c, round(n*100.0/total,1)) for c, n in top])
    print("   distinct:", len(colors))
    crop.save("C:/Users/KANG/AppData/Local/Temp/ck_%d.png" % i)
