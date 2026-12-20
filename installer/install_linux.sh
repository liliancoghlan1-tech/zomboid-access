#!/usr/bin/env bash
# Zomboid Access for Linux and SteamOS (Steam Deck): installs, updates or removes the mod and the speech bridge.
# Run it from the unpacked Linux release (the folder holding files/mods/ZomboidAccess and files/ZomboidAccessBridge):
#   bash install_linux.sh               install or update
#   bash install_linux.sh --uninstall   remove the bridge and the launch option (the mod and your saves stay)
# Everything goes in your home folder, so SteamOS's read-only system is never touched and no password is asked:
#   the mod                ~/Zomboid/mods/ZomboidAccess   (turned on in ~/Zomboid/mods/default.txt)
#   the speech bridge      ~/.local/share/ZomboidAccess/ZomboidAccessBridge
#   the launch option      "<bridge>" %command%  in Project Zomboid's Steam properties (Steam is closed to change it)
# The bridge speaks through Speech Dispatcher (or Orca when it runs). See the README, "Linux and Steam Deck", for when
# Speech Dispatcher isn't installed.
set -euo pipefail

APPID=108600
MOD_ID=ZomboidAccess
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
zomboid="${ZA_ZOMBOID:-$HOME/Zomboid}"
home_dir="${ZA_HOME:-${XDG_DATA_HOME:-$HOME/.local/share}/ZomboidAccess}"
bridge_dir="$home_dir/ZomboidAccessBridge"
bridge="$bridge_dir/ZomboidAccessBridge"
steam_dir="${ZA_STEAM:-$HOME/.local/share/Steam}"
[ -d "$steam_dir" ] || steam_dir="$HOME/.steam/steam"

say() { printf '%s\n' "$*"; }

find_package() {
    local d
    for d in "$here" "$here/.." "$here/Zomboid-Access"; do
        if [ -d "$d/files/mods/$MOD_ID" ] && [ -x "$d/files/ZomboidAccessBridge/ZomboidAccessBridge" ]; then
            (cd "$d" && pwd)
            return 0
        fi
    done
    return 1
}

steam_running() { pgrep -x steam >/dev/null 2>&1 || pgrep -f 'ubuntu12_32/steam' >/dev/null 2>&1; }

# Steam saves its settings as it exits, so the launch option can only be changed while it is closed.
close_steam() {
    steam_running || return 0
    # In SteamOS's Game Mode, Steam is the whole screen: closing it would end the session. Change it from Desktop Mode.
    if pgrep -x gamescope-session >/dev/null 2>&1 || pgrep -f 'gamescope.*-e' >/dev/null 2>&1; then
        say "Steam is running in Game Mode, so it is left open."
        return 1
    fi
    say "Closing Steam to change Project Zomboid's launch options. It opens again when this is done."
    steam -shutdown >/dev/null 2>&1 || true
    for _ in $(seq 1 60); do
        steam_running || return 0
        sleep 1
    done
    return 1
}

reopen_steam() {
    [ "${steam_was_running:-0}" = 1 ] || return 0
    command -v steam >/dev/null 2>&1 && (nohup steam >/dev/null 2>&1 &) || true
}

# Edits "LaunchOptions" of app 108600 in every Steam account's localconfig.vdf, like the Windows setup does.
# $1: set | remove. Prints one line per account.
launch_option() {
    if ! command -v python3 >/dev/null 2>&1; then
        say "python3 isn't here, so the launch option wasn't changed."
        return 1
    fi
    python3 -I - "$1" "$steam_dir" "$APPID" "$bridge" <<'PY'
import glob, os, re, shutil, sys

mode, steam, appid, bridge = sys.argv[1:5]
ours = '"%s" %%command%%' % bridge
ours_re = re.compile(r'^\s*"[^"]*ZomboidAccessBridge"\s*%command%\s*')
launch_re = re.compile(r'"LaunchOptions"(\s*)"((?:[^"\\]|\\.)*)"')

def child(text, start, end, key):
    # The block that is the direct child `key` of text[start:end]: (index of "{", index of "}") or None.
    depth, i, last = 0, start, None
    while i < end:
        c = text[i]
        if c == '"':
            j = i + 1
            while j < end and text[j] != '"':
                j += 2 if text[j] == "\\" else 1
            if depth == 0:
                last = text[i + 1:j]
            i = j + 1
            continue
        if c == "{":
            if depth == 0 and last is not None and last.lower() == key.lower():
                d, k = 0, i
                while k < end:
                    if text[k] == '"':
                        k += 1
                        while k < end and text[k] != '"':
                            k += 2 if text[k] == "\\" else 1
                    elif text[k] == "{":
                        d += 1
                    elif text[k] == "}":
                        d -= 1
                        if d == 0:
                            return i, k
                    k += 1
                return None
            depth, last = depth + 1, None
        elif c == "}":
            depth, last = depth - 1, None
        i += 1
    return None

def app_block(text):
    rng = (-1, len(text))
    for key in ("UserLocalConfigStore", "Software", "Valve", "Steam", "apps", appid):
        rng = child(text, rng[0] + 1, rng[1], key)
        if rng is None:
            return None
    return rng

unescape = lambda s: s.replace('\\"', '"').replace("\\\\", "\\")
escape = lambda s: s.replace("\\", "\\\\").replace('"', '\\"')

configs = glob.glob(os.path.join(steam, "userdata", "*", "config", "localconfig.vdf"))
if not configs:
    print("Couldn't find Steam's settings.")
    sys.exit(1)
changed = 0
for path in configs:
    text = open(path, encoding="utf-8", errors="surrogateescape").read()
    block = app_block(text)
    if block is None:
        continue  # this Steam account never started the game
    o, c = block
    m = launch_re.search(text, o, c)
    old = unescape(m.group(2)) if m else ""
    rest = ours_re.sub("", old).strip()
    if mode == "set":
        if "%command%" in rest:
            print("Project Zomboid already has launch options that run another program, so they were left alone.")
            continue
        want = (ours + " " + rest).strip()
    else:
        want = rest
    if want == old:
        continue
    quoted = '"' + escape(want) + '"'
    if m:
        text = text[:m.start(2) - 1] + quoted + text[m.end(2) + 1:]
    else:
        line_start = text.rfind("\n", 0, o) + 1
        indent = re.match(r"\t*", text[line_start:o]).group(0) + "\t"
        text = text[:o + 1] + "\n" + indent + '"LaunchOptions"\t\t' + quoted + text[o + 1:]
    shutil.copyfile(path, path + ".before-zomboid-access")
    with open(path, "w", encoding="utf-8", errors="surrogateescape") as f:
        f.write(text)
    changed += 1
    print("Launch options are now: " + (want or "(none)"))
if changed == 0 and mode == "set":
    print("Nothing to change (already set, or Steam doesn't list Project Zomboid as started yet).")
PY
}

