#!/usr/bin/env python3
"""Compares Odak's outputs with the reference tools' (validate-analysis.yml).

    compare.py --fixtures DIR --odak DIR --fiji DIR --cellprofiler DIR --report FILE --expected DIR

For each fixture <name> (a folder of --fixtures with a manifest.json):
  * auto-QC counter gate (spec, "Equivalence gate"): per cell the same maxima (integer positions) and classes; a spot
    may differ in class only when R - G*rThresh or R - redMinimum is within 1e-4 relative of zero (a float tie), and
    such spots must be < 1 % of all spots. R and G must be equal. Per cell nBlack/nRed/nYellow equal and redMinimum
    equal to the macro's printed precision (3 decimals in the Results table); exact equality is reported too.
  * CellProfiler gate: nuclei and cells separately, a reference object matches when its best IoU with an Odak
    object is >= 0.9; >= 95 % of max(#reference, #Odak) objects must match. Pixel agreement is reported.
Regression lock (on top of the spec gates): for the committed fixtures Odak currently matches the references
exactly, so the workflow also fails when that changes even if the spec gate still passes — spot sets and classes
identical, no tie differences, redMinimum and CellArea equal as printed (Decimal equality of the macro's %.17g text —
Java prints the shortest round-trip digits padded with zeros — and Odak's double in shortest round-trip form; string
equality of the macro's d2s(x, 9) and Odak's %.9f), label images equal pixel for pixel including
numbering. A lock failure is reported as "LOCK FAIL (spec gate PASS|FAIL)".
DAPI gate: the DAPI image CellProfiler loaded (cp-dapi-loaded.npy) must equal float32(raw) / float32(2**bitDepth - 1)
exactly, i.e. both tools segment the same input. Cytoplasm gate: CellProfiler's cytoplasm image must equal Odak's
exactly. Threshold gate: Odak's nuclei and cells Otsu thresholds must equal threshold_otsu of those images in the
CellProfiler environment (cp-thresholds.txt, written by the CellProfiler job).
Writes the reference outputs into --expected/<name>/ (fiji-spots.csv, fiji-cells.csv, cp-nuclei.rle,
cp-cells.rle) and prints them between "----- BEGIN <path> -----" / "----- END <path> -----" markers.
Exit status 1 when a gate fails.
"""
import argparse
import csv
import decimal
import io
import json
import os
import sys

import numpy as np

TIE = 1e-4


def read_csv(path):
    with open(path, newline="") as f:
        return list(csv.DictReader(f))


def read_rle(path):
    with open(path) as f:
        header = f.readline().split()
        assert header[:2] == ["#", "odak-labels/1"], path
        w, h = int(header[2]), int(header[3])
        labels = np.zeros((h, w), dtype=np.int64)
        for line in f:
            if not line.strip():
                continue
            y, x, n, l = (int(v) for v in line.split())
            labels[y, x:x + n] = l
    return labels


def to_rle(labels):
    h, w = labels.shape
    out = ["# odak-labels/1 %d %d" % (w, h)]
    for y in range(h):
        row = labels[y]
        x = 0
        while x < w:
            l = int(row[x])
            if l == 0:
                x += 1
                continue
            x0 = x
            while x < w and row[x] == l:
                x += 1
            out.append("%d %d %d %d" % (y, x0, x - x0, l))
    return "\n".join(out) + "\n"


def read_tiff_labels(path):
    import tifffile
    a = tifffile.imread(path)
    a = np.asarray(a)
    if a.ndim > 2:
        a = np.squeeze(a)
    assert a.ndim == 2, (path, a.shape)
    return a.astype(np.int64)


