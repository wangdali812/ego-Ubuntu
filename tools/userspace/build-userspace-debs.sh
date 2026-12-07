#!/usr/bin/env bash
# Build patched Ubuntu 26.04 userspace DEBs:
#   - libcamera: SoftISP/camera fixes
#   - mesa: Turnip Vulkan fixes
#   - hexagonrpcd: strip trailing CR in SLPI FastRPC path segments
#   - libssc: built from upstream with TCS3701 streaming ambient_light + SLPI settle retry patches
#   - iio-sensor-proxy: rebuilt with -Dssc-support=enabled against patched libssc
#   - sensors: convenience target (hexagonrpcd + libssc + iio-sensor-proxy)
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
GAOKUN_DIR="${GAOKUN_DIR:-$(cd "$SCRIPT_DIR/../.." && pwd)}"
TARGET="${1:-all}"
OUT_DIR="${OUT_DIR:-$PWD/userspace-debs}"
BUILD_ROOT="${BUILD_ROOT:-$(mktemp -d)}"
VERSION_SUFFIX="${VERSION_SUFFIX:-+gaokun31}"
LIBSSC_REPO="${LIBSSC_REPO:-https://codeberg.org/DylanVanAssche/libssc.git}"
LIBSSC_REF="${LIBSSC_REF:-main}"
DEB_ARCH="${DEB_ARCH:-$(dpkg --print-architecture)}"
MULTIARCH="${MULTIARCH:-$(dpkg-architecture -qDEB_HOST_MULTIARCH 2>/dev/null || echo aarch64-linux-gnu)}"

cleanup() {
  rm -rf "$BUILD_ROOT"
}
trap cleanup EXIT

