#!/bin/sh
set -eu

: "${APELIN_PACKAGE_DIR:?run this through apelin_project_build}"
: "${APELIN_PROJECT_ROOT:?}" "${APELIN_BOOTSTRAP:?}" "${APELIN_ARCHITECTURE:?}"
: "${APELIN_BUILD_ID:?}" "${TMPDIR:?}"
: "${APELIN_PREFIX?}"

stage="$(mktemp -d "${TMPDIR:?}stage.XXXXXX")"
outdir="$(mktemp -d "${TMPDIR:?}out.XXXXXX")"
trap 'rm -rf -- "${stage:?}" "${outdir:?}"' EXIT

srcdir="${APELIN_PROJECT_ROOT}/Sources"
resdir="${APELIN_PROJECT_ROOT}/Resources"

case "${APELIN_BOOTSTRAP}" in
  # roothide devices are arm64e, but many App Store games (e.g. NRC, Unreal
  # Engine) ship as arm64-only and run in arm64 mode, which cannot load an
  # arm64e-only dylib. Build both slices so the tweak reaches arm64 games too.
  roothide) archs="arm64 arm64e"; bootstrap_def="-DAPELIN_BOOTSTRAP_ROOTHIDE=1" ;;
  rootless) archs="arm64 arm64e"; bootstrap_def="-DAPELIN_BOOTSTRAP_ROOTLESS=1" ;;
  *) echo "unknown APELIN_BOOTSTRAP: ${APELIN_BOOTSTRAP}" >&2; exit 1 ;;
esac

# ---- tweak dylib ----
for arch in ${archs}; do
  obj="${outdir}/GameUnmute-${arch}.o"
  clang -c "${srcdir}/GameUnmute.m" -o "${obj}" \
    -arch "${arch}" -fobjc-arc -I"${srcdir}" ${bootstrap_def} \
    -DAPELIN_BUILD_ID="\"${APELIN_BUILD_ID}\""
done

for arch in ${archs}; do
  clang -dynamiclib -o "${outdir}/GameUnmute-${arch}.dylib" "${outdir}/GameUnmute-${arch}.o" \
    -arch "${arch}" \
    -framework Foundation -framework UIKit -framework AVFoundation \
    -Wl,-U,_MSHookMessageEx -Wl,-U,_MSHookFunction \
    -Wl,-install_name,@rpath/GameUnmute.dylib
done

set -- "${outdir}"/GameUnmute-*.dylib
dylib="$1"
if [ $# -gt 1 ]; then
  dylib="${outdir}/GameUnmute.dylib"
  lipo -create "$@" -o "${dylib}"
fi
ldid -S "${dylib}"

# ---- preference bundle ----
for arch in ${archs}; do
  obj="${outdir}/GameUnmutePrefs-${arch}.o"
  clang -c "${srcdir}/GameUnmutePrefs.m" -o "${obj}" \
    -arch "${arch}" -fobjc-arc -I"${srcdir}" ${bootstrap_def}
done

for arch in ${archs}; do
  clang -bundle -o "${outdir}/GameUnmutePrefs-${arch}.bundlebin" "${outdir}/GameUnmutePrefs-${arch}.o" \
    -arch "${arch}" \
    -F "${SDKROOT}/System/Library/PrivateFrameworks" \
    -framework Foundation -framework UIKit -framework CoreGraphics -framework Preferences
done

set -- "${outdir}"/GameUnmutePrefs-*.bundlebin
prefsbin="$1"
if [ $# -gt 1 ]; then
  prefsbin="${outdir}/GameUnmutePrefs.bundlebin"
  lipo -create "$@" -o "${prefsbin}"
fi
ldid -S "${prefsbin}"

# ---- stage layout ----
libdir="${stage}${APELIN_PREFIX}/Library/MobileSubstrate/DynamicLibraries"
mkdir -p "${libdir}"
cp "${dylib}" "${libdir}/GameUnmute.dylib"

cat > "${libdir}/GameUnmute.plist" <<'EOF'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
	<key>Filter</key>
	<dict>
		<key>Classes</key>
		<array>
			<string>UIApplication</string>
		</array>
	</dict>
</dict>
</plist>
EOF

bundle="${stage}${APELIN_PREFIX}/Library/PreferenceBundles/GameUnmutePrefs.bundle"
mkdir -p "${bundle}"
cp "${prefsbin}" "${bundle}/GameUnmutePrefs"
cp "${resdir}/GameUnmutePrefs-Info.plist" "${bundle}/Info.plist"
cp "${resdir}/Root.plist" "${bundle}/Root.plist"
cp "${resdir}/icon.png" "${bundle}/icon.png"
cp "${resdir}/icon@2x.png" "${bundle}/icon@2x.png"
cp "${resdir}/icon@3x.png" "${bundle}/icon@3x.png"

loaderdir="${stage}${APELIN_PREFIX}/Library/PreferenceLoader/Preferences"
mkdir -p "${loaderdir}"
cp "${resdir}/GameUnmutePrefs.plist" "${loaderdir}/GameUnmutePrefs.plist"

mkdir -p "${stage}/DEBIAN"
cat > "${stage}/DEBIAN/control" <<EOF
Package: com.ckbso19.gameunmute
Name: 游戏静音解锁
Version: 1.2.19-beta2
Architecture: ${APELIN_ARCHITECTURE}
Description: 静音开关开启时让游戏音频照常播放（把 Ambient/SoloAmbient 会话改为 Playback）。
Maintainer: ckbso19
Author: ckbso19
Section: Tweaks
Depends: mobilesubstrate, preferenceloader
EOF

dpkg-deb -b --root-owner-group "${stage}" "${APELIN_PACKAGE_DIR}/"
