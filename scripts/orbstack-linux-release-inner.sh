#!/usr/bin/env bash
# Native guest with the release toolchain, Python 3.11+, protoc and SQLite headers.
set -euo pipefail

platform="${1:?platform}"
out_name="${2:?out archive basename}"
repo_root="${3:?repo root on shared mount}"
if [[ "$(getconf GNU_LIBC_VERSION)" != "glibc 2.31" ]]; then
  echo "error: the release guest must use glibc 2.31" >&2
  exit 1
fi
case "$platform" in
  linux|linux-arm64) ;;
  *) echo "unsupported Linux platform" >&2; exit 2 ;;
esac
cd "$repo_root"
export CARGO_TARGET_DIR="$HOME/aster-cli-release-${platform}"
export CARGO_INCREMENTAL=0
mkdir -p "$CARGO_TARGET_DIR"
work="$(mktemp -d "$CARGO_TARGET_DIR/run-XXXXXXXX")"
trap 'rm -rf -- "$work"' EXIT
pair="$work/pair"
archive="$work/release.tar.gz"
env -u GROK_VERSION python3 scripts/kact/release_cli.py "$platform" --pair "$pair" --profile release-dist
bash scripts/package-aster-cli.sh "$platform" "$pair/bin" "$archive"
python3 scripts/kact/release_cli.py "$platform" --pair "$pair" --archive "$archive"
cp -f "$archive" "dist/$out_name"
