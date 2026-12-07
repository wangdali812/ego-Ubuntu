#!/usr/bin/env bash
set -euo pipefail

install_firmware_tree() {
  local fw_src="$1"
  local fw_dst="$2"
  local f

  mkdir -p "$fw_dst"
  cp -a "$fw_src/." "$fw_dst/"

  # Replace any legacy non-directory entry at WCN6855/hw2.1 with a directory of
  # relative symlinks into ../hw2.0/ so dpkg/rpm never collides with distro
  # linux-firmware directories.
  if [[ -L "$fw_dst/ath11k/WCN6855/hw2.1" || -f "$fw_dst/ath11k/WCN6855/hw2.1" ]]; then
    rm -f "$fw_dst/ath11k/WCN6855/hw2.1"
  fi
  mkdir -p "$fw_dst/ath11k/WCN6855/hw2.1"
  for f in amss.bin board-2.bin m3.bin regdb.bin; do
    if [[ -e "$fw_dst/ath11k/WCN6855/hw2.0/$f" && ! -e "$fw_dst/ath11k/WCN6855/hw2.1/$f" ]]; then
      ln -s "../hw2.0/$f" "$fw_dst/ath11k/WCN6855/hw2.1/$f"
    fi
  done

  if [[ -f "$fw_dst/qcom/sc8280xp/HUAWEI/gaokun3/audioreach-tplg.bin" ]]; then
    rm -f "$fw_dst/qcom/sc8280xp/SC8280XP-HUAWEI-GAOKUN3-tplg.bin"
    ln -s "HUAWEI/gaokun3/audioreach-tplg.bin" \
      "$fw_dst/qcom/sc8280xp/SC8280XP-HUAWEI-GAOKUN3-tplg.bin"
  fi
}

