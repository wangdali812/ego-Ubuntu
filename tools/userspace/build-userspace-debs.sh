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
