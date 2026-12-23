#!/usr/bin/env bash
# Builds the Linux release: dist/Zomboid-Access-<version>-linux.tar.gz, to attach to the GitHub release beside the .zip.
#   Zomboid-Access/install_linux.sh           install, update, uninstall
#   Zomboid-Access/README.txt, LICENSE
#   Zomboid-Access/files/mods/ZomboidAccess   the mod
#   Zomboid-Access/files/ZomboidAccessBridge  the speech bridge (Linux build)
# Run from anywhere: bash installer/build_release_linux.sh
set -euo pipefail
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
root="$(dirname "$here")"
version="$(sed -n 's/^modversion=//p' "$root/mod/ZomboidAccess/42/mod.info" | tr -d '\r')"

bash "$root/bridge/build_linux.sh"

dist="$root/dist"
stage="$dist/Zomboid-Access"
rm -rf "$stage"
mkdir -p "$stage/files/mods"
cp "$here/install_linux.sh" "$stage/"
cp "$root/README.md" "$stage/README.txt"
cp "$root/LICENSE" "$stage/"
cp -r "$root/mod/ZomboidAccess" "$stage/files/mods/ZomboidAccess"
cp -r "$here/files/ZomboidAccessBridge" "$stage/files/ZomboidAccessBridge"
# never ship what a test run of the bridge left next to it
rm -f "$stage/files/ZomboidAccessBridge/voices.json" "$stage/files/ZomboidAccessBridge/bridge.log"
chmod +x "$stage/install_linux.sh" "$stage/files/ZomboidAccessBridge/ZomboidAccessBridge"

tarball="$dist/Zomboid-Access-$version-linux.tar.gz"
rm -f "$tarball"
tar -C "$dist" -czf "$tarball" Zomboid-Access
echo "Built $tarball"
