#!/usr/bin/env python3
"""Regenerates Tests/LIFAnalysisTests/SegmentationReferenceData.swift.

A cross-implementation CONSISTENCY check for Odak's Swift segmentation, NOT a CellProfiler parity test (the
authority for parity is A3's headless CellProfiler 4.2.8 run). It re-implements the IdentifyPrimaryObjects /
IdentifySecondaryObjects orchestration in Python on top of the real libraries:
  - SciPy: gaussian_filter, convolve1d, label, map_coordinates, maximum, sum
  - scikit-image: threshold_otsu, watershed
  - centrosome's own Python fill_labeled_holes / binary_shrink (read from a centrosome v1.2.3 checkout), with
    their Cython loops (fill_labeled_holes_loop, index_lookup) and propagate + heap.pxd transliterated below.
The synthetic scenes are regenerated bit-identically to Tests/LIFAnalysisTests/SyntheticCells.swift.

Versions used to produce the committed data (not CellProfiler's pins; see the A2 report):
  Python 3.13.18, numpy 2.5.3, scipy 1.18.1, scikit-image 0.26.0, centrosome source v1.2.3 (533caaa).

Usage: python3 -I generate.py --centrosome /path/to/centrosome-v1.2.3 > ../../Tests/LIFAnalysisTests/SegmentationReferenceData.swift
"""
import argparse, importlib.util, math, re, struct, sys, textwrap
import numpy as np, scipy, scipy.ndimage as nd, skimage, skimage.filters as skf, skimage.segmentation as seg

parser = argparse.ArgumentParser()
parser.add_argument('--centrosome', required=True, help='path to a centrosome v1.2.3 source checkout')
ARGS = parser.parse_args()
scind = nd

# ---- centrosome Python, loaded from source; Cython parts transliterated -----------------------------------
_src = open(ARGS.centrosome + '/centrosome/cpmorphology.py').read()
def _grab(name):
    return re.search(r'^def %s\(.*?(?=^def |\Z)' % name, _src, re.S | re.M).group(0)
_spec = importlib.util.spec_from_file_location('cindex', ARGS.centrosome + '/centrosome/index.py')
_cindex = importlib.util.module_from_spec(_spec); _spec.loader.exec_module(_cindex)

def index_lookup(index_i, index_j, image, table_in, iterations=None):  # _cpmorphology2.pyx
    table = table_in.astype(np.uint8)
    if iterations is None: iterations = len(index_i)
    for _ in range(iterations):
        hit = len(index_i)
        for idx in range(hit):
            i, j = index_i[idx], index_j[idx]; c = image[i, j]
            ind = ((image[i-1,j-1]==c)*1 + (image[i-1,j]==c)*2 + (image[i-1,j+1]==c)*4 + (image[i,j-1]==c)*8 + 16 +
                   (image[i,j+1]==c)*32 + (image[i+1,j-1]==c)*64 + (image[i+1,j]==c)*128 + (image[i+1,j+1]==c)*256)
            if table[ind] == 0: index_i[idx] = -index_i[idx]
        for idx in range(hit):
            if index_i[idx] < 0: image[-index_i[idx], index_j[idx]] = 0
        index_j = index_j[index_i >= 0]; index_i = index_i[index_i >= 0]
        if len(index_i) == hit: break
    return index_i, index_j

def prepare_for_index_lookup(image, border_value):  # _cpmorphology2.pyx (border_value False here)
    ii, jj = np.argwhere(image.astype(bool)).transpose().astype(np.int32) + 1
    out = np.zeros(np.array(image.shape) + 2, image.dtype); out[1:-1, 1:-1] = image
    return ii, jj, out.astype(np.uint32)

def extract_from_image_lookup(orig, ii, jj):
    o = np.zeros(orig.shape, orig.dtype); o[ii-1, jj-1] = orig[ii-1, jj-1]; return o

