"""Writes the handmade v1 sidecar fixtures.

Each fixture is `<name>.e4pix.json`, in the format the app wrote as `version: 1`.
The source is the 1200×800 image of `golden_source.dart`. As in v1, local adjustments use normalized coordinates of the
cropped output, and pixel brush marks use normalized coordinates of the source after lens correction, with the radius
relative to the source width.
After a change, run this again and regenerate the goldens (README.md):
`flutter test test/render/v1_golden_test.dart --update-goldens`

Usage: python -I make_fixtures.py (needs Pillow).
"""
import base64, copy, hashlib, io, json, math, os

from PIL import Image

HERE = os.path.dirname(os.path.abspath(__file__))
W, H = 1200, 800

# ── Neutral parameters as the app wrote them (AdjustmentParams.neutral.toJson()) ──
IDENT = {'points': [[0.0, 0.0], [1.0, 1.0]]}
NEUTRAL = {
    'exposure': 0.0, 'temperature': 5500, 'tint': 0.0, 'contrast': 0.0, 'highlights': 0.0,
    'shadows': 0.0, 'whites': 0.0, 'blacks': 0.0, 'saturation': 0.0, 'vibrance': 0.0,
    'sharpenAmount': 0.0, 'sharpenRadius': 1.0, 'sharpenMasking': 0.0,
    'denoiseLuma': 0.0, 'denoiseColor': 0.0,
    'lutNameA': '', 'lutIntensity': 1.0, 'lutNameB': '', 'lutIntensityB': 1.0,
    'curves': {k: copy.deepcopy(IDENT) for k in ('master', 'red', 'green', 'blue', 'luminance')},
    'hsl': {'hues': [0.0] * 8, 'sats': [0.0] * 8, 'lums': [0.0] * 8},
    'grain': {'amount': 0.0, 'size': 1.0, 'shadowThreshold': 85.0, 'highlightThreshold': 170.0,
              'shadowStrength': 0.6, 'highlightStrength': 0.3, 'shadowSize': 1.5, 'highlightSize': 0.6,
              'redRatio': 0.9, 'blueRatio': 1.2, 'correlation': 0.9, 'colorPreservation': 0.95},
    'crop': {'x': 0.0, 'y': 0.0, 'width': 1.0, 'height': 1.0, 'orientation': 0, 'straighten': 0.0,
             'flipH': False, 'flipV': False},
    'locals': [],
    'lensCorrection': {'enabled': False, 'caRed': 1.0, 'caBlue': 1.0, 'distortionEnabled': False,
                       'distortionK1': 0.0, 'distortionK2': 0.0, 'distortionK3': 0.0, 'distortionK4': 0.0,
                       'distortionK5': 0.0, 'opticalCenterX': 0.5, 'opticalCenterY': 0.5,
                       'vignettingEnabled': False, 'vignettingK1': 0.0, 'vignettingK2': 0.0,
                       'vignettingK3': 0.0},
    'perspective': {k: 0.0 for k in ('topLeftX', 'topLeftY', 'topRightX', 'topRightY',
                                     'bottomRightX', 'bottomRightY', 'bottomLeftX', 'bottomLeftY')},
    'srEnabled': False, 'srScale': 2,
    'brushMarks': {},
}

LOCAL_NEUTRAL = {'exposure': 0.0, 'contrast': 0.0, 'highlights': 0.0, 'shadows': 0.0, 'whites': 0.0,
                 'blacks': 0.0, 'temperatureShift': 0.0, 'tint': 0.0, 'saturation': 0.0, 'vibrance': 0.0}


def r4(v):
    return round(v, 4)


def params(**kw):
    p = copy.deepcopy(NEUTRAL)
    for k, v in kw.items():
        if isinstance(v, dict) and isinstance(p.get(k), dict):
            p[k].update(v)
        else:
            p[k] = v
    return p


def envelope(p, assets=None, extra=None, rating=0, flag='none'):
    e = {'version': 1, 'params': p, 'rating': rating, 'flag': flag,
         'savedAt': '2026-10-30T12:00:00.000'}
    if assets:
        e['assets'] = assets
    if extra:
        e.update(extra)
    return e


# ── Geometry ──
ROT90 = {'x': 0.12, 'y': 0.08, 'width': 0.7, 'height': 0.75, 'orientation': 1, 'straighten': 7.5,
         'flipH': False, 'flipV': False}
