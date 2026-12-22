#!/usr/bin/env bash
# Zomboid Access for Linux and SteamOS (Steam Deck): installs, updates or removes the mod and the speech bridge.
# Run it from the unpacked Linux release (the folder holding files/mods/ZomboidAccess and files/ZomboidAccessBridge):
#   bash install_linux.sh               install or update (automatic: a systemd user service starts at login,
#                                        waits for Project Zomboid to start and runs the bridge; no launch
#                                        option needed, and no checking on a timer)
#   bash install_linux.sh --launch-option
#                                        the old way instead: "<bridge>" %command% in Steam's launch options
#   bash install_linux.sh --uninstall   remove the bridge, the service and the launch option (mod and saves stay)
# Everything goes in your home folder, so SteamOS's read-only system is never touched and no password is asked:
#   the mod                ~/Zomboid/mods/ZomboidAccess   (turned on in ~/Zomboid/mods/default.txt)
#   the speech bridge      ~/.local/share/ZomboidAccess/ZomboidAccessBridge
#   the watcher            ~/.local/share/ZomboidAccess/zomboid_access_watcher.py
#   the user service       ~/.config/systemd/user/zomboid-access.service (enabled for default.target,
#                          so it also runs in SteamOS Game Mode, where the user manager is up)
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
watcher="$home_dir/zomboid_access_watcher.py"
systemd_dir="${ZA_SYSTEMD_DIR:-${XDG_CONFIG_HOME:-$HOME/.config}/systemd/user}"
service_name=zomboid-access.service
service_file="$systemd_dir/$service_name"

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

