#!/bin/sh
# Install or update apple-fm-acp from the latest GitHub release into ~/.local/bin.
# Usage: install.sh [--archive FILE --checksums FILE]   (the flags install a local build)
set -eu
install_dir=${APPLE_FM_ACP_INSTALL_DIR:-"${HOME:?HOME must be set}/.local/bin"}
archive=
checksums=
while [ "$#" -gt 0 ]; do
  case "$1" in
    --archive) archive=$2; shift 2;;
    --checksums) checksums=$2; shift 2;;
    *) echo "Unknown argument: $1" >&2; exit 2;;
  esac
done
if [ "$(uname -s)" != Darwin ] || [ "$(uname -m)" != arm64 ]; then
  echo "apple-fm-acp requires macOS on Apple silicon." >&2
  exit 1
fi
major=$(/usr/bin/sw_vers -productVersion | cut -d . -f 1)
if [ "$major" -lt 27 ]; then
  echo "apple-fm-acp requires macOS 27 or later (found macOS $major)." >&2
  exit 1
fi
tmp=$(mktemp -d "${TMPDIR:-/tmp}/apple-fm-acp.XXXXXX")
trap 'rm -rf "$tmp"' EXIT HUP INT TERM
if [ -z "$archive" ]; then
  curl -fsSL -H "Accept: application/vnd.github+json" \
    https://api.github.com/repos/StoneHub/apple-fm-acp/releases/latest -o "$tmp/release.json"
  url=$(tr ',' '\n' < "$tmp/release.json" | sed -n 's/.*"browser_download_url"[[:space:]]*:[[:space:]]*"\([^"]*macos-arm64\.tar\.gz\)".*/\1/p' | head -n 1)
  [ -n "$url" ] || { echo "The latest release has no macos-arm64 archive." >&2; exit 1; }
  archive="$tmp/${url##*/}"
  checksums="$tmp/SHA256SUMS"
  curl -fsSL "$url" -o "$archive"
  curl -fsSL "${url%/*}/SHA256SUMS" -o "$checksums"
fi
[ -n "$checksums" ] || { echo "--archive needs --checksums." >&2; exit 2; }
name=$(basename "$archive")
expected=$(awk -v name="$name" '$2 == name { print $1; exit }' "$checksums")
actual=$(shasum -a 256 "$archive" | awk '{print $1}')
[ -n "$expected" ] && [ "$actual" = "$expected" ] || { echo "Checksum verification failed for $name." >&2; exit 1; }
[ "$(tar -tzf "$archive")" = apple-fm-acp ] || { echo "Unexpected archive contents; not installed." >&2; exit 1; }
tar -xzf "$archive" -C "$tmp"
mkdir -p "$install_dir"
# Replace by rename so a running agent keeps its old file until it exits.
cp "$tmp/apple-fm-acp" "$install_dir/.apple-fm-acp.new"
chmod 755 "$install_dir/.apple-fm-acp.new"
mv -f "$install_dir/.apple-fm-acp.new" "$install_dir/apple-fm-acp"
echo "Installed $("$install_dir/apple-fm-acp" --version) to $install_dir/apple-fm-acp"
echo "Model: $("$install_dir/apple-fm-acp" --availability)"