FLIP_ROT270 = {'x': 0.05, 'y': 0.1, 'width': 0.8, 'height': 0.8, 'orientation': 3, 'straighten': -4.0,
               'flipH': True, 'flipV': False}
ROT180_FLIPV = {'x': 0.0, 'y': 0.0, 'width': 1.0, 'height': 1.0, 'orientation': 2, 'straighten': 0.0,
                'flipH': False, 'flipV': True}
CROP_SMALL = {'x': 0.04, 'y': 0.06, 'width': 0.9, 'height': 0.88, 'orientation': 0, 'straighten': 0.0,
              'flipH': False, 'flipV': False}
LENS_BARREL = {'enabled': True, 'distortionEnabled': True, 'distortionK1': -0.08,
               'vignettingEnabled': True, 'vignettingK1': 0.3}
LENS_MUSTACHE = {'enabled': True, 'distortionEnabled': True, 'distortionK1': 0.05, 'distortionK2': -0.04,
                 'opticalCenterX': 0.55, 'opticalCenterY': 0.45}
# A true trapezoid, as the Vertical slider makes: the top edge moves in.
KEYSTONE = {'topLeftX': 0.06, 'topLeftY': 0.0, 'topRightX': -0.06, 'topRightY': 0.0,
            'bottomRightX': 0.0, 'bottomRightY': 0.0, 'bottomLeftX': 0.0, 'bottomLeftY': 0.0}


# ── Strokes and marks ──
def polyline(pts, step):
    """Points along a polyline every `step` (normalized), always with the last one, as PathBrushTracker does."""
    out = [pts[0]]
    acc = 0.0
    for (x0, y0), (x1, y1) in zip(pts, pts[1:]):
        seg = math.hypot(x1 - x0, y1 - y0)
        t = step - acc
        while t <= seg:
            out.append((x0 + (x1 - x0) * t / seg, y0 + (y1 - y0) * t / seg))
            t += step
        acc = seg - (t - step)
    if out[-1] != pts[-1]:
        out.append(pts[-1])
    return [(r4(x), r4(y)) for x, y in out]


def brush_stroke(pts, radius, hardness=0.8, flow=1.0, erase=False, auto=False, tol=0.15, edge=0.6):
    return {'points': [[x, y] for x, y in polyline(pts, 0.004)], 'radius': radius, 'hardness': hardness,
            'flow': flow, 'erase': erase, 'autoMask': auto, 'tolerance': tol, 'edgeStrength': edge}


def local(lid, name, mask, **lp):
    p = dict(LOCAL_NEUTRAL)
    p.update(lp)
    return {'id': lid, 'name': name, 'mask': mask, 'params': p, 'enabled': True}


def ts(i):
    return f'2026-10-29T{10 + i // 60:02d}:{i % 60:02d}:00.000Z'


def stamp_stroke(src, dst_path, radius, hardness, t):
    """Clone or heal: a stroke is marks every 0.15 · radius along the path with one createdAt. The source moves with
    the target."""
    dx, dy = src[0] - dst_path[0][0], src[1] - dst_path[0][1]
    return [{'source': [r4(x + dx), r4(y + dy)], 'target': [x, y], 'radius': radius, 'hardness': hardness,
             'createdAt': ts(t)} for x, y in polyline(dst_path, radius * 0.15)]


def effect_stroke(path, radius, hardness, t, **extra):
    return [dict({'targetX': x, 'targetY': y, 'radius': radius, 'hardness': hardness}, **extra,
                 createdAt=ts(t)) for x, y in polyline(path, 0.005)]


def history_stroke(path, radius, hardness, t):
    return [{'target': [x, y], 'radius': radius, 'hardness': hardness, 'createdAt': ts(t)}
            for x, y in polyline(path, radius * 0.15)]


# Source coordinates, from pixels to normalized.
def n(x, y):
    return (r4(x / W), r4(y / H))


TEX = n(700, 580)            # Center of the textured area, the clone source.
SKY = [n(420, 120), n(520, 150), n(560, 110)]
A_STROKES = [  # Along the L-shaped object A.
    [n(200, 170), n(225, 300), n(240, 400)],
    [n(200, 380), n(300, 385), n(400, 380)],
    [n(250, 160), n(255, 330)],
]


def clone_marks(t0):
    return (stamp_stroke(TEX, SKY, 0.025, 0.8, t0) +
            stamp_stroke(n(640, 520), [n(1000, 420), n(1060, 470)], 0.018, 0.5, t0 + 1))