def fill_labeled_holes_loop(i, j, idx, i_count, is_not_hole, adjacent_non_hole, to_do, lcount, to_do_count):
    n = len(is_not_hole)
    while to_do_count > 0:
        ii = int(to_do[to_do_count-1]); to_do_count -= 1
        for jidx in range(i_count[ii]):
            jj = int(j[idx[ii]+jidx])
            if is_not_hole[jj] == 0:
                if ii <= lcount:
                    if adjacent_non_hole[jj] == 0: adjacent_non_hole[jj] = ii; continue
                    elif adjacent_non_hole[jj] == ii: continue
                elif jj > lcount: continue
                is_not_hole[jj] = 1; to_do[to_do_count] = jj; to_do_count += 1
    to_do_count = 0
    for jj in range(n):
        if is_not_hole[jj] == 0 and adjacent_non_hole[jj] != 0: to_do[to_do_count] = jj; to_do_count += 1
    while to_do_count > 0:
        ii = int(to_do[to_do_count-1]); to_do_count -= 1
        for jidx in range(i_count[ii]):
            jj = int(j[idx[ii]+jidx])
            if is_not_hole[jj] == 0 and adjacent_non_hole[jj] == 0:
                adjacent_non_hole[jj] = adjacent_non_hole[ii]; to_do[to_do_count] = jj; to_do_count += 1

_ns = {'np': np, 'scind': nd, 'four_connect': nd.generate_binary_structure(2, 1), 'Indexes': _cindex.Indexes,
       'fill_labeled_holes_loop': fill_labeled_holes_loop, 'index_lookup': index_lookup,
       'prepare_for_index_lookup': prepare_for_index_lookup, 'extract_from_image_lookup': extract_from_image_lookup,
       'erode_table': None, 'binary_shrink_ulr_table': None, 'binary_shrink_lrl_table': None,
       'binary_shrink_urb_table': None, 'binary_shrink_llt_table': None}
for _f in ('pattern_of', 'index_of', 'make_table', 'binary_shrink', 'fill_labeled_holes'):
    exec(_grab(_f), _ns)
binary_shrink = _ns['binary_shrink']; fill_labeled_holes = _ns['fill_labeled_holes']

def f32(x): return np.float32(x)
class LCG:
    def __init__(self, seed): self.s = seed
    def next(self):
        self.s = (self.s * 6364136223846793005 + 1442695040888963407) & (2**64 - 1)
        return (self.s >> 11) / float(1 << 53)
    def uniform(self, lo, hi): return lo + (hi - lo) * self.next()

def make(seed, W, H, specs, noise=2.0):
    n = W * H
    dapi = np.zeros(n, np.float32); red = np.zeros(n, np.float32); green = np.zeros(n, np.float32)
    nown = np.zeros(n, int); cown = np.zeros(n, int)
    frames = []
    for (cx, cy, a, b, d, cs) in specs:
        l = math.sqrt(d[0] * d[0] + d[1] * d[1]); frames.append((d[0] / l, d[1] / l))
    ext = [max(a, b) * cs * 1.6 + 4 for (cx, cy, a, b, d, cs) in specs]
    def smooth(d, w):
        s = min(max(0.5 - d / (2 * w), 0.0), 1.0); return s * s * (3 - 2 * s)
    for py in range(H):
        for px in range(W):
            x = px + 0.5; y = py + 0.5
            nmax = 0.0; nbest = 0; ninside = False
            rmin = math.inf; rsec = math.inf; owner = -1; orn = 0.0
            for k, (cx, cy, a, b, d, cs) in enumerate(specs):
                if abs(x - cx) > ext[k] or abs(y - cy) > ext[k]: continue
                c, s = frames[k]
                u = (x - cx) * c + (y - cy) * s
                v = -(x - cx) * s + (y - cy) * c
                rn = math.sqrt((u / a) * (u / a) + (v / b) * (v / b))
                cl = min(rn, 1.0)
                val = 200 * (1 - 0.25 * cl * cl) * smooth((rn - 1) * min(a, b), 1.5)
                if val > nmax: nmax = val; nbest = k + 1
                if rn <= 1: ninside = True
                ca = a * cs; cb = b * cs
                rc = math.sqrt((u / ca) * (u / ca) + (v / cb) * (v / cb))
                if rc < rmin: rsec = rmin; rmin = rc; owner = k; orn = rn
                elif rc < rsec: rsec = rc
            i = py * W + px
            if ninside and nbest > 0: nown[i] = nbest
            cyto = 0.0
            if owner >= 0:
                if rmin <= 1: cown[i] = owner + 1
                a, b, cs = specs[owner][2], specs[owner][3], specs[owner][5]
                radius = min(a, b) * cs
                edge = smooth((rmin - 1) * radius, 1.5)
                t = max(orn - 1, 0.0) * 0.9
                fall = 0.45 + 0.55 / (1 + t + t * t / 2)
                seam = 1.0
                if math.isfinite(rsec):
                    z = (rsec - rmin) * radius / 1.2
                    seam = 1 - 0.85 / (1 + z * z + z * z * z * z / 2)
                cyto = 150 * fall * edge * seam
            dapi[i] = f32(12 + nmax); red[i] = f32(5 + cyto); green[i] = f32(4 + 0.7 * cyto)
    rng = LCG(seed)
    for arr in (dapi, red, green):
        for i in range(n): arr[i] = f32(arr[i]) + f32(rng.uniform(-noise, noise))
    return dapi.reshape(H, W), red.reshape(H, W), green.reshape(H, W), nown.reshape(H, W), cown.reshape(H, W)

