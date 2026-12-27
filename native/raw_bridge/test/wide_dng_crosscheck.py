# Compares the code with tifffile and imagecodecs, which share nothing with it:
# 1. tifffile reads the files written here bit for bit as they were computed;
# 2. files written by tifffile, in every layout, are read bit for bit as tifffile reads them.
# Usage: python3 wide_dng_crosscheck.py <path of wide_dng_test> <empty temporary folder>
import subprocess, sys, os
import numpy as np
import tifffile

tool, work = sys.argv[1], sys.argv[2]
ok = True

# 1
ours = os.path.join(work, 'ours.dng')
w, h = 1000, 700
subprocess.run([tool, 'write', ours, str(w), str(h)], check=True, stdout=subprocess.DEVNULL)
y, x, c = np.meshgrid(np.arange(h), np.arange(w), np.arange(3), indexing='ij')
want = (((7 * x + 13 * y + 101 * c) % 4096).astype(np.float32) / np.float32(512) * np.float32(0.25)).astype(np.float16)
with tifffile.TiffFile(ours) as tif:
    page = tif.pages[0].pages[0]
    got = page.asarray()
    same = got.dtype == np.float16 and got.shape == want.shape and np.array_equal(got.view(np.uint16), want.view(np.uint16))
    print('ours read by tifffile: dtype', got.dtype, 'shape', got.shape, 'compression', page.compression.name,
          'predictor', page.predictor.name, 'bit-identical', same)
    ok &= same
    preview = tif.pages[0].asarray()
    print('preview', preview.shape, preview.dtype)

# 2
rng = np.random.default_rng(1)
count = 0
for dtype in (np.float16, np.float32):
    for compression in (None, 'zlib'):
        for predictor in (False, True, 34894, 34895):
            for tile in (None, (64, 64), (128, 256)):
                for byteorder in ('<', '>'):
                    hh, ww = 211, 333
                    data = np.exp2(rng.uniform(-14, 4, (hh, ww, 3))).astype(dtype)
                    path = os.path.join(work, 'theirs.tif')
                    kwargs = dict(photometric=34892, planarconfig='contig', metadata=None, compression=compression, predictor=predictor, byteorder=byteorder)
                    if tile:
                        kwargs['tile'] = tile
                    else:
                        kwargs['rowsperstrip'] = 37
                    try:
                        tifffile.imwrite(path, data, **kwargs)
                    except Exception as e:
                        print('tifffile cannot write', dtype.__name__, compression, predictor, tile, byteorder, ':', e)
                        continue
                    back = tifffile.imread(path)
                    out = os.path.join(work, 'theirs.raw')
                    r = subprocess.run([tool, 'dump', path, out], capture_output=True, text=True)
                    if r.returncode != 0:
                        print('FAILED to read', dtype.__name__, compression, predictor, tile, byteorder, r.stdout.strip())
                        ok = False
                        continue
                    mine = np.fromfile(out, dtype='<f4').reshape(hh, ww, 3)
                    same = np.array_equal(mine.view(np.uint32), back.astype(np.float32).view(np.uint32))
                    if not same:
                        print('DIFFERENT', dtype.__name__, compression, predictor, tile, byteorder, r.stdout.strip())
                        ok = False
                    count += 1
print(count, 'files written by tifffile read back bit-identical' if ok else 'checked, with failures')
sys.exit(0 if ok else 1)
