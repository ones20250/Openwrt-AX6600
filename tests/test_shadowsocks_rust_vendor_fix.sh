#!/usr/bin/env bash
# Regression Test: Verify prepare-shadowsocks-rust.sh converts cargo-vendor-github securely and idempotently
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
PREPARE_SS="$REPO_ROOT/.github/scripts/prepare-shadowsocks-rust.sh"
WORKFLOW_FILE="$REPO_ROOT/.github/workflows/WRT-CORE.yml"

if [ -n "${BASH:-}" ] && "$BASH" -c "true" 2>/dev/null; then
	BASH_BIN="$BASH"
elif [ -x "/bin/bash" ]; then
	BASH_BIN="/bin/bash"
else
	BASH_BIN="bash"
fi

TMP_DIR="$(mktemp -d 2>/dev/null || mktemp -d -t 'ss_rust_test')"
trap 'rm -rf "$TMP_DIR"' EXIT

make_sample_makefile() {
	local target="$1"
	mkdir -p "$(dirname "$target")"
	cat << 'EOF' > "$target"
include $(TOPDIR)/rules.mk

PKG_NAME:=shadowsocks-rust
PKG_VERSION:=1.24.0
PKG_RELEASE:=2

PKG_SOURCE:=$(PKG_NAME)-$(PKG_VERSION)-vendor.tar.zst
PKG_SOURCE_URL:=@OPENWRT
PKG_SOURCE_PROTO:=cargo-vendor-github
PKG_VENDOR_REPO:=shadowsocks/shadowsocks-rust
PKG_VENDOR_TAG:=v$(PKG_VERSION)
PKG_VENDOR_HASH:=a89865d1c5203de1b732017dd032e85f943d1592e8d3152eb7d2c4f3fca387bf
PKG_HASH:=27ab5b2afac5dbd037e08767efada6ca38a6a64e72ce05358f7ca7fe9e4ca895

RUST_PKG_FEATURES:=aead-cipher-2022,local-dns,local-http,local-redir,local-tun,local-tunnel

include $(INCLUDE_DIR)/package.mk
include $(INCLUDE_DIR)/rust-package.mk
EOF
}

echo "=== Running shadowsocks-rust Vendor Fallback & Integrity Tests ==="

# Test 1: Standard conversion preserves verified source hash, features, and sets CARGO_PKG_ARGS:=--locked
echo "--- Test 1: Convert cargo-vendor-github Makefile to verified source archive ---"
W1="$TMP_DIR/w1"
mkdir -p "$W1/include"
touch "$W1/include/rust-package.mk"
make_sample_makefile "$W1/feeds/packages/net/shadowsocks-rust/Makefile"

(cd "$W1" && "$BASH_BIN" "$PREPARE_SS") >/dev/null

MK1="$W1/feeds/packages/net/shadowsocks-rust/Makefile"
grep -Fxq 'PKG_SOURCE:=$(PKG_NAME)-$(PKG_VERSION).tar.gz' "$MK1"
grep -Fxq 'PKG_SOURCE_URL:=https://codeload.github.com/shadowsocks/shadowsocks-rust/tar.gz/v$(PKG_VERSION)?' "$MK1"
grep -Fxq 'PKG_HASH:=a89865d1c5203de1b732017dd032e85f943d1592e8d3152eb7d2c4f3fca387bf' "$MK1"
grep -Fxq 'RUST_PKG_FEATURES:=aead-cipher-2022,local-dns,local-http,local-redir,local-tun,local-tunnel' "$MK1"
grep -Fxq 'CARGO_PKG_ARGS:=--locked' "$MK1"
if grep -Eq 'cargo-vendor-github|PKG_VENDOR_' "$MK1"; then
	echo "FAIL: Leftover cargo-vendor variables in $MK1!" >&2
	exit 1
fi
echo "PASS: Makefile safely converted with PKG_VENDOR_HASH preserved."

# Test 2: Idempotency (running a second time produces identical file and exit 0)
echo "--- Test 2: Verify idempotent re-execution ---"
cp "$MK1" "$TMP_DIR/before_rerun"
(cd "$W1" && "$BASH_BIN" "$PREPARE_SS") >/dev/null
diff -u "$TMP_DIR/before_rerun" "$MK1"
echo "PASS: Second execution is strictly idempotent."

# Test 3: Legacy tree (no include/rust-package.mk) leaves Makefile untouched
echo "--- Test 3: Skip safely when include/rust-package.mk is absent ---"
W3="$TMP_DIR/w3"
make_sample_makefile "$W3/feeds/packages/net/shadowsocks-rust/Makefile"
cp "$W3/feeds/packages/net/shadowsocks-rust/Makefile" "$TMP_DIR/legacy_before"
(cd "$W3" && "$BASH_BIN" "$PREPARE_SS") >/dev/null
diff -u "$TMP_DIR/legacy_before" "$W3/feeds/packages/net/shadowsocks-rust/Makefile"
echo "PASS: Legacy tree safely skipped without modifying Makefile."

# Test 4: Missing Makefile skips safely
echo "--- Test 4: Skip safely when shadowsocks-rust Makefile does not exist ---"
W4="$TMP_DIR/w4"
mkdir -p "$W4/include"
touch "$W4/include/rust-package.mk"
(cd "$W4" && "$BASH_BIN" "$PREPARE_SS") >/dev/null
echo "PASS: Missing Makefile handled safely."