def heal_marks(t0):
    return (stamp_stroke(n(740, 330), [n(690, 200), n(770, 240)], 0.012, 0.6, t0) +
            stamp_stroke(n(860, 330), [n(820, 190), n(900, 260), n(960, 210)], 0.012, 0.6, t0 + 1))


def spot_heal_marks(t0):
    taps = [dict(targetX=x, targetY=y, radius=0.009, hardness=1.0, createdAt=ts(t0 + i))
            for i, (x, y) in enumerate([n(700, 200), n(760, 240)])]
    return taps + effect_stroke([n(820, 190), n(900, 260), n(960, 210)], 0.01, 0.9, t0 + 5)


def dodge_burn_marks(t0):
    return (effect_stroke([n(80, 650), n(500, 700)], 0.04, 0.6, t0, mode='dodge', range='midtones', exposure=0.5) +
            effect_stroke([n(80, 690), n(500, 640)], 0.04, 0.6, t0 + 1, mode='dodge', range='midtones', exposure=0.5) +
            effect_stroke([n(600, 120), n(1100, 160)], 0.05, 0.4, t0 + 2, mode='burn', range='shadows', exposure=0.4) +
            effect_stroke([n(700, 760), n(1150, 720)], 0.035, 0.8, t0 + 3, mode='dodge', range='highlights', exposure=0.3))


def sponge_marks(t0):
    return (effect_stroke([n(500, 300), n(1100, 350)], 0.05, 0.5, t0, mode='saturate', flow=0.5) +
            effect_stroke([n(800, 250), n(800, 450)], 0.04, 0.7, t0 + 1, mode='desaturate', flow=0.7))


def history_marks(t0):
    return history_stroke([n(300, 600), n(500, 650)], 0.03, 0.7, t0)


# ── SAM raster asset: 600×400, selects object A ──
def sam_asset():
    bw, bh = 600, 400
    im = Image.new('L', (bw, bh), 0)
    px = im.load()
    for y in range(bh):
        for x in range(bw):
            sx, sy = x * 2 + 1, y * 2 + 1
            if (180 <= sx < 270 and 150 <= sy < 420) or (180 <= sx < 420 and 340 <= sy < 420):
                px[x, y] = 255
    raw = im.tobytes()
    sha = hashlib.sha256(f'mask8:{bw}x{bh}:'.encode() + raw).hexdigest()
    buf = io.BytesIO()
    im.save(buf, 'PNG')
    aid = 'a_' + sha[:32]
    return aid, {aid: {'kind': 'mask8', 'w': bw, 'h': bh, 'sha256': sha,
                       'png': base64.b64encode(buf.getvalue()).decode()}}, (bw, bh)


SAM_ID, SAM_ASSETS, (SAM_W, SAM_H) = sam_asset()


def sam_mask(space, strokes=()):
    return {'type': 'brush', 'strokes': list(strokes),
            'base': {'asset': SAM_ID, 'w': SAM_W, 'h': SAM_H, 'extent': [0, 0, W, H], 'guideSpace': space}}


BRUSH_LOCAL = local('l_brush', '画笔', {'type': 'brush', 'strokes': [
    brush_stroke(A_STROKES[0], 0.03),
    brush_stroke(A_STROKES[1], 0.03),
    brush_stroke(A_STROKES[2], 0.02, hardness=0.2, flow=0.5),
    brush_stroke([n(180, 300), n(330, 300)], 0.015, erase=True),
    brush_stroke([n(1020, 620), n(1120, 700)], 0.05, hardness=0.0, flow=0.35),
]}, exposure=1.0, saturation=-30.0)

LINEAR = local('l_linear', '线性', {'type': 'linear', 'startX': 0.2, 'startY': 0.1, 'endX': 0.6, 'endY': 0.7},
               exposure=-0.8, contrast=20.0)
RADIAL = local('l_radial', '径向', {'type': 'radial', 'centerX': 0.7, 'centerY': 0.35, 'radiusX': 0.18,
                                   'radiusY': 0.1, 'rotation': 0.5, 'feather': 0.6, 'inverted': False},
               exposure=0.8, temperatureShift=20.0)
RADIAL_INV = local('l_radial_inv', '径向反选', {'type': 'radial', 'centerX': 0.4, 'centerY': 0.6, 'radiusX': 0.3,
                                            'radiusY': 0.25, 'rotation': -0.3, 'feather': 0.3, 'inverted': True},
                   exposure=-0.6, saturation=-40.0)

