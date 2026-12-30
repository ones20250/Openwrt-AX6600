#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# Regression Test: Verify pre-update feed filtering, escape hatches, WRT_TEST safety,
# and defense against Mesa Rust / qt5base / pon_userspace feed side effects.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
FILTER_SCRIPT="$REPO_ROOT/.github/scripts/filter-disabled-feeds.sh"
PREPARE_HOST="$REPO_ROOT/.github/scripts/prepare-build-host.sh"
WORKFLOW_FILE="$REPO_ROOT/.github/workflows/WRT-CORE.yml"

BASH_BIN="${BASH:-}"
if [ -z "$BASH_BIN" ] || ! "$BASH_BIN" -c "true" 2>/dev/null; then
	if command -v bash >/dev/null 2>&1 && bash -c "true" 2>/dev/null; then
		BASH_BIN="bash"
	elif [ -x "/bin/bash" ]; then
		BASH_BIN="/bin/bash"
	elif [ -x "/usr/bin/bash" ]; then
		BASH_BIN="/usr/bin/bash"
	elif [ -x "C:/Program Files/Git/bin/bash.exe" ]; then
		BASH_BIN="C:/Program Files/Git/bin/bash.exe"
	else
		BASH_BIN="sh"
	fi
fi

echo "=== Running Feed Filtering & Side-Effect Regression Tests ==="

for req in "$FILTER_SCRIPT" "$PREPARE_HOST" "$WORKFLOW_FILE"; do
	if [ ! -f "$req" ]; then
		echo "FAIL: Required file not found: $req" >&2
		exit 1
	fi
done

TMP_DIR="$(mktemp -d 2>/dev/null || mktemp -d -t 'feed_filter_test')"
trap 'rm -rf "$TMP_DIR"' EXIT

# -----------------------------------------------------------------------------
# Test 1: Static check - WRT-CORE.yml runs filter-disabled-feeds.sh before feeds update/install
# -----------------------------------------------------------------------------
echo "--- Test 1: Verify WRT-CORE.yml invokes filter-disabled-feeds.sh before feeds update/install ---"
awk '
	/filter-disabled-feeds\.sh/ { f_line = NR }
	/\.\/scripts\/feeds update -a/ { u_line = NR }
	/\.\/scripts\/feeds install -a/ { i_line = NR }
	END {
		if (!f_line || !u_line || !i_line || f_line >= u_line || u_line >= i_line) {
			exit 1
		}
	}
' "$WORKFLOW_FILE" || {
	echo "FAIL: filter-disabled-feeds.sh must run before ./scripts/feeds update -a and install -a in $WORKFLOW_FILE!" >&2
	exit 1
}
echo "PASS: WRT-CORE.yml invokes filter-disabled-feeds.sh prior to feeds update/install."

make_sample_workspace() {
	local ws="$1"
	local profile="${2:-PURE}"
	rm -rf "$ws"
	mkdir -p "$ws/Config" "$ws/wrt/scripts" "$ws/wrt/feeds/video" "$ws/wrt/package/feeds/video" "$ws/wrt/feeds/packages"

	cp "$REPO_ROOT/Config/IPQ60XX-WIFI-YES.txt" "$ws/Config/"
	cp "$REPO_ROOT/Config/GENERAL_AX6600.txt" "$ws/Config/"
	cp "$REPO_ROOT/Config/GENERAL_AX6600_PLUS.txt" "$ws/Config/"

	cat << 'EOF' > "$ws/wrt/feeds.conf.default"
src-git packages https://github.com/immortalwrt/packages.git;openwrt-25.12
src-git luci https://github.com/immortalwrt/luci.git;openwrt-25.12
src-git routing https://github.com/immortalwrt/routing.git;openwrt-25.12
src-git telephony https://github.com/immortalwrt/telephony.git;openwrt-25.12
src-git video https://github.com/openwrt/video.git;openwrt-25.12
src-git pon_drivers https://git.openwrt.org/feed/pon_drivers.git
src-git pon_userspace https://git.openwrt.org/feed/pon_userspace.git
#src-git commented_out https://example.com/commented.git
EOF
	if [ "$profile" = "PLUS" ]; then
		echo "src-git passwall_packages https://github.com/Openwrt-Passwall/openwrt-passwall-packages" >> "$ws/wrt/feeds.conf.default"
	fi
}

