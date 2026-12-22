# Zomboid Access speech bridge.
# The Zomboid Access game mod writes one line per thing to say into
# %USERPROFILE%\Zomboid\Lua\ZomboidAccess_speech.txt (~/Zomboid/Lua on Linux), or from Build 42.23 on into
# Zomboid\mod_storage\zomboidaccess\ZomboidAccess_speech.txt; the bridge reads both. This program watches that file and
# speaks each new line through Prism (https://github.com/ethindp/prism), which talks to whichever screen reader is
# running (NVDA, JAWS, ZDSR, ...) or, with none, to the Windows voices (OneCore, SAPI).
# On Linux (and so SteamOS on the Steam Deck) Prism speaks through Orca when it runs, or else Speech Dispatcher.
# If Prism finds neither, the bridge falls back to the spd-say command, and then to espeak-ng / espeak.
# A line is "S<tab>text" (say now, interrupting), "Q<tab>text" (say after), "P<tab>text" (say now, and don't let
# the next lines cut it off), "G<tab>text" (the tutorial guide on the radio, see Speaker.say) or "U<tab>text"
# (urgent: always interrupts). Lines starting with "#" mark a fresh file.
# Voices: everything is said in the "speech" voice except the radio, which has its own "radio" voice. Each is the
# screen reader or a SAPI or OneCore voice, set in the game's Options, Accessibility: the mod sends
# "V<tab>channel<tab>engine<tab>voice<tab>speed<tab>volume" to change one and "T<tab>channel<tab>text" for a sample,
# and the bridge lists the voices and current settings in Zomboid\Lua\ZomboidAccess_voices.txt for it.
#
# While the game starts, while a world loads, and on the "press to start" screen after it, the game runs no mod
# code at all. The game's own log (Zomboid\console.txt) says when each of those begins and ends, so the bridge
# announces them itself.
#
# Usage:
#   ZomboidAccessBridge.exe %command%   as the Steam launch option: starts the game, speaks while it runs,
#                                        and closes when the game closes. (The installer sets this up.)
#   ZomboidAccessBridge.exe             waits for the game to start, speaks while it runs, closes with it.
#   ZomboidAccessBridge.exe --test      says one line through the screen reader and exits.
#   ZomboidAccessBridge --game-starting  (Linux: what the installer's watcher runs when it sees the game start)
#                                        like no arguments, but says "Starting Project Zomboid" as the launch
#                                        option does, and gives up if no game shows up within a few seconds.
# On Linux the program is called ZomboidAccessBridge (no .exe) and is used the same way.
# Files: it reads the speech file and the game log, writes the voice list for the mod (Zomboid\Lua), and keeps its
# voice settings (voices.json) and log next to itself. When the game closes it deletes the speech file and the
# voice list (the mod starts the speech file again each time and keeps it small). No network.

import ctypes
import json
import logging
import os
import re
import subprocess
import sys
import threading
import time

VERSION = "0.9.4"
WINDOWS = sys.platform == "win32"
LINUX = sys.platform.startswith("linux")
# The game's own folder: %USERPROFILE%\Zomboid on Windows, ~/Zomboid on Linux.
ZOMBOID = os.path.join(os.path.expandvars("%USERPROFILE%") if WINDOWS else os.path.expanduser("~"), "Zomboid")
SPEECH_FILE = os.path.join(ZOMBOID, "Lua", "ZomboidAccess_speech.txt")
STATE_FILE = os.path.join(ZOMBOID, "Lua", "ZomboidAccess_voices.txt")
# From Build 42.23 the game puts what a mod writes with getFileWriter (and reads with getFileReader) in
# Zomboid/mod_storage/<mod id, lower case>/ instead of Zomboid/Lua/, and says so in console.txt. The bridge reads
# the speech file from both places and writes the voice list to both, so it works with either kind of build.
MOD_STORAGE = os.path.join(ZOMBOID, "mod_storage", "zomboidaccess")
SPEECH_FILES = [SPEECH_FILE, os.path.join(MOD_STORAGE, "ZomboidAccess_speech.txt")]
STATE_FILES = [STATE_FILE, os.path.join(MOD_STORAGE, "ZomboidAccess_voices.txt")]
CONSOLE_FILE = os.path.join(ZOMBOID, "console.txt")
GAME_EXE = "ProjectZomboid64.exe"
# On Linux the game is ProjectZomboid64 (a launcher) or projectzomboid.sh, which run Java with this main class.
LINUX_GAME_NAMES = ("ProjectZomboid64", "projectzomboid.sh", "ProjectZomboid64.sh")
LINUX_GAME_CLASS = b"zombie.gameStates.MainScreenState"
POLL_S = 0.04

