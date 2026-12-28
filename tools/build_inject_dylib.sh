#!/bin/sh
# Build the standalone injection dylib (no Settings pane, always enabled).
# Output: dist/GameUnmute-inject.dylib (arm64 + arm64e, min iOS 12.0).
# Run from anywhere with the Apelin toolchain on PATH (SDKROOT set).
#
# Decoupled from the Settings bundle: this script compiles ONLY the audio tweak
# (Sources/GameUnmute.m + Sources/ApelinBootstrap.h) with -DGM_STANDALONE=1.
# Changes to Sources/GameUnmutePrefs.m or Resources/ never require rebuilding
# it. If the audio source is unchanged since the last run, the existing dylib
# is kept as-is (pass --force or a new build id to rebuild).
set -eu

root="${APELIN_PROJECT_ROOT:-$(cd "$(dirname "$0")/.." && pwd)}"
srcdir="${root}/Sources"
out="${root}/dist"
mkdir -p "${out}"
target="${out}/GameUnmute-inject.dylib"
stamp="${out}/.inject-buildid"

force=0
if [ "${1:-}" = "--force" ]; then
  force=1
  shift
fi
build_id="${1:-${GM_BUILD_ID:-inject-1.2.14-tf}}"

if [ "${force}" -eq 0 ] && [ -f "${target}" ]; then
  prev_id=""
  [ -f "${stamp}" ] && prev_id="$(cat "${stamp}")"
  newer=0
  for src in "${srcdir}/GameUnmute.m" "${srcdir}/ApelinBootstrap.h" "$0"; do
    if [ -e "${src}" ] && [ "${src}" -nt "${target}" ]; then newer=1; fi
  done
  if [ "${newer}" -eq 0 ] && [ "${prev_id}" = "${build_id}" ]; then
    echo "up-to-date ${target} (${build_id})"
    exit 0
  fi
fi

work="$(mktemp -d "${TMPDIR:-/tmp}/gminject.XXXXXX")"
trap 'rm -rf -- "${work:?}"' EXIT

for arch in arm64 arm64e; do
  clang -c "${srcdir}/GameUnmute.m" -o "${work}/GameUnmute-${arch}.o" \
    -arch "${arch}" -miphoneos-version-min=12.0 -fobjc-arc -I"${srcdir}" \
    -Os -Wall \
    -DAPELIN_BOOTSTRAP_ROOTLESS=1 -DGM_STANDALONE=1 \
    -DAPELIN_BUILD_ID="\"${build_id}\""
done

for arch in arm64 arm64e; do
  clang -dynamiclib -o "${work}/GameUnmute-${arch}.dylib" "${work}/GameUnmute-${arch}.o" \
    -arch "${arch}" -miphoneos-version-min=12.0 \
    -framework Foundation -framework UIKit -framework AVFoundation \
    -Wl,-dead_strip -Wl,-x -Wl,-install_name,@rpath/GameUnmute.dylib
done

lipo -create "${work}/GameUnmute-arm64.dylib" "${work}/GameUnmute-arm64e.dylib" \
  -o "${target}"
ldid -S "${target}"
printf '%s' "${build_id}" > "${stamp}"
echo "built ${target} (${build_id})"