assert_active_feed() {
	local file="$1"
	local feed="$2"
	if ! grep -Eq "^[[:space:]]*src-[A-Za-z0-9_-]+[[:space:]]+${feed}([[:space:]]|$)" "$file"; then
		echo "FAIL: Expected feed '$feed' to remain active in $file!" >&2
		cat "$file" >&2
		exit 1
	fi
}

assert_disabled_feed() {
	local file="$1"
	local feed="$2"
	if grep -Eq "^[[:space:]]*src-[A-Za-z0-9_-]+[[:space:]]+${feed}([[:space:]]|$)" "$file"; then
		echo "FAIL: Expected feed '$feed' to be commented out in $file!" >&2
		cat "$file" >&2
		exit 1
	fi
	if ! grep -Fq "# disabled by CI (CONFIG_FEED_${feed}=n):" "$file"; then
		echo "FAIL: Missing CI disable marker for '$feed' in $file!" >&2
		cat "$file" >&2
		exit 1
	fi
}

# -----------------------------------------------------------------------------
# Test 2: PURE profile excludes video, pon_drivers, pon_userspace; keeps core feeds
# -----------------------------------------------------------------------------
echo "--- Test 2: PURE profile excludes disabled feeds and cleans stale dirs ---"
WS2="$TMP_DIR/ws2"
make_sample_workspace "$WS2" "PURE"
touch "$WS2/wrt/feeds/video.index" "$WS2/wrt/feeds/video.targetindex"
(
	cd "$WS2/wrt"
	GITHUB_WORKSPACE="$WS2" WRT_CONFIG="IPQ60XX-WIFI-YES" WRT_PROFILE="PURE" WRT_EXTRA_CONFIG="" WRT_PACKAGE="" \
		"$BASH_BIN" "$FILTER_SCRIPT"
) >/dev/null 2>&1

assert_active_feed "$WS2/wrt/feeds.conf.default" "packages"
assert_active_feed "$WS2/wrt/feeds.conf.default" "luci"
assert_active_feed "$WS2/wrt/feeds.conf.default" "routing"
assert_active_feed "$WS2/wrt/feeds.conf.default" "telephony"
assert_disabled_feed "$WS2/wrt/feeds.conf.default" "video"
assert_disabled_feed "$WS2/wrt/feeds.conf.default" "pon_drivers"
assert_disabled_feed "$WS2/wrt/feeds.conf.default" "pon_userspace"

if [ -e "$WS2/wrt/feeds/video" ] || [ -e "$WS2/wrt/feeds/video.index" ] || [ -e "$WS2/wrt/feeds/video.targetindex" ] || [ -e "$WS2/wrt/package/feeds/video" ]; then
	echo "FAIL: Stale disabled feed directory or index for video was not removed!" >&2
	exit 1
fi
if [ ! -d "$WS2/wrt/feeds/packages" ]; then
	echo "FAIL: Active feed directory feeds/packages should NOT be touched!" >&2
	exit 1
fi
echo "PASS: PURE profile excluded video/pon_drivers/pon_userspace and kept core feeds intact."

# -----------------------------------------------------------------------------
# Test 3: PLUS profile preserves passwall_packages alongside core feeds
# -----------------------------------------------------------------------------
echo "--- Test 3: PLUS profile keeps passwall_packages and core feeds active ---"
WS3="$TMP_DIR/ws3"
make_sample_workspace "$WS3" "PLUS"
(
	cd "$WS3/wrt"
	GITHUB_WORKSPACE="$WS3" WRT_CONFIG="IPQ60XX-WIFI-YES" WRT_PROFILE="PLUS" \
		WRT_EXTRA_CONFIG="./Config/GENERAL_AX6600_PLUS.txt" WRT_PACKAGE="" \
		"$BASH_BIN" "$FILTER_SCRIPT"
) >/dev/null 2>&1

assert_active_feed "$WS3/wrt/feeds.conf.default" "packages"
assert_active_feed "$WS3/wrt/feeds.conf.default" "luci"
assert_active_feed "$WS3/wrt/feeds.conf.default" "passwall_packages"
assert_disabled_feed "$WS3/wrt/feeds.conf.default" "video"
assert_disabled_feed "$WS3/wrt/feeds.conf.default" "pon_drivers"
assert_disabled_feed "$WS3/wrt/feeds.conf.default" "pon_userspace"

