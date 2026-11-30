#!/usr/bin/env bash
set -euo pipefail

install_common_image_assets() {
  local rootfs_dir="$1"
  local gaokun_dir="$2"
  local executable_assets=(
    "tools/bluetooth/patch-nvm-bdaddr.py:/usr/local/bin/patch-nvm-bdaddr.py"
    "tools/monitors/gdm-monitor-sync:/usr/local/bin/gdm-monitor-sync"
    "tools/touchscreen-tuner/touchscreen-tune:/usr/local/bin/touchscreen-tune"
    "tools/wifi/ath11k-board-alias.py:/usr/local/bin/ath11k-board-alias.py"
    "tools/image-assets/usr/local/bin/gaokun3-audio-route.sh:/usr/local/bin/gaokun3-audio-route.sh"
    "tools/power/gaokun3-power-tune:/usr/local/bin/gaokun3-power-tune"
    "tools/power/gaokun3-s2idle-check:/usr/local/bin/gaokun3-s2idle-check"
  )
  local service_assets=(
    "tools/bluetooth/patch-nvm-bdaddr.service:/etc/systemd/system/patch-nvm-bdaddr.service"
    "tools/monitors/gdm-monitor-sync.service:/etc/systemd/system/gdm-monitor-sync.service"
    "tools/image-assets/etc/systemd/system/gaokun3-audio-route.service:/etc/systemd/system/gaokun3-audio-route.service"
    "tools/stylus/gk3pend.service:/etc/systemd/system/gk3pend.service"
    "tools/power/gaokun3-power-tune.service:/etc/systemd/system/gaokun3-power-tune.service"
  )
  local data_assets=(
    "tools/audio/sc8280xp.conf:/usr/share/alsa/ucm2/Qualcomm/sc8280xp/sc8280xp.conf"
    "tools/audio/HUAWEI-GK-W7X.conf:/usr/share/alsa/ucm2/Qualcomm/sc8280xp/HUAWEI-GK-W7X.conf"
    "tools/touchscreen-tuner/tune.py:/usr/local/lib/gaokun-touchscreen-tuner/tune.py"
    "tools/touchscreen-tuner/tune-icon.svg:/usr/local/lib/gaokun-touchscreen-tuner/tune-icon.svg"
    "tools/touchscreen-tuner/touchscreen-tune.desktop:/usr/share/applications/touchscreen-tune.desktop"
    "tools/image-assets/usr/local/share/gaokun/monitors.xml:/usr/local/share/gaokun/monitors.xml"
    "tools/image-assets/usr/local/share/gaokun/mpv.conf:/usr/local/share/gaokun/mpv.conf"
    "tools/image-assets/usr/local/share/gaokun/pipewire-micarray-4ch.conf.example:/usr/local/share/gaokun/pipewire-micarray-4ch.conf.example"
    "tools/image-assets/etc/drirc:/etc/drirc"
  )
  local asset src dest

  sudo mkdir -p \
    "$rootfs_dir/etc/modules-load.d" \
    "$rootfs_dir/etc/modprobe.d" \
    "$rootfs_dir/etc/udev/rules.d" \
    "$rootfs_dir/etc/sysctl.d" \
    "$rootfs_dir/etc/pipewire/pipewire.conf.d" \
    "$rootfs_dir/etc/systemd/system" \
    "$rootfs_dir/etc/gaokun" \
    "$rootfs_dir/usr/local/bin" \
    "$rootfs_dir/usr/local/lib/ladspa" \
    "$rootfs_dir/usr/local/lib/gaokun-touchscreen-tuner" \
    "$rootfs_dir/usr/share/alsa/ucm2/Qualcomm/sc8280xp" \
    "$rootfs_dir/usr/share/applications" \
    "$rootfs_dir/usr/local/share/gaokun" \
    "$rootfs_dir/var/lib/gaokun3-fp"
  sudo chmod 0700 "$rootfs_dir/var/lib/gaokun3-fp"

  sudo cp -a "$gaokun_dir/tools/image-assets/etc/modules-load.d/." \
    "$rootfs_dir/etc/modules-load.d/"
  sudo cp -a "$gaokun_dir/tools/image-assets/etc/modprobe.d/." \
    "$rootfs_dir/etc/modprobe.d/"
  sudo cp -a "$gaokun_dir/tools/image-assets/etc/udev/rules.d/." \
    "$rootfs_dir/etc/udev/rules.d/"
  sudo cp -a "$gaokun_dir/tools/image-assets/etc/sysctl.d/." \
    "$rootfs_dir/etc/sysctl.d/"
  sudo cp -a "$gaokun_dir/tools/image-assets/etc/pipewire/pipewire.conf.d/." \
    "$rootfs_dir/etc/pipewire/pipewire.conf.d/"

  for asset in "${executable_assets[@]}"; do
    src="${asset%%:*}"
    dest="${asset#*:}"
    sudo install -Dm755 "$gaokun_dir/$src" "$rootfs_dir$dest"
  done

  for asset in "${service_assets[@]}"; do
    src="${asset%%:*}"
    dest="${asset#*:}"
    sudo install -Dm644 "$gaokun_dir/$src" "$rootfs_dir$dest"
  done

  for asset in "${data_assets[@]}"; do
    src="${asset%%:*}"
    dest="${asset#*:}"
    sudo install -Dm644 "$gaokun_dir/$src" "$rootfs_dir$dest"
  done
}
