#!/usr/bin/env bash
# Build patched Ubuntu 26.04 userspace DEBs (libcamera SoftISP/camera fixes,
# mesa-vulkan-drivers Turnip fixes, and optional libssc ambient_light fix)
# from Ubuntu apt sources + patches/userspace/*.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
GAOKUN_DIR="${GAOKUN_DIR:-$(cd "$SCRIPT_DIR/../.." && pwd)}"
TARGET="${1:-all}"
OUT_DIR="${OUT_DIR:-$PWD/userspace-debs}"
BUILD_ROOT="${BUILD_ROOT:-$(mktemp -d)}"
VERSION_SUFFIX="${VERSION_SUFFIX:-+gaokun31}"

cleanup() {
  rm -rf "$BUILD_ROOT"
}
trap cleanup EXIT

ensure_deb_src() {
  if grep -Eqs '^[[:space:]]*deb-src[[:space:]]' /etc/apt/sources.list /etc/apt/sources.list.d/*.list 2>/dev/null ||
     grep -Eqs 'Types:.*deb-src' /etc/apt/sources.list.d/*.sources 2>/dev/null; then
    return 0
  fi
  if [[ -f /etc/apt/sources.list.d/ubuntu.sources ]]; then
    local tmp_src="/etc/apt/sources.list.d/gaokun3-deb-src.sources"
    if [[ ! -f "$tmp_src" ]]; then
      sed 's/^Types: deb$/Types: deb deb-src/' /etc/apt/sources.list.d/ubuntu.sources > "$tmp_src"
      apt-get update
    fi
  fi
}

apply_patch_series() {
  local src_dir="$1"
  local patch_dir="$2"
  local mode="${3:-generic}"
  local p work_patch

  for p in "$patch_dir"/*.patch; do
    [[ -f "$p" ]] || continue
    work_patch="$p"
    if [[ "$mode" == "libcamera" ]] && grep -q "src/ipa/softisp/" "$p"; then
      if [[ ! -d "$src_dir/src/ipa/softisp" && -d "$src_dir/src/ipa/simple" ]]; then
        work_patch="$BUILD_ROOT/$(basename "$p").simple.patch"
        sed 's|src/ipa/softisp/|src/ipa/simple/|g' "$p" > "$work_patch"
      fi
    fi

    if patch -d "$src_dir" -p1 --dry-run -s -N < "$work_patch" >/dev/null 2>&1; then
      echo "==> Applying $(basename "$p")"
      patch -d "$src_dir" -p1 -N < "$work_patch"
    elif patch -d "$src_dir" -p1 --dry-run -s -R < "$work_patch" >/dev/null 2>&1; then
      echo "==> Skipping already-upstream $(basename "$p")"
    elif [[ "${ALLOW_PARTIAL_PATCHES:-0}" == "1" ]]; then
      echo "WARNING: $(basename "$p") does not apply cleanly to $src_dir; skipping." >&2
    else
      echo "ERROR: $(basename "$p") failed to apply cleanly to $src_dir (set ALLOW_PARTIAL_PATCHES=1 to override)." >&2
      return 1
    fi
  done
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
    apply_patch_series "$src_dir" "$patch_dir" "$mode"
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
  all)
    build_pkg libcamera "$GAOKUN_DIR/patches/userspace/libcamera" libcamera
    build_pkg mesa "$GAOKUN_DIR/patches/userspace/mesa" mesa
    ;;
  *)
    echo "Usage: $0 [libcamera|mesa|all]" >&2
    exit 1
    ;;
esac

echo "Install built packages on target system with:"
echo "  sudo apt install -y $OUT_DIR/*.deb"