TONE = dict(exposure=0.35, temperature=6200, tint=8.0, contrast=25.0, highlights=-40.0, shadows=35.0,
            whites=10.0, blacks=-15.0, saturation=12.0, vibrance=20.0,
            curves={'master': {'points': [[0.0, 0.0], [0.25, 0.2], [0.75, 0.82], [1.0, 1.0]]},
                    'red': {'points': [[0.0, 0.0], [0.5, 0.55], [1.0, 1.0]]},
                    'green': copy.deepcopy(IDENT), 'blue': {'points': [[0.0, 0.05], [1.0, 0.95]]},
                    'luminance': copy.deepcopy(IDENT)},
            hsl={'hues': [10.0, 0.0, -15.0, 0.0, 20.0, 0.0, 0.0, -10.0],
                 'sats': [0.0, 25.0, 0.0, -30.0, 0.0, 15.0, 0.0, 0.0],
                 'lums': [-10.0, 0.0, 0.0, 15.0, 0.0, 0.0, -20.0, 0.0]})
DETAIL = dict(denoiseLuma=40.0, denoiseColor=30.0, sharpenAmount=60.0, sharpenRadius=1.3, sharpenMasking=20.0)

F = {}
F['global_tone'] = envelope(params(**TONE))
F['global_detail'] = envelope(params(**DETAIL))
F['global_grain'] = envelope(params(grain={'amount': 50.0, 'size': 1.5},
                                    crop={'x': 0.4, 'y': 0.4, 'width': 0.3, 'height': 0.3}))
F['geom_rot90_straighten_crop'] = envelope(params(crop=ROT90))
F['geom_flip_rot270'] = envelope(params(crop=FLIP_ROT270))
F['geom_rot180_flipv'] = envelope(params(crop=ROT180_FLIPV))
F['geom_lens_barrel_keystone'] = envelope(params(lensCorrection=LENS_BARREL, perspective=KEYSTONE, crop=CROP_SMALL))
F['geom_lens_mustache_rot90'] = envelope(params(lensCorrection=LENS_MUSTACHE, crop=ROT90))
F['local_brush'] = envelope(params(locals=[BRUSH_LOCAL]))
F['local_brush_rot90'] = envelope(params(locals=[BRUSH_LOCAL], crop=ROT90))
F['local_brush_automask'] = envelope(params(locals=[local('l_auto', '自动蒙版', {'type': 'brush', 'strokes': [
    brush_stroke([n(170, 160), n(170, 330), n(175, 430)], 0.03, auto=True),
    brush_stroke([n(270, 160), n(280, 330)], 0.025, auto=True, tol=0.3, edge=0.9),
    brush_stroke([n(300, 790), n(600, 795), n(900, 785)], 0.03, auto=True),  # Close to the bottom edge.
]}, exposure=1.2)]))
F['local_linear_radial'] = envelope(params(locals=[LINEAR, RADIAL, RADIAL_INV]))
F['local_gradients_geometry'] = envelope(params(locals=[LINEAR, RADIAL], crop=FLIP_ROT270, perspective=KEYSTONE))
F['local_sam_source'] = envelope(
    params(locals=[local('l_sam', 'SAM', sam_mask('source', [
        brush_stroke([n(300, 370), n(400, 400)], 0.02, erase=True)]), exposure=1.2, saturation=30.0)]),
    assets=SAM_ASSETS)
F['local_sam_lenscorrected'] = envelope(
    params(locals=[local('l_sam', 'SAM', sam_mask('lensCorrected'), exposure=1.2)],
           lensCorrection=dict(LENS_BARREL, distortionK1=-0.1), crop=ROT90,
           brushMarks={'spot_removal': clone_marks(0)}),
    assets=SAM_ASSETS)