ensure_deb_src() {
  if grep -Eqs '^[[:space:]]*deb-src[[:space:]]' /etc/apt/sources.list /etc/apt/sources.list.d/*.list 2>/dev/null ||
     grep -Eqs '^[[:space:]]*Types:[[:space:]]*(deb[[:space:]]+deb-src|deb-src([[:space:]]+deb)?)[[:space:]]*$' /etc/apt/sources.list.d/*.sources 2>/dev/null; then
    return 0
  fi

  local updated=0 f
  local tmp_src="/etc/apt/sources.list.d/gaokun3-deb-src.sources"
  : > "$tmp_src"
  for f in /etc/apt/sources.list.d/*.sources; do
    [[ -f "$f" && "$f" != "$tmp_src" ]] || continue
    if grep -Eqs '^[[:space:]]*Types:[[:space:]]*deb[[:space:]]*$' "$f"; then
      sed -E 's/^[[:space:]]*Types:[[:space:]]*deb[[:space:]]*$/Types: deb-src/' "$f" >> "$tmp_src"
      printf '\n' >> "$tmp_src"
      updated=1
    fi
  done
  [[ "$updated" -eq 1 ]] || rm -f "$tmp_src"

  if [[ "$updated" -eq 0 ]]; then
    local tmp_list="/etc/apt/sources.list.d/gaokun3-deb-src.list"
    : > "$tmp_list"
    for f in /etc/apt/sources.list /etc/apt/sources.list.d/*.list; do
      [[ -f "$f" && "$f" != "$tmp_list" ]] || continue
      if grep -Eqs '^[[:space:]]*deb[[:space:]]' "$f"; then
        sed -n -E 's/^[[:space:]]*deb([[:space:]]+\[[^]]*\])?[[:space:]]+/deb-src\1 /p' "$f" >> "$tmp_list"
        updated=1
      fi
    done
    [[ "$updated" -eq 1 ]] || rm -f "$tmp_list"
  fi

  if [[ "$updated" -eq 1 ]]; then
    apt-get update
  fi
}

apply_patch_series() {
  local src_dir="$1"
  local patch_dir="$2"
  local mode="${3:-generic}"
  local report_file="$4"
  local p base work_patch applied=0 upstream=0 skipped=0

  : > "$report_file"
  for p in "$patch_dir"/*.patch; do
    [[ -f "$p" ]] || continue
    base="$(basename "$p")"
    if [[ "$mode" == "libcamera" ]]; then
      case "$base" in
        0001-base-thread-use-sched_setaffinity-on-bionic.patch|0003-ipa-manager-allow-trusting-unsigned-ipa.patch)
          echo "==> Skipping Android-only $base"
          echo "SKIPPED_ANDROID: $base" >> "$report_file"
          continue
          ;;
      esac
    fi

    work_patch="$p"
    if [[ "$mode" == "libcamera" ]] && grep -q "src/ipa/softisp/" "$p"; then
      if [[ ! -d "$src_dir/src/ipa/softisp" && -d "$src_dir/src/ipa/simple" ]]; then
        work_patch="$BUILD_ROOT/${base}.simple.patch"
        sed 's|src/ipa/softisp/|src/ipa/simple/|g' "$p" > "$work_patch"
      fi
    fi

    if patch -d "$src_dir" -p1 -F0 --dry-run -s -N < "$work_patch" >/dev/null 2>&1; then
      echo "==> Applying $base"
      patch -d "$src_dir" -p1 -F0 -N < "$work_patch"
      echo "APPLIED: $base" >> "$report_file"
      applied=$((applied + 1))
    elif patch -d "$src_dir" -p1 -F0 --dry-run -s -R < "$work_patch" >/dev/null 2>&1; then
      echo "==> Skipping already-upstream $base"
      echo "UPSTREAM: $base" >> "$report_file"
      upstream=$((upstream + 1))
    else
      echo "WARNING: $base did not apply cleanly to $src_dir." >&2
      echo "CONFLICT_SKIPPED: $base" >> "$report_file"
      skipped=$((skipped + 1))
      if [[ "${STRICT_PATCHES:-0}" == "1" ]]; then
        return 1
      fi
    fi
  done

  echo "==> Patch summary ($mode): applied=$applied upstream=$upstream skipped=$skipped"
  if (( applied == 0 && upstream == 0 )); then
    echo "ERROR: zero patches from $patch_dir applied or matched upstream." >&2
    return 1
  fi
}

bump_changelog() {
  local src_dir="$1"
  local note="$2"
  if command -v dch >/dev/null 2>&1; then
    local codename
    codename="$(dpkg-parsechangelog -l "$src_dir/debian/changelog" -S Distribution 2>/dev/null || echo "resolute")"
    (
      cd "$src_dir"
      DEBFULLNAME="gaokun3-ubuntu" DEBEMAIL="noreply@users.noreply.github.com" \
        dch --force-distribution -l "$VERSION_SUFFIX" -D "$codename" "$note"
    )
  fi
}

collect_runtime_debs() {
  local src_pkg="$1"
  local pkg_work="$2"
  local f base

  for f in "$pkg_work"/*.deb; do
    [[ -f "$f" ]] || continue
    base="$(basename "$f")"
    case "$base" in
      *-dbgsym_*|*-dbg_*|*-dev_*|*-doc_*|*-common-dev_*) continue ;;
    esac
    if [[ "$src_pkg" == "mesa" ]]; then
      case "$base" in
        mesa-vulkan-drivers_*) cp -a "$f" "$OUT_DIR/" ;;
      esac
    elif [[ "$src_pkg" == "libcamera" ]]; then
      case "$base" in
        libcamera0*|libcamera-ipa_*|gstreamer1.0-libcamera_*|libcamera-tools_*|libcamera-v4l2_*)
          cp -a "$f" "$OUT_DIR/"
          ;;
      esac
    elif [[ "$src_pkg" == "libssc" ]]; then
      case "$base" in
        libssc[0-9]*_*|libssc-tools_*) cp -a "$f" "$OUT_DIR/" ;;
      esac
    elif [[ "$src_pkg" == "hexagonrpcd" ]]; then
      case "$base" in
        hexagonrpcd_*|libhexagonrpc*) cp -a "$f" "$OUT_DIR/" ;;
      esac
    elif [[ "$src_pkg" == "iio-sensor-proxy" ]]; then
      case "$base" in
        iio-sensor-proxy_*) cp -a "$f" "$OUT_DIR/" ;;
      esac
    else
      cp -a "$f" "$OUT_DIR/"
    fi
  done
}

build_pkg() {
  local src_pkg="$1"
  local patch_dir="$2"
  local mode="$3"
  local pkg_work="$BUILD_ROOT/$src_pkg"
  local src_dir

  mkdir -p "$pkg_work" "$OUT_DIR"
  echo "==> Installing build dependencies for $src_pkg"
  DEBIAN_FRONTEND=noninteractive apt-get build-dep -y "$src_pkg"
  apt-get clean
  (
    cd "$pkg_work"
    apt-get source "$src_pkg"
  )
  src_dir="$(find "$pkg_work" -mindepth 1 -maxdepth 1 -type d | head -n 1)"
  [[ -n "$src_dir" ]] || { echo "Missing unpacked source for $src_pkg" >&2; return 1; }

  if [[ -n "$patch_dir" && -d "$patch_dir" ]]; then
    apply_patch_series "$src_dir" "$patch_dir" "$mode" "$OUT_DIR/${src_pkg}-patches.txt"
  fi
  bump_changelog "$src_dir" "Apply gaokun3 $src_pkg patches"

  (
    cd "$src_dir"
    DEB_BUILD_OPTIONS="nocheck parallel=$(nproc)" dpkg-buildpackage -b -uc -us
  )
  collect_runtime_debs "$src_pkg" "$pkg_work"
  rm -rf "$pkg_work"
  echo "==> Collected runtime DEBs for $src_pkg in $OUT_DIR"
}

build_libssc() {
  local pkg_work="$BUILD_ROOT/libssc"
  local src_dir="$pkg_work/src"
  local stage="$pkg_work/stage"
  local dev_out="$BUILD_ROOT/libssc-debs"
  local upstream_ver pkg_ver

  mkdir -p "$pkg_work" "$dev_out" "$OUT_DIR"
  echo "==> Installing build dependencies for libssc"
  DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends \
    git ca-certificates meson ninja-build pkg-config \
    libglib2.0-dev libqmi-glib-dev libprotobuf-c-dev protobuf-c-compiler protobuf-compiler python3-dev

  echo "==> Cloning libssc ($LIBSSC_REF) from $LIBSSC_REPO"
  git clone --depth 1 --branch "$LIBSSC_REF" "$LIBSSC_REPO" "$src_dir"

  if [[ -d "$GAOKUN_DIR/patches/userspace/libssc" ]]; then
    apply_patch_series "$src_dir" "$GAOKUN_DIR/patches/userspace/libssc" libssc "$OUT_DIR/libssc-patches.txt"
  fi

  upstream_ver="$(sed -n "s/^[[:space:]]*version[[:space:]]*:[[:space:]]*'\([^']*\)'.*/\1/p" "$src_dir/meson.build" | head -n 1)"
  upstream_ver="${upstream_ver:-0.4.0}"
  pkg_ver="${upstream_ver}${VERSION_SUFFIX}"

  meson setup "$pkg_work/build" "$src_dir" \
    --prefix=/usr \
    --libdir="lib/${MULTIARCH}" \
    -Dbuildtype=release
  ninja -C "$pkg_work/build" -j"$(nproc)"
  DESTDIR="$stage" ninja -C "$pkg_work/build" install

  # Package libssc0 (runtime shared library)
  local rt_dir="$pkg_work/pkg-libssc0"
  mkdir -p "$rt_dir/DEBIAN" "$rt_dir/usr/lib/${MULTIARCH}"
  cp -a "$stage/usr/lib/${MULTIARCH}/libssc.so."* "$rt_dir/usr/lib/${MULTIARCH}/"
  cat > "$rt_dir/DEBIAN/control" <<EOF
Package: libssc0
Version: ${pkg_ver}
Architecture: ${DEB_ARCH}
Maintainer: gaokun3-ubuntu <noreply@users.noreply.github.com>
Depends: libc6, libglib2.0-0t64 | libglib2.0-0, libqmi-glib5, libprotobuf-c1
Section: libs
Priority: optional
Description: Qualcomm Sensor Core (SSC) client library (gaokun3 patched)
 Includes TCS3701 streaming ambient_light SUID selection and SLPI discovery
 settle retries for Huawei MateBook E Go (gaokun3).
EOF
  local so_file so_ver
  so_file="$(basename "$(find "$rt_dir/usr/lib/${MULTIARCH}" -maxdepth 1 -name 'libssc.so.*' | sort | head -n 1)")"
  so_ver="${so_file#libssc.so.}"
  so_ver="${so_ver%%.*}"
  printf 'libssc %s libssc0 (>= %s)\n' "${so_ver:-2}" "${pkg_ver}" > "$rt_dir/DEBIAN/shlibs"
  printf 'activate-noawait ldconfig\n' > "$rt_dir/DEBIAN/triggers"
  dpkg-deb --build --root-owner-group "$rt_dir" "$dev_out/libssc0_${pkg_ver}_${DEB_ARCH}.deb"

  # Package libssc-dev (headers + .so + pkg-config for iio-sensor-proxy build)
  local dv_dir="$pkg_work/pkg-libssc-dev"
  mkdir -p "$dv_dir/DEBIAN" "$dv_dir/usr/lib/${MULTIARCH}"
  cp -a "$stage/usr/include" "$dv_dir/usr/"
  cp -a "$stage/usr/lib/${MULTIARCH}/libssc.so" "$dv_dir/usr/lib/${MULTIARCH}/"
  if [[ -d "$stage/usr/lib/${MULTIARCH}/pkgconfig" ]]; then
    cp -a "$stage/usr/lib/${MULTIARCH}/pkgconfig" "$dv_dir/usr/lib/${MULTIARCH}/"
  fi
  cat > "$dv_dir/DEBIAN/control" <<EOF
Package: libssc-dev
Version: ${pkg_ver}
Architecture: ${DEB_ARCH}
Maintainer: gaokun3-ubuntu <noreply@users.noreply.github.com>
Depends: libssc0 (= ${pkg_ver}), libglib2.0-dev, libqmi-glib-dev, libprotobuf-c-dev
Section: libdevel
Priority: optional
Description: Qualcomm Sensor Core (SSC) client library development files (gaokun3 patched)
EOF
  dpkg-deb --build --root-owner-group "$dv_dir" "$dev_out/libssc-dev_${pkg_ver}_${DEB_ARCH}.deb"

  # Package libssc-tools (ssccli diagnostic tool)
  if [[ -x "$stage/usr/bin/ssccli" ]]; then
    local tl_dir="$pkg_work/pkg-libssc-tools"
    mkdir -p "$tl_dir/DEBIAN" "$tl_dir/usr/bin"
    cp -a "$stage/usr/bin/ssccli" "$tl_dir/usr/bin/"
    cat > "$tl_dir/DEBIAN/control" <<EOF
Package: libssc-tools
Version: ${pkg_ver}
Architecture: ${DEB_ARCH}
Maintainer: gaokun3-ubuntu <noreply@users.noreply.github.com>
Depends: libssc0 (= ${pkg_ver}), libc6, libglib2.0-0t64 | libglib2.0-0
Section: utils
Priority: optional
Description: Qualcomm Sensor Core (SSC) CLI diagnostic tool (ssccli)
EOF
    dpkg-deb --build --root-owner-group "$tl_dir" "$dev_out/libssc-tools_${pkg_ver}_${DEB_ARCH}.deb"
  fi

  cp -a "$dev_out"/libssc0_*.deb "$OUT_DIR/"
  if compgen -G "$dev_out/libssc-tools_*.deb" >/dev/null; then
    cp -a "$dev_out"/libssc-tools_*.deb "$OUT_DIR/"
  fi
  echo "==> Collected runtime DEBs for libssc in $OUT_DIR"
}