# Automatic enablement without Steam launch options: a systemd user service, started at login
# (default.target, which SteamOS reaches in Game Mode too), runs a small watcher. The watcher doesn't
# check on a timer: it sleeps until the kernel (inotify) reports a write in ~/Zomboid, which the game
# does as soon as it starts (its log, console.txt). Then it checks /proc once, and if the game has just
# started it runs the bridge with --game-starting: the bridge says "Starting Project Zomboid", speaks
# while the game runs and closes with it. The bridge's own lock keeps one bridge at a time, so if the
# player still has the old launch option, that bridge speaks and the watcher's bridge stands down.
# When Project Zomboid is uninstalled in Steam (Manage, Uninstall), the watcher notices through the
# same inotify and removes Zomboid Access too (mod, bridge, watcher, service); saves stay.
write_watcher() {
    cat > "$watcher" <<'PY'
#!/usr/bin/env python3
# Zomboid Access watcher: run by the zomboid-access systemd user service from login.
# Usage: zomboid_access_watcher.py <bridge> <Zomboid folder> <Steam folder> <service file>
# - Sleeps until something is written in the game's folder (~/Zomboid: the game writes its log there as
#   soon as it starts), then checks once whether Project Zomboid is running, and if it has just started,
#   runs the speech bridge until the game closes. No timer: while nothing happens it uses no CPU.
#   If another bridge is already speaking (the old Steam launch option), the bridge's lock makes the one
#   started here stand down at once.
# - Also sleeps on the Steam libraries' steamapps folders: when Project Zomboid is uninstalled in Steam
#   (its appmanifest_108600.acf and its steamapps/common/ProjectZomboid folder both gone from every
#   library, checked again a minute later), Zomboid Access removes itself: the mod, the bridge, this
#   watcher and its service. Saves and the rest of ~/Zomboid stay. A library that isn't there (an SD card
#   taken out) never counts as "uninstalled".
import ctypes
import ctypes.util
import os
import re
import select
import shutil
import signal
import struct
import subprocess
import sys
import time

BRIDGE = sys.argv[1] if len(sys.argv) > 1 else ""
ZOMBOID = sys.argv[2] if len(sys.argv) > 2 else os.path.join(os.path.expanduser("~"), "Zomboid")
STEAM = sys.argv[3] if len(sys.argv) > 3 else os.path.join(os.path.expanduser("~"), ".local", "share", "Steam")
SERVICE_FILE = sys.argv[4] if len(sys.argv) > 4 else ""
APPID = "108600"
MANIFEST = "appmanifest_%s.acf" % APPID
GAME_DIR = "ProjectZomboid"
MOD_ID = "ZomboidAccess"
GAME_NAMES = ("ProjectZomboid64", "projectzomboid.sh", "ProjectZomboid64.sh")
GAME_CLASS = b"zombie.gameStates.MainScreenState"
IN_MODIFY, IN_CLOSE_WRITE, IN_MOVED_FROM, IN_MOVED_TO, IN_CREATE, IN_DELETE = 0x2, 0x8, 0x40, 0x80, 0x100, 0x200
WRITES = IN_MODIFY | IN_CLOSE_WRITE | IN_MOVED_TO | IN_CREATE  # writes only: reading the folder wakes nothing
GONE = IN_DELETE | IN_MOVED_FROM
CONFIRM_S = 60  # an uninstall is checked again after this long before anything is removed
FALLBACK_S = 30  # only if inotify can't be used: look this often for the game (uninstalls aren't noticed then)
child = None


def say(text):
    print("zomboid-access watcher: " + text, flush=True)


def proc_args(pid):
    try:
        with open("/proc/%s/cmdline" % pid, "rb") as f:
            return [a for a in f.read().split(b"\0") if a]
    except OSError:
        return []


def game_running():
    mine = str(os.getpid())
    for pid in os.listdir("/proc"):
        if not pid.isdigit() or pid == mine:
            continue
        args = proc_args(pid)
        if any(GAME_CLASS in a for a in args):
            return True
        if args and os.path.basename(args[0].decode("utf-8", "replace")) in GAME_NAMES:
            return True
    return False


def libraries():
    """Every Steam library's steamapps folder that Steam lists, mounted or not."""
    main = os.path.join(STEAM, "steamapps")
    found = [main]
    try:
        with open(os.path.join(main, "libraryfolders.vdf"), encoding="utf-8", errors="replace") as f:
            for m in re.finditer(r'"path"\s*"((?:[^"\\]|\\.)*)"', f.read()):
                p = os.path.join(m.group(1).replace("\\\\", "\\"), "steamapps")
                if os.path.realpath(p) not in [os.path.realpath(x) for x in found]:
                    found.append(p)
    except OSError:
        pass
    return found


def game_installed():
    """True if any library has the game, False if every library that holds it is there and it is gone,
    None if a library is missing (an SD card out) and so nothing can be said."""
    missing_library = False
    for lib in libraries():
        if not os.path.isdir(lib):
            missing_library = True
            continue
        if os.path.exists(os.path.join(lib, MANIFEST)) or os.path.isdir(os.path.join(lib, "common", GAME_DIR)):
            return True
    return None if missing_library else False


class Inotify:
    """Waits for changes in a few folders, through inotify."""

    def __init__(self):
        self.fd = None
        self.libc = None
        try:
            self.libc = ctypes.CDLL(ctypes.util.find_library("c") or "libc.so.6", use_errno=True)
            fd = self.libc.inotify_init1(os.O_NONBLOCK | os.O_CLOEXEC)
            if fd < 0:
                raise OSError(ctypes.get_errno(), "inotify_init1")
            self.fd = fd
        except (OSError, AttributeError) as e:
            say("inotify unavailable (%s); checking for the game every %d s" % (e, FALLBACK_S))

    def add(self, path, mask):
        if self.fd is None or not os.path.isdir(path):
            return None
        wd = self.libc.inotify_add_watch(self.fd, os.fsencode(path), mask)
        return wd if wd >= 0 else None

    def _read(self):
        events = []
        try:
            while True:
                data = os.read(self.fd, 65536)
                if not data:
                    break
                i = 0
                while i + 16 <= len(data):
                    wd, mask, _cookie, size = struct.unpack_from("iIII", data, i)
                    name = data[i + 16:i + 16 + size].rstrip(b"\0").decode("utf-8", "replace")
                    events.append((wd, mask, name))
                    i += 16 + size
        except BlockingIOError:
            pass
        return events

    def drain(self):
        if self.fd is not None:
            self._read()

    def wait(self):
        if self.fd is None:
            time.sleep(FALLBACK_S)
            return None
        select.select([self.fd], [], [])
        time.sleep(0.5)  # let a burst of writes settle, then look once
        return self._read()


def remove_self():
    """Project Zomboid is gone: remove the mod, the bridge, this watcher and its service."""
    say("Project Zomboid was uninstalled; removing Zomboid Access")
    spd = shutil.which("spd-say")
    if spd:
        subprocess.run([spd, "-w", "Project Zomboid was uninstalled, so Zomboid Access removed itself too."],
                       stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, timeout=30)
    shutil.rmtree(os.path.join(ZOMBOID, "mods", MOD_ID), ignore_errors=True)
    bridge_dir = os.path.dirname(BRIDGE)
    if os.path.basename(bridge_dir) == "ZomboidAccessBridge":
        shutil.rmtree(bridge_dir, ignore_errors=True)
    if SERVICE_FILE:
        name = os.path.basename(SERVICE_FILE)
        for path in (os.path.join(os.path.dirname(SERVICE_FILE), "default.target.wants", name), SERVICE_FILE):
            try:
                os.remove(path)
            except OSError:
                pass
        if shutil.which("systemctl"):
            subprocess.run(["systemctl", "--user", "daemon-reload"], timeout=30,
                           stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    try:
        os.remove(os.path.abspath(__file__))
    except OSError:
        pass
    # Steam's launch option, if the old way was ever used, points at the removed bridge; Steam can't be
    # changed while it runs, and a missing program there only means the option is left over.


def stop(signum, frame):
    if child is not None and child.poll() is None:
        child.terminate()
    sys.exit(0)


def main():
    global child
    if not BRIDGE or not os.access(BRIDGE, os.X_OK):
        say("bridge not executable: %r" % BRIDGE)
        return 1
    signal.signal(signal.SIGTERM, stop)
    signal.signal(signal.SIGINT, stop)
    os.makedirs(ZOMBOID, exist_ok=True)
    ino = Inotify()
    zomboid_wd = ino.add(ZOMBOID, WRITES)
    # Only watch for an uninstall if the game is installed now, in a library that is there.
    library_wds = set()
    if game_installed():
        for lib in libraries():
            # the manifest goes from steamapps, the game's folder from steamapps/common
            for folder in (lib, os.path.join(lib, "common")):
                wd = ino.add(folder, GONE)
                if wd is not None:
                    library_wds.add(wd)
    # Logged in with the game already running (or the watcher restarted mid-game): speak, but don't say
    # it is starting.
    running = game_running()
    if running:
        child = subprocess.Popen([BRIDGE])
    while True:
        if child is not None:
            child.wait()
            child = None
            ino.drain()  # what the game wrote while it ran, and while it closed
            running = game_running()
        events = ino.wait()
        if events is not None and library_wds and any(
                wd in library_wds and name in (MANIFEST, GAME_DIR, "common") for wd, _m, name in events):
            if game_installed() is False:
                time.sleep(CONFIRM_S)
                if game_installed() is False and not game_running():
                    remove_self()
                    return 0
        if events is None or any(wd == zomboid_wd for wd, _m, _n in events):
            now = game_running()
            if now and not running:
                child = subprocess.Popen([BRIDGE, "--game-starting"])
            running = now


if __name__ == "__main__":
    sys.exit(main())
PY
    chmod +x "$watcher"
}

install_service() {
    if ! command -v python3 >/dev/null 2>&1; then
        say "python3 isn't here, so the automatic service wasn't installed."
        return 1
    fi
    write_watcher
    mkdir -p "$systemd_dir/default.target.wants"
    cat > "$service_file" <<EOF
[Unit]
Description=Zomboid Access speech bridge watcher

[Service]
Type=simple
ExecStart=/usr/bin/env python3 "$watcher" "$bridge" "$zomboid" "$steam_dir" "$service_file"
Restart=on-failure
RestartSec=5
Environment=PYTHONUNBUFFERED=1
Environment=DBUS_SESSION_BUS_ADDRESS=unix:path=%t/bus

[Install]
WantedBy=default.target
EOF
    # Enable by hand as well as through systemctl, so it is on at next login even where
    # systemctl --user cannot reach the user manager right now (e.g. a stand-in home).
    ln -sf "../$service_name" "$systemd_dir/default.target.wants/$service_name"
    if command -v systemctl >/dev/null 2>&1; then
        systemctl --user daemon-reload >/dev/null 2>&1 || true
        systemctl --user enable "$service_name" >/dev/null 2>&1 || true
        # Restart so an updated watcher/bridge path takes over; harmless if it wasn't running.
        systemctl --user restart "$service_name" >/dev/null 2>&1 || \
            say "The service is installed and enabled; it starts at your next login."
    else
        say "systemctl isn't here, so the service file was installed but not started."
    fi
    say "Installed the automatic service ($service_name): it starts at login and runs the bridge"
    say "whenever Project Zomboid starts. No Steam launch option is needed."
}

remove_service() {
    if command -v systemctl >/dev/null 2>&1; then
        systemctl --user disable --now "$service_name" >/dev/null 2>&1 || true
    fi
    rm -f "$systemd_dir/default.target.wants/$service_name" "$service_file" "$watcher"
    if command -v systemctl >/dev/null 2>&1; then
        systemctl --user daemon-reload >/dev/null 2>&1 || true
    fi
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
    # The game clears its mod list the first time it starts, so turning the mod on before that is undone (as the
    # Windows setup says too). It leaves reset-mods-42_00.txt behind once it has done that.
    if [ ! -f "$zomboid/mods/reset-mods-42_00.txt" ]; then
        say "Start Project Zomboid once, wait about a minute, close it, then run this again."
        say "(The game clears its mod list the first time it starts, so installing before that would be undone."
        say "The very first time it stops on a Terms of Service screen; closing it there is fine.)"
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
    # The bridge: keep the player's voice settings (voices.json) across updates. Stop the watcher
    # first so it doesn't restart the bridge halfway through replacing it; install_service starts
    # it again below (the launch-option path removes the service instead).
    if command -v systemctl >/dev/null 2>&1; then
        systemctl --user stop "$service_name" >/dev/null 2>&1 || true
    fi
    pkill -f "^$bridge( |$)" >/dev/null 2>&1 || true
    local keep=""
    [ -f "$bridge_dir/voices.json" ] && keep="$(mktemp)" && cp "$bridge_dir/voices.json" "$keep"
    rm -rf "$bridge_dir"
    cp -r "$pkg/files/ZomboidAccessBridge" "$bridge_dir"
    rm -f "$bridge_dir/bridge.log"
    [ -n "$keep" ] && mv "$keep" "$bridge_dir/voices.json"
    chmod +x "$bridge"
    say "Installed the speech bridge in $bridge_dir."

    if [ "${1:-}" = "--launch-option" ]; then
        remove_service
        steam_was_running=0
        steam_running && steam_was_running=1
        if close_steam; then
            launch_option set || say "In Steam, open Project Zomboid's Properties, and in Launch Options type: \"$bridge\" %command%"
        else
            say "Steam didn't close, so its launch options weren't changed. In Steam, open Project Zomboid's Properties, and in Launch Options type: \"$bridge\" %command%"
        fi
        reopen_steam
    elif ! install_service; then
        say "Falling back to the Steam launch option: \"$bridge\" %command%"
        steam_was_running=0
        steam_running && steam_was_running=1
        if close_steam; then
            launch_option set || true
        fi
        reopen_steam
    else
        # An old launch option, if one is still set, is left alone: that bridge speaks and the
        # watcher stands down for the session. Removing it is optional and needs Steam closed,
        # so it is not forced here (Game Mode included).
        say "If Project Zomboid still has the old bridge launch option, it keeps working and the"
        say "watcher stands down; you can clear it in Steam's Properties whenever you like."
    fi
    check_speech
    "$bridge" --test >/dev/null 2>&1 || true
    say "Done. You should have just heard: Zomboid Access is speaking through ..."
}

uninstall() {
    remove_service
    steam_was_running=0
    steam_running && steam_was_running=1
    if close_steam; then
        launch_option remove || true
    else
        say "Steam didn't close: remove the bridge from Project Zomboid's launch options yourself."
    fi
    reopen_steam
    pkill -f "^$bridge( |$)" >/dev/null 2>&1 || true
    rm -rf "$bridge_dir"
    say "Removed the speech bridge. The mod stays in $zomboid/mods/$MOD_ID: turn it off in the game's Mods screen, or delete that folder."
}

case "${1:-}" in
    --uninstall) uninstall ;;
    ""|--install) install ;;
    --launch-option) install --launch-option ;;
    *) say "Usage: bash install_linux.sh [--uninstall|--launch-option]"; exit 2 ;;
esac
