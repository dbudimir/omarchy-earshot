#!/usr/bin/env python3
"""Earshot speech helper (plan 34).

Contract:
  Input:  --text TEXT or --text-file PATH; --voice NAME (Heart, Bella,
          Sarah, Michael, Puck; default Heart); --speed 0.5-3.0 (default 1.0).
  Output: --out PATH writes a WAV file; --play plays through PipeWire
          (pw-play); --silent synthesizes but plays nothing, announcing
          each word on stdout at its timed offset so the highlight can
          advance in silence (the read-aloud-off pass). One of
          --out/--play/--silent is required. Playback stops when
          the process receives SIGTERM/SIGINT (the service kills it).
  Model:  kokoro-v1.0.onnx + voices-v1.0.bin (kokoro-onnx upstream,
          model-files-v1.0) are downloaded on first run from the
          earshot-releases Blob store, SHA-256 verified against the pins
          below, and cached in $XDG_DATA_HOME/earshot/models (or
          $EARSHOT_MODEL_DIR). A failed checksum deletes the file and
          fails, never runs. Offline after the first download.
Long text is chunked into sentences here so callers deal in paragraphs.
"""
import argparse, hashlib, json, os, queue, re, signal, subprocess, sys, tempfile, threading, time, urllib.request, wave

MODEL_URL = "https://yftbu40bjgislqbv.public.blob.vercel-storage.com/kokoro-v1.0.onnx"
VOICES_URL = "https://yftbu40bjgislqbv.public.blob.vercel-storage.com/voices-v1.0.bin"
MODEL_SHA256 = "7d5df8ecf7d4b1878015a32686053fd0eebe2bc377234608764cc0ef3636a6c5"
VOICES_SHA256 = "bca610b8308e8d99f32e6fe4197e7ec01679264efed0cac9140fe9c29f1fbf7d"
VOICES = {"heart": "af_heart", "bella": "af_bella", "sarah": "af_sarah",
          "michael": "am_michael", "puck": "am_puck"}
SAMPLE_RATE = 24000
# Typical pw-play -> PipeWire stream open + buffer fill latency (seconds).
PW_PLAY_LATENCY = 0.14

def fail(msg):
    print(f"earshot-speak: {msg}", file=sys.stderr)
    sys.exit(1)

def cache_dir():
    d = os.environ.get("EARSHOT_MODEL_DIR") or os.path.join(
        os.environ.get("XDG_DATA_HOME", os.path.expanduser("~/.local/share")),
        "earshot", "models")
    os.makedirs(d, exist_ok=True)
    return d

def sha256(path):
    h = hashlib.sha256()
    with open(path, "rb") as f:
        for chunk in iter(lambda: f.read(1 << 20), b""):
            h.update(chunk)
    return h.hexdigest()

def _stamp_matches(path, pin):
    stamp = path + ".verified"
    try:
        st = os.stat(path)
        meta = json.load(open(stamp))
        return (meta.get("sha256") == pin
                and meta.get("size") == st.st_size
                and meta.get("mtime_ns") == st.st_mtime_ns)
    except Exception:
        return False

def _write_stamp(path, pin):
    try:
        st = os.stat(path)
        with open(path + ".verified", "w") as f:
            json.dump({"sha256": pin, "size": st.st_size, "mtime_ns": st.st_mtime_ns}, f)
    except OSError:
        pass

def ensure_file(name, url, pin):
    path = os.path.join(cache_dir(), name)
    if os.path.isfile(path):
        if _stamp_matches(path, pin):
            return path
        if sha256(path) == pin:
            _write_stamp(path, pin)
            return path
    print(f"earshot-speak: downloading {name}...", file=sys.stderr)
    tmp = path + ".part"
    try:
        urllib.request.urlretrieve(url, tmp)
    except Exception as e:
        fail(f"download of {name} failed: {e}")
    if sha256(tmp) != pin:
        os.unlink(tmp)
        fail(f"checksum mismatch for {name}; deleted, not used")
    os.replace(tmp, path)
    _write_stamp(path, pin)
    return path

