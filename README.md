# Ubuntu 26.04 ARM64 for HUAWEI MateBook E Go (`gaokun3`)

面向 **华为 MateBook E Go 2022 性能版（GK-W7X / SC8280XP, codename `gaokun3`）** 的 Ubuntu 26.04 ARM64 镜像与内核/DEB 构建仓库（基于 Linux `7.2.15`）。

本仓库融合了多个社区上游项目，目标是在标准 GitHub Actions ARM64 (`ubuntu-24.04-arm`) 环境下**一键构建即用镜像**（标准 EL1 内核 + `systemd-boot`）：

- **构建流水线 & Ubuntu 基座**：[KawaiiHachimi/linux-gaokun-buildbot](https://github.com/KawaiiHachimi/linux-gaokun-buildbot)
- **基础硬件 & 相机驱动**：[right-0903/linux-gaokun](https://github.com/right-0903/linux-gaokun)
- **工程调优 & SPI-GSI / 扬声器安全配置**：[cheetahbeatbeat/easy-for-gaokun](https://github.com/cheetahbeatbeat/easy-for-gaokun)
- **同基线 (Linux 7.2) 核心稳定性补丁、指纹栈与手写笔栈**：[vahiru/gaokun-android](https://github.com/vahiru/gaokun-android)

---

## 核心特性一览

### 1. 内核与启动（Linux 7.2.15）
- **精简稳定启动**：单一 `7.2.15-gaokun3` (EL1) 内核 + `sc8280xp-huawei-gaokun3.dtb`，完整保留高通 `Venus` 硬件视频编解码与正常 TrustZone 服务，同时显著加快云端构建速度。
- **核心稳定性补丁（精选自 `vahiru/gaokun-android` 通用修复，剔除 Android 专有项）**：
  - `wifi/`：27 个 WCN6855 / `ath11k` 稳定性补丁 + `tools/wifi/ath11k-board-alias.py` 注入 `HW_GK3` BDF 别名（修复 Ch 12/13 与 +22 dBm 功率受限）。
  - `pcie-pm/`：13 个 NVMe / PCIe ASPM / 休眠唤醒稳定性补丁。
  - `ec-usb/`：18 个华为 EC、Type-C PD / DP Alt-Mode、电池与 USB 唤醒补丁。
  - `drm/`：24 个 Adreno GPU / DPU 显示管线与 BOE / CSOT 面板识别及竖屏原生方向补丁。
  - `core/`：SMP2P handover 限频、FastRPC 内存泄漏修复、ACPI 被动温控保护。
  - `others/0019`：`qcom,force-gsi-mode` 与 GPU telemetry 节点支持。

### 2. 指纹识别（电源键二合一，支持 GNOME 设置 / GDM / `sudo`）
- **内核层** (`patches/fingerprint/0001..0003`)：通过 QSEECOM TZ 与 SPI 通信暴露 `/dev/gaokun3_fpcmd`，自动通过 GPIO61/62 识别 **FocalTech FTE7001** 或 **Goodix GDIX5125** 模组。
- **用户态** (`tools/fingerprint/`)：
  - `gaokun3-fp`：命令行诊断、录入与测试工具。
  - `gaokun3-fprintd`：原生实现 `net.reactivated.Fprint` D-Bus 接口，通过 `dpkg-divert` 无缝替换 `/usr/libexec/fprintd`，直接兼容 GNOME 设置、GDM 锁屏/登录与 `sudo` (`libpam-fprintd`)。

> [!NOTE]
> **指纹固件已随镜像直接内置（开箱即用，请保持本仓库为私有仓库）：**
> 已从公开的 `uup-drivers-sc8280xp` (`200.0.10.0`) 驱动包（`QcTreeExtOem8280.cab` 与 `gfspi.cab` 中的 `gfspi.dll`）提取并校验 SHA-256，预置到 `firmware/qcom/sc8280xp/HUAWEI/gaokun3/`：
> - `/lib/firmware/qcom/sc8280xp/HUAWEI/gaokun3/fingerpr.mbn`
> - `/lib/firmware/qcom/sc8280xp/HUAWEI/gaokun3/gaokun3-goodix-cfg.bin`（224 字节模板）
>
> 刷机启动后无需手动提取固件，直接打开系统 **设置 -> 用户 -> 指纹登录**，或在终端执行 `fprintd-enroll` / `sudo gaokun3-fp detect` 即可使用。

### 3. 触摸与手写笔（HPP3 + IC IDLE 省电）
- `patches/input/0001..0026`：`himax_hx83121a_spi` 触摸 + `himax_hx83121a_pen` 从核笔帧驱动，并启用真正的触摸 IC Firmware IDLE（休眠/息屏约省电 0.33–0.4 W）。
- 用户态 `gk3pend` 服务 (`tools/stylus/`) + 内核启动参数 `usbhid.quirks=0x12d1:0x10b8:0x21000000`：支持磁吸配对/充电与 **HUAWEI M-Pencil 二代 / 三代（HPP3 协议）**。
- **兼容说明**：**荣耀一代手写笔 / 华为 M-Pencil 一代（CD52, HPP2 协议）** 使用不兼容的旧协议，当前驱动不支持。

### 4. 音频、摄像头、电源调优与桌面专项修复
- **四扬声器 & SpeakerFX 音效 & 四麦阵列**：
  - `patches/audio/*` + `HUAWEI-GK-W7X.conf`（功放增益安全上限 `17` / +1.50 dB）+ `gaokun3-audio-route.sh`；
  - `tools/audio/gaokun3_speakerfx.so` + `/etc/pipewire/pipewire.conf.d/50-gaokun3-speakerfx.conf`（移植自 `vahiru/gaokun-android/speakerfx`：虚拟低音、三频段动态均衡、声场串扰消除与 `-1 dBFS` 前瞻限幅）；
  - 已对 `audioreach-tplg.bin` 开启 4 路录音通道支持，预置 `hdrec_bf_data.bin` 与 `gaokun3_micarray.so` 波束成形插件，并默认启用 PipeWire WebRTC 回声消除（`51-gaokun3-aec.conf`）。
- **功耗调度 & 深度睡眠自检**：
  - `tools/power/gaokun3-power-tune` + `/etc/sysctl.d/99-gaokun3-power.conf`（设置 `sched_util_clamp_min_rt_default=0` 并随插电/电池切换小大核频点）；
  - `tools/power/gaokun3-s2idle-check`（一键查看 `qcom_stats` 的 `ddr` / `cxsd` / `aosd` 与唤醒源）。
- **前后摄像头 (`SoftISP` / `libcamera`)**：保留 Ubuntu 标准 `libcamera` + `gnome-snapshot` 方案，集成 `patches/camera/*` 24MHz Windows 时序与 `huawei-gaokun3-camera-prober` 自动探测前置 (`hi846` / `s5k4h7`) 与后置 (`ov13b10` / `s5k3l6`)；另在 `patches/userspace/` 附带 `libcamera` SoftISP 与 `mesa` Turnip 参考补丁。
- **桌面专项修复**：
  - `/etc/drirc`：修复 QQ / Electron / Chromium 类应用在高通 Freedreno GPU 下的渲染花屏/崩溃。
  - `/etc/udev/rules.d/99-gaokun3-permissions.rules`：开放 `renderD*` 与 `dma_heap` 访问权限以启用硬件视频解码。
  - `/usr/local/share/gaokun/monitors.xml` + `gdm-monitor-sync` + `mpv.conf`。

---

## GitHub Actions 一键构建方法

1. 将本仓库推送到 GitHub。
2. 打开仓库页面的 **Actions -> Build Image - Ubuntu Gaokun3 -> Run workflow**。
3. 默认参数已就绪：
   - `ubuntu_release`: `26.04`
   - `kernel_tag`: `v7.2.15`（自动从 `gregkh/linux` 拉取）
   - `rebuild_package_debs`: `true`（自动先编译全套 DEB 内核与固件包，再生成可刷写磁盘镜像）
4. 构建完成后，在 GitHub Releases 下载分卷 `.img.xz` 解压刷盘即可。

> Default user / 默认用户：`user`，默认密码：`user`（免密 `sudo`）。