F['local_missing_raster'] = envelope(params(locals=[
    local('l_missing', '资产缺失', {'type': 'brush', 'strokes': [], 'base': {
        'asset': 'a_00000000000000000000000000000000', 'w': 600, 'h': 400, 'extent': [0, 0, W, H],
        'guideSpace': 'source'}}, exposure=1.5),
    local('l_lost', '阶段 2 之前的 SAM（栅格从未保存）', {'type': 'brush', 'strokes': []}, exposure=1.5),
]))
F['pixel_clone'] = envelope(params(brushMarks={'spot_removal': clone_marks(0)}))
F['pixel_healing'] = envelope(params(brushMarks={'healing': heal_marks(0)}))
F['pixel_spot_heal'] = envelope(params(brushMarks={'spot_heal': spot_heal_marks(0)}))
F['pixel_history_no_snapshot'] = envelope(params(brushMarks={'history_brush': history_marks(0)}))
F['pixel_dodge_burn'] = envelope(params(brushMarks={'dodge_burn': dodge_burn_marks(0)}))
F['pixel_sponge'] = envelope(params(brushMarks={'sponge': sponge_marks(0)}))
F['pixel_mixed_order'] = envelope(params(brushMarks={
    'spot_removal': stamp_stroke(TEX, SKY, 0.025, 0.8, 0) + stamp_stroke(n(500, 250), [n(650, 500), n(750, 560)], 0.03, 0.7, 4),
    'dodge_burn': effect_stroke([n(400, 130), n(600, 130)], 0.04, 0.6, 1, mode='dodge', range='midtones', exposure=0.6),
    'healing': stamp_stroke(n(560, 200), [n(450, 120), n(520, 140)], 0.02, 0.6, 2),
    'sponge': effect_stroke([n(420, 100), n(580, 160)], 0.05, 0.5, 3, mode='desaturate', flow=0.8),
}))
F['pixel_rot90'] = envelope(params(crop=ROT90, brushMarks={
    'spot_removal': clone_marks(0),
    'dodge_burn': effect_stroke([n(200, 250), n(260, 400)], 0.04, 0.6, 5, mode='dodge', range='midtones', exposure=0.6),
}))
F['pixel_lens_keystone'] = envelope(params(lensCorrection=LENS_BARREL, perspective=KEYSTONE, crop=FLIP_ROT270,
                                           brushMarks={'spot_removal': clone_marks(0), 'healing': heal_marks(3)}))
# Unknown entries: a brush id, an enum value, a mask type, a local adjustment that cannot be read at all, and keys at
# the top level and in params. Also marks without createdAt, which still apply and sort first.
unknowns = params(locals=[
    LINEAR,
    {'id': 'l_future', 'name': '未来的蒙版', 'mask': {'type': 'colorRange', 'hue': 0.3, 'width': 0.1},
     'params': dict(LOCAL_NEUTRAL, exposure=2.0), 'enabled': True},
    {'id': 'l_bad', 'name': '坏项', 'mask': {'type': 'linear'}, 'params': 'not-an-object', 'enabled': True},
], brushMarks={
    'liquify': [{'path': [[0.1, 0.1], [0.2, 0.2]], 'strength': 0.5, 'createdAt': ts(0)}],
    'dodge_burn': effect_stroke([n(600, 650), n(1000, 650)], 0.04, 0.6, 1, mode='dodge', range='midtones', exposure=0.5)
    + [{'targetX': 0.5, 'targetY': 0.5, 'radius': 0.05, 'hardness': 0.5, 'mode': 'overlay', 'range': 'midtones',
        'exposure': 0.5, 'createdAt': ts(2)}],
    'spot_removal': [{k: v for k, v in m.items() if k != 'createdAt'} for m in stamp_stroke(TEX, SKY, 0.025, 0.8, 3)],
})
unknowns['futureParam'] = {'enabled': True, 'amount': 0.4}
F['tolerant_unknowns'] = envelope(unknowns, extra={'futureTopLevel': {'note': 'kept verbatim'}}, rating=3, flag='pick')
F['minimal_keys'] = {'version': 1, 'params': {'exposure': 0.5, 'contrast': 10,
                                              'crop': {'orientation': 1}, 'locals': [], 'brushMarks': {}}}
F['everything'] = envelope(params(
    **TONE, **DETAIL, lensCorrection=LENS_BARREL, perspective=KEYSTONE, crop=ROT90,
    locals=[BRUSH_LOCAL, LINEAR, RADIAL, local('l_sam', 'SAM', sam_mask('lensCorrected'), exposure=0.9)],
    brushMarks={'spot_removal': clone_marks(0), 'healing': heal_marks(3), 'spot_heal': spot_heal_marks(6),
                'dodge_burn': dodge_burn_marks(12), 'sponge': sponge_marks(17), 'history_brush': history_marks(20)}),
    assets=SAM_ASSETS)

for name, data in F.items():
    with open(os.path.join(HERE, f'{name}.e4pix.json'), 'w', encoding='utf-8', newline='\n') as f:
        json.dump(data, f, ensure_ascii=False, indent=1)
        f.write('\n')
print(len(F), 'fixtures')