build_iio_sensor_proxy() {
  local pkg_work="$BUILD_ROOT/iio-sensor-proxy"
  local src_dir="$pkg_work/src"
  local stage="$pkg_work/stage"
  local upstream_ver pkg_ver proxy_bin
  local iio_repo="${IIO_SENSOR_PROXY_REPO:-https://gitlab.freedesktop.org/hadess/iio-sensor-proxy.git}"
  local iio_ref="${IIO_SENSOR_PROXY_REF:-master}"

  mkdir -p "$pkg_work" "$OUT_DIR"

  if ! pkg-config --exists libssc 2>/dev/null; then
    if ! compgen -G "$BUILD_ROOT/libssc-debs/libssc-dev_*.deb" >/dev/null; then
      build_libssc
    fi
    dpkg -i "$BUILD_ROOT"/libssc-debs/libssc0_*.deb "$BUILD_ROOT"/libssc-debs/libssc-dev_*.deb
  fi

  echo "==> Installing build dependencies for iio-sensor-proxy 3.9+"
  DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends \
    git ca-certificates meson ninja-build pkg-config \
    libglib2.0-dev libgudev-1.0-dev libpolkit-gobject-1-dev systemd udev

  echo "==> Cloning iio-sensor-proxy ($iio_ref) from $iio_repo"
  git clone --depth 1 --branch "$iio_ref" "$iio_repo" "$src_dir"

  if [[ -d "$GAOKUN_DIR/patches/userspace/iio-sensor-proxy" ]]; then
    apply_patch_series "$src_dir" "$GAOKUN_DIR/patches/userspace/iio-sensor-proxy" iio-sensor-proxy "$OUT_DIR/iio-sensor-proxy-patches.txt"
  fi

  upstream_ver="$(sed -n "s/^[[:space:]]*version[[:space:]]*:[[:space:]]*'\([^']*\)'.*/\1/p" "$src_dir/meson.build" | head -n 1)"
  upstream_ver="${upstream_ver:-3.9}"
  pkg_ver="${upstream_ver}${VERSION_SUFFIX}"

  meson setup "$pkg_work/build" "$src_dir" \
    --prefix=/usr \
    --libexecdir=/usr/libexec \
    -Dudevrulesdir=/usr/lib/udev/rules.d \
    -Dsystemdsystemunitdir=/usr/lib/systemd/system \
    -Dssc-support=enabled \
    -Dtests=false \
    -Dgtk-tests=false \
    -Dgtk_doc=false
  ninja -C "$pkg_work/build" -j"$(nproc)"
  DESTDIR="$stage" ninja -C "$pkg_work/build" install

  proxy_bin="$(find "$stage" -type f -name 'iio-sensor-proxy' | head -n 1)"
  [[ -n "$proxy_bin" ]] || { echo "ERROR: built iio-sensor-proxy binary not found" >&2; return 1; }
  if ! readelf -d "$proxy_bin" | grep -q 'libssc'; then
    echo "ERROR: Built iio-sensor-proxy is NOT linked against libssc!" >&2
    return 1
  fi

  mkdir -p "$stage/DEBIAN"
  cat > "$stage/DEBIAN/control" <<'CTLEOF'
