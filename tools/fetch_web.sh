#!/usr/bin/env bash
# Put the smabo-web build named in web.lock at assets/web/smabo-web.zip (not
# committed). The app bundles that one file and serves what is inside it.
#
#   tools/fetch_web.sh               download the release zip, check its sha256
#   tools/fetch_web.sh --from DIR    copy a local build instead (smabo-web/dist),
#                                    for trying an unreleased smabo-web
#
# Run it before `flutter build` / `flutter run`. The app serves these files on
# the server's port (http://<phone>:9090/).
set -euo pipefail
cd "$(dirname "$0")/.."
out=assets/web/smabo-web.zip
repo=smabo-smartphone-robot/smabo-web

if [ "${1:-}" = "--from" ]; then
  src="${2:?usage: tools/fetch_web.sh --from DIR}"
  [ -f "$src/index.html" ] || { echo "no index.html in $src" >&2; exit 1; }
  rm -f "$out"; (cd "$src" && zip -qrX - .) > "$out"
  echo "copied $src -> $out (not the version in web.lock)"
  exit 0
fi

version="$(sed -n 's/^version=//p' web.lock)"
want="$(sed -n 's/^sha256=//p' web.lock)"
[ -n "$version" ] || { echo "web.lock has no version" >&2; exit 1; }
zip="smabo-web-$version.zip"
tmp="$(mktemp -d)"; trap 'rm -rf "$tmp"' EXIT
curl -fsSL -o "$tmp/$zip" "https://github.com/$repo/releases/download/v$version/$zip"
got="$( (command -v sha256sum >/dev/null && sha256sum "$tmp/$zip" || shasum -a 256 "$tmp/$zip") | cut -d' ' -f1)"
if [ -z "$want" ]; then
  echo "web.lock has no sha256; this zip's is:"; echo "sha256=$got"; exit 1
fi
[ "$got" = "$want" ] || { echo "sha256 mismatch for $zip: got $got, web.lock says $want" >&2; exit 1; }
unzip -tq "$tmp/$zip" >/dev/null
cp "$tmp/$zip" "$out"
echo "smabo-web $version -> $out"