ABBREVIATIONS = {"dr", "mr", "mrs", "ms", "st", "sr", "jr", "vs", "etc",
                 "e.g", "i.e", "a.m", "p.m", "u.s", "u.k"}

def _closes_sentence(piece):
    """Whether a split piece really ends a sentence: its last word is
    not a known abbreviation or a single-letter initial (J. R. R.)."""
    tail = piece.rstrip("\"'”’)]")
    if not tail.endswith((".", "!", "?")):
        return False
    word = tail.rsplit(None, 1)[-1].rstrip(".!?").lower()
    return word not in ABBREVIATIONS and len(word) > 1

def sentences(text):
    """Split into sentences per the shared contract
    (shared/fixtures/speech-sentences.json): terminal punctuation
    (plus any closing quote) ends a sentence, except after a known
    abbreviation or an initial."""
    text = text.strip()
    if not text:
        return []
    tokens = re.split(r"([.!?]+[\"'”’)]*)\s+", text)
    pieces = [tokens[i] + tokens[i + 1] for i in range(0, len(tokens) - 1, 2)]
    if tokens[-1]:
        pieces.append(tokens[-1])
    out = []
    for piece in pieces:
        if out and (not _closes_sentence(out[-1])
                    or (out[-1].rstrip("\"'”’)]").endswith("..")
                        and piece[:1].islower())):
            # An abbreviation or initial did not end the sentence, and
            # an ellipsis trails into a lowercase continuation.
            out[-1] += " " + piece
        else:
            out.append(piece)
    return out

_BREAK_WORDS = {
    "and", "but", "so", "yet", "because", "which", "who", "whom", "whose",
    "when", "while", "where", "although", "though", "if", "since", "unless",
    "until", "whereas", "whether", "after", "before",
}
_CLAUSE_MARKS = set(",;:—–")
_MIN_PIECE = 18
MAX_CHUNK_LENGTH = 80

def _best_cut(s):
    """Best space index to split `s` into two balanced pieces, preferring
    clause punctuation, then conjunctions, matching Mac TextChunker.swift."""
    n = len(s)
    mid = n / 2.0
    best = None  # (score, idx)
    for i, ch in enumerate(s):
        if ch != " ":
            continue
        if i < _MIN_PIECE or (n - i - 1) < _MIN_PIECE:
            continue
        prev = s[i - 1]
        j = i + 1
        while j < n and s[j].isalpha():
            j += 1
        nxt = s[i + 1:j].lower()
        if prev in _CLAUSE_MARKS:
            strength = 2.0
        elif nxt in _BREAK_WORDS:
            strength = 1.0
        else:
            strength = 0.0
        score = strength - abs(i - mid) / (n / 2.0)
        if best is None or score > best[0]:
            best = (score, i)
    return best[1] if best is not None else None

def _split_long(s, max_len):
    s = s.strip()
    if len(s) <= max_len:
        return [s] if s else []
    cut = _best_cut(s)
    if cut is None:
        return [s]
    left = s[:cut].strip()
    right = s[cut + 1:].strip()
    if not left or not right:
        return [s]
    return _split_long(left, max_len) + _split_long(right, max_len)

def chunk_sentences(sent_texts, max_len=MAX_CHUNK_LENGTH):
    """Subdivide long sentences at natural clause breaks for faster
    time-to-first-word, returning [(text, ends_sentence), ...] while
    preserving exact 1-to-1 word order with `text.split()`."""
    out = []
    for sent in sent_texts:
        pieces = _split_long(sent, max_len)
        for i, piece in enumerate(pieces):
            out.append((piece, i == len(pieces) - 1))
    return out

def load_lexicon():
    """Pronunciation overrides from the shared layer (shared/lexicon.json):
    the installed plugin carries a copy at its root; in this repo the
    file lives at ../../shared relative to the helper. A missing or
    unreadable file means no overrides."""
    here = os.path.dirname(os.path.abspath(__file__))
    for candidate in (os.path.join(here, "..", "lexicon.json"),
                      os.path.join(here, "..", "..", "shared", "lexicon.json")):
        if os.path.exists(candidate):
            try:
                data = json.load(open(candidate))
                return {e["word"].lower(): e["respell"]
                        for e in data.get("entries", [])}
            except Exception:
                return {}
    return {}