def compare_spots(name, manifest, odak_dir, fiji_dir, report):
    r_thresh = manifest["puncta"]["rThresh"]
    o_spots = read_csv(os.path.join(odak_dir, "odak-spots.csv"))
    f_spots = read_csv(os.path.join(fiji_dir, "fiji-spots.csv"))
    o_cells = {int(r["cell"]): r for r in read_csv(os.path.join(odak_dir, "odak-cells.csv"))}
    f_cells = {int(r["cell"]): r for r in read_csv(os.path.join(fiji_dir, "fiji-cells.csv"))}
    ok = True
    lines = []

    def by_cell(rows, who):
        d = {}
        for r in rows:
            key = (int(r["x"]), int(r["y"]))
            cell = d.setdefault(int(r["cell"]), {})
            assert key not in cell, "%s %s: duplicate spot %s in cell %s" % (name, who, key, r["cell"])
            cell[key] = r
        return d

    o_by, f_by = by_cell(o_spots, "Odak"), by_cell(f_spots, "Fiji")
    assert len(f_spots) > 0, "%s: the reference found no spots" % name
    total = len(f_spots)
    pos_mismatch = 0
    class_mismatch_tie = 0
    class_mismatch_hard = 0
    value_mismatch = 0
    near_tie = 0
    details = []
    for cell in sorted(set(o_by) | set(f_by)):
        o, f = o_by.get(cell, {}), f_by.get(cell, {})
        only_o, only_f = sorted(set(o) - set(f)), sorted(set(f) - set(o))
        if only_o or only_f:
            pos_mismatch += len(only_o) + len(only_f)
            details.append("cell %d: positions only in Odak %s, only in Fiji %s" % (cell, only_o[:10], only_f[:10]))
        red_min = float(f_cells[cell]["redMinimum"]) if cell in f_cells else float("nan")
        for p in sorted(set(o) & set(f)):
            fr, fg = float(f[p]["red"]), float(f[p]["green"])
            orr, og = float(o[p]["red"]), float(o[p]["green"])
            if (fr, fg) != (orr, og):
                value_mismatch += 1
                details.append("cell %d %s: R,G Odak %s,%s Fiji %s,%s" % (cell, p, orr, og, fr, fg))
            d1 = fr - fg * r_thresh
            d2 = fr - red_min
            tie = abs(d1) <= TIE * max(abs(fr), abs(fg * r_thresh)) or abs(d2) <= TIE * abs(red_min)
            near_tie += tie
            if o[p]["class"] != f[p]["class"]:
                if tie:
                    class_mismatch_tie += 1
                else:
                    class_mismatch_hard += 1
                details.append("cell %d %s: class Odak %s Fiji %s (R-G*rThresh=%g, R-redMinimum=%g%s)"
                               % (cell, p, o[p]["class"], f[p]["class"], d1, d2, ", tie" if tie else ""))
    count_mismatch = 0
    red_min_exact = 0
    printed_diffs = []
    red_min_3dp = 0
    red_min_maxdiff = 0.0
    for cell in sorted(set(o_cells) | set(f_cells)):
        if cell not in o_cells or cell not in f_cells:
            count_mismatch += 1
            details.append("cell %d missing in %s" % (cell, "Odak" if cell not in o_cells else "Fiji"))
            continue
        oc, fc = o_cells[cell], f_cells[cell]
        for k in ("nBlack", "nRed", "nYellow", "X_tl", "Y_tl"):
            if int(float(oc[k])) != int(float(fc[k])):
                count_mismatch += 1
                details.append("cell %d %s: Odak %s Fiji %s" % (cell, k, oc[k], fc[k]))
        if float(oc["CellArea"]) != float(fc["CellArea"]):
            count_mismatch += 1
            details.append("cell %d CellArea: Odak %s Fiji %s" % (cell, oc["CellArea"], fc["CellArea"]))
        # Java's %.17g prints the shortest round-trip digits padded with zeros (JDK >= 19), Odak's (C) %.17g the
        # exact 17 digits: compare the macro's text with Odak's double formatted the Java way (Python's repr is the
        # same shortest round-trip digits).
        D = decimal.Decimal
        for k in ("redMinimum", "CellArea"):
            if D(fc[k]) != D(repr(float(oc[k]))):
                printed_diffs.append("cell %d %s: Odak %s, Fiji %s" % (cell, k, oc[k], fc[k]))
        if oc["redMinimum_d2s9"] != fc["redMinimum_d2s9"]:
            printed_diffs.append("cell %d redMinimum d2s(9): Odak %s, Fiji %s" % (cell, oc["redMinimum_d2s9"], fc["redMinimum_d2s9"]))
        a, b = float(oc["redMinimum"]), float(fc["redMinimum"])
        red_min_exact += a == b
        red_min_3dp += ("%.3f" % a) == ("%.3f" % b)
        red_min_maxdiff = max(red_min_maxdiff, abs(a - b))
    n_cells = len(f_cells)
    tie_fraction = class_mismatch_tie / total if total else 0.0
    gate = (pos_mismatch == 0 and class_mismatch_hard == 0 and value_mismatch == 0 and count_mismatch == 0
            and tie_fraction < 0.01 and red_min_3dp == n_cells and len(o_spots) == total)
    lock = (gate and class_mismatch_tie == 0 and not printed_diffs)
    if not lock:
        report["lock"].append("%s puncta: LOCK FAIL (spec gate %s): %d position diffs, %d class diffs (%d at ties), "
                              "%d R/G diffs, %d count diffs, %d printed-value diffs%s" % (
                                  name, "PASS" if gate else "FAIL", pos_mismatch, class_mismatch_hard + class_mismatch_tie,
                                  class_mismatch_tie, value_mismatch, count_mismatch, len(printed_diffs),
                                  "; " + "; ".join(printed_diffs[:10]) if printed_diffs else ""))
    ok = ok and gate and lock
    lines.append("| %s | %d | %d | %d | %d | %d (%.2f %%) | %d | %d | %d/%d | %d/%d | %.3g | %s |" % (
        name, total, len(o_spots), pos_mismatch, class_mismatch_hard, class_mismatch_tie, 100 * tie_fraction,
        value_mismatch, near_tie, red_min_exact, n_cells, red_min_3dp, n_cells, red_min_maxdiff,
        "PASS" if gate else "FAIL"))
    report["spots"].extend(lines)
    report["spot_details"].extend("%s: %s" % (name, d) for d in details)
    report["totals"]["spots"] += total
    report["totals"]["spot_mismatches"] += pos_mismatch + class_mismatch_hard + class_mismatch_tie + value_mismatch
    return ok


