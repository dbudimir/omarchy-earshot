#!/usr/bin/env python3
"""Read or update Earshot's Hyprland keybind in ~/.config/hypr/bindings.lua
and apply it live via hyprctl keyword unbind/bindd."""
import argparse, os, re, subprocess, sys, tempfile

BINDINGS_PATH = os.path.expanduser("~/.config/hypr/bindings.lua")
CMD_STR = "omarchy-shell earshot summon"
BIND_RE = re.compile(
    r'^(?P<prefix>\s*o\.bind\(\s*")(?P<combo>[^"]+)(?P<mid>",\s*"[^"]*",\s*"omarchy-shell earshot summon"\s*\)\s*)$'
)

MOD_MAP = {
    "SUPER": ("SUPER", "Super"),
    "META": ("SUPER", "Super"),
    "CTRL": ("CTRL", "Ctrl"),
    "CONTROL": ("CTRL", "Ctrl"),
    "ALT": ("ALT", "Alt"),
    "SHIFT": ("SHIFT", "Shift"),
}

def parse_combo(raw):
    parts = [p.strip() for p in re.split(r"[+,]", raw) if p.strip()]
    mods_hypr = []
    mods_disp = []
    key = ""
    for p in parts:
        up = p.upper()
        if up in MOD_MAP:
            hm, dm = MOD_MAP[up]
            if hm not in mods_hypr:
                mods_hypr.append(hm)
                mods_disp.append(dm)
        else:
            key = p.upper() if len(p) == 1 else p
    if not key:
        return None
    lua_combo = " + ".join(mods_hypr + [key])
    disp_combo = "+".join(mods_disp + [key])
    hypr_mods = " ".join(mods_hypr)
    return lua_combo, disp_combo, hypr_mods, key

def read_current():
    if not os.path.isfile(BINDINGS_PATH):
        return None
    with open(BINDINGS_PATH, "r", encoding="utf-8") as f:
        for line in f:
            m = BIND_RE.match(line.rstrip("\n"))
            if m:
                return parse_combo(m.group("combo"))
    return None

def hypr_keyword(*args):
    try:
        subprocess.run(["hyprctl", "keyword", *args],
                       capture_output=True, text=True, timeout=5)
    except Exception:
        pass

def set_combo(raw):
    parsed = parse_combo(raw)
    if not parsed:
        print("earshot-bind: invalid shortcut", file=sys.stderr)
        sys.exit(1)
    lua_combo, disp_combo, new_mods, new_key = parsed
    old = read_current()

    lines = []
    replaced = False
    if os.path.isfile(BINDINGS_PATH):
        with open(BINDINGS_PATH, "r", encoding="utf-8") as f:
            for line in f:
                m = BIND_RE.match(line.rstrip("\n"))
                if m and not replaced:
                    lines.append(f'{m.group("prefix")}{lua_combo}{m.group("mid")}\n')
                    replaced = True
                else:
                    lines.append(line)
    if not replaced:
        if lines and not lines[-1].endswith("\n"):
            lines[-1] += "\n"
        lines.append(f'o.bind("{lua_combo}", "Earshot selection", "{CMD_STR}")\n')

    os.makedirs(os.path.dirname(BINDINGS_PATH), exist_ok=True)
    fd, tmp = tempfile.mkstemp(dir=os.path.dirname(BINDINGS_PATH), prefix=".bindings-")
    try:
        with os.fdopen(fd, "w", encoding="utf-8") as f:
            f.writelines(lines)
        os.replace(tmp, BINDINGS_PATH)
    except Exception:
        try: os.unlink(tmp)
        except OSError: pass
        raise

    if old:
        _, _, old_mods, old_key = old
        hypr_keyword("unbind", f"{old_mods}, {old_key}")
    hypr_keyword("bindd", f"{new_mods}, {new_key}, Earshot selection, exec, {CMD_STR}")
    print(disp_combo)

def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--get", action="store_true")
    ap.add_argument("--set")
    a = ap.parse_args()
    if a.set:
        set_combo(a.set)
    else:
        cur = read_current()
        print(cur[1] if cur else "Super+Shift+E")

if __name__ == "__main__":
    main()