install_common_image_assets() {
  local rootfs_dir="$1"
  local gaokun_dir="$2"
  local priv=""
  if [[ "$(id -u)" -ne 0 ]]; then
    priv="sudo"
  fi
  local executable_assets=(
    "tools/bluetooth/patch-nvm-bdaddr.py:/usr/local/bin/patch-nvm-bdaddr.py"
    "tools/bluetooth/gaokun3-bt-recover:/usr/local/bin/gaokun3-bt-recover"
    "tools/monitors/gdm-monitor-sync:/usr/local/bin/gdm-monitor-sync"
    "tools/monitors/gaokun3-xwayland-warmup:/usr/local/bin/gaokun3-xwayland-warmup"
    "tools/touchscreen-tuner/touchscreen-tune:/usr/local/bin/touchscreen-tune"
    "tools/wifi/ath11k-board-alias.py:/usr/local/bin/ath11k-board-alias.py"
    "tools/wifi/gaokun3-wifi-recover:/usr/local/bin/gaokun3-wifi-recover"
    "tools/image-assets/usr/local/bin/gaokun3-audio-route.sh:/usr/local/bin/gaokun3-audio-route.sh"
    "tools/power/gaokun3-power-tune:/usr/local/bin/gaokun3-power-tune"
    "tools/power/gaokun3-s2idle-check:/usr/local/bin/gaokun3-s2idle-check"
    "tools/power/gaokun3-charge-limit:/usr/local/bin/gaokun3-charge-limit"
    "tools/power/gaokun3-display-ctl:/usr/local/bin/gaokun3-display-ctl"
    "tools/power/gaokun3-thermal-ctl:/usr/local/bin/gaokun3-thermal-ctl"
    "tools/diag/gaokun3-diag:/usr/local/bin/gaokun3-diag"
    "tools/audio/gaokun3-jack-watch:/usr/local/bin/gaokun3-jack-watch"
    "tools/audio/gaokun3-mic-mode:/usr/local/bin/gaokun3-mic-mode"
    "tools/sensors/gaokun3-fetch-slpi-sensors.sh:/usr/local/bin/gaokun3-fetch-slpi-sensors"
    "tools/sensors/gaokun3-ssc-recover.sh:/usr/local/bin/gaokun3-ssc-recover"
    "tools/sensors/gaokun3-rproc-kick.sh:/usr/local/bin/gaokun3-rproc-kick"
    "tools/touchscreen-tuner/gaokun3-touch-mode:/usr/local/bin/gaokun3-touch-mode"
    "tools/power/gaokun3-keyboard:/usr/local/bin/gaokun3-keyboard"
    "tools/userspace/build-userspace-debs.sh:/usr/local/bin/gaokun3-build-userspace-debs"
  )
  local service_assets=(
    "tools/bluetooth/patch-nvm-bdaddr.service:/etc/systemd/system/patch-nvm-bdaddr.service"
    "tools/bluetooth/gaokun3-bt-recover.service:/etc/systemd/system/gaokun3-bt-recover.service"
    "tools/monitors/gdm-monitor-sync.service:/etc/systemd/system/gdm-monitor-sync.service"
    "tools/image-assets/etc/systemd/system/gaokun3-audio-route.service:/etc/systemd/system/gaokun3-audio-route.service"
    "tools/stylus/gk3pend.service:/etc/systemd/system/gk3pend.service"
    "tools/power/gaokun3-power-tune.service:/etc/systemd/system/gaokun3-power-tune.service"
    "tools/power/gaokun3-charge-limit.service:/etc/systemd/system/gaokun3-charge-limit.service"
    "tools/power/gaokun3-thermal-guard.service:/etc/systemd/system/gaokun3-thermal-guard.service"
    "tools/wifi/gaokun3-wifi-recover.service:/etc/systemd/system/gaokun3-wifi-recover.service"
    "tools/sensors/gaokun3-ssc-recover.service:/etc/systemd/system/gaokun3-ssc-recover.service"
    "tools/sensors/gaokun3-rproc-kick.service:/etc/systemd/system/gaokun3-rproc-kick.service"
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
    "tools/monitors/gaokun3-xwayland-warmup.desktop:/etc/xdg/autostart/gaokun3-xwayland-warmup.desktop"
  )
  local asset src dest

  $priv mkdir -p \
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
  $priv chmod 0700 "$rootfs_dir/var/lib/gaokun3-fp"

  $priv cp -a "$gaokun_dir/tools/image-assets/etc/modules-load.d/." \
    "$rootfs_dir/etc/modules-load.d/"
  $priv cp -a "$gaokun_dir/tools/image-assets/etc/modprobe.d/." \
    "$rootfs_dir/etc/modprobe.d/"
  $priv cp -a "$gaokun_dir/tools/image-assets/etc/udev/rules.d/." \
    "$rootfs_dir/etc/udev/rules.d/"
  $priv cp -a "$gaokun_dir/tools/image-assets/etc/sysctl.d/." \
    "$rootfs_dir/etc/sysctl.d/"
  $priv cp -a "$gaokun_dir/tools/image-assets/etc/pipewire/pipewire.conf.d/." \
    "$rootfs_dir/etc/pipewire/pipewire.conf.d/"

  for asset in "${executable_assets[@]}"; do
    src="${asset%%:*}"
    dest="${asset#*:}"
    $priv install -Dm755 "$gaokun_dir/$src" "$rootfs_dir$dest"
  done

  for asset in "${service_assets[@]}"; do
    src="${asset%%:*}"
    dest="${asset#*:}"
    $priv install -Dm644 "$gaokun_dir/$src" "$rootfs_dir$dest"
  done

  $priv mkdir -p "$rootfs_dir/etc/systemd/system/fprintd.service.d"
  $priv install -Dm644 \
    "$gaokun_dir/tools/image-assets/etc/systemd/system/fprintd.service.d/override.conf" \
    "$rootfs_dir/etc/systemd/system/fprintd.service.d/override.conf"

  $priv mkdir -p "$rootfs_dir/etc/systemd/system/hexagonrpcd.service.d"
  $priv install -Dm644 \
    "$gaokun_dir/tools/image-assets/etc/systemd/system/hexagonrpcd.service.d/override.conf" \
    "$rootfs_dir/etc/systemd/system/hexagonrpcd.service.d/override.conf"

  $priv mkdir -p "$rootfs_dir/etc/systemd/system/hexagonrpcd-sdsp.service.d"
  $priv install -Dm644 \
    "$gaokun_dir/tools/image-assets/etc/systemd/system/hexagonrpcd-sdsp.service.d/override.conf" \
    "$rootfs_dir/etc/systemd/system/hexagonrpcd-sdsp.service.d/override.conf"

  $priv mkdir -p "$rootfs_dir/etc/systemd/system/iio-sensor-proxy.service.d"
  $priv install -Dm644 \
    "$gaokun_dir/tools/image-assets/etc/systemd/system/iio-sensor-proxy.service.d/override.conf" \
    "$rootfs_dir/etc/systemd/system/iio-sensor-proxy.service.d/override.conf"

  $priv mkdir -p "$rootfs_dir/etc/systemd/user"
  $priv install -Dm644 \
    "$gaokun_dir/tools/audio/gaokun3-jack-watch.service" \
    "$rootfs_dir/etc/systemd/user/gaokun3-jack-watch.service"

  for asset in "${data_assets[@]}"; do
    src="${asset%%:*}"
    dest="${asset#*:}"
    $priv install -Dm644 "$gaokun_dir/$src" "$rootfs_dir$dest"
  done
}
