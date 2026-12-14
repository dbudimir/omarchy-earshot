#!/usr/bin/env python3
"""Earshot capture & OCR helper (plan 33).

Contract:
  Input:  region {x, y, w, h} as CLI args (--x/--y/--w/--h), as JSON on
          stdin ({"x":..,"y":..,"w":..,"h":..}), or a pre-captured image
          via --image PATH (with optional --origin-x/--origin-y offset,
          used by the fixture tests).
  Output: JSON on stdout:
          {"text": str,
           "words": [{"text","x","y","w","h","conf"}, ...]}
          Word boxes are in screen coordinates.
  Failures exit non-zero with the reason on stderr.

Capture uses grim -g "x,y wxh" when no --image is given.
OCR uses Tesseract TSV output (per-word boxes + confidences).
The OCR engine is swappable behind this contract: Tesseract is first;
plan 33 falls forward to Surya/EasyOCR only if fixtures miss the bar.
"""
import argparse, csv, io, json, os, struct, subprocess, sys

def png_size(path):
    """Read (width, height) from a PNG IHDR chunk without extra dependencies."""
    try:
        with open(path, "rb") as f:
            head = f.read(24)
        if len(head) == 24 and head[:8] == b"\x89PNG\r\n\x1a\n" and head[12:16] == b"IHDR":
            return struct.unpack(">II", head[16:24])
    except OSError:
        pass
    return None

def ppm_size(data):
    """Read (width, height) from a binary PPM (P6) header."""
    tokens = []
    i, n = 0, len(data)
    while len(tokens) < 3 and i < n:
        c = data[i:i+1]
        if c == b"#":
            nl = data.find(b"\n", i)
            i = n if nl == -1 else nl + 1
        elif c in b" \t\r\n":
            i += 1
        else:
            j = i
            while j < n and data[j:j+1] not in b" \t\r\n#":
                j += 1
            tokens.append(data[i:j])
            i = j
    if len(tokens) == 3 and tokens[0] == b"P6":
        try:
            return int(tokens[1]), int(tokens[2])
        except ValueError:
            pass
    return None

def fail(msg):
    print(f"earshot-ocr: {msg}", file=sys.stderr)
    sys.exit(1)

def capture_region_ppm(x, y, w, h):
    """Capture directly to uncompressed PPM bytes on stdout (no PNG encode
    or temp file round-trip)."""
    geom = f"{x},{y} {w}x{h}"
    try:
        r = subprocess.run(["grim", "-t", "ppm", "-g", geom, "-"],
                           capture_output=True, timeout=20)
    except subprocess.TimeoutExpired:
        fail("grim timed out after 20s (no screencopy response)")
    if r.returncode != 0:
        err = r.stderr.decode("utf-8", "replace").strip()
        fail(f"grim failed: {err or r.returncode}")
    return r.stdout

def _tesseract_env():
    # Single-threaded OpenMP avoids thread-pool contention overhead on small
    # crops and is consistently faster than Tesseract's default multi-threading.
    env = dict(os.environ)
    env.setdefault("OMP_THREAD_LIMIT", "1")
    return env

def _parse_tsv(tsv_text, origin_x, origin_y, sx, sy):
    reader = csv.DictReader(io.StringIO(tsv_text), delimiter="\t", quoting=csv.QUOTE_NONE)
    lines = {}
    line_words = {}
    for row in reader:
        if row.get("level") != "5":
            continue
        raw_text = (row.get("text") or "").strip()
        if not raw_text:
            continue
        try:
            conf = float(row.get("conf", "-1"))
            wx, wy = int(row["left"]), int(row["top"])
            ww, wh = int(row["width"]), int(row["height"])
        except (TypeError, ValueError, KeyError):
            continue
        key = (row.get("block_num"), row.get("par_num"), row.get("line_num"))
        tokens = raw_text.split()
        # Keep word list 1-to-1 with text.split() so speech word indices never drift.
        for idx, tok in enumerate(tokens):
            sub_x = wx + (ww * idx / len(tokens))
            sub_w = ww / len(tokens)
            word = {
                "text": tok,
                "x": round(origin_x + sub_x / sx),
                "y": round(origin_y + wy / sy),
                "w": max(1, round(sub_w / sx)),
                "h": max(1, round(wh / sy)),
                "conf": round(conf, 1),
            }
            lines.setdefault(key, []).append(tok)
            line_words.setdefault(key, []).append(word)
    words = [w for lw in line_words.values() for w in lw]
    text = "\n".join(" ".join(v) for v in lines.values())
    return {"text": text, "words": words}

