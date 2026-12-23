#!/usr/bin/env bash
# Install CUETools 2.2.6 plus a console ripper that can submit to CTDB.
#
#   scripts/cueripper/install.sh [DEST]     (default ~/.local/share/cuetools)
#
# Builds CUETools.Ripper.Console.ctdb-submit.exe from the upstream v2.2.6 source
# with ctdb-submit.patch, against the DLLs in the official release zip. A Wine
# prefix in DEST/wineprefix is left alone if present; creating one, with
# dosdevices/d:: linked to the CD drive, is a separate step (see the runbook).
set -euo pipefail

here=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
dest=${1:-$HOME/.local/share/cuetools}
zip_sha=103b209502935c911f2162a5babfb21550476413aee13d88187e39783a2a2e32
commit=4ddf769ce6d9ff850165f2468c8b58c1718844da
app=$dest/app/CUETools_2.2.6

mkdir -p "$dest/app"
if ! echo "$zip_sha  $dest/CUETools_2.2.6.zip" | sha256sum -c --quiet 2>/dev/null; then
  curl -fsSL -o "$dest/CUETools_2.2.6.zip" \
    https://github.com/gchudov/cuetools.net/releases/download/v2.2.6/CUETools_2.2.6.zip
  echo "$zip_sha  $dest/CUETools_2.2.6.zip" | sha256sum -c
fi
[[ -d $app ]] || nix shell nixpkgs#unzip -c unzip -q "$dest/CUETools_2.2.6.zip" -d "$dest/app"

work=$(mktemp -d)
trap 'rm -rf -- "$work"' EXIT
git clone -q --depth 1 --branch v2.2.6 --filter=blob:none --sparse \
  https://github.com/gchudov/cuetools.net "$work/src" 2>/dev/null
[[ $(git -C "$work/src" rev-parse HEAD) == "$commit" ]]
git -C "$work/src" sparse-checkout set CUETools.Ripper.Console
git -C "$work/src" apply "$here/ctdb-submit.patch"

refs=()
for d in CUETools.{AccurateRip,CDImage,Codecs,CTDB,CTDB.Types,Parity,Ripper} \
  plugins/{CUETools.Ripper.SCSI,Bwg.Scsi,Bwg.Logging,Bwg.Hardware}; do
  refs+=("-r:$app/$d.dll")
done
exe=$app/CUETools.Ripper.Console.ctdb-submit.exe
nix shell nixpkgs#mono -c mcs -unsafe -optimize -platform:x86 -out:"$exe" \
  "${refs[@]}" "$work/src/CUETools.Ripper.Console/Program.cs"
cp "$app/CUETools.Ripper.Console.exe.config" "$exe.config"
echo "$exe"
