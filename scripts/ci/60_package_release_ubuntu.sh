#!/usr/bin/env bash
set -euo pipefail

: "${WORKDIR:?missing WORKDIR}"
: "${ARTIFACT_DIR:?missing ARTIFACT_DIR}"
: "${IMAGE_FILE:?missing IMAGE_FILE}"
: "${IMAGE_CHUNK_SIZE:?missing IMAGE_CHUNK_SIZE}"
: "${UBUNTU_RELEASE:?missing UBUNTU_RELEASE}"
: "${KERNEL_TAG:?missing KERNEL_TAG}"
: "${DESKTOP_ENVIRONMENT:?missing DESKTOP_ENVIRONMENT}"
: "${EXTRA_PACKAGES:?missing EXTRA_PACKAGES}"

KREL="$(cat "$WORKDIR/kernel-release.txt")"
IMAGE_BASENAME="$(basename "$IMAGE_FILE")"
ZST_FILE="$ARTIFACT_DIR/${IMAGE_BASENAME}.zst"
RELEASE_BODY_FILE="$ARTIFACT_DIR/release-body.md"
SPLIT_THRESHOLD_BYTES=$((2 * 1024 * 1024 * 1024))

if [ -n "${ROOTFS_DIR:-}" ] && [ -d "${ROOTFS_DIR:-}" ]; then
  sudo rm -rf "$ROOTFS_DIR"
fi

mkdir -p "$ARTIFACT_DIR"
IMAGE_ALLOC_MIB="$(du -BM --block-size=1M "$IMAGE_FILE" | awk '{print $1}')"
AVAIL_MIB="$(df -BM --output=avail "$ARTIFACT_DIR" | tail -n 1 | tr -d '[:space:]M')"
REQUIRED_MIB=$((IMAGE_ALLOC_MIB + 1024))
if [ "${AVAIL_MIB:-0}" -lt "$REQUIRED_MIB" ]; then
  echo "Insufficient free disk space in $ARTIFACT_DIR: ${AVAIL_MIB} MiB available, need at least ${REQUIRED_MIB} MiB" >&2
  exit 1
fi

zstd -T0 -9 "$IMAGE_FILE" -o "$ZST_FILE"
rm -f "$IMAGE_FILE"

if [ "$(stat -c '%s' "$ZST_FILE")" -lt "$SPLIT_THRESHOLD_BYTES" ]; then
  PACKAGE_GLOB="${IMAGE_BASENAME}.zst"
  cat > "$RELEASE_BODY_FILE" <<EOF
## Build Information

- Distribution: \`Ubuntu ${UBUNTU_RELEASE}\`
- Kernel Tag: \`${KERNEL_TAG}\`
- Kernel Release: \`${KREL}\`
- Architecture: \`arm64\`
- Root Filesystem: \`ext4\`
- Bootloader: \`systemd-boot\`
- Image File: \`${IMAGE_BASENAME}\`
- Compressed File: \`${IMAGE_BASENAME}.zst\`
- Build Time (UTC): \`$(date -u +"%Y-%m-%dT%H:%M:%SZ")\`

## Rootfs Selection

- Desktop Environment: \`${DESKTOP_ENVIRONMENT}\`
- Extra Packages: \`${EXTRA_PACKAGES}\`

## Default Login

- Username: \`user\`
- Password: \`user\`
EOF
else
  split -b "$IMAGE_CHUNK_SIZE" -d -a 3 \
    "$ZST_FILE" \
    "$ZST_FILE.part-"
  PACKAGE_GLOB="${IMAGE_BASENAME}.zst.part-*"
  cat > "$RELEASE_BODY_FILE" <<EOF
## Build Information

- Distribution: \`Ubuntu ${UBUNTU_RELEASE}\`
- Kernel Tag: \`${KERNEL_TAG}\`
- Kernel Release: \`${KREL}\`
- Architecture: \`arm64\`
- Root Filesystem: \`ext4\`
- Bootloader: \`systemd-boot\`
- Image File: \`${IMAGE_BASENAME}\`
- Compressed File: \`${IMAGE_BASENAME}.zst\`
- Build Time (UTC): \`$(date -u +"%Y-%m-%dT%H:%M:%SZ")\`

## Rootfs Selection

- Desktop Environment: \`${DESKTOP_ENVIRONMENT}\`
- Extra Packages: \`${EXTRA_PACKAGES}\`

## Default Login

- Username: \`user\`
- Password: \`user\`

## Reassemble And Decompress

\`\`\`bash
cat ${IMAGE_BASENAME}.zst.part-* > ${IMAGE_BASENAME}.zst
zstd -d ${IMAGE_BASENAME}.zst -o ${IMAGE_BASENAME}
\`\`\`
EOF
fi

sudo chown "$(id -u):$(id -g)" "$RELEASE_BODY_FILE"

TAG_NAME="ubuntu${UBUNTU_RELEASE}-${KREL}-$(date -u +%Y%m%d%H%M%S)"

echo "$TAG_NAME" > "$WORKDIR/tag-name.txt"
echo "$KREL" > "$WORKDIR/kernel-release-export.txt"
echo "$PACKAGE_GLOB" > "$WORKDIR/package-glob.txt"
echo "$(basename "$RELEASE_BODY_FILE")" > "$WORKDIR/release-body-file.txt"