def apply_lexicon(text, lexicon):
    """Respellings replace the word everywhere it appears (entries are
    context-free by the shared file's rule), keeping capitalization."""
    for word, respell in lexicon.items():
        def repl(m):
            return respell.capitalize() if m.group(0)[:1].isupper() else respell
        text = re.sub(rf"\b{re.escape(word)}\b", repl, text, flags=re.IGNORECASE)
    return text

_ONES = [
    "", "one", "two", "three", "four", "five", "six", "seven", "eight", "nine",
    "ten", "eleven", "twelve", "thirteen", "fourteen", "fifteen", "sixteen",
    "seventeen", "eighteen", "nineteen",
]
_TENS = ["", "", "twenty", "thirty", "forty", "fifty", "sixty", "seventy", "eighty", "ninety"]

def _two_digits(n):
    if n < 20:
        return _ONES[n]
    t, o = divmod(n, 10)
    return f"{_TENS[t]} {_ONES[o]}".strip()

def _year_words(y):
    if y == 2000:
        return "two thousand"
    if 2001 <= y <= 2009:
        return f"two thousand {_ONES[y - 2000]}"
    hi, lo = divmod(y, 100)
    if lo == 0:
        return f"{_two_digits(hi)} hundred"
    if lo < 10:
        return f"{_two_digits(hi)} oh {_ONES[lo]}"
    return f"{_two_digits(hi)} {_two_digits(lo)}"

_UNIT_AFTER = re.compile(
    r"^\s+(?:px|pt|em|rem|ms|ns|kb|mb|gb|tb|hz|khz|mhz|ghz|km|cm|mm|kg|mg|lbs?|oz|ft|mi|mph|rpm|fps|db|watts?|volts?|amps?)\b",
    re.IGNORECASE,
)

def normalize_years(text):
    """Speak standalone 4-digit years (1100-2099) naturally (e.g. 1809 ->
    'eighteen oh nine'), matching shared/fixtures/speech-normalize.json."""
    def repl(m):
        start, end = m.span()
        before = text[start - 1] if start > 0 else ""
        after = text[end] if end < len(text) else ""
        after2 = text[end + 1] if end + 1 < len(text) else ""
        if before in "$€£¥#.,0123456789":
            return m.group(0)
        if after in "%0123456789" or after.isalpha():
            return m.group(0)
        if after == "." and after2.isdigit():
            return m.group(0)
        if _UNIT_AFTER.match(text[end:]):
            return m.group(0)
        y = int(m.group(0))
        if 1100 <= y <= 2099:
            return _year_words(y)
        return m.group(0)
    return re.sub(r"\b(1[1-9]\d\d|20\d\d)\b", repl, text)

def prepare_spoken(text, lexicon):
    return apply_lexicon(normalize_years(text), lexicon)

def _fallback_word_weight(w):
    """Spoken-length heuristic when phonemizer is unavailable (handles
    years/numbers, currencies, percentages, and spelled-out acronyms)."""
    stripped = w.strip("\"'”’()[]")
    # Numbers/years expand dramatically when spoken ("1809" -> ~6 words).
    digits = re.findall(r"\d", stripped)
    letters = re.findall(r"[A-Za-z]", stripped)
    wt = 0.0
    if digits:
        wt += len(digits) * 5.2
    if letters:
        # All-caps short acronyms (PDF, OCR, API, URL) are spelled letter-by-letter.
        if len(letters) <= 5 and "".join(letters).isupper() and not digits:
            wt += len(letters) * 2.8
        else:
            wt += len(letters)
    if "$" in stripped or "€" in stripped or "£" in stripped:
        wt += 6.0
    if "%" in stripped:
        wt += 7.0
    if "&" in stripped or "+" in stripped:
        wt += 3.5
    if "." in stripped and digits:
        wt += 4.0  # "point"
    return max(2.5, wt + 1.8)