Package: iio-sensor-proxy
Version: __PKGVER__
Architecture: __ARCH__
Maintainer: gaokun3-ubuntu <noreply@users.noreply.github.com>
Depends: libssc0, libc6, libglib2.0-0t64 | libglib2.0-0, libgudev-1.0-0, libpolkit-gobject-1-0
Section: utils
Priority: optional
Description: IIO sensors to D-Bus proxy (gaokun3 build with Qualcomm SSC support)
 Built from upstream 3.9+ with -Dssc-support=enabled against patched libssc.
CTLEOF
  sed -i -e "s|__PKGVER__|${pkg_ver}|g" -e "s|__ARCH__|${DEB_ARCH}|g" "$stage/DEBIAN/control"

  cat > "$stage/DEBIAN/postinst" <<'POSTEOF'
#!/bin/sh
set -e
if command -v udevadm >/dev/null 2>&1; then
  udevadm control --reload-rules >/dev/null 2>&1 || true
fi
if command -v systemctl >/dev/null 2>&1; then
  systemctl daemon-reload >/dev/null 2>&1 || true
fi
POSTEOF
  chmod 0755 "$stage/DEBIAN/postinst"

  dpkg-deb --build --root-owner-group "$stage" "$OUT_DIR/iio-sensor-proxy_${pkg_ver}_${DEB_ARCH}.deb"
  rm -rf "$pkg_work"
  echo "==> Collected runtime DEB for iio-sensor-proxy (${pkg_ver}) in $OUT_DIR"
}
if [[ "$(id -u)" -ne 0 ]]; then
  echo "Run as root (sudo $0 $TARGET)" >&2
  exit 1
