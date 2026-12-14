#!/usr/bin/env python3
"""Earshot scroll & resize highlight tracker for Wayland/Hyprland.

Wayland does not expose global scroll events, so while a live read is in
progress this lightweight worker watches the source window with tiny
downscaled PPM snapshots (`grim -t ppm -s 0.25`), masks out the active
highlight box so highlight transitions don't self-trigger, and when the
window content scrolls or resizes:

  1. Emits `EARSHOT_UNSETTLED` immediately so the overlay hides the stale
     highlight box.
  2. Waits until two consecutive snapshots settle (~150-250ms).
  3. Runs a fresh OCR pass on the window via `earshot-ocr.py` and aligns
     the remaining words using a port of Mac's `TokenAligner.swift`.
  4. Emits `EARSHOT_REANCHOR <json>` with updated screen-space boxes for
     remaining words.
"""
import importlib.util
import json
import os
import select
import signal
import subprocess
import sys
import time
import unicodedata

HERE = os.path.dirname(os.path.abspath(__file__))

def _load_ocr():
    spec = importlib.util.spec_from_file_location(
        "earshot_ocr", os.path.join(HERE, "earshot-ocr.py"))
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod

# --- TokenAligner (port of Earshot/Tracking/TokenAligner.swift) ------------

ANCHOR_LENGTH = 5
ANCHOR_SEARCH_SPAN = 40
LOOKAHEAD = 6

def normalize_word(word):
    decomposed = unicodedata.normalize("NFKD", str(word or ""))
    return "".join(
        ch.lower() for ch in decomposed
        if not unicodedata.combining(ch) and ch.isalnum()
    )

def _within_one_edit(a, b):
    i = j = edits = 0
    la, lb = len(a), len(b)
    while i < la and j < lb:
        if a[i] == b[j]:
            i += 1
            j += 1
            continue
        edits += 1
        if edits > 1:
            return False
        if la > lb:
            i += 1
        elif lb > la:
            j += 1
        else:
            i += 1
            j += 1
    return edits + (la - i) + (lb - j) <= 1

def words_match(a, b):
    if a == b:
        return bool(a)
    if min(len(a), len(b)) < 5 or abs(len(a) - len(b)) > 1:
        return False
    return _within_one_edit(a, b)

def _find_anchor(old, start, new, rank):
    end = min(start + ANCHOR_SEARCH_SPAN, len(old))
    for i in range(start, end):
        run = old[i:min(i + ANCHOR_LENGTH, len(old))]
        if not run or not run[0]:
            continue
        required = min(3, len(run))
        best = None  # (score, neg_rank, j)
        for j, w in enumerate(new):
            if not words_match(run[0], w):
                continue
            score = sum(
                1 for k in range(len(run))
                if j + k < len(new) and words_match(run[k], new[j + k])
            )
            if score < required:
                continue
            r = rank(j) if rank else 0.0
            if best is None or score > best[0] or (score == best[0] and r < best[1]):
                best = (score, r, j)
        if best is not None:
            return i, best[2]
    return None

def align_tokens(old_words, start, new_words, rank=None):
    """Map indices in `old_words` (from `start` on) to indices in `new_words`."""
    old = [normalize_word(w) for w in old_words]
    new = [normalize_word(w) for w in new_words]
    if start >= len(old) or not new:
        return {}
    found = _find_anchor(old, start, new, rank)
    if found is None:
        return {}
    i, j = found
    mapping = {}
    while i < len(old) and j < len(new):
        if words_match(old[i], new[j]):
            mapping[i] = j
            i += 1
            j += 1
        else:
            d_new = next(
                (d for d in range(1, LOOKAHEAD + 1)
                 if j + d < len(new) and words_match(old[i], new[j + d])),
                None,
            )
            if d_new is not None:
                j += d_new
                continue
            d_old = next(
                (d for d in range(1, LOOKAHEAD + 1)
                 if i + d < len(old) and words_match(old[i + d], new[j])),
                None,
            )
            if d_old is not None:
                i += d_old
                continue
            i += 1
            j += 1
    return mapping

# --- Thumbnail capture & masked pixel diff ---------------------------------

THUMB_SCALE = 0.25
SCROLL_DIFF_THRESHOLD = 0.025  # 2.5% of unmasked pixels changed
SETTLE_DIFF_THRESHOLD = 0.010  # <1.0% between consecutive frames = settled
PIXEL_DELTA = 24
MASK_PAD = 14  # logical px around highlight rect to mask out