def _punctuation_pause(w):
    tail = w.rstrip("\"'”’)]")
    if tail.endswith((",", ";", ":", "—", "–")):
        return 3.5
    if tail.endswith((".", "!", "?", "…")):
        return 1.5
    return 0.0

def _word_weight(w, phonemize=None, cache=None):
    base = None
    if phonemize is not None:
        key = w.strip()
        if cache is not None and key in cache:
            base = cache[key]
        else:
            try:
                ph = phonemize(key)
                # Strip spaces and stress marks so only spoken phoneme units count.
                units = re.sub(r"[\sˈˌː.,!?;:\"'()\[\]]+", "", ph or "")
                if units:
                    base = max(2.5, len(units) + 1.5)
                    if cache is not None:
                        cache[key] = base
            except Exception:
                base = None
    if base is None:
        base = _fallback_word_weight(w)
    return base + _punctuation_pause(w)

def _make_phonemizer(kokoro, lexicon):
    tok = getattr(kokoro, "tokenizer", None)
    fn = getattr(tok, "phonemize", None)
    if not callable(fn):
        return None
    def phonemize_word(w):
        return fn(prepare_spoken(w, lexicon), lang="en-us")
    return phonemize_word

def speech_bounds(arr, threshold=0.008):
    """Return (lead_sec, end_sec) of audible speech inside a sentence waveform."""
    import numpy as np
    dur = len(arr) / SAMPLE_RATE
    if len(arr) == 0:
        return 0.0, 0.0
    idx = np.flatnonzero(np.abs(arr) > threshold)
    if len(idx) == 0:
        return 0.0, dur
    return float(idx[0]) / SAMPLE_RATE, float(idx[-1] + 1) / SAMPLE_RATE

def sentence_word_timings(sent, lead, end, phonemize=None, cache=None):
    """Per-word (start, end) seconds relative to a single sentence's audio."""
    words = sent.split()
    if not words:
        return []
    active = max(0.05, end - lead)
    weights = [_word_weight(w, phonemize, cache) for w in words]
    total = sum(weights) or 1.0
    out = []
    t = lead
    for w, wt in zip(words, weights):
        step = active * wt / total
        out.append({"text": w, "start": round(t, 3), "end": round(t + step, 3)})
        t += step
    return out

def word_timings(sent_texts, durations, bounds=None, phonemize=None, cache=None):
    """Estimate per-word (start, end) seconds across the joined audio."""
    out = []
    t = 0.0
    for idx, (sent, dur) in enumerate(zip(sent_texts, durations)):
        lead, end = bounds[idx] if bounds is not None else (0.0, dur)
        for tw in sentence_word_timings(sent, lead, end, phonemize, cache):
            out.append({
                "text": tw["text"],
                "start": round(t + tw["start"], 3),
                "end": round(t + tw["end"], 3),
            })
        t += dur
    return out

def _synth_sentence(kokoro, sent, lexicon, voice, speed, model_speed, ends_sentence=True):
    import numpy as np
    spoken_sent = prepare_spoken(sent, lexicon)
    if not ends_sentence and spoken_sent and spoken_sent[-1] not in _CLAUSE_MARKS:
        spoken_sent += ","
    samples, _sr = kokoro.create(spoken_sent, voice=voice, speed=model_speed, lang="en-us")
    arr = np.asarray(samples, dtype=np.float32)
    if speed > 2.0 and len(arr) > 1:
        n = max(1, int(round(len(arr) * model_speed / speed)))
        arr = np.interp(np.linspace(0, len(arr) - 1, n),
                        np.arange(len(arr)), arr).astype(np.float32)
    return arr

def _write_wav(path, arr):
    import numpy as np
    pcm = (np.clip(arr, -1.0, 1.0) * 32767).astype("<i2").tobytes()
    with wave.open(path, "wb") as w:
        w.setnchannels(1); w.setsampwidth(2); w.setframerate(SAMPLE_RATE)
        w.writeframes(pcm)