# Test 5: Reject unsafe PKG_VENDOR_HASH:=skip or missing PKG_VENDOR_HASH
echo "--- Test 5: Reject PKG_VENDOR_HASH:=skip or invalid hash ---"
W5="$TMP_DIR/w5"
mkdir -p "$W5/include"
touch "$W5/include/rust-package.mk"
make_sample_makefile "$W5/feeds/packages/net/shadowsocks-rust/Makefile"
sed -i 's/^PKG_VENDOR_HASH:=.*/PKG_VENDOR_HASH:=skip/' "$W5/feeds/packages/net/shadowsocks-rust/Makefile"
set +e
(cd "$W5" && "$BASH_BIN" "$PREPARE_SS") 2>/dev/null
EXIT5=$?
set -e
if [ "$EXIT5" -eq 0 ]; then
	echo "FAIL: Expected prepare-shadowsocks-rust.sh to reject PKG_VENDOR_HASH:=skip!" >&2
	exit 1
fi
echo "PASS: Strictly rejected PKG_VENDOR_HASH:=skip (exit $EXIT5)."

# Test 6: Reject PKG_HASH:=skip on already-converted or non-vendor Makefile
echo "--- Test 6: Reject PKG_HASH:=skip on non-vendor Makefile ---"
W6="$TMP_DIR/w6"
mkdir -p "$W6/include" "$W6/feeds/packages/net/shadowsocks-rust"
touch "$W6/include/rust-package.mk"
cat << 'EOF' > "$W6/feeds/packages/net/shadowsocks-rust/Makefile"
PKG_NAME:=shadowsocks-rust
PKG_SOURCE:=shadowsocks-rust-1.24.0.tar.gz
PKG_HASH:=skip
include $(INCLUDE_DIR)/rust-package.mk
EOF
set +e
(cd "$W6" && "$BASH_BIN" "$PREPARE_SS") 2>/dev/null
EXIT6=$?
set -e
if [ "$EXIT6" -eq 0 ]; then
	echo "FAIL: Expected prepare-shadowsocks-rust.sh to reject PKG_HASH:=skip!" >&2
	exit 1
fi
echo "PASS: Strictly rejected non-vendor PKG_HASH:=skip (exit $EXIT6)."

# Test 7: Verify WRT-CORE.yml invokes prepare-shadowsocks-rust.sh after prepare-i2c-tools.sh
echo "--- Test 7: Verify WRT-CORE.yml calls prepare-shadowsocks-rust.sh ---"
awk '
	/prepare-i2c-tools\.sh/ { i2c_line = NR }
	/prepare-shadowsocks-rust\.sh/ { ss_line = NR }
	/Custom Settings/ { settings_line = NR }
	END {
		if (!i2c_line || !ss_line || !settings_line || ss_line <= i2c_line || ss_line >= settings_line) {
			exit 1
		}
	}
' "$WORKFLOW_FILE" || {
	echo "FAIL: prepare-shadowsocks-rust.sh ordering check failed in $WORKFLOW_FILE!" >&2
	exit 1
}
echo "PASS: WRT-CORE.yml properly invokes prepare-shadowsocks-rust.sh in Custom Packages."

# Test 8: Verify GNU Make variable precedence if make is installed (CARGO_PKG_ARGS resolves to --locked without --offline)
echo "--- Test 8: Verify GNU Make CARGO_PKG_ARGS precedence ---"
if command -v make >/dev/null 2>&1; then
	W8="$TMP_DIR/w8"
	mkdir -p "$W8/include" "$W8/feeds/packages/net/shadowsocks-rust"
	touch "$W8/rules.mk"
	cat << 'EOF' > "$W8/include/rust-package.mk"
CARGO_PKG_ARGS = $(if $(PKG_SKIP_DOWNLOAD),,--offline)
CARGO_PKG_ARGS += --locked
EOF
	cat << 'EOF' > "$W8/include/package.mk"
# mock
EOF
	make_sample_makefile "$W8/feeds/packages/net/shadowsocks-rust/Makefile"
	(cd "$W8" && "$BASH_BIN" "$PREPARE_SS") >/dev/null
	cat << 'EOF' > "$W8/test_eval.mk"
TOPDIR := .
INCLUDE_DIR := ./include
PKG_SKIP_DOWNLOAD :=
include feeds/packages/net/shadowsocks-rust/Makefile
.PHONY: print-args
print-args:
	@printf '%s\n' '$(CARGO_PKG_ARGS)'
EOF
	EVAL_ARGS=$(make -C "$W8" --no-print-directory -s -f test_eval.mk print-args)
	if [ "$EVAL_ARGS" != "--locked" ]; then
		echo "FAIL: Expected GNU Make CARGO_PKG_ARGS to equal '--locked', got '$EVAL_ARGS'!" >&2
		exit 1
	fi
	echo "PASS: GNU Make resolved CARGO_PKG_ARGS cleanly to '--locked' (no --offline)."
else
	echo "SKIP: 'make' not installed in local shell; skipping GNU Make runtime check."
fi

echo "=== All shadowsocks-rust vendor fix tests passed! ==="
