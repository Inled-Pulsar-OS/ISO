#!/bin/bash
# Extracts one file from a package published at apt.inled.es (used by CI, where there is no PKG checkout).
# Usage: fetch-from-apt.sh <package> <branch> <path-inside-package (e.g. usr/share/x/y.jpg)> <destination>
set -euo pipefail
pkg="$1"; branch="${2:-stable}"; inner="${3#/}"; dest="$4"
tmp="$(mktemp -d)"; trap 'rm -rf "$tmp"' EXIT
fn=""
for arch in all amd64; do
    fn="$(curl -fsSL --retry 3 "https://apt.inled.es/dists/$branch/main/binary-$arch/Packages" 2>/dev/null \
        | awk -v p="$pkg" '$0=="Package: "p{f=1} f&&/^Filename:/{print $2; exit} /^$/{f=0}')" || true
    [ -n "$fn" ] && break
done
[ -n "$fn" ] || { echo "fetch-from-apt: $pkg not found in $branch" >&2; exit 1; }
curl -fsSL --retry 3 -o "$tmp/pkg.deb" "https://apt.inled.es/$fn"
(cd "$tmp" && ar x pkg.deb && tar -xf data.tar.* "./$inner" 2>/dev/null || tar -xf data.tar.* "$inner")
install -Dm644 "$tmp/$inner" "$dest"