def parse_ppm(data):
    """Return (width, height, rgb_bytes) from binary PPM (P6) bytes."""
    tokens = []
    i, n = 0, len(data)
    while len(tokens) < 4 and i < n:
        c = data[i:i + 1]
        if c == b"#":
            nl = data.find(b"\n", i)
            i = n if nl == -1 else nl + 1
        elif c in b" \t\r\n":
            i += 1
        else:
            j = i
            while j < n and data[j:j + 1] not in b" \t\r\n#":
                j += 1
            tokens.append(data[i:j])
            i = j
    if len(tokens) < 4 or tokens[0] != b"P6":
        return None
    try:
        w, h = int(tokens[1]), int(tokens[2])
    except ValueError:
        return None
    # Single whitespace byte separates maxval from raw RGB data.
    body = data[i + 1:]
    if len(body) < w * h * 3:
        return None
    return w, h, body

def capture_thumb(region):
    x, y, w, h = region["x"], region["y"], region["w"], region["h"]
    if w <= 0 or h <= 0:
        return None
    geom = f"{int(x)},{int(y)} {int(w)}x{int(h)}"
    try:
        r = subprocess.run(
            ["grim", "-t", "ppm", "-s", str(THUMB_SCALE), "-g", geom, "-"],
            capture_output=True, timeout=5,
        )
    except (subprocess.TimeoutExpired, OSError):
        return None
    if r.returncode != 0:
        return None
    return parse_ppm(r.stdout)

def thumb_diff_ratio(prev, curr, region, mask_boxes):
    """Fraction of sampled unmasked pixels whose RGB channel diff > PIXEL_DELTA."""
    if not prev or not curr:
        return 0.0
    pw, ph, pbuf = prev
    cw, ch, cbuf = curr
    if pw != cw or ph != ch or pw <= 0 or ph <= 0:
        return 1.0
    sx = pw / float(max(1, region["w"]))
    sy = ph / float(max(1, region["h"]))
    rx, ry = region["x"], region["y"]
    # Pre-convert logical mask boxes into thumbnail pixel rectangles.
    rects = []
    for b in mask_boxes:
        if not b or b.get("w", 0) <= 0 or b.get("h", 0) <= 0:
            continue
        x0 = int((b["x"] - rx - MASK_PAD) * sx)
        y0 = int((b["y"] - ry - MASK_PAD) * sy)
        x1 = int((b["x"] + b["w"] - rx + MASK_PAD) * sx) + 1
        y1 = int((b["y"] + b["h"] - ry + MASK_PAD) * sy) + 1
        rects.append((x0, y0, x1, y1))

    changed = 0
    total = 0
    step = 2 if (pw * ph) > 4000 else 1
    stride = pw * 3
    for py in range(0, ph, step):
        row_off = py * stride
        row_rects = [r for r in rects if r[1] <= py <= r[3]]
        for px in range(0, pw, step):
            if row_rects and any(r[0] <= px <= r[2] for r in row_rects):
                continue
            off = row_off + px * 3
            total += 1
            if (abs(pbuf[off] - cbuf[off]) > PIXEL_DELTA
                    or abs(pbuf[off + 1] - cbuf[off + 1]) > PIXEL_DELTA
                    or abs(pbuf[off + 2] - cbuf[off + 2]) > PIXEL_DELTA):
                changed += 1
    return (changed / float(total)) if total > 0 else 0.0

# --- Main daemon loop ------------------------------------------------------