def compare_labels(name, kind, ref, odak, report):
    """Per-object best IoU both ways, pixel agreement after matching, and raw label equality."""
    ref_ids = [int(v) for v in np.unique(ref) if v != 0]
    odak_ids = [int(v) for v in np.unique(odak) if v != 0]
    pairs = {}
    m = (ref != 0) | (odak != 0)
    for a, b in zip(ref[m].ravel(), odak[m].ravel()):
        pairs[(int(a), int(b))] = pairs.get((int(a), int(b)), 0) + 1
    area_r = {i: int((ref == i).sum()) for i in ref_ids}
    area_o = {i: int((odak == i).sum()) for i in odak_ids}
    best_r, match_r = {}, {}
    for (a, b), n in pairs.items():
        if a == 0 or b == 0:
            continue
        iou = n / (area_r[a] + area_o[b] - n)
        if iou > best_r.get(a, 0):
            best_r[a], match_r[a] = iou, b
    best_o = {}
    for (a, b), n in pairs.items():
        if a == 0 or b == 0:
            continue
        iou = n / (area_r[a] + area_o[b] - n)
        best_o[b] = max(best_o.get(b, 0), iou)
    ious = [best_r.get(i, 0.0) for i in ref_ids]
    matched = sum(1 for v in ious if v >= 0.9)
    denom = max(len(ref_ids), len(odak_ids))
    frac = matched / denom if denom else 1.0
    # Pixel agreement: map each reference label to its best Odak label (IoU >= 0.5), compare pixel by pixel.
    mapping = {a: b for a, b in match_r.items() if best_r[a] >= 0.5}
    mapped = np.zeros_like(ref)
    for a, b in mapping.items():
        mapped[ref == a] = b
    disagree = int((mapped != odak).sum())
    raw_disagree = int((ref != odak).sum())
    fg = int(((ref != 0) | (odak != 0)).sum())
    gate = frac >= 0.95
    assert ref_ids, "%s %s: the reference has no objects" % (name, kind)
    if raw_disagree != 0 or len(ref_ids) != len(odak_ids):
        report["lock"].append("%s %s: LOCK FAIL (spec gate %s): %d pixels differ (raw labels, numbering included), "
                              "%d after matching; %d reference vs %d Odak objects" % (
                                  name, kind, "PASS" if gate else "FAIL", raw_disagree, disagree, len(ref_ids), len(odak_ids)))
        gate_and_lock = False
    else:
        gate_and_lock = True
    hist = [0, 0, 0, 0, 0]  # [1.0 exact, >=0.99, >=0.95, >=0.9, <0.9]
    for v in ious:
        hist[0 if v == 1.0 else 1 if v >= 0.99 else 2 if v >= 0.95 else 3 if v >= 0.9 else 4] += 1
    report["labels"].append("| %s | %s | %d | %d | %d/%d (%.1f %%) | %s | %s | %d of %d fg px (%.3f %%) | %d | %s |" % (
        name, kind, len(ref_ids), len(odak_ids), matched, denom, 100 * frac,
        "%.4f" % min(ious) if ious else "-", "/".join(str(h) for h in hist), disagree, fg,
        100.0 * disagree / fg if fg else 0.0, raw_disagree, "PASS" if gate else "FAIL"))
    for i in ref_ids:
        if best_r.get(i, 0) < 1.0:
            report["label_details"].append("%s %s: reference object %d best IoU %.4f (Odak %s, area %d)" % (
                name, kind, i, best_r.get(i, 0), match_r.get(i, "-"), area_r[i]))
    for b in odak_ids:
        if best_o.get(b, 0) < 0.5:
            report["label_details"].append("%s %s: Odak object %d has no reference match (best IoU %.4f, area %d)" % (
                name, kind, b, best_o.get(b, 0), area_o[b]))
    report["iou"][kind].extend(ious)
    report["iou_denominator"][kind] += denom
    report["iou_matched"][kind] += matched
    return gate and gate_and_lock


