from PIL import Image
import struct

SRC = r'F:\WorkBuddy_Ai\局域网对讲机\对讲机图标.png'
DST = r'F:\WorkBuddy_Ai\局域网对讲机\walkie.ico'

src = Image.open(SRC).convert('RGBA')
print('source size', src.size)
sizes = [16, 24, 32, 48, 64, 128, 192]


def bmp_entry(im, size):
    im = im.resize((size, size), Image.LANCZOS)
    px = im.load()
    hdr = struct.pack('<IiiHHIIiiII', 40, size, size * 2, 1, 32, 0, size * size * 4, 0, 0, 0, 0)
    body = bytearray()
    for y in range(size - 1, -1, -1):
        for x in range(size):
            r, g, b, a = px[x, y]
            body += bytes((b, g, r, a))
    mask_row = ((size + 31) // 32) * 4
    mask = b'\x00' * (mask_row * size)
    return hdr + bytes(body) + mask


entries = [(s, bmp_entry(src, s)) for s in sizes]

out = bytearray(struct.pack('<HHH', 0, 1, len(entries)))
offset = 6 + 16 * len(entries)
dirs = bytearray()
blobs = bytearray()
for s, data in entries:
    w = 0 if s >= 256 else s
    dirs += struct.pack('<BBBBHHII', w, w, 0, 0, 1, 32, len(data), offset)
    blobs += data
    offset += len(data)
out += dirs + blobs
open(DST, 'wb').write(out)

chk = open(DST, 'rb').read()
cnt = struct.unpack('<H', chk[4:6])[0]
print('ico entries', cnt, 'bytes', len(chk))
for i in range(cnt):
    off = 6 + i * 16
    w_, h_, _, _, _, bpp, sz, ofs = struct.unpack('<BBBBHHII', chk[off:off + 16])
    w_ = w_ or 256
    fmt = 'PNG' if chk[ofs:ofs + 8] == b'\x89PNG\r\n\x1a\n' else 'BMP'
    print('  %dx%d %dbpp %s %d bytes' % (w_, w_, bpp, fmt, sz))