eps = np.finfo(float).eps
def smooth_mask(img, sigma):
    f = lambda x: nd.gaussian_filter(x, sigma, mode='constant', cval=0)
    return f(img) / (f(np.ones_like(img)) + eps)

def cp_smooth(image, filter_size):
    sigma = filter_size / 2.35; h = max(int(filter_size / 2.0), 1)
    f = 1 / np.sqrt(2.0 * np.pi) / sigma * np.exp(-0.5 * np.arange(-h, h + 1) ** 2 / sigma ** 2)
    g = lambda x: nd.convolve1d(nd.convolve1d(x, f, axis=0, mode='constant'), f, axis=1, mode='constant')
    e = g(np.ones(image.shape)); out = g(image); return out / e

def strel_disk(radius):
    ir = int(radius); x, y = np.mgrid[-ir:ir + 1, -ir:ir + 1]; return (x * x + y * y <= radius * radius)

def is_local_max(image, labels, fp):
    H, W = image.shape; r = fp.shape[0] // 2; res = labels > 0
    for y in range(H):
        for x in range(W):
            if not res[y, x]: continue
            l = labels[y, x]; v = image[y, x]
            for dy in range(-r, r + 1):
                for dx in range(-r, r + 1):
                    if (dy or dx) and fp[dy + r, dx + r]:
                        yy, xx = y + dy, x + dx
                        if 0 <= yy < H and 0 <= xx < W and labels[yy, xx] == l and v < image[yy, xx]:
                            res[y, x] = False
    return res

def primary(dapi, min_d, max_d, discard=True):
    t = skf.threshold_otsu(dapi) * 1.0
    binary = smooth_mask(dapi, 1.3488 / 0.6744 / 2.0) >= t
    binary = fill_labeled_holes(binary, size_fn=lambda size, fg: size < max_d * max_d)
    labels, _ = nd.label(binary, np.ones((3, 3), bool))
    blurred = cp_smooth(dapi, 2.35 * min_d / 3.5)
    if min_d > 10:
        fac = 10.0 / min_d; sup = 7
    else:
        fac = 1.0; sup = min_d / 1.5
    fp = strel_disk(max(1, sup - 0.5))
    if fac < 1:
        shape = np.array(dapi.shape) * fac
        ij = np.mgrid[0:shape[0], 0:shape[1]].astype(float) / fac
        rimg = nd.map_coordinates(blurred, ij); rlab = nd.map_coordinates(labels, ij, order=0).astype(labels.dtype)
    else:
        rimg, rlab = blurred, labels
    bm = is_local_max(rimg, rlab, fp); bm[rimg <= 0] = 0
    if fac < 1:
        inv = float(dapi.shape[0]) / bm.shape[0]
        ij = np.mgrid[0:dapi.shape[0], 0:dapi.shape[1]].astype(float) / inv
        bm = nd.map_coordinates(bm.astype(float), ij) > 0.5
    bm = binary_shrink(bm)
    ml, mn = nd.label(bm, np.ones((3, 3), bool))
    markers = np.zeros(ml.shape, np.int16); markers[ml > 0] = -ml[ml > 0]
    ws = -seg.watershed(connectivity=np.ones((3, 3), bool), image=1 - dapi, markers=markers, mask=labels != 0)
    unedited = ws.copy(); lab = ws.copy()
    if discard:
        b = np.unique(np.concatenate([lab[0], lab[-1], lab[:, 0], lab[:, -1]]))
        b = b[b > 0]
        if len(b): lab[np.isin(lab, b)] = 0
    areas = np.array(nd.sum(np.ones(lab.shape), lab, np.arange(mn + 1)), dtype=int)
    ai = areas[lab]
    lab[ai < np.pi * min_d * min_d / 4] = 0
    lab[ai > np.pi * max_d * max_d / 4] = 0
    lab = fill_labeled_holes(lab)
    u = np.unique(lab[lab != 0]); tbl = np.zeros(max(int(lab.max()), 0) + 1, int); tbl[u] = np.arange(1, len(u) + 1)
    return tbl[lab], unedited

