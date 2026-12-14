<p align="left">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="assets/earshot-wordmark-white.svg">
    <source media="(prefers-color-scheme: light)" srcset="assets/earshot-wordmark.svg">
    <img alt="Earshot" src="assets/earshot-wordmark.svg" height="44">
  </picture>
</p>

**Drag a box over any text on your screen. Earshot reads it aloud.**

Earshot is a free, on-device screen reader for [Omarchy](https://omarchy.org) (plugin id `77projects.earshot`) and [macOS](https://clickdragread.com). Select any region of any window — PDFs, terminals, code, images, browsers, or chat — and hear it read with a neural voice while each word highlights in sync on screen.

- **Reads anything you can see** — works across every app, including text inside images, terminals, and locked-down PDFs.
- **Live word-by-word highlight** — follows the source window when you move, resize, or scroll it. Turn off *Read aloud* to highlight silently.
- **Natural neural voices** — 5 US English Kokoro voices (*Heart*, *Bella*, *Sarah*, *Michael*, *Puck*) with playback speed from `0.5×` to `3.0×`.
- **100% on-device & free** — capture, OCR, and speech all run locally on your machine. No account, no subscription, no telemetry, no word limits.

---

## Install

```sh
omarchy plugin add https://github.com/dbudimir/omarchy-earshot.git --enable
```

### Dependencies (one-time setup)

Omarchy plugins copy files only and never run install hooks, so install the OCR and speech dependencies once:

```sh
sudo pacman -S grim tesseract tesseract-data-eng python-onnxruntime-cpu
```

Then install `kokoro-onnx` into a small venv that sees the system `onnxruntime` package (recommended on Arch so it works on CPUs without AVX-512):

```sh
uv venv --system-site-packages ~/.local/share/earshot/venv-sys
uv pip install --python ~/.local/share/earshot/venv-sys/bin/python kokoro-onnx
```

*(Alternatively, `pip install kokoro-onnx onnxruntime` works anywhere pip manages your Python environment.)*

### First-run model download

On the first read, the speech helper downloads the Kokoro v1.0 ONNX model (`kokoro-v1.0.onnx`) and voices bundle (`voices-v1.0.bin`) from the Earshot release store, verifies pinned SHA-256 checksums, and caches them in `~/.local/share/earshot/models/`. Everything runs offline after that; a checksum mismatch deletes the file and refuses to run.

---

## Usage

- **Start a read:** press `Super+Shift+E` (or click the Earshot mark in the bar → **Read Selection…**), then drag a rectangle over any text.
- **Stop or cancel:** press `Esc` anytime (or press `Super+Shift+E` while reading).
- **Controls panel:** click the Earshot mark in the bar (or press the shortcut twice) to open the panel:
  - **Read Selection… / Stop** — start a new drag or stop the active read.
  - **Re-read** — re-capture and read the last selected region from the top.
  - **Shortcut** — click to record a new modifier+key combination (written to `~/.config/hypr/bindings.lua` and rebound live via `hyprctl`).
  - **Voice** — choose from *Heart*, *Bella*, *Sarah*, *Michael*, or *Puck*.
  - **Speed** — adjust from `0.5×` to `3.0×`.
  - **Read aloud** — toggle audio on/off while keeping live word highlighting.

Settings are stored in `settings.json` inside the plugin directory and persist across shell restarts and plugin updates.

---

## Updating

```sh
omarchy plugin update 77projects.earshot
```

---

## Links

- Website & macOS app: [clickdragread.com](https://clickdragread.com)
- Bug reports & feedback: [GitHub Issues](https://github.com/dbudimir/omarchy-earshot/issues)

## License

MIT — see [LICENSE](LICENSE).