fi

export DEBIAN_FRONTEND=noninteractive
apt-get update
apt-get install -y dpkg-dev devscripts build-essential patch
ensure_deb_src

case "$TARGET" in
  libcamera)
    build_pkg libcamera "$GAOKUN_DIR/patches/userspace/libcamera" libcamera
    ;;
  mesa)
    build_pkg mesa "$GAOKUN_DIR/patches/userspace/mesa" mesa
    ;;
  hexagonrpcd)
    build_pkg hexagonrpcd "$GAOKUN_DIR/patches/userspace/hexagonrpcd" hexagonrpcd
    ;;
  libssc)
    build_libssc
    ;;
  iio-sensor-proxy)
    build_iio_sensor_proxy
    ;;
  sensors)
    build_pkg hexagonrpcd "$GAOKUN_DIR/patches/userspace/hexagonrpcd" hexagonrpcd
    build_libssc
    build_iio_sensor_proxy
    ;;
  all)
    build_pkg libcamera "$GAOKUN_DIR/patches/userspace/libcamera" libcamera
    build_pkg mesa "$GAOKUN_DIR/patches/userspace/mesa" mesa
    build_pkg hexagonrpcd "$GAOKUN_DIR/patches/userspace/hexagonrpcd" hexagonrpcd
    build_libssc
    build_iio_sensor_proxy
    ;;
  *)
    echo "Usage: $0 [libcamera|mesa|hexagonrpcd|libssc|iio-sensor-proxy|sensors|all]" >&2
    exit 1
    ;;
esac

echo "Install built packages on target system with:"
echo "  sudo apt install -y $OUT_DIR/*.deb"
