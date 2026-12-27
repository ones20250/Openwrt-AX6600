#!/usr/bin/env bash
set -euo pipefail

SCRIPT="$GITHUB_WORKSPACE/files/etc/uci-defaults/99-apk-repository-sanitize"
ROOT="$(mktemp -d)"
trap 'rm -rf "$ROOT"' EXIT
mkdir -p "$ROOT/etc/apk/repositories.d" "$ROOT/etc/apk/keys"
# Test fixture only; production firmware receives the real key from openwrt-keyring.
printf '%s\n' 'test fixture - not a production signing key' > "$ROOT/etc/apk/keys/immortalwrt-25.12.pem"

cat > "$ROOT/etc/apk/repositories.d/distfeeds.list" <<'EOF'
https://raw.githubusercontent.com/zsl8002/Openwrt-AX6600/apk-plus/example/targets/qualcommax/ipq60xx/packages/packages.adb
https://raw.githubusercontent.com/zsl8002/Openwrt-AX6600/apk-plus/example/packages/aarch64_cortex-a53/base/packages.adb
https://raw.githubusercontent.com/zsl8002/Openwrt-AX6600/apk-plus/example/packages/aarch64_cortex-a53/luci/packages.adb
https://raw.githubusercontent.com/zsl8002/Openwrt-AX6600/apk-plus/example/packages/aarch64_cortex-a53/packages/packages.adb
https://raw.githubusercontent.com/zsl8002/Openwrt-AX6600/apk-plus/example/packages/aarch64_cortex-a53/routing/packages.adb
https://raw.githubusercontent.com/zsl8002/Openwrt-AX6600/apk-plus/example/packages/aarch64_cortex-a53/telephony/packages.adb
https://raw.githubusercontent.com/zsl8002/Openwrt-AX6600/apk-plus/example/targets/qualcommax/ipq60xx/kmods/6.18.60/packages.adb
https://sourceforge.net/projects/openwrt-passwall-build/files/packages.adb
# https://raw.githubusercontent.com/example/packages/aarch64_cortex-a53/passwall_packages/packages.adb
EOF
cat > "$ROOT/etc/apk/repositories.d/customfeeds.list" <<'EOF'
https://sourceforge.net/projects/openwrt-passwall-build/files/custom.adb
# Custom feeds are intentionally disabled.
EOF
cat > "$ROOT/etc/apk/repositories" <<'EOF'
https://downloads.immortalwrt.org/releases/25.12.2/packages/aarch64_cortex-a53/base/packages.adb
https://downloads.openwrt.org/releases/25.12.2/packages/aarch64_cortex-a53/luci/packages.adb
EOF

AX6600_ROOT="$ROOT" sh "$SCRIPT"
DIST="$ROOT/etc/apk/repositories.d/distfeeds.list"
MIRROR="https://mirrors.vsean.net/openwrt/releases/25.12.2/packages/aarch64_cortex-a53"
TARGET='https://raw.githubusercontent.com/zsl8002/Openwrt-AX6600/apk-plus/example/targets/qualcommax/ipq60xx/packages/packages.adb'

grep -Fqx "$TARGET" "$DIST"
for feed in base luci packages routing telephony; do
  grep -Fqx "$MIRROR/$feed/packages.adb" "$DIST"
done
if grep -Eiq 'sourceforge\.net/projects/openwrt-passwall-build|passwall2|/kmods/|downloads\.openwrt\.org|downloads\.immortalwrt\.org|/packages/(x86_64|aarch64_cortex-a72|aarch64_generic)/' \
  "$ROOT/etc/apk/repositories" "$ROOT/etc/apk/repositories.d/"*.list; then
  echo "APK repository sanitizer test failed: stale/incorrect feed remains." >&2
  exit 1
fi
if grep -Ev '^[[:space:]]*(#|$)' "$ROOT/etc/apk/repositories" "$ROOT/etc/apk/repositories.d/customfeeds.list" | grep -q .; then
  echo "APK repository sanitizer test failed: unexpected secondary feed remains." >&2
  exit 1
fi
echo "APK repository sanitizer test passed."