def propagate(image, labels, mask, weight):
    H, W = image.shape
    out = np.zeros(labels.shape, np.int32); dist = -np.ones(labels.shape)
    dist[labels > 0] = 0
    heap = [(0, 0, int(labels[i, j]), int(i), int(j)) for i, j in np.argwhere((labels != 0) & mask)]
    def smaller(a, b): return a < b
    def push(item):
        heap.append(item); c = len(heap) - 1
        while c > 0:
            p = (c + 1) // 2 - 1
            if smaller(heap[c], heap[p]): heap[p], heap[c] = heap[c], heap[p]; c = p
            else: break
    def pop():
        top = heap[0]; last = len(heap) - 1
        if last == 0: heap.pop(); return top
        heap[0], heap[last] = heap[last], heap[0]; heap.pop()
        i = 0; sm = 0; cnt = len(heap)
        while True:
            l = 2 * i + 1; r = 2 * i + 2
            if l < cnt:
                if smaller(heap[l], heap[i]): sm = l
                if r < cnt and smaller(heap[r], heap[sm]): sm = r
            else: break
            if sm == i: break
            heap[i], heap[sm] = heap[sm], heap[i]; i = sm
        return top
    def fetch(i, j): return image[min(max(i, 0), H - 1), min(max(j, 0), W - 1)]
    DI = (-1, -1, -1, 0, 0, 1, 1, 1); DJ = (-1, 0, 1, -1, 1, -1, 0, 1)
    while heap:
        _, _, lab, i1, j1 = pop()
        if out[i1, j1] != 0: continue
        out[i1, j1] = lab; d0 = dist[i1, j1]
        for k in range(8):
            i2 = i1 + DI[k]; j2 = j1 + DJ[k]
            if i2 < 0 or i2 >= H or j2 < 0 or j2 >= W or out[i2, j2] > 0 or not mask[i2, j2]: continue
            pd = 0.0
            for di in (-1, 0, 1):
                for dj in (-1, 0, 1):
                    v1 = fetch(i1 + di, j1 + dj); v2 = fetch(i2 + di, j2 + dj)
                    pd += v1 - v2 if v1 > v2 else v2 - v1
            man = abs(i1 - i2) + abs(j1 - j2)
            d = math.sqrt(pd * pd + man * weight * weight) + d0
            if dist[i2, j2] == -1 or dist[i2, j2] > d:
                dist[i2, j2] = d
                bits = struct.unpack('<Q', struct.pack('<d', d))[0]
                push((bits >> 32, (bits & 0xffffffff) >> 1, lab, i2, j2))
    out[labels > 0] = labels[labels > 0]
    return out

def cytoplasm(red, green):
    c = (red.astype(float) / float(red.max()) + green.astype(float) / float(green.max())) / 2
    return smooth_mask(c, 1.0).astype(np.float32).astype(float)