def run():
    ocr = _load_ocr()
    signal.signal(signal.SIGTERM, lambda *_: sys.exit(0))
    signal.signal(signal.SIGINT, lambda *_: sys.exit(0))

    region = None
    words = []
    current_index = 0
    current_box = None
    seen_boxes = []  # highlight boxes visible since last baseline snapshot
    paused = False

    baseline = None
    unsettled = False
    last_unsettled_thumb = None
    pending_reanchor = False

    def drain_stdin(timeout):
        nonlocal region, words, current_index, current_box, paused
        nonlocal baseline, unsettled, last_unsettled_thumb, pending_reanchor
        rlist, _, _ = select.select([sys.stdin], [], [], timeout)
        while rlist:
            line = sys.stdin.readline()
            if not line:
                return False
            line = line.strip()
            if line:
                try:
                    msg = json.loads(line)
                except Exception:
                    msg = None
                if msg:
                    cmd = msg.get("cmd")
                    if cmd == "quit":
                        return False
                    elif cmd == "init":
                        region = msg.get("region")
                        words = msg.get("words") or []
                        current_index = int(msg.get("index", 0))
                        current_box = None
                        seen_boxes.clear()
                        baseline = capture_thumb(region) if region else None
                        unsettled = False
                        last_unsettled_thumb = None
                        pending_reanchor = False
                    elif cmd == "window":
                        region = {
                            "x": int(msg["x"]), "y": int(msg["y"]),
                            "w": int(msg["w"]), "h": int(msg["h"]),
                        }
                        if msg.get("resized"):
                            if not unsettled:
                                unsettled = True
                                print("EARSHOT_UNSETTLED", flush=True)
                            last_unsettled_thumb = None
                            pending_reanchor = True
                        else:
                            # Pure move: shift baseline without triggering re-OCR.
                            baseline = capture_thumb(region)
                            seen_boxes.clear()
                    elif cmd == "word":
                        current_index = max(0, int(msg.get("index", 0)))
                        box = msg.get("box")
                        if current_box:
                            seen_boxes.append(current_box)
                        current_box = box
                        if box:
                            seen_boxes.append(box)
                    elif cmd == "pause":
                        paused = bool(msg.get("paused", False))
                        if not paused and region and not unsettled:
                            baseline = capture_thumb(region)
                            seen_boxes.clear()
            rlist, _, _ = select.select([sys.stdin], [], [], 0)
        return True

    while True:
        poll_wait = 0.15 if unsettled else 0.35
        if not drain_stdin(poll_wait):
            break
        if paused or not region or not words:
            continue

        thumb = capture_thumb(region)
        if thumb is None:
            continue

        if not unsettled:
            if baseline is None:
                baseline = thumb
                seen_boxes.clear()
                continue
            masks = list(seen_boxes)
            if current_box:
                masks.append(current_box)
            diff = thumb_diff_ratio(baseline, thumb, region, masks)
            if diff >= SCROLL_DIFF_THRESHOLD:
                unsettled = True
                pending_reanchor = True
                last_unsettled_thumb = thumb
                print("EARSHOT_UNSETTLED", flush=True)
            else:
                baseline = thumb
                seen_boxes.clear()
        else:
            # Wait for two consecutive snapshots to agree before re-OCRing.
            if last_unsettled_thumb is None:
                last_unsettled_thumb = thumb
                continue
            diff = thumb_diff_ratio(last_unsettled_thumb, thumb, region, [])
            if diff >= SETTLE_DIFF_THRESHOLD:
                last_unsettled_thumb = thumb
                continue
            # Settled! Re-OCR the window (highlight is hidden while unsettled).
            if pending_reanchor:
                pending_reanchor = False
                try:
                    ppm = ocr.capture_region_ppm(
                        region["x"], region["y"], region["w"], region["h"])
                    fresh = ocr.ocr_ppm(
                        ppm, region["x"], region["y"], region["w"], region["h"])
                    new_words = fresh.get("words") or []
                except SystemExit:
                    new_words = []
                except Exception:
                    new_words = []

                start = max(0, min(current_index, len(words) - 1))
                old_texts = [w.get("text", "") for w in words]
                new_texts = [w.get("text", "") for w in new_words]
                ref = words[start] if start < len(words) else None

                def rank(j):
                    if not ref or ref.get("w", 0) <= 0:
                        return 0.0
                    nw = new_words[j]
                    return abs((nw["x"] - ref["x"])) + abs((nw["y"] - ref["y"]))

                mapping = align_tokens(old_texts, start, new_texts, rank=rank)
                boxes = {}
                for old_i, new_j in mapping.items():
                    nw = new_words[new_j]
                    boxes[str(old_i)] = {
                        "x": nw["x"], "y": nw["y"], "w": nw["w"], "h": nw["h"],
                    }
                    # Update our own reference boxes for future tie-breaking.
                    words[old_i]["x"] = nw["x"]
                    words[old_i]["y"] = nw["y"]
                    words[old_i]["w"] = nw["w"]
                    words[old_i]["h"] = nw["h"]
                payload = json.dumps({"from": start, "boxes": boxes})
                print(f"EARSHOT_REANCHOR {payload}", flush=True)

            unsettled = False
            last_unsettled_thumb = None
            baseline = capture_thumb(region)
            seen_boxes.clear()

if __name__ == "__main__":
    run()
