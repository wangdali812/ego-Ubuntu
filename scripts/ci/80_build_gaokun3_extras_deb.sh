#!/usr/bin/env bash
set -euo pipefail

. "$(dirname "$0")/lib/common_image.sh"

: "${GAOKUN_DIR:?missing GAOKUN_DIR}"
: "${ARTIFACT_DIR:?missing ARTIFACT_DIR}"

DEB_ARCH="${DEB_ARCH:-arm64}"
EXTRAS_VERSION="${EXTRAS_VERSION:-$(date -u +%Y.%m.%d.%H%M)-1}"
WORKDIR="${WORKDIR:-$(mktemp -d)}"
STAGE_DIR="$WORKDIR/gaokun3-extras_${EXTRAS_VERSION}_${DEB_ARCH}"

rm -rf "$STAGE_DIR"
mkdir -p "$STAGE_DIR/DEBIAN" "$ARTIFACT_DIR"

make -C "$GAOKUN_DIR/tools/fingerprint" clean all
make -C "$GAOKUN_DIR/tools/fingerprint" DESTDIR="$STAGE_DIR" install

make -C "$GAOKUN_DIR/tools/audio" clean all
make -C "$GAOKUN_DIR/tools/audio" DESTDIR="$STAGE_DIR" install

gcc -O2 -Wall -Wextra "$GAOKUN_DIR/tools/stylus/gk3pend.c" -lm -o "$WORKDIR/gk3pend"
install -Dm755 "$WORKDIR/gk3pend" "$STAGE_DIR/usr/local/bin/gk3pend"

install_common_image_assets "$STAGE_DIR" "$GAOKUN_DIR"

# Avoid dpkg file conflict with alsa-ucm-conf on /usr/share/alsa/ucm2/Qualcomm/sc8280xp/sc8280xp.conf;
# postinst diverts the distro file and symlinks to our copy under /usr/local/share/gaokun/ucm2/.
if [[ -f "$STAGE_DIR/usr/share/alsa/ucm2/Qualcomm/sc8280xp/sc8280xp.conf" ]]; then
  install -Dm644 "$STAGE_DIR/usr/share/alsa/ucm2/Qualcomm/sc8280xp/sc8280xp.conf" \
    "$STAGE_DIR/usr/local/share/gaokun/ucm2/sc8280xp.conf"
  rm -f "$STAGE_DIR/usr/share/alsa/ucm2/Qualcomm/sc8280xp/sc8280xp.conf"
fi

sed \
  -e "s|@PKGVER@|${EXTRAS_VERSION}|g" \
  -e "s|@ARCH@|${DEB_ARCH}|g" \
  "$GAOKUN_DIR/packaging/deb/gaokun3-extras/DEBIAN/control.in" > "$STAGE_DIR/DEBIAN/control"

install -Dm755 "$GAOKUN_DIR/packaging/deb/gaokun3-extras/DEBIAN/postinst" "$STAGE_DIR/DEBIAN/postinst"
install -Dm755 "$GAOKUN_DIR/packaging/deb/gaokun3-extras/DEBIAN/prerm" "$STAGE_DIR/DEBIAN/prerm"

OUT_DEB="$ARTIFACT_DIR/gaokun3-extras_${EXTRAS_VERSION}_${DEB_ARCH}.deb"
dpkg-deb --build --root-owner-group "$STAGE_DIR" "$OUT_DEB"
echo "Built $OUT_DEB"
