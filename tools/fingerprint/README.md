# gaokun3-ubuntu Linux Fingerprint Stack

This directory ports the fingerprint driver and matching stack from [`vahiru/gaokun-android`](https://github.com/vahiru/gaokun-android) to Ubuntu 26.04 ARM64:

- Kernel driver (`patches/fingerprint/0001..0003`): exposes `/dev/gaokun3_fpcmd` (TEE QSEECOM `fingerpr.mbn` + Goodix/FocalTech SPI capture).
- `gaokun3-fp`: standalone diagnostic / enroll / verify CLI.
- `gaokun3-fprintd`: `sd-bus` daemon implementing `net.reactivated.Fprint` (`Manager` + `Device`), installed via `dpkg-divert` over `/usr/libexec/fprintd` so `fprintd-enroll`, `fprintd-verify`, GNOME Settings, GDM unlock, and `sudo` (`libpam-fprintd`) work out of the box once firmware is present.

## Firmware (Pre-bundled in Private Repo)

For private builds, `fingerpr.mbn` and `gaokun3-goodix-cfg.bin` (224-byte template extracted from `gfspi.dll` inside `uup-drivers-sc8280xp 200.0.10.0`) are already pre-bundled in `firmware/qcom/sc8280xp/HUAWEI/gaokun3/` and installed into:

```text
/lib/firmware/qcom/sc8280xp/HUAWEI/gaokun3/fingerpr.mbn
/lib/firmware/qcom/sc8280xp/HUAWEI/gaokun3/gaokun3-goodix-cfg.bin
```

After first boot, run directly:

```bash
sudo gaokun3-fp detect
fprintd-enroll
```