def fnv1a64(data):
    """FNV-1a 64 of a byte string (the regular CI checks Odak's cytoplasm image against this)."""
    h = 0xcbf29ce484222325
    for b in data:
        h = ((h ^ b) * 0x100000001b3) & 0xFFFFFFFFFFFFFFFF
    return "%016x" % h


def read_thresholds(path):
    out = {}
    with open(path) as f:
        for line in f:
            if line.strip():
                k, v = line.split()
                out[k] = float(v)
    return out


def cytoplasm_diagnostics(name, manifest, odak_dir, cp_dir, exp_dir, report):
    """Gates on CellProfiler's intermediate images and thresholds:
    - DAPI: the image CellProfiler loaded (cp-dapi-loaded.npy) equals float32(raw) / float32(2**bits - 1) exactly;
    - cytoplasm: CellProfiler's cytoplasm image (cp-cytoplasm.npy, float32) equals Odak's exactly (0 difference);
    - thresholds: Odak's two Otsu thresholds (odak-thresholds.txt) equal threshold_otsu of those two images computed
      in the CellProfiler job's own environment (cp-thresholds.txt).
    Writes expected/<name>/cp-cytoplasm.fnv64 and cp-thresholds.txt for the regular CI."""
    w, h = manifest["width"], manifest["height"]
    bits = manifest.get("bitDepth", 16)
    scale = float(2 ** bits - 1)
    try:
        cp = np.load(os.path.join(cp_dir, "cp-cytoplasm.npy"))
        dapi = np.load(os.path.join(cp_dir, "cp-dapi-loaded.npy"))
        cp_t = read_thresholds(os.path.join(cp_dir, "cp-thresholds.txt"))
        odak_t = read_thresholds(os.path.join(odak_dir, "odak-thresholds.txt"))
        odak = np.fromfile(os.path.join(odak_dir, "odak-cytoplasm.f32"), dtype="<f4").reshape(h, w)
    except (OSError, ValueError) as e:
        report["diagnostics"].append("%s: diagnostics missing (%s)" % (name, e))
        report["lock"].append("%s: DAPI/cytoplasm/threshold gate FAIL: an input is missing (%s)" % (name, e))
        return False
    ok = True
    # cytoplasm, exact
    cyto_ok = cp.dtype == np.float32 and cp.shape == odak.shape
    diff = np.abs(cp.astype(np.float64) - odak.astype(np.float64)).max() if cyto_ok else float("inf")
    if not (cyto_ok and diff == 0):
        ok = False
        report["lock"].append("%s: cytoplasm gate FAIL: CellProfiler's cytoplasm (dtype %s) differs from Odak's by up "
                              "to %.3g (%d pixels)" % (name, cp.dtype, diff,
                                                       int((cp != odak).sum()) if cyto_ok else -1))
    with open(os.path.join(exp_dir, "cp-cytoplasm.fnv64"), "w") as f:
        f.write("%s %d %d\n" % (fnv1a64(cp.astype("<f4").tobytes()), w, h))
    # DAPI as loaded
    raw = np.fromfile(os.path.join(manifest["_dir"], manifest["planes"]["nuclei"]),
                      dtype="u1" if bits == 8 else "<u2").reshape(h, w)
    dapi_err = np.abs(dapi.astype(np.float64) - raw.astype(np.float64) / scale).max()
    expected32 = raw.astype(np.float32) / np.float32(scale)
    dapi_ok = dapi.dtype == np.float32 and dapi.shape == raw.shape
    dapi_err32 = np.abs(dapi.astype(np.float64) - expected32.astype(np.float64)).max() if dapi_ok else float("inf")
    if not (dapi_ok and dapi_err32 == 0):
        ok = False
        report["lock"].append("%s: DAPI gate FAIL: CellProfiler's loaded DAPI (dtype %s) differs from "
                              "float32(raw)/float32(%d) by up to %.3g" % (name, dapi.dtype, int(scale), dapi_err32))
    # thresholds
    t_diffs = []
    for k in ("nuclei", "cells"):
        if k not in cp_t or k not in odak_t or cp_t[k] != odak_t[k]:
            t_diffs.append("%s: CellProfiler %r, Odak %r" % (k, cp_t.get(k), odak_t.get(k)))
    if t_diffs:
        ok = False
        report["lock"].append("%s: threshold gate FAIL: %s" % (name, "; ".join(t_diffs)))
    with open(os.path.join(exp_dir, "cp-thresholds.txt"), "w") as f:
        f.write("nuclei %r\ncells %r\n" % (cp_t.get("nuclei"), cp_t.get("cells")))
    report["diagnostics"].append(
        "%s: cytoplasm (CP dtype %s, max %.4f) max |CP - Odak| = %.3g (gate: 0); loaded DAPI dtype %s, "
        "max |DAPI - raw/%d| = %.3g, max |DAPI - float32(raw)/float32(%d)| = %.3g (gate: 0); Otsu nuclei CP %r / "
        "Odak %r, cells CP %r / Odak %r (gate: equal)" % (
            name, cp.dtype, float(cp.max()), diff, dapi.dtype, int(scale), dapi_err, int(scale), dapi_err32,
            cp_t.get("nuclei"), odak_t.get("nuclei"), cp_t.get("cells"), odak_t.get("cells")))
    return ok


