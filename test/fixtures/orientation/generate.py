"""生成 EXIF 方向探针图（spike S4），写成 orientation_fixtures.dart。

存储像素 48×32，四个象限颜色不同：左上红、右上绿、左下蓝、右下白。
JPEG / PNG / WebP / TIFF 各一套：EXIF Orientation 1–8，另加一张不带 EXIF 的；BMP 只有不带 EXIF 的一张。
字节以 base64 内嵌，测试在 flutter_tester、Windows、Android 上都不需要读文件。
用法：python -I generate.py（需要 Pillow，带 WebP 支持）。
"""
import base64, io, os
from PIL import Image

W, H = 48, 32
COLORS = {(0, 0): (255, 0, 0), (1, 0): (0, 255, 0), (0, 1): (0, 0, 255), (1, 1): (255, 255, 255)}

img = Image.new('RGB', (W, H))
px = img.load()
for y in range(H):
    for x in range(W):
        px[x, y] = COLORS[(x * 2 // W, y * 2 // H)]

def exif_for(o):
    e = Image.Exif()
    e[0x0112] = o
    return e.tobytes()

def encode(fmt, o):
    buf = io.BytesIO()
    kw = {} if o is None else {'exif': exif_for(o)}
    if fmt == 'jpg':
        img.save(buf, 'JPEG', quality=95, subsampling=0, **kw)
    elif fmt == 'png':
        img.save(buf, 'PNG', **kw)
    elif fmt == 'webp':
        img.save(buf, 'WEBP', lossless=True, **kw)
    elif fmt == 'tif':
        img.save(buf, 'TIFF', compression='tiff_deflate', **({} if o is None else {'tiffinfo': {0x0112: o}}))
    elif fmt == 'bmp':
        img.save(buf, 'BMP')
    return buf.getvalue()

entries = []
for fmt in ['jpg', 'png', 'webp', 'tif']:
    for o in [None] + list(range(1, 9)):
        entries.append((f"o{'none' if o is None else o}.{fmt}", encode(fmt, o)))
entries.append(('onone.bmp', encode('bmp', None)))

out = os.path.join(os.path.dirname(os.path.abspath(__file__)), 'orientation_fixtures.dart')
with open(out, 'w', encoding='utf-8', newline='\n') as f:
    f.write('// 由 generate.py 生成，不要手改。\n')
    f.write('// 存储像素 48×32：左上红、右上绿、左下蓝、右下白；文件名 o<EXIF Orientation>.<格式>。\n\n')
    f.write('const orientationFixtures = <String, String>{\n')
    for name, data in entries:
        f.write(f"  '{name}':\n      '{base64.b64encode(data).decode()}',\n")
    f.write('};\n')