def stream_play(kokoro, sent_texts, lexicon, voice, speed, model_speed,
                phonemize=None, cache=None, stop_ev=None, job_id=None, play=True):
    """Synthesize sentences on a background thread and play each one as soon
    as it is ready — fast time-to-first-word and 0ms drift reset per sentence."""
    q = queue.Queue(maxsize=2)
    own_stop = stop_ev is None
    if stop_ev is None:
        stop_ev = threading.Event()
    active_proc = [None]
    err_out = [None]

    if own_stop:
        def on_term(*_a):
            stop_ev.set()
            proc = active_proc[0]
            if proc is not None:
                try: proc.terminate()
                except OSError: pass
            sys.exit(0)
        signal.signal(signal.SIGTERM, on_term)

    def emit_word(idx):
        if job_id is not None:
            print(f"EARSHOT_WORD {job_id} {idx}", flush=True)
        else:
            print(f"EARSHOT_WORD {idx}", flush=True)

    def producer():
        word_offset = 0
        try:
            for item in sent_texts:
                if stop_ev.is_set():
                    break
                if isinstance(item, tuple):
                    sent, ends_sentence = item
                else:
                    sent, ends_sentence = item, True
                arr = _synth_sentence(kokoro, sent, lexicon, voice, speed, model_speed,
                                      ends_sentence=ends_sentence)
                lead, end = speech_bounds(arr)
                timings = sentence_word_timings(sent, lead, end, phonemize, cache)
                wav_path = None
                if play:
                    fd, wav_path = tempfile.mkstemp(suffix=".wav", prefix="earshot-")
                    os.close(fd)
                    _write_wav(wav_path, arr)
                q.put((wav_path, word_offset, timings, len(arr) / SAMPLE_RATE))
                word_offset += len(timings)
        except Exception as exc:
            q.put(("ERROR", exc, None, 0.0))
        finally:
            q.put(None)

    t = threading.Thread(target=producer, daemon=True)
    t.start()

    try:
        while not stop_ev.is_set():
            item = q.get()
            if item is None:
                break
            if item[0] == "ERROR":
                err_out[0] = str(item[1])
                if own_stop:
                    fail(f"synthesis failed: {item[1]}")
                return err_out[0]
            wav_path, word_offset, timings, sent_dur = item
            try:
                if play:
                    p = subprocess.Popen(["pw-play", wav_path])
                    active_proc[0] = p
                    t0 = time.monotonic() + PW_PLAY_LATENCY
                    for i, tw in enumerate(timings):
                        while time.monotonic() - t0 < tw["start"]:
                            if stop_ev.is_set():
                                p.terminate()
                                break
                            if p.poll() is not None:
                                break
                            time.sleep(0.015)
                        if stop_ev.is_set() or p.poll() is not None:
                            break
                        emit_word(word_offset + i)
                    while p.poll() is None:
                        if stop_ev.is_set():
                            p.terminate()
                            break
                        time.sleep(0.015)
                    p.wait()
                else:
                    t0 = time.monotonic()
                    for i, tw in enumerate(timings):
                        while time.monotonic() - t0 < tw["start"]:
                            if stop_ev.is_set():
                                break
                            time.sleep(0.015)
                        if stop_ev.is_set():
                            break
                        emit_word(word_offset + i)
                    while not stop_ev.is_set() and time.monotonic() - t0 < sent_dur:
                        time.sleep(0.015)
            except KeyboardInterrupt:
                stop_ev.set()
                if active_proc[0] is not None:
                    active_proc[0].terminate()
                raise
            finally:
                active_proc[0] = None
                if wav_path:
                    try: os.unlink(wav_path)
                    except OSError: pass
    finally:
        if own_stop:
            stop_ev.set()
        while True:
            try:
                leftover = q.get_nowait()
            except queue.Empty:
                break
            if leftover and leftover[0] not in (None, "ERROR"):
                try: os.unlink(leftover[0])
                except OSError: pass
    return err_out[0]