def secondary(cyto, nuclei, unedited, lam=0.05):
    t = skf.threshold_otsu(cyto) * 1.0
    # IdentifySecondaryObjects sets threshold_smoothing_scale = 0 (identifysecondaryobjects.py:425):
    # Threshold.apply_threshold then returns (data >= threshold) & mask without smoothing.
    mask = cyto >= t
    lin = unedited.copy()
    edge = np.unique(np.hstack((lin[0, :], lin[-1, :], lin[:, 0], lin[:, -1])))
    touching = np.zeros(lin.max() + 1, bool); touching[edge] = True
    lin[(~touching[lin]) & (nuclei == 0)] = 0
    lo = propagate(cyto, lin, mask, lam)
    filled = fill_labeled_holes(lo, mask=lo == 0)
    mx = filled.max()
    lookup = np.array(nd.maximum(nuclei, filled, list(range(mx + 1))), int); lookup[0] = 0
    return lookup[filled]

def rle(a):
    flat = a.ravel().tolist(); out = []; cur = flat[0]; n = 0
    for v in flat:
        if v == cur: n += 1
        else: out += [cur, n]; cur = v; n = 1
    out += [cur, n]; return out


def diameters(pixel_size, lo=8.0, hi=40.0):
    # Swift: Int((µm / px).rounded()) — half away from zero (not Python's banker's round)
    r = lambda v: int(math.floor(v + 0.5))
    a = max(1, r(lo / pixel_size)); return a, max(a, r(hi / pixel_size))

SCENES = [
    # name, seed, width, height, pixel size, specs (cx, cy, a, b, direction, cellScale)
    ('touching', 17, 128, 128, 0.5, [(40, 40, 14, 10, (1, 0), 1.9), (64, 46, 12, 10, (12, 5), 1.9),
                                     (95, 95, 13, 11, (5, 12), 1.8)]),
    # non-square; nuclei crossing the left and bottom borders; a nucleus too small for 16 px (size filter)
    ('border', 5, 160, 120, 0.5, [(6, 50, 13, 10, (1, 0), 1.9), (50, 52, 13, 11, (5, 12), 1.9),
                                  (110, 40, 12, 10, (12, 5), 2.0), (100, 115, 12, 9, (1, 0), 1.8),
                                  (140, 90, 4, 3, (1, 0), 3.0)]),
    # min diameter 10 px at 0.8 µm/px: full-resolution maxima path; non-square
    ('fullres', 9, 100, 140, 0.8, [(30, 35, 9, 7, (1, 0), 2.0), (46, 40, 8, 7, (12, 5), 2.0),
                                   (60, 100, 10, 8, (5, 12), 2.0)]),
]

def fmt(values):
    return '\n'.join('        ' + l for l in textwrap.wrap(', '.join(str(v) for v in values), 108))

out = ['// Generated by Scripts/segmentation-reference/generate.py — do not edit.',
       '// numpy %s, scipy %s, scikit-image %s, centrosome v1.2.3 source.' % (np.__version__, scipy.__version__, skimage.__version__),
       '@testable import LIFAnalysis', '', 'enum SegmentationReferenceData {',
       '    struct Scene {', '        let name: String', '        let seed: UInt64', '        let width: Int',
       '        let height: Int', '        let pixelSizeMicrons: Double', '        let specs: [SyntheticCells.Spec]',
       '        let nuclei: [Int32]   // run-length encoded label image (value, count, …)',
       '        let cells: [Int32]', '    }', '', '    static let scenes: [Scene] = [']
for name, seed, W, H, px, specs in SCENES:
    dapi, red, green, gn, gc = make(seed, W, H, specs)
    lo, hi = diameters(px)
    nuc, un = primary(dapi.astype(float), lo, hi)
    cells = secondary(cytoplasm(red, green), nuc, un)
    spec_src = ', '.join('SyntheticCells.Spec(cx: %r, cy: %r, a: %r, b: %r, direction: (%r, %r), cellScale: %r)'
                         % (cx, cy, a, b, d[0], d[1], cs) for (cx, cy, a, b, d, cs) in specs)
    print('%s: %d nuclei, %d cells, unedited %d' % (name, nuc.max(), cells.max(), un.max()), file=sys.stderr)
    out += ['        Scene(name: "%s", seed: %d, width: %d, height: %d, pixelSizeMicrons: %r,' % (name, seed, W, H, px),
            '              specs: [' + spec_src + '],', '              nuclei: [', fmt(rle(nuc)), '              ],',
            '              cells: [', fmt(rle(cells)), '              ]),']
out += ['    ]', '}']
print('\n'.join(out))