# What the game's log says, and what to say then. Every way into a world goes
# LoadingQueueState -> GameLoadingState ("game loading took N seconds" when it is done) -> the
# "press to start" screen -> exit GameLoadingState when the player presses -> IngameState.
STATE_EXIT = b"STATE: exit zombie.gameStates."
LOADED_MARK = b"game loading took"
STARTING_TEXT = "Starting Project Zomboid. This takes about a minute."
STILL_STARTING_TEXT = "Still starting."
STILL_LOADING_TEXT = "Still loading the world."
LOADED_TEXT = "The world has loaded. Press {Cross} to begin, or click the left mouse button."
STILL_WAITING_TEXT = "The world is ready. Press {Cross} to begin, or click the left mouse button."
LEAVING_TEXT = "Leaving the world and saving. Please wait."
STILL_LEAVING_TEXT = "Still saving."
REMIND_S = 20.0  # how long a silent loading screen waits before saying it's still there

log = logging.getLogger("zomboidAccess")

# Button names as the game's Controller option "Button style" labels them, like the mod: 1 Xbox, 2 PlayStation,
# 3 Steam Deck. Our own lines write {Cross}.
OPTIONS_FILE = os.path.join(ZOMBOID, "options.ini")
BUTTON_NAMES = {"1": {"Cross": "A"}, "3": {"Cross": "A"}}


def buttons(text):
    style = "2"
    try:
        with open(OPTIONS_FILE, encoding="utf-8", errors="replace") as f:
            for line in f:
                if line.startswith("controllerButtonStyle="):
                    style = line.split("=", 1)[1].strip()
    except OSError:
        pass
    names = BUTTON_NAMES.get(style, {})
    return re.sub(r"{(\w+)}", lambda m: names.get(m.group(1), m.group(1)), text)


def _here():
    return os.path.dirname(sys.executable if getattr(sys, "frozen", False) else os.path.abspath(__file__))


class Tail:
    """New complete lines of a file that the game may empty or recreate at any time.
    A new session is noticed by the file shrinking, being recreated (its file ID; not the creation time, which
    Windows reuses for a file recreated within seconds), or by its first bytes changing: both files begin with a
    timestamp line (the mod's "#<ms>", the game log's date), and a restarted file can already be as long as what
    was read before."""

    HEAD = 64

    def __init__(self, path, fromStart=False):
        self.path = path
        st = self._stat()
        self.offset = 0 if fromStart or not st else st.st_size
        self.fileId = st.st_ino if st else None
        self.head = self._readHead() if self.offset else b""
        self.partial = b""

    def _readHead(self):
        try:
            with open(self.path, "rb") as f:
                return f.read(self.HEAD)
        except OSError:
            return b""

    def _stat(self):
        try:
            return os.stat(self.path)
        except OSError:
            return None

    def read(self, limit=4 * 1024 * 1024):
        st = self._stat()
        if not st:
            return []
        if st.st_size < self.offset or st.st_ino != self.fileId:
            self._restart(st)
        if st.st_size == self.offset:
            return []
        try:
            with open(self.path, "rb") as f:
                if self.head and f.read(len(self.head)) != self.head:
                    self._restart(st)
                f.seek(self.offset)
                data = f.read(min(st.st_size - self.offset, limit))
                self.offset += len(data)
                if len(self.head) < self.HEAD:
                    f.seek(0)
                    self.head = f.read(min(self.HEAD, self.offset))
        except OSError:
            return []
        lines = (self.partial + data).split(b"\n")
        self.partial = lines.pop()  # an unfinished last line waits for the next read
        return [l for l in lines if not l.startswith(b"#")]

    def _restart(self, st):
        # The game started a new session, or the mod started its file again.
        self.offset = 0
        self.partial = b""
        self.head = b""
        self.fileId = st.st_ino