# Idempotency check
cp "$WS3/wrt/feeds.conf.default" "$TMP_DIR/ws3_feeds_before"
(
	cd "$WS3/wrt"
	GITHUB_WORKSPACE="$WS3" WRT_CONFIG="IPQ60XX-WIFI-YES" WRT_PROFILE="PLUS" \
		WRT_EXTRA_CONFIG="./Config/GENERAL_AX6600_PLUS.txt" WRT_PACKAGE="" \
		"$BASH_BIN" "$FILTER_SCRIPT"
) >/dev/null 2>&1
diff -u "$TMP_DIR/ws3_feeds_before" "$WS3/wrt/feeds.conf.default"
echo "PASS: PLUS profile filtered disabled feeds idempotently and preserved passwall_packages."

# -----------------------------------------------------------------------------
# Test 4: Escape hatch via WRT_PACKAGE overrides CONFIG_FEED_video=n
# -----------------------------------------------------------------------------
echo "--- Test 4: WRT_PACKAGE CONFIG_FEED_video=y escape hatch preserves video feed ---"
WS4="$TMP_DIR/ws4"
make_sample_workspace "$WS4" "PLUS"
(
	cd "$WS4/wrt"
	GITHUB_WORKSPACE="$WS4" WRT_CONFIG="IPQ60XX-WIFI-YES" WRT_PROFILE="PLUS" \
		WRT_EXTRA_CONFIG="./Config/GENERAL_AX6600_PLUS.txt" \
		WRT_PACKAGE='CONFIG_PACKAGE_htop=y\nCONFIG_FEED_video=y' \
		"$BASH_BIN" "$FILTER_SCRIPT"
) >/dev/null 2>&1

assert_active_feed "$WS4/wrt/feeds.conf.default" "video"
assert_active_feed "$WS4/wrt/feeds.conf.default" "passwall_packages"
assert_disabled_feed "$WS4/wrt/feeds.conf.default" "pon_drivers"
assert_disabled_feed "$WS4/wrt/feeds.conf.default" "pon_userspace"
if [ ! -d "$WS4/wrt/feeds/video" ]; then
	echo "FAIL: Overridden active feed dir feeds/video should not be deleted!" >&2
	exit 1
fi

# Re-running with video enabled on an already-filtered feeds.conf.default restores video
# while keeping unrelated commented-out lines untouched, even when all feeds become enabled
WS4B="$TMP_DIR/ws4b"
make_sample_workspace "$WS4B" "PURE"
(
	cd "$WS4B/wrt"
	GITHUB_WORKSPACE="$WS4B" WRT_CONFIG="IPQ60XX-WIFI-YES" WRT_PROFILE="PURE" WRT_EXTRA_CONFIG="" WRT_PACKAGE="" \
		"$BASH_BIN" "$FILTER_SCRIPT"
	GITHUB_WORKSPACE="$WS4B" WRT_CONFIG="IPQ60XX-WIFI-YES" WRT_PROFILE="PURE" WRT_EXTRA_CONFIG="" \
		WRT_PACKAGE='# 100% safe\nCONFIG_FEED_video=y' \
		"$BASH_BIN" "$FILTER_SCRIPT"
) >/dev/null 2>&1
assert_active_feed "$WS4B/wrt/feeds.conf.default" "video"
assert_disabled_feed "$WS4B/wrt/feeds.conf.default" "pon_drivers"
grep -Fxq "#src-git commented_out https://example.com/commented.git" "$WS4B/wrt/feeds.conf.default"

(
	cd "$WS4B/wrt"
	GITHUB_WORKSPACE="$WS4B" WRT_CONFIG="IPQ60XX-WIFI-YES" WRT_PROFILE="PURE" WRT_EXTRA_CONFIG="" \
		WRT_PACKAGE='CONFIG_FEED_video=y\nCONFIG_FEED_pon_drivers=y\nCONFIG_FEED_pon_userspace=y' \
		"$BASH_BIN" "$FILTER_SCRIPT"
) >/dev/null 2>&1
assert_active_feed "$WS4B/wrt/feeds.conf.default" "video"
assert_active_feed "$WS4B/wrt/feeds.conf.default" "pon_drivers"
assert_active_feed "$WS4B/wrt/feeds.conf.default" "pon_userspace"
grep -Fxq "#src-git commented_out https://example.com/commented.git" "$WS4B/wrt/feeds.conf.default"
echo "PASS: WRT_PACKAGE CONFIG_FEED_video=y escape hatch preserved and restored video feed cleanly."

