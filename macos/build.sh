#!/bin/bash
# FFmpegMCP — native Apple Silicon (arm64) build of FFmpeg + the ffmpeg-mcp server.
#
# Usage:  macos/build.sh [--prefix DIR] [--jobs N] [--no-mcp] [--clean]
#
# Produces (by default) in macos/prefix/bin:
#   ffmpeg, ffprobe   – statically linked against FFmpeg libs, using only Apple system
#                       frameworks/libs (VideoToolbox, AudioToolbox, AVFoundation,
#                       CoreImage, SecureTransport, zlib, bzip2, iconv). LGPL-2.1+.
#   ffmpeg-mcp        – stdio MCP server (Swift), see mcp/README.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
PREFIX="$ROOT/macos/prefix"
BUILD_DIR="$ROOT/macos/_build"
JOBS="$(sysctl -n hw.ncpu 2>/dev/null || echo 8)"
BUILD_MCP=1
CLEAN=0

while [ $# -gt 0 ]; do
  case "$1" in
    --prefix) PREFIX="$2"; shift 2 ;;
    --jobs|-j) JOBS="$2"; shift 2 ;;
    --no-mcp) BUILD_MCP=0; shift ;;
    --clean) CLEAN=1; shift ;;
    -h|--help) sed -n '2,12p' "$0"; exit 0 ;;
    *) echo "unknown option: $1" >&2; exit 2 ;;
  esac
done

if [ "$(uname -s)" != "Darwin" ] || [ "$(uname -m)" != "arm64" ]; then
  echo "This script targets macOS on Apple Silicon (arm64)." >&2
  exit 1
fi
command -v clang >/dev/null || { echo "Install Xcode Command Line Tools: xcode-select --install" >&2; exit 1; }

[ "$CLEAN" = 1 ] && rm -rf "$BUILD_DIR"
mkdir -p "$BUILD_DIR" "$PREFIX"
cd "$BUILD_DIR"

# --disable-autodetect keeps the build reproducible: Homebrew libraries that happen
# to be installed (some GPL) are never picked up silently. Only Apple-provided
# components are enabled explicitly below.
"$ROOT/configure" \
  --prefix="$PREFIX" \
  --arch=arm64 --target-os=darwin --cc=clang \
  --extra-cflags="-mcpu=apple-m1 -mmacosx-version-min=12.0" \
  --extra-ldflags="-mmacosx-version-min=12.0" \
  --extra-libs="-liconv" \
  --extra-version=FFmpegMCP \
  --enable-static --disable-shared \
  --disable-autodetect \
  --enable-pthreads \
  --enable-neon \
  --enable-videotoolbox \
  --enable-audiotoolbox \
  --enable-avfoundation \
  --enable-coreimage \
  --enable-appkit \
  --enable-securetransport \
  --enable-zlib --enable-bzlib --enable-iconv \
  --disable-doc --disable-htmlpages --disable-manpages --disable-podpages --disable-txtpages \
  --disable-debug

make -j"$JOBS"
make install

if [ "$BUILD_MCP" = 1 ]; then
  ( cd "$ROOT/mcp" && swift build -c release --arch arm64 )
  install -m 755 "$(cd "$ROOT/mcp" && swift build -c release --arch arm64 --show-bin-path)/ffmpeg-mcp" "$PREFIX/bin/ffmpeg-mcp"
fi

echo
echo "Done. Binaries in $PREFIX/bin:"
ls -l "$PREFIX/bin"
file "$PREFIX/bin/"*