def run_daemon(idle_timeout):
    """Warm worker mode: load Kokoro once, accept JSON speak/stop/quit lines
    on stdin, and exit automatically after idle_timeout seconds without a read."""
    import select
    try:
        from kokoro_onnx import Kokoro
    except ImportError:
        fail("kokoro-onnx is not installed; install with: "
             "pip install kokoro-onnx onnxruntime (see omarchy/README.md)")
    lexicon = load_lexicon()
    model = ensure_file("kokoro-v1.0.onnx", MODEL_URL, MODEL_SHA256)
    voices = ensure_file("voices-v1.0.bin", VOICES_URL, VOICES_SHA256)
    kokoro = Kokoro(model, voices)
    # Prime ONNX Runtime's first-inference arena/threadpool allocation while
    # the user is dragging so the first real chunk synthesizes at warm speed.
    try:
        kokoro.create("Ready.", voice=VOICES["heart"], speed=1.0, lang="en-us")
    except Exception:
        pass
    phonemize = _make_phonemizer(kokoro, lexicon)
    ph_cache = {}

    job_thread = [None]
    job_stop = [None]

    def cancel_job():
        ev = job_stop[0]
        if ev is not None:
            ev.set()
        th = job_thread[0]
        if th is not None and th.is_alive():
            th.join(timeout=1.0)
        job_thread[0] = None
        job_stop[0] = None

    def on_term(*_a):
        cancel_job()
        sys.exit(0)

    signal.signal(signal.SIGTERM, on_term)
    signal.signal(signal.SIGINT, on_term)

    print("EARSHOT_READY", flush=True)
    last_active = time.monotonic()

    while True:
        busy = job_thread[0] is not None and job_thread[0].is_alive()
        if busy:
            last_active = time.monotonic()
            wait_sec = 0.25
        else:
            remaining = idle_timeout - (time.monotonic() - last_active)
            if remaining <= 0:
                break
            wait_sec = min(1.0, remaining)
        ready, _, _ = select.select([sys.stdin], [], [], wait_sec)
        if not ready:
            continue
        line = sys.stdin.readline()
        if not line:
            break  # EOF: shell exited or restarted
        line = line.strip()
        if not line:
            continue
        try:
            msg = json.loads(line)
        except Exception:
            continue
        cmd = msg.get("cmd")
        if cmd == "quit":
            break
        if cmd == "stop":
            cancel_job()
            last_active = time.monotonic()
            continue
        if cmd == "speak":
            cancel_job()
            job_id = int(msg.get("id", 0))
            text = str(msg.get("text", "")).strip()
            voice_name = str(msg.get("voice", "Heart")).lower()
            voice = VOICES.get(voice_name, VOICES["heart"])
            speed = max(0.5, min(3.0, float(msg.get("speed", 1.0))))
            play = bool(msg.get("play", True))
            model_speed = min(speed, 2.0)
            sent_texts = chunk_sentences(sentences(text))
            if not sent_texts:
                print(f"EARSHOT_DONE {job_id}", flush=True)
                continue
            ev = threading.Event()
            job_stop[0] = ev
            def runner(jid=job_id, sents=sent_texts, vc=voice, sp=speed, msp=model_speed, pl=play, stop=ev):
                err = stream_play(kokoro, sents, lexicon, vc, sp, msp,
                                  phonemize, ph_cache, stop_ev=stop, job_id=jid, play=pl)
                if stop.is_set():
                    return
                if err:
                    print(f"EARSHOT_ERROR {jid} {err}", flush=True)
                else:
                    print(f"EARSHOT_DONE {jid}", flush=True)
            th = threading.Thread(target=runner, daemon=True)
            job_thread[0] = th
            th.start()
            last_active = time.monotonic()

    cancel_job()