# -----------------------------------------------------------------------------
# Test 5: Escape hatch & override precedence with Config/PRIVATE.txt
# -----------------------------------------------------------------------------
echo "--- Test 5: Config/PRIVATE.txt escape hatch and override precedence ---"
WS5="$TMP_DIR/ws5"
make_sample_workspace "$WS5" "PURE"
printf 'CONFIG_FEED_video=y\r\nCONFIG_FEED_pon_userspace=y\r\n' > "$WS5/Config/PRIVATE.txt"
(
	cd "$WS5/wrt"
	GITHUB_WORKSPACE="$WS5" WRT_CONFIG="IPQ60XX-WIFI-YES" WRT_PROFILE="PURE" WRT_EXTRA_CONFIG="" WRT_PACKAGE="" \
		"$BASH_BIN" "$FILTER_SCRIPT"
) >/dev/null 2>&1

assert_active_feed "$WS5/wrt/feeds.conf.default" "video"
assert_active_feed "$WS5/wrt/feeds.conf.default" "pon_userspace"
assert_disabled_feed "$WS5/wrt/feeds.conf.default" "pon_drivers"

# PRIVATE.txt comes after WRT_PACKAGE in Settings.sh, so PRIVATE.txt =n overrides WRT_PACKAGE =y
WS5B="$TMP_DIR/ws5b"
make_sample_workspace "$WS5B" "PURE"
printf '# CONFIG_FEED_video is not set\n' > "$WS5B/Config/PRIVATE.txt"
(
	cd "$WS5B/wrt"
	GITHUB_WORKSPACE="$WS5B" WRT_CONFIG="IPQ60XX-WIFI-YES" WRT_PROFILE="PURE" WRT_EXTRA_CONFIG="" \
		WRT_PACKAGE='CONFIG_FEED_video=y' \
		"$BASH_BIN" "$FILTER_SCRIPT"
) >/dev/null 2>&1

assert_disabled_feed "$WS5B/wrt/feeds.conf.default" "video"
echo "PASS: Config/PRIVATE.txt escape hatch and precedence verified."

# -----------------------------------------------------------------------------
# Test 6: WRT_TEST=true & *test* config name isolation
# -----------------------------------------------------------------------------
echo "--- Test 6: WRT_TEST=true safety & *test* config skips GENERAL_AX6600.txt ---"
WS6A="$TMP_DIR/ws6a"
make_sample_workspace "$WS6A" "PLUS"
(
	cd "$WS6A/wrt"
	GITHUB_WORKSPACE="$WS6A" WRT_CONFIG="IPQ60XX-WIFI-YES" WRT_PROFILE="PLUS" \
		WRT_EXTRA_CONFIG="./Config/GENERAL_AX6600_PLUS.txt" WRT_TEST="true" WRT_PACKAGE="" \
		"$BASH_BIN" "$FILTER_SCRIPT"
) >/dev/null 2>&1

assert_disabled_feed "$WS6A/wrt/feeds.conf.default" "video"
assert_disabled_feed "$WS6A/wrt/feeds.conf.default" "pon_drivers"
assert_disabled_feed "$WS6A/wrt/feeds.conf.default" "pon_userspace"

# Config containing "test" in WRT_CONFIG skips GENERAL_AX6600.txt (matching Custom Settings)
WS6B="$TMP_DIR/ws6b"
make_sample_workspace "$WS6B" "PURE"
printf 'CONFIG_TARGET_qualcommax=y\n' > "$WS6B/Config/my_test_cfg.txt"
(
	cd "$WS6B/wrt"
	GITHUB_WORKSPACE="$WS6B" WRT_CONFIG="my_test_cfg" WRT_PROFILE="PURE" WRT_EXTRA_CONFIG="" WRT_PACKAGE="" \
		"$BASH_BIN" "$FILTER_SCRIPT"
) >/dev/null 2>&1

assert_active_feed "$WS6B/wrt/feeds.conf.default" "video"
assert_active_feed "$WS6B/wrt/feeds.conf.default" "pon_drivers"
assert_active_feed "$WS6B/wrt/feeds.conf.default" "pon_userspace"
echo "PASS: WRT_TEST=true and *test* config isolation behaved safely."

