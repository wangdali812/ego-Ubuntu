#!/usr/bin/env bash
# Fetch and install Huawei MateBook E Go (gaokun3) SLPI sensor VFS files
# for hexagonrpcd-sdsp from the public uup-drivers-sc8280xp release archive.
#
# Layout served by hexagonrpcd -R /usr/share/qcom/sc8280xp/HUAWEI/gaokun3:
#   sensors/config/*.json
#   sensors/sns_reg.conf         (renamed from sns_reg_config, LF line endings)
#   sensors/registry/registry    (MUST be 0-byte empty file; do NOT run sscregistrygen)
#   dsp/sdsp/RSCS.bin
#   socinfo/{hw_platform,platform_subtype,platform_subtype_id,platform_version,soc_id,revision}
set -euo pipefail

DRIVER_ZIP_URL="${DRIVER_ZIP_URL:-https://github.com/matebook-e-go/uup-drivers-sc8280xp/releases/download/200.0.10.0/200.0.10.0.zip}"
DEST_ROOT="${DEST_ROOT:-/usr/share/qcom/sc8280xp/HUAWEI/gaokun3}"
LOCAL_ZIP="${1:-}"

if [[ "$(id -u)" -ne 0 ]]; then
  echo "Run as root: sudo $0 [optional-local-200.0.10.0.zip]" >&2
  exit 1
fi

for cmd in unzip cabextract python3; do
  if ! command -v "$cmd" >/dev/null 2>&1; then
    echo "Missing required tool: $cmd (install with: sudo apt-get install -y unzip cabextract python3)" >&2
    exit 1
  fi
done

WORK="$(mktemp -d)"
cleanup() { rm -rf "$WORK"; }
trap cleanup EXIT

ZIP_PATH="$WORK/drivers.zip"
if [[ -n "$LOCAL_ZIP" ]]; then
  cp -a "$LOCAL_ZIP" "$ZIP_PATH"
else
  echo "==> Downloading driver archive from $DRIVER_ZIP_URL"
  curl -fL --retry 3 -o "$ZIP_PATH" "$DRIVER_ZIP_URL"
fi

echo "==> Extracting sensor CAB archives"
mkdir -p "$WORK/cabs" "$WORK/sns" "$WORK/scss"
unzip -o -j "$ZIP_PATH" '*qcSensorsConfigQrd8280*.cab' '*qcsubsys_ext_scss8280*.cab' -d "$WORK/cabs"

SNS_CAB="$(find "$WORK/cabs" -maxdepth 1 -iname 'qcSensorsConfigQrd8280*.cab' | head -n 1)"
SCSS_CAB="$(find "$WORK/cabs" -maxdepth 1 -iname 'qcsubsys_ext_scss8280*.cab' | head -n 1)"

if [[ -z "$SNS_CAB" || -z "$SCSS_CAB" ]]; then
  echo "ERROR: Could not locate required CAB files inside $ZIP_PATH" >&2
  ls -la "$WORK/cabs" >&2
  exit 1
fi

cabextract -q -d "$WORK/sns" "$SNS_CAB"
cabextract -q -d "$WORK/scss" "$SCSS_CAB"

echo "==> Installing SLPI VFS files into $DEST_ROOT"
install -d -m 0755 \
  "$DEST_ROOT/sensors/config" \
  "$DEST_ROOT/sensors/registry" \
  "$DEST_ROOT/dsp/sdsp" \
  "$DEST_ROOT/socinfo"

# 1. Sensor config JSONs
json_count=0
while IFS= read -r -d '' jf; do
  base="$(basename "$jf")"
  install -m 0644 "$jf" "$DEST_ROOT/sensors/config/$base"
  json_count=$((json_count + 1))
done < <(find "$WORK/sns" -type f -iname '*.json' -print0)

if [[ "$json_count" -eq 0 ]]; then
  echo "ERROR: No sensor config JSON files found in $SNS_CAB" >&2
  exit 1
fi

# 2. sns_reg_config -> sensors/sns_reg.conf (must be the ~400 B version=1 text file)
SNS_REG="$(find "$WORK/sns" -type f -iname 'sns_reg_config' | head -n 1)"
if [[ -z "$SNS_REG" ]]; then
  echo "ERROR: sns_reg_config not found in $SNS_CAB" >&2
  exit 1
fi
install -m 0644 "$SNS_REG" "$DEST_ROOT/sensors/sns_reg.conf"

# 3. sensors/registry/registry MUST be a 0-byte empty file so SLPI falls back to enabling all sensors
: > "$DEST_ROOT/sensors/registry/registry"
chmod 0644 "$DEST_ROOT/sensors/registry/registry"

# 4. socinfo files (extract from CAB if present, otherwise synthesize from sysfs if available)
for sf in hw_platform platform_subtype platform_subtype_id platform_version soc_id revision; do
  found="$(find "$WORK/sns" -type f -name "$sf" | head -n 1 || true)"
  if [[ -n "$found" ]]; then
    install -m 0644 "$found" "$DEST_ROOT/socinfo/$sf"
  elif [[ "$DEST_ROOT" == /usr/share/qcom/* && -r "/sys/devices/soc0/$sf" ]]; then
    install -m 0644 "/sys/devices/soc0/$sf" "$DEST_ROOT/socinfo/$sf"
  fi
done

# 5. RSCS.bin companion binary for SLPI
RSCS_BIN="$(find "$WORK/scss" -type f -iname 'RSCS.bin' | head -n 1)"
if [[ -z "$RSCS_BIN" ]]; then
  echo "ERROR: RSCS.bin not found in $SCSS_CAB" >&2
  exit 1
fi
install -m 0644 "$RSCS_BIN" "$DEST_ROOT/dsp/sdsp/RSCS.bin"

# 6. Convert Windows CRLF -> Unix LF on all JSON, conf, and socinfo text files
python3 - "$DEST_ROOT" <<'PY'
from pathlib import Path
import sys

root = Path(sys.argv[1])
targets = list((root / "sensors/config").glob("*.json"))
targets.append(root / "sensors/sns_reg.conf")
targets.extend(p for p in (root / "socinfo").iterdir() if p.is_file())

for p in targets:
    data = p.read_bytes()
    if b"\r\n" in data or b"\r" in data:
        p.write_bytes(data.replace(b"\r\n", b"\n").replace(b"\r", b"\n"))
PY

echo "==> Installed $json_count sensor JSON configs, sns_reg.conf, empty registry, socinfo, and RSCS.bin into $DEST_ROOT"
if [[ "$DEST_ROOT" == /usr/share/qcom/* ]] && command -v systemctl >/dev/null 2>&1 && systemctl list-unit-files hexagonrpcd-sdsp.service >/dev/null 2>&1; then
  systemctl daemon-reload || true
  systemctl enable --now hexagonrpcd-sdsp.service || true
  if systemctl is-active -q iio-sensor-proxy.service 2>/dev/null; then
    systemctl restart iio-sensor-proxy.service || true
  fi
fi