def emit(path, text):
    print("----- BEGIN %s -----" % path)
    sys.stdout.write(text if text.endswith("\n") else text + "\n")
    print("----- END %s -----" % path)


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--fixtures", required=True)
    ap.add_argument("--odak", required=True)
    ap.add_argument("--fiji")
    ap.add_argument("--cellprofiler")
    ap.add_argument("--report", required=True)
    ap.add_argument("--expected", required=True)
    a = ap.parse_args()
    names = sorted(d for d in os.listdir(a.fixtures) if os.path.isfile(os.path.join(a.fixtures, d, "manifest.json")))
    assert names, "no fixtures in %s" % a.fixtures
    report = {"spots": [], "spot_details": [], "lock": [], "labels": [], "label_details": [], "diagnostics": [],
              "iou": {"nuclei": [], "cells": []}, "iou_denominator": {"nuclei": 0, "cells": 0},
              "iou_matched": {"nuclei": 0, "cells": 0}, "totals": {"spots": 0, "spot_mismatches": 0}}
    ok = True
    have_fiji = a.fiji and all(os.path.isfile(os.path.join(a.fiji, n, "fiji-spots.csv")) for n in names)
    have_cp = a.cellprofiler and all(os.path.isfile(os.path.join(a.cellprofiler, n, "cp-cells.tiff")) for n in names)
    for n in names:
        fdir = os.path.join(a.fixtures, n)
        with open(os.path.join(fdir, "manifest.json")) as f:
            manifest = json.load(f)
        manifest["_dir"] = fdir
        odak_dir = os.path.join(a.odak, n)
        exp_dir = os.path.join(a.expected, n)
        os.makedirs(exp_dir, exist_ok=True)
        if have_fiji:
            fiji_dir = os.path.join(a.fiji, n)
            ok &= compare_spots(n, manifest, odak_dir, fiji_dir, report)
            for fn in ("fiji-spots.csv", "fiji-cells.csv"):
                with open(os.path.join(fiji_dir, fn)) as f:
                    text = f.read()
                with open(os.path.join(exp_dir, fn), "w") as f:
                    f.write(text)
        if have_cp:
            cp_dir = os.path.join(a.cellprofiler, n)
            for kind, ref_file, odak_file in (("nuclei", "cp-nuclei.tiff", "odak-nuclei.rle"),
                                              ("cells", "cp-cells.tiff", "odak-cells.rle")):
                ref = read_tiff_labels(os.path.join(cp_dir, ref_file))
                odak = read_rle(os.path.join(odak_dir, odak_file))
                assert ref.shape == odak.shape == (manifest["height"], manifest["width"]), (ref.shape, odak.shape)
                ok &= compare_labels(n, kind, ref, odak, report)
                with open(os.path.join(exp_dir, "cp-%s.rle" % kind), "w") as f:
                    f.write(to_rle(ref))
            ok &= cytoplasm_diagnostics(n, manifest, odak_dir, cp_dir, exp_dir, report)
    for kind in ("nuclei", "cells"):
        d, m = report["iou_denominator"][kind], report["iou_matched"][kind]
        if have_cp and d and m / d < 0.95:
            ok = False
    out = io.StringIO()
    out.write("# Odak vs reference tools\n\n")
    if have_fiji:
        out.write("## auto-QC counter (Fiji / ImageJ 1.54f) vs Odak\n\n")
        out.write("| fixture | Fiji spots | Odak spots | position diffs | class diffs (no tie) | class diffs at float ties "
                  "| R/G value diffs | spots near a tie | redMinimum exact | redMinimum 3 dp | max abs diff | gate |\n")
        out.write("|---|---|---|---|---|---|---|---|---|---|---|---|\n")
        out.write("\n".join(report["spots"]) + "\n\n")
        out.write("Total: %d reference spots, %d mismatching.\n\n" % (
            report["totals"]["spots"], report["totals"]["spot_mismatches"]))
        if report["spot_details"]:
            out.write("Details:\n\n" + "\n".join("- " + d for d in report["spot_details"][:200]) + "\n\n")
    else:
        out.write("## auto-QC counter: no Fiji results\n\n")
    if have_cp:
        out.write("## CellProfiler 4.2.8 vs Odak\n\n")
        out.write("| fixture | objects | CP | Odak | IoU >= 0.9 | min IoU | IoU 1.0/>=.99/>=.95/>=.9/<.9 "
                  "| pixels disagreeing (matched labels) | raw label diffs | gate |\n")
        out.write("|---|---|---|---|---|---|---|---|---|---|\n")
        out.write("\n".join(report["labels"]) + "\n\n")
        for kind in ("nuclei", "cells"):
            d, m = report["iou_denominator"][kind], report["iou_matched"][kind]
            ious = report["iou"][kind]
            out.write("- %s: %d/%d objects with IoU >= 0.9 (%.1f %%); IoU min %.4f, median %.4f\n" % (
                kind, m, d, 100.0 * m / d if d else 100.0, min(ious) if ious else 0, float(np.median(ious)) if ious else 0))
        out.write("\n")
        if report["label_details"]:
            out.write("Objects not matching exactly:\n\n" + "\n".join("- " + d for d in report["label_details"]) + "\n\n")
        if report["diagnostics"]:
            out.write("Diagnostics:\n\n" + "\n".join("- " + d for d in report["diagnostics"]) + "\n\n")
    else:
        out.write("## CellProfiler: no results\n\n")
    out.write("## Regression lock (exact equality with the references)\n\n")
    out.write(("\n".join("- " + l for l in report["lock"]) if report["lock"] else "All fixtures: exact (spots, classes, "
              "printed redMinimum/CellArea, label images incl. numbering).") + "\n\n")
    out.write("Overall: %s\n" % ("PASS" if ok else "FAIL"))
    with open(a.report, "w") as f:
        f.write(out.getvalue())
    print(out.getvalue())
    for n in names:
        exp_dir = os.path.join(a.expected, n)
        for fn in sorted(os.listdir(exp_dir)):
            with open(os.path.join(exp_dir, fn)) as f:
                emit("expected/%s/%s" % (n, fn), f.read())
    return 0 if ok and have_fiji and have_cp else 1


if __name__ == "__main__":
    sys.exit(main())