# -----------------------------------------------------------------------------
# Test 7: Alternate config, feeds.conf, src-link/tabs/CRLF, prefix names, and comments
# -----------------------------------------------------------------------------
echo "--- Test 7: feeds.conf, src-link, prefix collision, CRLF, and comment safety ---"
WS7="$TMP_DIR/ws7"
make_sample_workspace "$WS7" "PURE"
printf 'CONFIG_TARGET_qualcommax=y\n#CONFIG_FEED_packages=n\n' > "$WS7/Config/ALT_BOARD.txt"
cat << 'EOF' > "$WS7/wrt/feeds.conf"
src-git	packages	https://example.com/packages.git
src-link	pon	/tmp/pon
src-git-full	pon_drivers	https://example.com/pon_drivers.git
src-include	extra.conf
src-git	video	https://example.com/video.git
EOF
(
	cd "$WS7/wrt"
	GITHUB_WORKSPACE="$WS7" WRT_CONFIG="ALT_BOARD" WRT_PROFILE="PURE" WRT_EXTRA_CONFIG="" \
		WRT_PACKAGE=$'-n\nCONFIG_PACKAGE_curl=y' \
		"$BASH_BIN" "$FILTER_SCRIPT"
) >/dev/null 2>&1

assert_active_feed "$WS7/wrt/feeds.conf" "packages"
assert_active_feed "$WS7/wrt/feeds.conf" "pon"
grep -Fxq "src-include	extra.conf" "$WS7/wrt/feeds.conf"
assert_disabled_feed "$WS7/wrt/feeds.conf" "pon_drivers"
assert_disabled_feed "$WS7/wrt/feeds.conf" "video"
echo "PASS: feeds.conf, tabs, src-link, src-include, prefix collision, and commented #CONFIG_FEED_*=n handled accurately."

# -----------------------------------------------------------------------------
# Test 7b: Simulated CI Update Feeds step verifies disabled feeds never enter feeds/ or .config-package.in
# -----------------------------------------------------------------------------
echo "--- Test 7b: Simulated CI Update Feeds skips video/pon_drivers/pon_userspace end-to-end ---"
WS7B="$TMP_DIR/ws7b"
make_sample_workspace "$WS7B" "PLUS"
rm -rf "$WS7B/wrt/feeds" "$WS7B/wrt/package/feeds"
mkdir -p "$WS7B/wrt/scripts" "$WS7B/wrt/package/feeds"
cat << 'EOF' > "$WS7B/wrt/scripts/feeds"
#!/usr/bin/env bash
set -euo pipefail
cmd="${1:-}"
shift || true
CONF="feeds.conf"
[ -f "$CONF" ] || CONF="feeds.conf.default"
active_feeds() {
	awk '!/^[[:space:]]*(#|$)/ && $1 ~ /^src-/ && $1 != "src-include" { print $2 }' "$CONF"
}
case "$cmd" in
	update)
		for f in $(active_feeds); do
			mkdir -p "feeds/$f"
			echo "$f" >> "feeds/.updated"
		done
		;;
	install)
		if [ "${1:-}" = "-a" ]; then
			for f in $(active_feeds); do
				mkdir -p "package/feeds/$f"
				echo "$f" >> "feeds/.installed"
			done
		elif [ "${1:-}" = "-f" ]; then
			shift
			for pkg in "$@"; do
				echo "$pkg" >> "feeds/.forced_pkgs"
			done
		fi
		;;
esac
EOF
chmod +x "$WS7B/wrt/scripts/feeds"
(
	cd "$WS7B/wrt"
	GITHUB_WORKSPACE="$WS7B" WRT_CONFIG="IPQ60XX-WIFI-YES" WRT_PROFILE="PLUS" \
		WRT_EXTRA_CONFIG="./Config/GENERAL_AX6600_PLUS.txt" WRT_PACKAGE="" \
		"$BASH_BIN" "$FILTER_SCRIPT"
	./scripts/feeds update -a
	./scripts/feeds install -a
	./scripts/feeds install -f python3-pysocks python3-unidecode
) >/dev/null 2>&1