SCREEN_READER = "screen reader"
# What players can choose besides the screen reader: a voice of its own, with its own speed and volume.
if WINDOWS:
    ENGINES = {"SAPI": "SAPI", "OneCore": "ONE_CORE"}
elif LINUX:
    ENGINES = {"Speech Dispatcher": "SPEECH_DISPATCHER"}
else:
    ENGINES = {}
CHANNELS = ("speech", "radio")
DEFAULT_VOICE = {"engine": SCREEN_READER, "voice": "", "rate": 50, "volume": 100}


class Channel:
    """One voice: the screen reader, or a SAPI or OneCore voice of its own (with its own speed and volume)."""

    def __init__(self, name, settings):
        self.name = name
        self.settings = dict(DEFAULT_VOICE, **settings)
        self.own = None  # this channel's own backend, when it isn't the screen reader
        self.guardUntil = 0.0
        self.guardFrom = 0.0

    @property
    def engine(self):
        return self.settings["engine"]

    def configure(self, ctx, prism):
        self.own = None
        if self.engine == SCREEN_READER or ctx is None or self.engine not in ENGINES:
            return
        try:
            b = ctx.create(getattr(prism.BackendId, ENGINES[self.engine]))
            want = self.settings["voice"]
            for i in range(b.voices_count):
                if b.get_voice_name(i) == want:
                    b.voice = i
                    break
            b.rate = max(0, min(100, int(self.settings["rate"]))) / 100.0
            b.volume = max(0, min(100, int(self.settings["volume"]))) / 100.0
            self.own = b
            log.info("%s voice: %s %s, speed %s, volume %s", self.name, self.engine, want,
                     self.settings["rate"], self.settings["volume"])
        except Exception:
            log.error("%s voice %r could not be set up; using the screen reader", self.name, self.settings,
                      exc_info=True)