# "mod = ZomboidAccess," inside the mods block of mods/default.txt, keeping the player's other mods.
enable_mod() {
    local list="$zomboid/mods/default.txt" line="    mod = $MOD_ID,"
    if [ ! -f "$list" ]; then
        printf 'VERSION = 1,\n\nmods\n{\n%s\n}\n\nmaps\n{\n}\n' "$line" > "$list"
        return
    fi
    grep -Eq "^\s*mod\s*=\s*\\\\?$MOD_ID\s*," "$list" && return
    cp "$list" "$list.before-zomboid-access"
    awk -v line="$line" '
        { print }
        /^[ \t]*mods[ \t]*$/ { inmods = 1; next }
        inmods && !added && /^[ \t]*\{[ \t]*$/ { print line; added = 1 }
        END { if (!added) { print ""; print "mods"; print "{"; print line; print "}" } }
    ' "$list.before-zomboid-access" > "$list"
    say "Turned the mod on (your other mods stay on)."
}

check_speech() {
    if command -v spd-say >/dev/null 2>&1 || ldconfig -p 2>/dev/null | grep -q 'libspeechd\.so\.2'; then
        return 0
    fi
    say ""
    say "Speech Dispatcher isn't installed, so the bridge has nothing to speak with yet."
    say "See the README, section \"Linux and Steam Deck\", for how to add it."
}

install() {
    local pkg
    if ! pkg="$(find_package)"; then
        say "Run this from the unpacked Zomboid Access Linux release (it needs files/mods/$MOD_ID and files/ZomboidAccessBridge)."
        exit 1
    fi
    mkdir -p "$zomboid/mods" "$home_dir"
    # The mod: replace it whole, so files a newer version dropped don't linger.
    rm -rf "$zomboid/mods/$MOD_ID.new"
    cp -r "$pkg/files/mods/$MOD_ID" "$zomboid/mods/$MOD_ID.new"
    rm -rf "$zomboid/mods/$MOD_ID"
    mv "$zomboid/mods/$MOD_ID.new" "$zomboid/mods/$MOD_ID"
    say "Installed the mod in $zomboid/mods/$MOD_ID."
    enable_mod
    # The bridge: keep the player's voice settings (voices.json) across updates.
    pkill -x ZomboidAccessBridge >/dev/null 2>&1 || true
    local keep=""
    [ -f "$bridge_dir/voices.json" ] && keep="$(mktemp)" && cp "$bridge_dir/voices.json" "$keep"
    rm -rf "$bridge_dir"
    cp -r "$pkg/files/ZomboidAccessBridge" "$bridge_dir"
    rm -f "$bridge_dir/bridge.log"
    [ -n "$keep" ] && mv "$keep" "$bridge_dir/voices.json"
    chmod +x "$bridge"
    say "Installed the speech bridge in $bridge_dir."

    steam_was_running=0
    steam_running && steam_was_running=1
    if close_steam; then
        launch_option set || say "In Steam, open Project Zomboid's Properties, and in Launch Options type: \"$bridge\" %command%"
    else
        say "Steam didn't close, so its launch options weren't changed. In Steam, open Project Zomboid's Properties, and in Launch Options type: \"$bridge\" %command%"
    fi
    reopen_steam
    check_speech
    "$bridge" --test >/dev/null 2>&1 || true
    say "Done. You should have just heard: Zomboid Access is speaking through ..."
}

uninstall() {
    steam_was_running=0
    steam_running && steam_was_running=1
    if close_steam; then
        launch_option remove || true
    else
        say "Steam didn't close: remove the bridge from Project Zomboid's launch options yourself."
    fi
    reopen_steam
    pkill -x ZomboidAccessBridge >/dev/null 2>&1 || true
    rm -rf "$bridge_dir"
    say "Removed the speech bridge. The mod stays in $zomboid/mods/$MOD_ID: turn it off in the game's Mods screen, or delete that folder."
}

case "${1:-}" in
    --uninstall) uninstall ;;
    ""|--install) install ;;
    *) say "Usage: bash install_linux.sh [--uninstall]"; exit 2 ;;
esac