def ocr_ppm(ppm_bytes, origin_x, origin_y, logical_w=None, logical_h=None):
    sx = sy = 1.0
    if logical_w and logical_h and logical_w > 0 and logical_h > 0:
        dims = ppm_size(ppm_bytes)
        if dims and dims[0] > 0 and dims[1] > 0:
            sx = dims[0] / float(logical_w)
            sy = dims[1] / float(logical_h)
    try:
        r = subprocess.run(["tesseract", "stdin", "stdout", "--psm", "6", "tsv"],
                           input=ppm_bytes, capture_output=True, env=_tesseract_env())
    except FileNotFoundError:
        fail("tesseract not found on PATH")
    if r.returncode != 0:
        err = r.stderr.decode("utf-8", "replace").strip()
        fail(f"tesseract failed: {err or r.returncode}")
    return _parse_tsv(r.stdout.decode("utf-8", "replace"), origin_x, origin_y, sx, sy)

def ocr_image(path, origin_x, origin_y, logical_w=None, logical_h=None):
    if not os.path.isfile(path):
        fail(f"image not found: {path}")
    # grim captures in physical monitor pixels while Hyprland/QML overlay
    # coordinates are logical pixels. Scale word boxes back to logical space
    # when the captured image dimensions differ from the requested region.
    sx = sy = 1.0
    if logical_w and logical_h and logical_w > 0 and logical_h > 0:
        dims = png_size(path)
        if dims and dims[0] > 0 and dims[1] > 0:
            sx = dims[0] / float(logical_w)
            sy = dims[1] / float(logical_h)
    try:
        r = subprocess.run(["tesseract", path, "stdout", "--psm", "6", "tsv"],
                           capture_output=True, text=True, env=_tesseract_env())
    except FileNotFoundError:
        fail("tesseract not found on PATH")
    if r.returncode != 0:
        fail(f"tesseract failed: {r.stderr.strip() or r.returncode}")
    return _parse_tsv(r.stdout, origin_x, origin_y, sx, sy)

def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--x", type=int); ap.add_argument("--y", type=int)
    ap.add_argument("--w", type=int); ap.add_argument("--h", type=int)
    ap.add_argument("--image")
    ap.add_argument("--origin-x", type=int, default=None)
    ap.add_argument("--origin-y", type=int, default=None)
    a = ap.parse_args()
    x = y = w = h = None
    if a.x is not None:
        x, y, w, h = a.x, a.y, a.w, a.h
    elif not a.image and not sys.stdin.isatty():
        raw = sys.stdin.read().strip()
        if raw:
            try:
                d = json.loads(raw)
                x, y, w, h = int(d["x"]), int(d["y"]), int(d["w"]), int(d["h"])
            except Exception as e:
                fail(f"bad JSON input: {e}")
    if a.image:
        ox = a.origin_x if a.origin_x is not None else (x or 0)
        oy = a.origin_y if a.origin_y is not None else (y or 0)
        print(json.dumps(ocr_image(a.image, ox, oy)))
        return
    if None in (x, y, w, h) or w <= 0 or h <= 0:
        fail("region {x,y,w,h} with positive w/h is required")
    ppm = capture_region_ppm(x, y, w, h)
    print(json.dumps(ocr_ppm(ppm, x, y, w, h)))

if __name__ == "__main__":
    main()