class CommandVoice:
    """Linux fallback when Prism finds no backend (no Orca, and no libspeechd it can load): speak with the spd-say
    command (Speech Dispatcher), or with espeak-ng / espeak straight. Looks enough like a Prism backend for Speaker.
    Never waits for the words to be said: the bridge keeps reading the speech file meanwhile."""

    class _Features:
        supports_output = False
        supports_is_speaking = True

    features = _Features()

    def __init__(self, name, path):
        self.name = name
        self.path = path
        self.proc = None
        self.pending = []  # espeak has no queue of its own: lines waiting their turn
        self.lock = threading.Lock()
        if name != "spd-say":
            threading.Thread(target=self._espeakLoop, daemon=True).start()

    @classmethod
    def find(cls):
        import shutil
        for name in ("spd-say", "espeak-ng", "espeak"):
            path = shutil.which(name)
            if path:
                return cls(name, path)
        return None

    @property
    def speaking(self):
        with self.lock:
            return bool(self.pending) or (self.proc is not None and self.proc.poll() is None)

    def _start(self, args, text):
        proc = subprocess.Popen(args, stdin=subprocess.PIPE, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        try:
            proc.stdin.write(text.encode("utf-8"))
            proc.stdin.close()
        except OSError:
            pass
        return proc

    def speak(self, text, interrupt):
        if self.name == "spd-say":
            # Speech Dispatcher queues lines itself; "-C" stops what is being said. "-e" reads the text from
            # standard input, so nothing in it can be taken as an option. spd-say only hands the line over and
            # exits, so waiting for the last one keeps the lines (and a "-C") in order.
            if self.proc is not None:
                try:
                    self.proc.wait(timeout=2)
                except subprocess.TimeoutExpired:
                    pass
            if interrupt:
                subprocess.run([self.path, "-C"], timeout=5, stdin=subprocess.DEVNULL,
                               stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
            self.proc = self._start([self.path, "-e", "-N", "ZomboidAccess"], text)
            return
        with self.lock:
            if interrupt:
                self.pending = []
                if self.proc is not None and self.proc.poll() is None:
                    self.proc.terminate()
            self.pending.append(text)

    output = speak

    def _espeakLoop(self):
        while True:
            with self.lock:
                busy = self.proc is not None and self.proc.poll() is None
                text = self.pending.pop(0) if self.pending and not busy else None
                if text is not None:
                    self.proc = self._start([self.path, "--stdin"], text)
            time.sleep(0.05)


class Speaker:
    """Prism, with one voice per channel, and the tutorial guide's protection the NVDA add-on had."""

    def __init__(self):
        try:
            import prism  # here, not at the top: if it can't load, the game must still start
            self.prism = prism
            self.ctx = prism.Context()
        except Exception:
            if WINDOWS:
                raise
            log.error("Prism could not load; using the speech commands instead", exc_info=True)
            self.prism = self.ctx = None
        self.reader = None
        self.nextCheck = 0.0
        self._pick()
        saved = self._load()
        self.channels = {c: Channel(c, saved.get(c, {})) for c in CHANNELS}
        for ch in self.channels.values():
            ch.configure(self.ctx, prism)
        self.voices = self._listVoices()

    # ---------- settings ----------
    # Kept next to the bridge, so they also apply to what is said before the mod runs (starting, loading).

    @staticmethod
    def _settingsFile():
        return os.path.join(_here(), "voices.json")

    def _load(self):
        try:
            with open(self._settingsFile(), encoding="utf-8") as f:
                return json.load(f)
        except (OSError, ValueError):
            return {}

    def _save(self):
        try:
            with open(self._settingsFile(), "w", encoding="utf-8") as f:
                json.dump({c: ch.settings for c, ch in self.channels.items()}, f, indent=1)
        except OSError:
            log.error("could not save the voices", exc_info=True)

    def _listVoices(self):
        voices = []
        if self.ctx is None:
            return voices
        for engine, bid in ENGINES.items():
            try:
                b = self.ctx.create(getattr(self.prism.BackendId, bid))
                names = [b.get_voice_name(i) for i in range(b.voices_count)]
                if bid == "SPEECH_DISPATCHER":
                    # eSpeak NG gives every language dozens of variants ("English+Adam"): over 13,000 entries,
                    # too many for a list read by ear. Keep one voice per language.
                    names = [n for n in names if "+" not in n]
                voices += [(engine, n) for n in names]
            except Exception:
                log.info("no %s voices", engine)
        return voices

    # The mod reads this to fill the voice settings in Options, Accessibility. Removed when the game closes.
    def writeState(self):
        lines = ["#" + str(int(time.time() * 1000)), "reader\t" + (self.reader.name if self.reader else "none")]
        lines += ["voice\t%s\t%s" % v for v in self.voices]
        for c, ch in self.channels.items():
            st = ch.settings
            lines.append("set\t%s\t%s\t%s\t%d\t%d" % (c, st["engine"], st["voice"], st["rate"], st["volume"]))
        for path in STATE_FILES:
            try:
                # The game makes these folders only once something writes there: on a fresh install, neither
                # Zomboid/Lua nor the mod's mod_storage folder may exist yet.
                os.makedirs(os.path.dirname(path), exist_ok=True)
                with open(path, "w", encoding="utf-8", newline="\n") as f:
                    f.write("\n".join(lines) + "\n")
            except OSError:
                log.error("could not write the voice list to %s", path, exc_info=True)

    def setVoice(self, fields):
        # "V<tab>channel<tab>engine<tab>voice<tab>speed<tab>volume", from Options, Accessibility.
        if len(fields) < 5 or fields[0] not in self.channels:
            return
        name, engine, voice, rate, volume = fields[:5]
        if engine != SCREEN_READER and engine not in ENGINES:
            return
        try:
            settings = {"engine": engine, "voice": voice, "rate": int(rate), "volume": int(volume)}
        except ValueError:
            return
        ch = self.channels[name]
        ch.settings = settings
        ch.configure(self.ctx, self.prism)
        self._save()
        self.writeState()

    # ---------- the screen reader ----------

    def _pick(self):
        try:
            if self.ctx is None:
                raise RuntimeError("Prism is not loaded")
            best = self.ctx.acquire_best()
        except Exception:
            if self.reader is None and not WINDOWS:
                self.reader = CommandVoice.find()
                if self.reader:
                    log.info("screen reader: none; speaking with %s", self.reader.name)
                    return
            if self.reader is None:
                log.error("no speech backend", exc_info=True)
            return
        if self.reader is None or best.name != self.reader.name:
            self.reader = best
            log.info("screen reader: %s", best.name)

    def refresh(self):
        # A screen reader started or closed after us: move to the best one there is now.
        now = time.monotonic()
        if now >= self.nextCheck:
            self.nextCheck = now + 5.0
            self._pick()

    # ---------- speaking ----------

    def _backend(self, ch):
        return ch.own or self.reader

    def _out(self, ch, text, interrupt):
        b = self._backend(ch)
        if b is None:
            return
        if b.features.supports_output:
            b.output(text, interrupt)
        else:
            b.speak(text, interrupt)

    # A protected line (the tutorial guide "G" when it shares the everyday voice, or "P") isn't cut off: while it
    # is said, ordinary "S" lines wait instead. Only "U" (danger, combat) interrupts everything.
    # The guard lasts until the voice says it has stopped, when it can tell us (NVDA can't, through Prism),
    # or else about as long as the words take at a brisk screen reader speed.
    def _guard(self, ch, text):
        now = time.monotonic()
        ch.guardUntil = max(ch.guardUntil, now) + 1.0 + 0.25 * len(text.split())
        ch.guardFrom = now

    def _guarded(self, ch):
        now = time.monotonic()
        if now >= ch.guardUntil:
            return False
        b = self._backend(ch)
        if b is not None and b.features.supports_is_speaking and now - ch.guardFrom > 0.5:
            try:
                if not b.speaking:
                    ch.guardUntil = 0.0
                    return False
            except Exception:
                pass
        return True

    def say(self, line):
        if not line:
            return
        kind, _, text = line.partition("\t")
        if not text:
            kind, text = "S", line
        if kind == "V":
            self.setVoice(text.split("\t"))
            return
        speech, radio = self.channels["speech"], self.channels["radio"]
        try:
            if kind == "T":
                # A sample of a voice, as it is changed in Options: "T<tab>channel<tab>text".
                name, _, sample = text.partition("\t")
                if name in self.channels and sample.strip():
                    self._out(self.channels[name], sample.strip(), True)
                return
            text = text.strip()
            if not text:
                return
            if kind == "G":
                # The radio queues behind itself. In the everyday voice it is protected; in a voice of its own
                # it talks alongside, and nothing has to wait for it.
                if self._backend(radio) is self._backend(speech):
                    self._guard(speech, text)
                    self._out(speech, text, False)
                else:
                    self._out(radio, text, False)
            elif kind == "U":
                speech.guardUntil = 0.0
                self._out(speech, text, True)
            elif kind == "P":
                self._out(speech, text, not self._guarded(speech))
                self._guard(speech, text)
            elif kind == "S" and not self._guarded(speech):
                self._out(speech, text, True)
            else:
                self._out(speech, text, False)
        except Exception:
            log.error("could not speak %r", line, exc_info=True)


class Loading:
    """Says what the game is doing while no mod code runs, from the game's log."""

    def __init__(self, speaker, launching):
        self.speaker = speaker
        self.phase = "starting" if launching else None
        self.lastSaid = time.monotonic()

    def _say(self, text):
        self.speaker.say("S\t" + buttons(text))
        self.lastSaid = time.monotonic()

    def heard(self):
        # The mod spoke: Lua is running, so whatever we were waiting on is over.
        self.lastSaid = time.monotonic()
        if self.phase in ("starting", "leaving"):
            self.phase = None

    def line(self, raw):
        if LOADED_MARK in raw:
            self.phase = "ready"
            self._say(LOADED_TEXT)
            return
        i = raw.find(STATE_EXIT)
        if i < 0:
            return
        state = raw[i + len(STATE_EXIT):].strip().rstrip(b".")
        if state == b"LoadingQueueState":
            # The mod has just said "Loading the world..."; from here on Lua is silent.
            self.phase = "loading"
            self.lastSaid = time.monotonic()
        elif state == b"GameLoadingState":
            self.phase = None  # the player pressed to begin; the mod speaks again
        elif state == b"IngameState":
            self.phase = "leaving"
            self._say(LEAVING_TEXT)
        elif state in (b"TISLogoState", b"TermsOfServiceState"):
            if self.phase == "starting":
                self.phase = None

    def tick(self):
        if self.phase is None or time.monotonic() - self.lastSaid < REMIND_S:
            return
        self._say({
            "starting": STILL_STARTING_TEXT,
            "loading": STILL_LOADING_TEXT,
            "ready": STILL_WAITING_TEXT,
            "leaving": STILL_LEAVING_TEXT,
        }[self.phase])


def _linuxGameRunning():
    # Look through /proc for the game: its launcher by name, or the Java process by its main class.
    mine = os.getpid()
    for pid in os.listdir("/proc"):
        if not pid.isdigit() or int(pid) == mine:
            continue
        try:
            with open("/proc/%s/cmdline" % pid, "rb") as f:
                args = f.read().split(b"\0")
        except OSError:
            continue
        if any(LINUX_GAME_CLASS in a for a in args):
            return True
        if args and args[0] and os.path.basename(args[0].decode("utf-8", "replace")) in LINUX_GAME_NAMES:
            return True
    return False


def _gameRunning():
    if not WINDOWS:
        try:
            return _linuxGameRunning()
        except Exception:
            return True
    try:
        out = subprocess.run(
            ["tasklist", "/FI", "IMAGENAME eq " + GAME_EXE, "/NH"],
            capture_output=True, creationflags=subprocess.CREATE_NO_WINDOW, timeout=10,
        ).stdout
        return GAME_EXE.lower().encode() in out.lower()
    except Exception:
        return True


def _alreadyRunning():
    # One bridge at a time, or every line is said twice.
    if not WINDOWS:
        import fcntl
        folder = os.environ.get("XDG_RUNTIME_DIR") or _here()
        try:
            _alreadyRunning.lock = open(os.path.join(folder, "ZomboidAccessBridge.lock"), "w")
            fcntl.flock(_alreadyRunning.lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
            return False
        except BlockingIOError:
            return True
        except OSError:
            return False
    kernel32 = ctypes.windll.kernel32
    _alreadyRunning.mutex = kernel32.CreateMutexW(None, False, "Local\\ZomboidAccessBridge")
    return kernel32.GetLastError() == 183  # ERROR_ALREADY_EXISTS


def useZomboidFolder(argv):
    # The game keeps its folder in %USERPROFILE%\Zomboid unless it was started with -cachedir=<folder>.
    global ZOMBOID, SPEECH_FILE, STATE_FILE, CONSOLE_FILE, OPTIONS_FILE, MOD_STORAGE, SPEECH_FILES, STATE_FILES
    for a in argv:
        if a.lower().startswith("-cachedir="):
            ZOMBOID = os.path.join(a.split("=", 1)[1].strip('"'), "Zomboid")
    SPEECH_FILE = os.path.join(ZOMBOID, "Lua", "ZomboidAccess_speech.txt")
    STATE_FILE = os.path.join(ZOMBOID, "Lua", "ZomboidAccess_voices.txt")
    MOD_STORAGE = os.path.join(ZOMBOID, "mod_storage", "zomboidaccess")
    SPEECH_FILES = [SPEECH_FILE, os.path.join(MOD_STORAGE, "ZomboidAccess_speech.txt")]
    STATE_FILES = [STATE_FILE, os.path.join(MOD_STORAGE, "ZomboidAccess_voices.txt")]
    CONSOLE_FILE = os.path.join(ZOMBOID, "console.txt")
    OPTIONS_FILE = os.path.join(ZOMBOID, "options.ini")


def main(argv):
    useZomboidFolder(argv)
    try:
        logging.basicConfig(
            filename=os.path.join(_here(), "bridge.log"), filemode="w", level=logging.INFO,
            format="%(asctime)s %(levelname)s %(message)s",
        )
    except OSError:
        pass
    log.info("Zomboid Access bridge %s, arguments %r", VERSION, argv)

    if argv[:1] == ["--test"]:
        sp = Speaker()
        sp.say("S\tZomboid Access is speaking through " + (sp.reader.name if sp.reader else "nothing") + ".")
        time.sleep(3)
        return 0

    starting = argv[:1] == ["--game-starting"]
    if starting:
        argv = argv[1:]
    # Steam waits on us: start the game first, so a problem with speech never keeps it from starting.
    try:
        game = startGame(argv) if argv else None
    except OSError:
        log.error("could not start the game", exc_info=True)
        return 1
    if game:
        log.info("started the game, pid %d", game.pid)
    try:
        return speak(game, starting)
    except Exception:
        log.error("the bridge stopped", exc_info=True)
        return game.wait() if game else 1


def startGame(argv):
    if not WINDOWS:
        # The packaged bridge (PyInstaller) points LD_LIBRARY_PATH at its own folder, and a program it starts would
        # inherit that and could load the bridge's libraries. Give the game what Steam gave us.
        env = dict(os.environ)
        if getattr(sys, "frozen", False):
            if "LD_LIBRARY_PATH_ORIG" in env:
                env["LD_LIBRARY_PATH"] = env.pop("LD_LIBRARY_PATH_ORIG")
            else:
                env.pop("LD_LIBRARY_PATH", None)
        return subprocess.Popen(argv, env=env)
    # The packaged bridge points Windows' DLL search at its own folder, and a program it starts inherits that: the game
    # then loaded the bridge's VCRUNTIME140.dll and kept it open. Give the game the normal search.
    # (Then put ours back: the bridge itself still loads Prism from there.)
    kernel32, ours = ctypes.windll.kernel32, ctypes.create_unicode_buffer(1024)
    hadOurs = kernel32.GetDllDirectoryW(1024, ours) > 0
    kernel32.SetDllDirectoryW(None)
    try:
        return subprocess.Popen(argv)
    finally:
        if hadOurs:
            kernel32.SetDllDirectoryW(ours.value)


def speak(game, starting=False):
    if _alreadyRunning():
        log.info("another bridge is already speaking")
        return game.wait() if game else 0

    sp = Speaker()
    sp.writeState()
    speeches = [Tail(path) for path in SPEECH_FILES]  # only one of them is written, depending on the build
    console = Tail(CONSOLE_FILE)
    loading = Loading(sp, launching=game is not None or starting)
    if game or starting:
        sp.say("S\t" + STARTING_TEXT)

    gameGone = threading.Event()

    def watch():
        if game:
            game.wait()
        else:
            # Started on its own: wait for the game to start, then for it to close. Told the game is starting
            # (the watcher saw it), don't wait long: if it isn't there after all, there is nothing to say.
            tries = 0
            while not _gameRunning():
                tries += 1
                if starting and tries > 5:
                    log.info("told the game was starting, but it isn't running")
                    gameGone.set()
                    return
                time.sleep(2)
        # The process Steam started may hand over to another one: wait until no game is left.
        while _gameRunning():
            time.sleep(2)
        gameGone.set()
    threading.Thread(target=watch, daemon=True).start()

    while not gameGone.is_set():
        try:
            sp.refresh()
            for raw in console.read():
                loading.line(raw)
            for speech in speeches:
                if os.path.islink(speech.path):
                    continue  # a link someone made to the other file, which is read anyway: don't say it twice
                for raw in speech.read():
                    loading.heard()
                    sp.say(raw.decode("utf-8", "replace").rstrip("\r"))
            loading.tick()
        except Exception:
            log.error("poll failed", exc_info=True)
        time.sleep(POLL_S)
    log.info("the game has closed")
    # Nothing in these files is needed once the game is gone.
    # A link someone put there by hand is left alone, so nothing is ever removed through it.
    for path in SPEECH_FILES + STATE_FILES:
        try:
            if not os.path.islink(path):
                os.remove(path)
        except OSError:
            pass
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
