#!/usr/bin/env bash
# Builds the bridge for Linux (and SteamOS) as a folder: ZomboidAccessBridge and _internal, into
# installer/files/ZomboidAccessBridge, like bridge/build.ps1 does on Windows.
# Needs Python 3.10 or later with venv. Build on a system with glibc 2.34 or older than the one players run
# (Prism's Linux wheels need glibc 2.34; SteamOS 3.5 and later have newer).
# Run from anywhere: bash bridge/build_linux.sh
set -euo pipefail
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
venv="$here/.venv-linux"
work="$here/build"
out="$(dirname "$here")/installer/files"

[ -d "$venv" ] || python3 -m venv "$venv"
"$venv/bin/python" -m pip install -q -r "$here/requirements.txt"
# prismatoid finds its native module in prism/_native at run time, which PyInstaller doesn't follow:
# put the module and libprism.so straight into the bundled prism package, as build.ps1 does with the .pyd and .dll.
native="$("$venv/bin/python" -c 'import os, prism; print(os.path.join(os.path.dirname(prism.__file__), "_native"))')"
cffi="$(ls "$native"/_prism_cffi*.so | head -n 1)"
"$venv/bin/pyinstaller" --noconfirm --onedir --name ZomboidAccessBridge \
    --collect-all prism --hidden-import _cffi_backend \
    --add-binary "$cffi:prism" --add-binary "$native/libprism.so:prism" \
    --distpath "$out" --workpath "$work" --specpath "$work" \
    "$here/zomboid_access_bridge.py"
echo "Built $out/ZomboidAccessBridge"