def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--text"); ap.add_argument("--text-file")
    ap.add_argument("--voice", default="Heart")
    ap.add_argument("--speed", type=float, default=1.0)
    ap.add_argument("--out"); ap.add_argument("--play", action="store_true")
    ap.add_argument("--silent", action="store_true")
    ap.add_argument("--timing-file")
    ap.add_argument("--daemon", action="store_true")
    ap.add_argument("--idle-timeout", type=float, default=120.0)
    a = ap.parse_args()
    if a.daemon:
        run_daemon(a.idle_timeout)
        return
    text = a.text or (open(a.text_file).read() if a.text_file else None)
    if not text or not text.strip():
        fail("no text given (--text or --text-file)")
    lexicon = load_lexicon()
    voice = VOICES.get(a.voice.lower())
    if not voice:
        fail(f"unknown voice {a.voice!r}; choose from {', '.join(VOICES)}")
    if not 0.5 <= a.speed <= 3.0:
        fail("speed must be between 0.5 and 3.0")
    if not a.out and not a.play and not a.silent:
        fail("one of --out, --play or --silent is required")
    try:
        from kokoro_onnx import Kokoro
    except ImportError:
        fail("kokoro-onnx is not installed; install with: "
             "pip install kokoro-onnx onnxruntime (see omarchy/README.md)")
    model = ensure_file("kokoro-v1.0.onnx", MODEL_URL, MODEL_SHA256)
    voices = ensure_file("voices-v1.0.bin", VOICES_URL, VOICES_SHA256)
    kokoro = Kokoro(model, voices)
    import numpy as np
    # shortcut: kokoro-onnx caps speed at 2.0 but Earshot's range is
    # 0.5-3.0; synthesize at 2.0 and resample the remainder (pitch rises
    # above 2.0). Upgrade when kokoro-onnx accepts 3.0 natively.
    model_speed = min(a.speed, 2.0)
    # Split sentences on the original OCR text so word_timings indices stay
    # 1-to-1 with earshot-ocr.py's word boxes even when a lexicon entry
    # respells a word into multiple spoken words.
    sent_texts = sentences(text)
    if not sent_texts:
        fail("nothing synthesized")

    phonemize = _make_phonemizer(kokoro, lexicon)
    ph_cache = {}

    # Live playback path: stream sentence-by-sentence so reading starts
    # immediately after sentence 1 and highlight drift resets every sentence.
    if a.play and not a.out and not a.timing_file:
        stream_play(kokoro, chunk_sentences(sent_texts), lexicon, voice, a.speed, model_speed, phonemize, ph_cache)
        return

    chunks = []
    durations = []
    bounds = []
    for sent in sent_texts:
        arr = _synth_sentence(kokoro, sent, lexicon, voice, a.speed, model_speed)
        chunks.append(arr)
        durations.append(len(arr) / SAMPLE_RATE)
        bounds.append(speech_bounds(arr))
    audio = np.concatenate(chunks)
    timings = word_timings(sent_texts, durations, bounds, phonemize, ph_cache)
    if a.timing_file:
        with open(a.timing_file, "w") as f:
            json.dump({"duration": round(len(audio) / SAMPLE_RATE, 3),
                       "words": timings}, f)
    if a.silent:
        # Read-aloud off: the audio is synthesized only to measure the
        # word timings; it is never written or played. Words are still
        # announced in real time so the highlight advances at the
        # chosen speed, in silence.
        t0 = time.monotonic()
        for i, tw in enumerate(timings):
            while time.monotonic() - t0 < tw["start"]:
                time.sleep(0.015)
            print(f"EARSHOT_WORD {i}", flush=True)
        return
    out = a.out
    tmp = None
    if a.play and not out:
        fd, tmp = tempfile.mkstemp(suffix=".wav", prefix="earshot-")
        os.close(fd); out = tmp
    _write_wav(out, audio)
    if a.play:
        try:
            # The service's stop is SIGTERM: route it to pw-play so the
            # audio actually ceases, not just the synthesizer.
            p = subprocess.Popen(["pw-play", out])
            signal.signal(signal.SIGTERM,
                          lambda *a: (p.terminate(), sys.exit(0)))
            try:
                t0 = time.monotonic() + PW_PLAY_LATENCY
                for i, tw in enumerate(timings):
                    while time.monotonic() - t0 < tw["start"]:
                        if p.poll() is not None:
                            break
                        time.sleep(0.015)
                    if p.poll() is not None:
                        break
                    print(f"EARSHOT_WORD {i}", flush=True)
                p.wait()
            except KeyboardInterrupt:
                p.terminate(); raise
        finally:
            if tmp:
                try: os.unlink(tmp)
                except OSError: pass

if __name__ == "__main__":
    main()
