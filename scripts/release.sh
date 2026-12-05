#!/bin/sh
# Build the release files into release/. Local only: nothing is tagged, uploaded or published.
set -eu
cd "$(dirname "$0")/.."
if [ -n "$(git status --porcelain --untracked-files=all)" ]; then
  echo "Release packaging requires a clean Git worktree." >&2
  exit 1
fi
swift build -c release
binary=.build/release/apple-fm-acp
version=$("$binary" --version | awk '{print $2}')
archive="apple-fm-acp-$version-macos-arm64.tar.gz"
rm -rf release
mkdir release
COPYFILE_DISABLE=1 tar -czf "release/$archive" -C .build/release apple-fm-acp
cp scripts/install.sh release/install.sh
(cd release && shasum -a 256 "$archive" install.sh > SHA256SUMS)
echo "Release $version written to release/:"
ls -lh release