for banned in video pon_drivers pon_userspace; do
	if [ -e "$WS7B/wrt/feeds/$banned" ] || [ -e "$WS7B/wrt/package/feeds/$banned" ]; then
		echo "FAIL: Disabled feed '$banned' was fetched/installed despite filter!" >&2
		exit 1
	fi
done
for required in packages luci routing telephony passwall_packages; do
	if [ ! -d "$WS7B/wrt/feeds/$required" ] || [ ! -d "$WS7B/wrt/package/feeds/$required" ]; then
		echo "FAIL: Required active feed '$required' was not fetched/installed!" >&2
		exit 1
	fi
done
grep -Fxq "python3-pysocks" "$WS7B/wrt/feeds/.forced_pkgs"
grep -Fxq "python3-unidecode" "$WS7B/wrt/feeds/.forced_pkgs"
echo "PASS: Simulated CI Update Feeds skipped disabled feeds and installed all required feeds."

# -----------------------------------------------------------------------------
# Test 8: Defense-in-depth when CONFIG_FEED_video=y escape hatch is active on PLUS
# -----------------------------------------------------------------------------
echo "--- Test 8: Escape hatch CONFIG_FEED_video=y on PLUS keeps MESA_RUST/bindgen/cbindgen off ---"
MOCK_BIN="$TMP_DIR/mock-bin"
MOCK_GO="$TMP_DIR/mock-go"
MOCK_LLVM="$TMP_DIR/mock-llvm"
mkdir -p "$MOCK_BIN" "$MOCK_GO/bin" "$MOCK_LLVM/bin"
cat << EOF > "$MOCK_GO/bin/go"
#!/usr/bin/env bash
if [ "\${1:-}" = "env" ] && [ "\${2:-}" = "GOROOT" ]; then echo "$MOCK_GO"; exit 0; fi
if [ "\${1:-}" = "version" ]; then echo "go version go1.24.0 linux/amd64"; exit 0; fi
EOF
ln -sf "$MOCK_GO/bin/go" "$MOCK_BIN/go"
cat << EOF > "$MOCK_BIN/llvm-config"
#!/usr/bin/env bash
if [ "\${1:-}" = "--prefix" ]; then echo "$MOCK_LLVM"; exit 0; fi
EOF
for t in clang opt llvm-dis llc llvm-strip; do
	cat << 'EOF' > "$MOCK_LLVM/bin/$t"
#!/usr/bin/env bash
prev=""
for a in "$@"; do
	[ "$a" = "--version" ] && echo "Ubuntu clang version 18.1.3"
	[ "$prev" = "-o" ] && : > "$a"
	prev="$a"
done
EOF
	cp "$MOCK_LLVM/bin/$t" "$MOCK_BIN/$t"
done
chmod +x "$MOCK_BIN/"* "$MOCK_GO/bin/go" "$MOCK_LLVM/bin/"*

W8="$TMP_DIR/w8_mesa"
mkdir -p "$W8/include" "$W8/build-reports"
printf 'RUST_VERSION:=1.99.1\n' > "$W8/include/rust-values.mk"
cat "$REPO_ROOT/Config/IPQ60XX-WIFI-YES.txt" "$REPO_ROOT/Config/GENERAL_AX6600.txt" "$REPO_ROOT/Config/GENERAL_AX6600_PLUS.txt" > "$W8/.config"
printf 'CONFIG_FEED_video=y\n' >> "$W8/.config"
(
	cd "$W8"
	PATH="$MOCK_BIN:$PATH" GITHUB_WORKSPACE="$W8" RUNNER_TEMP="$TMP_DIR" "$BASH_BIN" "$PREPARE_HOST"
) >/dev/null
grep -Fxq "CONFIG_RUST_TOOLCHAIN_PREBUILT=y" "$W8/.config"
grep -Fxq "# CONFIG_MESA_RUST is not set" "$W8/.config"
grep -Fxq "# CONFIG_BUILD_BINDGEN is not set" "$W8/.config"
grep -Fxq "# CONFIG_USE_CBINDGEN is not set" "$W8/.config"
grep -Fxq "# CONFIG_USE_CORROSION is not set" "$W8/.config"
echo "PASS: Defense-in-depth forces # CONFIG_MESA_RUST is not set even when video feed escape hatch is enabled."

echo "=== All Feed Filtering & Side-Effect Regression Tests Passed! ==="
