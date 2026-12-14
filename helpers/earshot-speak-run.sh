#!/bin/sh
# Launch earshot-speak.py with the first Python that can host it: the
# system-site venv (the test box's route to Arch's onnxruntime package),
# then the plain venv from the README, then system python3.
here=$(dirname "$0")
for py in "$HOME/.local/share/earshot/venv-sys/bin/python" \
          "$HOME/.local/share/earshot/venv/bin/python" \
          "$(command -v python3)"; do
  if [ -x "$py" ]; then exec "$py" "$here/earshot-speak.py" "$@"; fi
done
echo "earshot-speak: no python3 found" >&2
exit 1
