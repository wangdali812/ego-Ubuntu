#!/usr/bin/env bash
set -euo pipefail

: "${GAOKUN_DIR:?missing GAOKUN_DIR}"
: "${WORKDIR:?missing WORKDIR}"
: "${KERN_SRC:?missing KERN_SRC}"

KERN_OUT="${KERN_OUT:-$WORKDIR/kernel-out}"
KERN_SRC_BASE="${KERN_SRC_BASE:-$WORKDIR/mainline-linux-base}"

if [[ "$(uname -m)" == "aarch64" ]]; then
  CROSS_COMPILE="${CROSS_COMPILE:-}"
else
  CROSS_COMPILE="${CROSS_COMPILE:-aarch64-linux-gnu-}"
fi

export ARCH=arm64
export CCACHE_DIR="${CCACHE_DIR:-$HOME/.ccache}"
export CCACHE_BASEDIR="${CCACHE_BASEDIR:-$WORKDIR}"
export CCACHE_NOHASHDIR="${CCACHE_NOHASHDIR:-true}"
export CCACHE_COMPILERCHECK="${CCACHE_COMPILERCHECK:-content}"
export PATH="/usr/lib/ccache:$PATH"

configure_git_identity() {
  local repo_dir="$1"
  git -C "$repo_dir" config user.name "github-actions[bot]"
  git -C "$repo_dir" config user.email "github-actions[bot]@users.noreply.github.com"
}

apply_patch_dir() {
  local repo_dir="$1"
  local patch_dir="$2"
  if compgen -G "$patch_dir/*.patch" >/dev/null; then
    echo "==> Applying patches from ${patch_dir#$GAOKUN_DIR/}"
    git -C "$repo_dir" am "$patch_dir"/*.patch
  fi
}

build_variant() {
  local src_dir="$1"
  local out_dir="$2"
  local localversion="${3:-}"

  rm -rf "$out_dir"
  mkdir -p "$out_dir"

  unset KCONFIG_CONFIG
  make -C "$src_dir" O="$out_dir" ARCH=arm64 CROSS_COMPILE="$CROSS_COMPILE" gaokun3_defconfig

  "$src_dir"/scripts/config --file "$out_dir/.config" \
    --disable LOCALVERSION_AUTO \
    --disable VIDEO_QCOM_IRIS \
    --enable MEDIA_SUPPORT \
    --enable VIDEO_DEV \
    --module VIDEO_QCOM_VENUS \
    --module SND_SEQUENCER \
    --enable QCOM_SCM \
    --enable QCOM_QSEECOM \
    --enable PCI_PWRCTRL \
    --enable POWER_SEQUENCING \
    --enable POWER_SEQUENCING_QCOM_WCN \
    --enable GAOKUN3_FPCMD \
    --enable TOUCHSCREEN_HIMAX_HX83121A_SPI \
    --enable TOUCHSCREEN_HIMAX_HX83121A_PEN \
    --enable INPUT_UINPUT \
    --enable HUAWEI_GAOKUN3_CAMERA_PROBER \
    --enable I2C_OF_PROBER \
    --enable I2C_QCOM_CCI \
    --enable SC_CAMCC_8280XP \
    --enable GPIO_SHARED_PROXY \
    --enable TYPEC_MUX_GPIO_SBU \
    --enable LEDS_CLASS \
    --enable LEDS_GPIO \
    --enable LEDS_CLASS_FLASH \
    --enable LEDS_QCOM_FLASH \
    --enable GPIO_CDEV \
    --enable CRC32

  if [[ -n "$localversion" ]]; then
    "$src_dir"/scripts/config --file "$out_dir/.config" --set-str LOCALVERSION "$localversion"
  fi

  make -C "$src_dir" O="$out_dir" ARCH=arm64 CROSS_COMPILE="$CROSS_COMPILE" olddefconfig
  for cfg_expect in \
    "CONFIG_MEDIA_SUPPORT=y" \
    "CONFIG_VIDEO_DEV=y" \
    "CONFIG_VIDEO_HI846=y" \
    "CONFIG_VIDEO_OV13B10=y" \
    "CONFIG_VIDEO_QCOM_VENUS=m" \
    "CONFIG_SND_SEQUENCER=m" \
    "CONFIG_POWER_SEQUENCING_QCOM_WCN=y" \
    "CONFIG_GAOKUN3_FPCMD=y"; do
    grep -qx "$cfg_expect" "$out_dir/.config" || {
      echo "ERROR: expected $cfg_expect in $out_dir/.config after olddefconfig" >&2
      return 1
    }
  done
  grep -Eq '^CONFIG_PCI_PWRCTRL_PWRSEQ=[ym]$' "$out_dir/.config" || { echo "ERROR: missing CONFIG_PCI_PWRCTRL_PWRSEQ" >&2; return 1; }
  make -C "$src_dir" O="$out_dir" ARCH=arm64 CROSS_COMPILE="$CROSS_COMPILE" -j"$(nproc)"
  make -C "$src_dir" O="$out_dir" ARCH=arm64 CROSS_COMPILE="$CROSS_COMPILE" modules_prepare
}

mkdir -p "$WORKDIR"

configure_git_identity "$KERN_SRC"
for dir in upstream core media others wifi pcie-pm ec-usb audio drm camera input dts fingerprint; do
  apply_patch_dir "$KERN_SRC" "$GAOKUN_DIR/patches/$dir"
done
git -C "$KERN_SRC" am "$GAOKUN_DIR/patches/0099-arm64-gaokun3-import-local-dts-and-defconfig.patch"

ccache -z || true
build_variant "$KERN_SRC" "$KERN_OUT"
ccache -s || true

BASE_KREL="$(cat "$KERN_OUT/include/config/kernel.release")"
echo "$BASE_KREL" > "$WORKDIR/kernel-release.txt"

if [[ "$KERN_SRC_BASE" != "$KERN_SRC" ]]; then
  rm -rf "$KERN_SRC_BASE"
  mkdir -p "$KERN_SRC_BASE"
  cp -a "$KERN_SRC"/. "$KERN_SRC_BASE"/
fi
