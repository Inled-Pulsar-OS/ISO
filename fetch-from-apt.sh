#!/bin/bash
# Extracts one file from a package published at apt.inled.es (used by CI, where there is no PKG checkout).
# Usage: fetch-from-apt.sh <package> <branch> <path-inside-package (e.g. usr/share/x/y.jpg)> <destination>
set -euo pipefail
pkg="$1"; branch="${2:-stable}"; inner="${3#/}"; dest="$4"
# apt.inled.es sits behind Cloudflare, which answers a "Just a moment..." challenge (403) to plain
# curl requests coming from datacenter IPs (GitHub runners) and only lets apt's own User-Agent through.
UA="${APT_FETCH_UA:-Debian APT-HTTP/1.3 (2.6.1)}"
fetch() { curl -fsSL --retry 3 -A "$UA" "$@"; }
tmp="$(mktemp -d)"; trap 'rm -rf "$tmp"' EXIT
fn=""
for arch in all amd64; do
    fn="$(fetch "https://apt.inled.es/dists/$branch/main/binary-$arch/Packages" \
        | awk -v p="$pkg" '$0=="Package: "p{f=1} f&&/^Filename:/{print $2; exit} /^$/{f=0}')" || true
    [ -n "$fn" ] && break
done
[ -n "$fn" ] || { echo "fetch-from-apt: $pkg not found in $branch" >&2; exit 1; }
fetch -o "$tmp/pkg.deb" "https://apt.inled.es/$fn"
(cd "$tmp" && ar x pkg.deb && tar -xf data.tar.* "./$inner" 2>/dev/null || tar -xf data.tar.* "$inner")
install -Dm644 "$tmp/$inner" "$dest"
