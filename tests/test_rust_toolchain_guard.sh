#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# Regression Test: Verify core-tree Rust toolchain migration, PURE/PLUS isolation,
# static libstd safety for shadowsocks-rust, and kernel Rust exclusion gates.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
PREPARE_HOST="$REPO_ROOT/.github/scripts/prepare-build-host.sh"
PREPARE_RUST="$REPO_ROOT/.github/scripts/prepare-rust.sh"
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

echo "=== Running Rust Toolchain Migration & Kernel Safety Guard Tests ==="

for req in "$PREPARE_HOST" "$PREPARE_RUST" "$WORKFLOW_FILE"; do
	if [ ! -f "$req" ]; then
		echo "FAIL: Required file not found: $req" >&2
		exit 1
	fi
done

TMP_DIR="$(mktemp -d 2>/dev/null || mktemp -d -t 'rust_guard_test')"
trap 'rm -rf "$TMP_DIR"' EXIT

# Create mocked host toolchain binaries in PATH (go, llvm-config, clang, opt, llvm-dis, llc, llvm-strip, rustup, make)
MOCK_BIN="$TMP_DIR/mock-bin"
MOCK_GO="$TMP_DIR/mock-go"
MOCK_LLVM="$TMP_DIR/mock-llvm"
MOCK_RUST="$TMP_DIR/mock-rust"
mkdir -p "$MOCK_BIN" "$MOCK_GO/bin" "$MOCK_LLVM/bin" "$MOCK_RUST/bin" "$MOCK_RUST/lib/rustlib/aarch64-unknown-linux-musl/lib"

cat << EOF > "$MOCK_GO/bin/go"
#!/usr/bin/env bash
if [ "\${1:-}" = "env" ] && [ "\${2:-}" = "GOROOT" ]; then
	echo "$MOCK_GO"
	exit 0
fi
if [ "\${1:-}" = "version" ]; then
	echo "go version go1.24.0 linux/amd64"
	exit 0
fi
exit 0
EOF
ln -sf "$MOCK_GO/bin/go" "$MOCK_BIN/go"

cat << EOF > "$MOCK_BIN/llvm-config"
#!/usr/bin/env bash
if [ "\${1:-}" = "--prefix" ]; then
	echo "$MOCK_LLVM"
	exit 0
fi
exit 0
EOF

for llvm_tool in clang opt llvm-dis llc llvm-strip; do
	cat << 'EOF' > "$MOCK_LLVM/bin/$llvm_tool"
#!/usr/bin/env bash
if [ -n "${MOCK_CLANG_LOG:-}" ]; then
	echo "$0 $*" >> "$MOCK_CLANG_LOG"
fi
prev=""
for arg in "$@"; do
	if [ "$arg" = "--version" ]; then
		echo "Ubuntu clang version 18.1.3"
	elif [ "$prev" = "-o" ]; then
		: > "$arg"
	fi
	prev="$arg"
done
exit 0
EOF
	cp "$MOCK_LLVM/bin/$llvm_tool" "$MOCK_BIN/$llvm_tool"
done

for rtool in cargo rustc rustdoc; do
	cat << 'EOF' > "$MOCK_RUST/bin/$rtool"
#!/usr/bin/env bash
if [ "${1:-}" = "--version" ]; then
	echo "rustc 1.99.1"
fi
exit 0
EOF
done

cat << EOF > "$MOCK_BIN/rustup"
#!/usr/bin/env bash
case "\${1:-}" in
	show)
		echo "stable-x86_64-unknown-linux-gnu (default)"
		;;
	target)
		exit 0
		;;
	run)
		if [ "\${3:-}" = "rustc" ] && [ "\${4:-}" = "--print" ] && [ "\${5:-}" = "sysroot" ]; then
			echo "$MOCK_RUST"
		fi
		;;
esac
exit 0
EOF

cat << 'EOF' > "$MOCK_BIN/make"
#!/usr/bin/env bash
for arg in "$@"; do
	if [ "$arg" = "ci-rust-target" ]; then
		echo "aarch64-unknown-linux-musl"
		exit 0
	fi
done
if [ -n "${MOCK_MAKE_LOG:-}" ]; then
	echo "$*" >> "$MOCK_MAKE_LOG"
fi
exit 0
EOF

chmod +x "$MOCK_BIN/"* "$MOCK_GO/bin/go" "$MOCK_LLVM/bin/"* "$MOCK_RUST/bin/"*

setup_core_tree() {
	local dir="$1"
	rm -rf "$dir"
	mkdir -p "$dir/include" "$dir/build-reports"
	printf 'RUST_VERSION:=1.99.1\n' > "$dir/include/rust-values.mk"
	touch "$dir/rules.mk"
}

run_prepare_host() {
	local workdir="$1"
	(
		cd "$workdir"
		PATH="$MOCK_BIN:$PATH" GITHUB_WORKSPACE="$workdir" RUNNER_TEMP="$TMP_DIR" "$BASH_BIN" "$PREPARE_HOST"
	) >/dev/null
}

run_prepare_rust() {
	local workdir="$1"
	(
		cd "$workdir"
		PATH="$MOCK_BIN:$PATH" GITHUB_WORKSPACE="$workdir" "$BASH_BIN" "$PREPARE_RUST"
	)
}

# -----------------------------------------------------------------------------
# Test 1: PURE profile on core-tree layout (no feeds/packages/lang/rust)
# -----------------------------------------------------------------------------
echo "--- Test 1: PURE profile disables Rust toolchain and skips feed rust cleanly ---"
W1="$TMP_DIR/w1"
setup_core_tree "$W1"
cat "$REPO_ROOT/Config/IPQ60XX-WIFI-YES.txt" "$REPO_ROOT/Config/GENERAL_AX6600.txt" > "$W1/.config"
run_prepare_host "$W1"

grep -Fxq "CONFIG_RUST_TOOLCHAINOPTS=y" "$W1/.config"
grep -Fxq "CONFIG_RUST_TOOLCHAIN_NONE=y" "$W1/.config"
grep -Fxq "# CONFIG_RUST_TOOLCHAIN_PREBUILT is not set" "$W1/.config"
grep -Fxq "# CONFIG_KERNEL_RUST is not set" "$W1/.config"
grep -Fxq "# CONFIG_BUILD_BINDGEN is not set" "$W1/.config"
grep -Fxq "# CONFIG_USE_CBINDGEN is not set" "$W1/.config"
grep -Fxq "# CONFIG_USE_CORROSION is not set" "$W1/.config"
grep -Fxq "# CONFIG_MESA_RUST is not set" "$W1/.config"
if grep -q "^CONFIG_USE_RUST_TOOLCHAIN=y" "$W1/.config"; then
	echo "FAIL: PURE should not enable CONFIG_USE_RUST_TOOLCHAIN=y!" >&2
	exit 1
fi
grep -Fq "Core Rust toolchain: none (not required)" "$W1/build-reports/host-toolchains.txt"

run_prepare_rust "$W1" >/dev/null
grep -Fq "Rust toolchain: disabled" "$W1/build-reports/rust-toolchain.txt"
echo "PASS: PURE profile isolates Rust and prepare-rust.sh succeeds."

# -----------------------------------------------------------------------------
# Test 2: PURE profile with CONFIG_EXPERIMENTAL=y stays isolated from Rust
# -----------------------------------------------------------------------------
echo "--- Test 2: PURE with CONFIG_EXPERIMENTAL=y still keeps Rust disabled ---"
W2="$TMP_DIR/w2"
setup_core_tree "$W2"
cat "$REPO_ROOT/Config/IPQ60XX-WIFI-YES.txt" "$REPO_ROOT/Config/GENERAL_AX6600.txt" > "$W2/.config"
printf 'CONFIG_EXPERIMENTAL=y\nCONFIG_PACKAGE_trust=y\n' >> "$W2/.config"
run_prepare_host "$W2"

grep -Fxq "CONFIG_RUST_TOOLCHAINOPTS=y" "$W2/.config"
grep -Fxq "CONFIG_RUST_TOOLCHAIN_NONE=y" "$W2/.config"
grep -Fxq "# CONFIG_RUST_TOOLCHAIN_PREBUILT is not set" "$W2/.config"
echo "PASS: PURE with EXPERIMENTAL=y and unrelated 'trust' package keeps Rust disabled."

# -----------------------------------------------------------------------------
# Test 3: PLUS profile enables core-tree prebuilt Rust, static libstd, no kernel Rust
# -----------------------------------------------------------------------------
echo "--- Test 3: PLUS profile enables prebuilt Rust, disables dynamic libstd & kernel Rust ---"
W3="$TMP_DIR/w3"
setup_core_tree "$W3"
cat "$REPO_ROOT/Config/IPQ60XX-WIFI-YES.txt" "$REPO_ROOT/Config/GENERAL_AX6600.txt" "$REPO_ROOT/Config/GENERAL_AX6600_PLUS.txt" > "$W3/.config"
run_prepare_host "$W3"

grep -Fxq "CONFIG_RUST_TOOLCHAINOPTS=y" "$W3/.config"
grep -Fxq "CONFIG_RUST_TOOLCHAIN_PREBUILT=y" "$W3/.config"
grep -Fxq "# CONFIG_RUST_TOOLCHAIN_NONE is not set" "$W3/.config"
grep -Fxq "# CONFIG_RUST_PREFER_DYNAMIC is not set" "$W3/.config"
grep -Fxq "# CONFIG_KERNEL_RUST is not set" "$W3/.config"
grep -Fxq "# CONFIG_BUILD_BINDGEN is not set" "$W3/.config"
grep -Fxq "# CONFIG_USE_CBINDGEN is not set" "$W3/.config"
grep -Fxq "# CONFIG_USE_CORROSION is not set" "$W3/.config"
grep -Fxq "# CONFIG_MESA_RUST is not set" "$W3/.config"
grep -Fq "Core Rust toolchain: prebuilt (core-tree, static-libstd, kernel-rust=n)" "$W3/build-reports/host-toolchains.txt"

# Simulate defconfig expansion in PLUS
printf 'CONFIG_USE_RUST_PREBUILT=y\nCONFIG_USE_RUST_TOOLCHAIN=y\nCONFIG_PACKAGE_shadowsocks-rust-sslocal=y\n' >> "$W3/.config"
run_prepare_rust "$W3" >/dev/null
grep -Fq "Rust toolchain: core-tree (prebuilt)" "$W3/build-reports/rust-toolchain.txt"
grep -Fq "Rust version: 1.99.1" "$W3/build-reports/rust-toolchain.txt"
grep -Fq "Rust target: aarch64-unknown-linux-musl" "$W3/build-reports/rust-toolchain.txt"
echo "PASS: PLUS profile configures prebuilt core-tree Rust safely."

# -----------------------------------------------------------------------------
# Test 4: PLUS with passwall2 overridden =n does not enable Rust
# -----------------------------------------------------------------------------
echo "--- Test 4: PLUS with passwall2 and Shadowsocks_Rust_Client disabled stays Rust-free ---"
W4="$TMP_DIR/w4"
setup_core_tree "$W4"
cat "$REPO_ROOT/Config/IPQ60XX-WIFI-YES.txt" "$REPO_ROOT/Config/GENERAL_AX6600.txt" "$REPO_ROOT/Config/GENERAL_AX6600_PLUS.txt" > "$W4/.config"
printf 'CONFIG_PACKAGE_luci-app-passwall2=n\n# CONFIG_PACKAGE_luci-app-passwall2_INCLUDE_Shadowsocks_Rust_Client is not set\n' >> "$W4/.config"
run_prepare_host "$W4"

grep -Fxq "CONFIG_RUST_TOOLCHAIN_NONE=y" "$W4/.config"
grep -Fxq "# CONFIG_RUST_TOOLCHAIN_PREBUILT is not set" "$W4/.config"
echo "PASS: Overridden passwall2=n keeps Rust toolchain disabled."

# -----------------------------------------------------------------------------
# Test 5: PURE + luci-app-passwall2=y (without explicit Shadowsocks_Rust_Client) enables Rust
# -----------------------------------------------------------------------------
echo "--- Test 5: PURE + luci-app-passwall2=y detects implicit aarch64 Rust dependency ---"
W5="$TMP_DIR/w5"
setup_core_tree "$W5"
cat "$REPO_ROOT/Config/IPQ60XX-WIFI-YES.txt" "$REPO_ROOT/Config/GENERAL_AX6600.txt" > "$W5/.config"
printf 'CONFIG_PACKAGE_luci-app-passwall2=y\n' >> "$W5/.config"
run_prepare_host "$W5"

grep -Fxq "CONFIG_RUST_TOOLCHAIN_PREBUILT=y" "$W5/.config"
grep -Fxq "# CONFIG_KERNEL_RUST is not set" "$W5/.config"
echo "PASS: Implicit PassWall2 Rust dependency properly enabled prebuilt Rust."

# -----------------------------------------------------------------------------
# Test 6: Post-defconfig transitive fallback from WRT-CORE.yml handles non-rust-named pkg
# -----------------------------------------------------------------------------
echo "--- Test 6: Post-defconfig fallback handles arbitrary Rust package (ripgrep) ---"
FALLBACK_SNIPPET="$(awk '/# 若 defconfig 传递选中了依赖/{flag=1} /echo "=== 正在执行 \.config 配置断言校验 ==="/{flag=0} flag' "$WORKFLOW_FILE")"
if [ -z "$FALLBACK_SNIPPET" ]; then
	echo "FAIL: Could not extract post-defconfig Rust fallback snippet from $WORKFLOW_FILE!" >&2
	exit 1
fi

W6="$TMP_DIR/w6"
setup_core_tree "$W6"
mkdir -p "$W6/tmp"
cat << 'EOF' > "$W6/.config"
CONFIG_DEVEL=y
CONFIG_PACKAGE_ripgrep=y
CONFIG_RUST_TOOLCHAINOPTS=y
CONFIG_RUST_TOOLCHAIN_NONE=y
EOF
cat << 'EOF' > "$W6/tmp/.packageinfo"
Source-Makefile: feeds/packages/utils/ripgrep/Makefile
Build-Depends: USE_RUST_TOOLCHAIN:libstd-rust !USE_RUST_TOOLCHAIN:rust/host
Package: ripgrep
EOF

FALLBACK_SCRIPT="$TMP_DIR/run_fallback.sh"
cat << 'EOF' > "$FALLBACK_SCRIPT"
#!/usr/bin/env bash
set -euo pipefail
cd "$1"
EOF
echo "$FALLBACK_SNIPPET" >> "$FALLBACK_SCRIPT"
chmod +x "$FALLBACK_SCRIPT"

MOCK_MAKE_LOG="$W6/make.log" GITHUB_WORKSPACE="$REPO_ROOT" PATH="$MOCK_BIN:$PATH" "$BASH_BIN" "$FALLBACK_SCRIPT" "$W6" >/dev/null
grep -Fxq "CONFIG_RUST_TOOLCHAIN_PREBUILT=y" "$W6/.config"
grep -Fxq "# CONFIG_RUST_PREFER_DYNAMIC is not set" "$W6/.config"
grep -Fxq "# CONFIG_KERNEL_RUST is not set" "$W6/.config"
grep -Fxq "# CONFIG_MESA_RUST is not set" "$W6/.config"
grep -q "defconfig" "$W6/make.log"
echo "PASS: Post-defconfig fallback caught ripgrep and re-ran defconfig with prebuilt Rust."

echo "--- Test 6b: Post-defconfig fallback ignores ripgrep overridden to =n ---"
W6B="$TMP_DIR/w6b"
setup_core_tree "$W6B"
mkdir -p "$W6B/tmp"
cat << 'EOF' > "$W6B/.config"
CONFIG_DEVEL=y
CONFIG_PACKAGE_ripgrep=y
CONFIG_PACKAGE_ripgrep=n
CONFIG_RUST_TOOLCHAINOPTS=y
CONFIG_RUST_TOOLCHAIN_NONE=y
EOF
cp "$W6/tmp/.packageinfo" "$W6B/tmp/.packageinfo"
MOCK_MAKE_LOG="$W6B/make.log" GITHUB_WORKSPACE="$REPO_ROOT" PATH="$MOCK_BIN:$PATH" "$BASH_BIN" "$FALLBACK_SCRIPT" "$W6B" >/dev/null
grep -Fxq "CONFIG_RUST_TOOLCHAIN_NONE=y" "$W6B/.config"
if [ -f "$W6B/make.log" ]; then
	echo "FAIL: Overridden ripgrep=n should not trigger post-defconfig Rust fallback!" >&2
	exit 1
fi
echo "PASS: Post-defconfig fallback honors =n overrides in .config."

echo "--- Test 6c: Post-defconfig fallback strips stale CONFIG_MESA_RUST=y ---"
W6C="$TMP_DIR/w6c"
setup_core_tree "$W6C"
mkdir -p "$W6C/tmp"
cat << 'EOF' > "$W6C/.config"
CONFIG_DEVEL=y
CONFIG_PACKAGE_ripgrep=y
CONFIG_MESA_RUST=y
CONFIG_RUST_TOOLCHAINOPTS=y
CONFIG_RUST_TOOLCHAIN_NONE=y
EOF
cp "$W6/tmp/.packageinfo" "$W6C/tmp/.packageinfo"
MOCK_MAKE_LOG="$W6C/make.log" GITHUB_WORKSPACE="$REPO_ROOT" PATH="$MOCK_BIN:$PATH" "$BASH_BIN" "$FALLBACK_SCRIPT" "$W6C" >/dev/null
grep -Fxq "# CONFIG_MESA_RUST is not set" "$W6C/.config"
if grep -q "^CONFIG_MESA_RUST=y" "$W6C/.config"; then
	echo "FAIL: Fallback failed to clear stale CONFIG_MESA_RUST=y!" >&2
	exit 1
fi
echo "PASS: Post-defconfig fallback forced # CONFIG_MESA_RUST is not set."

# -----------------------------------------------------------------------------
# Test 7: Extract # 7. Rust assertions from WRT-CORE.yml and run positive/negative matrix
# -----------------------------------------------------------------------------
echo "--- Test 7: Verify # 7. Rust & Kernel Safety assertions from WRT-CORE.yml ---"
RUST_ASSERT_SNIPPET="$(awk '/# 7\. Rust 工具链与内核安全边界断言/{flag=1} flag && /if \[\[.*FAIL/{flag=0} flag' "$WORKFLOW_FILE")"
if [ -z "$RUST_ASSERT_SNIPPET" ]; then
	echo "FAIL: Could not extract # 7. Rust assertion block from $WORKFLOW_FILE!" >&2
	exit 1
fi

ASSERT_SCRIPT="$TMP_DIR/run_rust_assert.sh"
cat << 'EOF' > "$ASSERT_SCRIPT"
#!/usr/bin/env bash
set -e
cd "$1"
FAIL=0
EOF
echo "$RUST_ASSERT_SNIPPET" >> "$ASSERT_SCRIPT"
cat << 'EOF' >> "$ASSERT_SCRIPT"
if [[ $FAIL -ne 0 ]]; then
	exit 1
fi
exit 0
EOF
chmod +x "$ASSERT_SCRIPT"

run_assert_case() {
	local name="$1"
	local cfg="$2"
	local expect="$3"
	local pkginfo="${4:-}"
	local dir="$TMP_DIR/assert_case"
	setup_core_tree "$dir"
	printf '%s\n' "$cfg" > "$dir/.config"
	if [ -n "$pkginfo" ]; then
		mkdir -p "$dir/tmp"
		printf '%s\n' "$pkginfo" > "$dir/tmp/.packageinfo"
	fi
	set +e
	GITHUB_WORKSPACE="$REPO_ROOT" "$BASH_BIN" "$ASSERT_SCRIPT" "$dir" > "$TMP_DIR/assert.log" 2>&1
	local rc=$?
	set -e
	if [ "$rc" -ne "$expect" ]; then
		echo "FAIL: $name expected exit $expect, got $rc" >&2
		cat "$TMP_DIR/assert.log" >&2
		exit 1
	fi
	echo "PASS: $name (exit $rc)"
}

run_assert_case "7a. Valid PURE config" \
"CONFIG_DEVEL=y
CONFIG_RUST_TOOLCHAINOPTS=y
CONFIG_RUST_TOOLCHAIN_NONE=y" 0

run_assert_case "7b. Valid PLUS config (prebuilt + static libstd)" \
"CONFIG_DEVEL=y
CONFIG_RUST_TOOLCHAINOPTS=y
CONFIG_RUST_TOOLCHAIN_PREBUILT=y
CONFIG_USE_RUST_PREBUILT=y
CONFIG_USE_RUST_TOOLCHAIN=y
CONFIG_PACKAGE_shadowsocks-rust-sslocal=y" 0

run_assert_case "7c. Reject CONFIG_KERNEL_RUST=y" \
"CONFIG_USE_RUST_TOOLCHAIN=y
CONFIG_USE_RUST_PREBUILT=y
CONFIG_KERNEL_RUST=y
CONFIG_PACKAGE_shadowsocks-rust-sslocal=y" 1

run_assert_case "7d1. Reject CONFIG_BUILD_BINDGEN=y" \
"CONFIG_USE_RUST_TOOLCHAIN=y
CONFIG_USE_RUST_PREBUILT=y
CONFIG_BUILD_BINDGEN=y
CONFIG_PACKAGE_shadowsocks-rust-sslocal=y" 1

run_assert_case "7d2. Reject CONFIG_USE_CBINDGEN=y" \
"CONFIG_USE_RUST_TOOLCHAIN=y
CONFIG_USE_RUST_PREBUILT=y
CONFIG_USE_CBINDGEN=y
CONFIG_PACKAGE_shadowsocks-rust-sslocal=y" 1

run_assert_case "7d3. Reject CONFIG_USE_CORROSION=y" \
"CONFIG_USE_RUST_TOOLCHAIN=y
CONFIG_USE_RUST_PREBUILT=y
CONFIG_USE_CORROSION=y
CONFIG_PACKAGE_shadowsocks-rust-sslocal=y" 1

run_assert_case "7d4. Reject CONFIG_MESA_RUST=y" \
"CONFIG_USE_RUST_TOOLCHAIN=y
CONFIG_USE_RUST_PREBUILT=y
CONFIG_MESA_RUST=y
CONFIG_PACKAGE_shadowsocks-rust-sslocal=y" 1

run_assert_case "7e. Reject Rust package without USE_RUST_TOOLCHAIN" \
"CONFIG_PACKAGE_shadowsocks-rust-sslocal=y" 1

run_assert_case "7f. Reject USE_RUST_BUILD instead of USE_RUST_PREBUILT" \
"CONFIG_USE_RUST_TOOLCHAIN=y
CONFIG_USE_RUST_BUILD=y
CONFIG_PACKAGE_shadowsocks-rust-sslocal=y" 1

run_assert_case "7g1. Reject RUST_PREFER_DYNAMIC=y without libstd-rust" \
"CONFIG_USE_RUST_TOOLCHAIN=y
CONFIG_USE_RUST_PREBUILT=y
CONFIG_RUST_PREFER_DYNAMIC=y
CONFIG_PACKAGE_shadowsocks-rust-sslocal=y" 1

run_assert_case "7g2. Allow RUST_PREFER_DYNAMIC=y when libstd-rust=y is selected" \
"CONFIG_USE_RUST_TOOLCHAIN=y
CONFIG_USE_RUST_PREBUILT=y
CONFIG_RUST_PREFER_DYNAMIC=y
CONFIG_PACKAGE_libstd-rust=y
CONFIG_PACKAGE_shadowsocks-rust-sslocal=y" 0

run_assert_case "7h. Reject USE_RUST_TOOLCHAIN=y on PURE without Rust packages" \
"CONFIG_USE_RUST_TOOLCHAIN=y
CONFIG_USE_RUST_PREBUILT=y" 1

run_assert_case "7i1. Reject CONFIG_USE_LLVM_BUILD=y slow-build guard" \
"CONFIG_USE_RUST_TOOLCHAIN=y
CONFIG_USE_RUST_PREBUILT=y
CONFIG_USE_LLVM_BUILD=y
CONFIG_PACKAGE_shadowsocks-rust-sslocal=y" 1

run_assert_case "7i2. Reject CONFIG_RUST_TOOLCHAIN_BUILD=y slow-build guard" \
"CONFIG_USE_RUST_TOOLCHAIN=y
CONFIG_USE_RUST_PREBUILT=y
CONFIG_RUST_TOOLCHAIN_BUILD=y
CONFIG_PACKAGE_shadowsocks-rust-sslocal=y" 1

run_assert_case "7j. Overridden ripgrep=n in .config does not trip Rust requirement" \
"CONFIG_DEVEL=y
CONFIG_PACKAGE_ripgrep=y
CONFIG_PACKAGE_ripgrep=n
CONFIG_RUST_TOOLCHAINOPTS=y
CONFIG_RUST_TOOLCHAIN_NONE=y" 0 \
"Source-Makefile: feeds/packages/utils/ripgrep/Makefile
Build-Depends: USE_RUST_TOOLCHAIN:libstd-rust !USE_RUST_TOOLCHAIN:rust/host
Package: ripgrep"

run_assert_case "7k. Overridden shadowsocks-rust=n in .config does not trip Rust requirement" \
"CONFIG_DEVEL=y
CONFIG_PACKAGE_shadowsocks-rust-sslocal=y
# CONFIG_PACKAGE_shadowsocks-rust-sslocal is not set
CONFIG_RUST_TOOLCHAINOPTS=y
CONFIG_RUST_TOOLCHAIN_NONE=y" 0

run_assert_case "7l. Overridden shadowsocks-rust=n plus selected ripgrep=y still requires Rust" \
"CONFIG_DEVEL=y
CONFIG_PACKAGE_shadowsocks-rust-sslocal=y
CONFIG_PACKAGE_shadowsocks-rust-sslocal=n
CONFIG_PACKAGE_ripgrep=y
CONFIG_RUST_TOOLCHAINOPTS=y
CONFIG_RUST_TOOLCHAIN_NONE=y" 1 \
"Source-Makefile: feeds/packages/utils/ripgrep/Makefile
Build-Depends: USE_RUST_TOOLCHAIN:libstd-rust !USE_RUST_TOOLCHAIN:rust/host
Package: ripgrep"

# -----------------------------------------------------------------------------
# Test 8: Legacy feeds/packages/lang/rust tree backward compatibility
# -----------------------------------------------------------------------------
echo "--- Test 8: Legacy feed-based rust tree preserves ci-prebuilt.mk injection ---"
W8="$TMP_DIR/w8"
mkdir -p "$W8/feeds/packages/lang/rust" "$W8/build-reports"
touch "$W8/feeds/packages/lang/rust/rust-values.mk" "$W8/rules.mk"
cat << 'EOF' > "$W8/feeds/packages/lang/rust/Makefile"
include $(TOPDIR)/rules.mk
$(eval $(call HostBuild))
EOF
cat "$REPO_ROOT/Config/IPQ60XX-WIFI-YES.txt" "$REPO_ROOT/Config/GENERAL_AX6600.txt" > "$W8/.config"

run_prepare_host "$W8"
grep -Fq "Core Rust toolchain: feed-managed" "$W8/build-reports/host-toolchains.txt"
run_prepare_rust "$W8" >/dev/null
grep -Fxq "include ./ci-prebuilt.mk" "$W8/feeds/packages/lang/rust/Makefile"
test -f "$W8/feeds/packages/lang/rust/ci-prebuilt.mk"
echo "PASS: Legacy feed-based Rust tree continues working identically."

# -----------------------------------------------------------------------------
# Test 9: prepare-rust.sh blocks KERNEL_RUST=y and unconfigured Rust package
# -----------------------------------------------------------------------------
echo "--- Test 9: prepare-rust.sh defensive checks ---"
W9A="$TMP_DIR/w9a"
setup_core_tree "$W9A"
printf 'CONFIG_USE_RUST_TOOLCHAIN=y\nCONFIG_KERNEL_RUST=y\n' > "$W9A/.config"
set +e
run_prepare_rust "$W9A" 2>/dev/null
RC9A=$?
set -e
if [ "$RC9A" -eq 0 ]; then
	echo "FAIL: prepare-rust.sh should fail when CONFIG_KERNEL_RUST=y!" >&2
	exit 1
fi

W9B="$TMP_DIR/w9b"
setup_core_tree "$W9B"
printf 'CONFIG_PACKAGE_shadowsocks-rust-sslocal=y\n' > "$W9B/.config"
set +e
run_prepare_rust "$W9B" 2>/dev/null
RC9B=$?
set -e
if [ "$RC9B" -eq 0 ]; then
	echo "FAIL: prepare-rust.sh should fail when shadowsocks-rust is enabled without USE_RUST_TOOLCHAIN!" >&2
	exit 1
fi

W9C="$TMP_DIR/w9c"
setup_core_tree "$W9C"
printf 'CONFIG_USE_RUST_TOOLCHAIN=y\nCONFIG_BUILD_BINDGEN=y\n' > "$W9C/.config"
set +e
run_prepare_rust "$W9C" 2>/dev/null
RC9C=$?
set -e
if [ "$RC9C" -eq 0 ]; then
	echo "FAIL: prepare-rust.sh should fail when CONFIG_BUILD_BINDGEN=y!" >&2
	exit 1
fi

W9D="$TMP_DIR/w9d"
setup_core_tree "$W9D"
mkdir -p "$W9D/tmp"
printf 'CONFIG_PACKAGE_ripgrep=m\n' > "$W9D/.config"
cat << 'EOF' > "$W9D/tmp/.packageinfo"
Source-Makefile: feeds/packages/utils/ripgrep/Makefile
Build-Depends: USE_RUST_TOOLCHAIN:libstd-rust !USE_RUST_TOOLCHAIN:rust/host
Package: ripgrep
EOF
set +e
run_prepare_rust "$W9D" 2>/dev/null
RC9D=$?
set -e
if [ "$RC9D" -eq 0 ]; then
	echo "FAIL: prepare-rust.sh should fail when ripgrep=m is selected without USE_RUST_TOOLCHAIN!" >&2
	exit 1
fi

W9E="$TMP_DIR/w9e"
setup_core_tree "$W9E"
printf 'CONFIG_USE_RUST_TOOLCHAIN=y\nCONFIG_MESA_RUST=y\n' > "$W9E/.config"
set +e
run_prepare_rust "$W9E" 2>/dev/null
RC9E=$?
set -e
if [ "$RC9E" -eq 0 ]; then
	echo "FAIL: prepare-rust.sh should fail when CONFIG_MESA_RUST=y!" >&2
	exit 1
fi

W9F="$TMP_DIR/w9f"
setup_core_tree "$W9F"
printf 'CONFIG_PACKAGE_shadowsocks-rust-sslocal=y\nCONFIG_PACKAGE_shadowsocks-rust-sslocal=n\n' > "$W9F/.config"
run_prepare_rust "$W9F" >/dev/null
grep -Fq "Rust toolchain: disabled" "$W9F/build-reports/rust-toolchain.txt"
echo "PASS: prepare-rust.sh defensive guards verified."

# -----------------------------------------------------------------------------
# Test 10: =m (ipk module) Rust packages handled end-to-end
# -----------------------------------------------------------------------------
echo "--- Test 10: =m module Rust packages trigger prebuilt Rust and pass #7 ---"
W10="$TMP_DIR/w10"
setup_core_tree "$W10"
cat "$REPO_ROOT/Config/IPQ60XX-WIFI-YES.txt" "$REPO_ROOT/Config/GENERAL_AX6600.txt" > "$W10/.config"
printf 'CONFIG_PACKAGE_shadowsocks-rust-sslocal=m\n' >> "$W10/.config"
run_prepare_host "$W10"
grep -Fxq "CONFIG_RUST_TOOLCHAIN_PREBUILT=y" "$W10/.config"
grep -Fxq "# CONFIG_RUST_PREFER_DYNAMIC is not set" "$W10/.config"

run_assert_case "10a. Allow shadowsocks-rust-sslocal=m with prebuilt Rust" \
"CONFIG_USE_RUST_TOOLCHAIN=y
CONFIG_USE_RUST_PREBUILT=y
CONFIG_PACKAGE_shadowsocks-rust-sslocal=m" 0

run_assert_case "10b. Reject shadowsocks-rust-sslocal=m without USE_RUST_TOOLCHAIN" \
"CONFIG_PACKAGE_shadowsocks-rust-sslocal=m" 1

W10M="$TMP_DIR/w10m"
setup_core_tree "$W10M"
mkdir -p "$W10M/tmp"
cat << 'EOF' > "$W10M/.config"
CONFIG_DEVEL=y
CONFIG_PACKAGE_ripgrep=m
CONFIG_RUST_TOOLCHAINOPTS=y
CONFIG_RUST_TOOLCHAIN_NONE=y
EOF
cat << 'EOF' > "$W10M/tmp/.packageinfo"
Source-Makefile: feeds/packages/utils/ripgrep/Makefile
Build-Depends/host: rust/host
Package: ripgrep
EOF
MOCK_MAKE_LOG="$W10M/make.log" GITHUB_WORKSPACE="$REPO_ROOT" PATH="$MOCK_BIN:$PATH" "$BASH_BIN" "$FALLBACK_SCRIPT" "$W10M" >/dev/null
grep -Fxq "CONFIG_RUST_TOOLCHAIN_PREBUILT=y" "$W10M/.config"
echo "PASS: =m Rust packages and Build-Depends/host: rust/host handled cleanly."

# -----------------------------------------------------------------------------
# Test 11: Orphan _INCLUDE_ option, EXPERIMENTAL without DEVEL, and '+' pkg names
# -----------------------------------------------------------------------------
echo "--- Test 11: Edge cases (orphan _INCLUDE_, EXPERIMENTAL w/o DEVEL, '+' in name) ---"
W11A="$TMP_DIR/w11a"
setup_core_tree "$W11A"
cat "$REPO_ROOT/Config/IPQ60XX-WIFI-YES.txt" "$REPO_ROOT/Config/GENERAL_AX6600.txt" > "$W11A/.config"
printf 'CONFIG_PACKAGE_luci-app-passwall2_INCLUDE_Shadowsocks_Rust_Client=y\n' >> "$W11A/.config"
run_prepare_host "$W11A"
grep -Fxq "CONFIG_RUST_TOOLCHAIN_NONE=y" "$W11A/.config"

W11B="$TMP_DIR/w11b"
setup_core_tree "$W11B"
cat "$REPO_ROOT/Config/IPQ60XX-WIFI-YES.txt" > "$W11B/.config"
printf 'CONFIG_EXPERIMENTAL=y\n' >> "$W11B/.config"
run_prepare_host "$W11B"
grep -Fxq "CONFIG_DEVEL=y" "$W11B/.config"
grep -Fxq "CONFIG_RUST_TOOLCHAINOPTS=y" "$W11B/.config"
grep -Fxq "CONFIG_RUST_TOOLCHAIN_NONE=y" "$W11B/.config"

W11C="$TMP_DIR/w11c"
setup_core_tree "$W11C"
cat "$REPO_ROOT/Config/IPQ60XX-WIFI-YES.txt" "$REPO_ROOT/Config/GENERAL_AX6600.txt" > "$W11C/.config"
printf 'CONFIG_PACKAGE_foo+bar-rust=y\n' >> "$W11C/.config"
run_prepare_host "$W11C"
grep -Fxq "CONFIG_RUST_TOOLCHAIN_PREBUILT=y" "$W11C/.config"

W11D="$TMP_DIR/w11d"
setup_core_tree "$W11D"
cat "$REPO_ROOT/Config/IPQ60XX-WIFI-YES.txt" "$REPO_ROOT/Config/GENERAL_AX6600.txt" > "$W11D/.config"
printf 'CONFIG_PACKAGE_foo.rust=y\n' >> "$W11D/.config"
run_prepare_host "$W11D"
grep -Fxq "CONFIG_RUST_TOOLCHAIN_PREBUILT=y" "$W11D/.config"

# Empty .config with non-empty .packageinfo must not trip awk FNR==NR dual-file bug
W11E="$TMP_DIR/w11e"
setup_core_tree "$W11E"
mkdir -p "$W11E/tmp"
: > "$W11E/.config"
cat << 'EOF' > "$W11E/tmp/.packageinfo"
Source-Makefile: feeds/packages/utils/ripgrep/Makefile
Build-Depends: libstd-rust
Package: ripgrep
EOF
EMPTY_MATCH=$("$BASH_BIN" "$REPO_ROOT/.github/scripts/rust-toolchain-policy.sh" find-rust-pkg "$W11E/.config" "$W11E/tmp/.packageinfo")
if [ -n "$EMPTY_MATCH" ]; then
	echo "FAIL: Empty .config falsely matched '$EMPTY_MATCH' in find-rust-pkg!" >&2
	exit 1
fi
echo "PASS: Orphan _INCLUDE_, EXPERIMENTAL w/o DEVEL, '+', '.', and empty .config handled safely."

# -----------------------------------------------------------------------------
# Test 12: Multi-package Source-Makefile with conditional PACKAGE_<pkg>:libstd-rust
# -----------------------------------------------------------------------------
echo "--- Test 12: Conditional PACKAGE_<pkg>:libstd-rust scoping in tmp/.packageinfo ---"
W12="$TMP_DIR/w12"
setup_core_tree "$W12"
mkdir -p "$W12/tmp"
cat "$REPO_ROOT/Config/IPQ60XX-WIFI-YES.txt" "$REPO_ROOT/Config/GENERAL_AX6600.txt" > "$W12/.config"
printf 'CONFIG_PACKAGE_sub_c=y\n' >> "$W12/.config"
cat << 'EOF' > "$W12/tmp/.packageinfo"
Source-Makefile: feeds/packages/utils/multi/Makefile
Build-Depends: PACKAGE_sub_rust:libstd-rust PACKAGE_sub_rust:rust/host
Package: sub_c
Package: sub_rust
EOF
run_prepare_host "$W12"
grep -Fxq "CONFIG_RUST_TOOLCHAIN_NONE=y" "$W12/.config"

printf 'CONFIG_PACKAGE_sub_rust=y\n' >> "$W12/.config"
run_prepare_host "$W12"
grep -Fxq "CONFIG_RUST_TOOLCHAIN_PREBUILT=y" "$W12/.config"
echo "PASS: Conditional PACKAGE_<pkg>:libstd-rust avoids false positives on sibling packages."

# -----------------------------------------------------------------------------
# Test 13: collect-build-reports.sh probes STAGING_DIR_HOST in core-tree mode
# -----------------------------------------------------------------------------
echo "--- Test 13: collect-build-reports.sh core-tree rustc path detection ---"
COLLECT_REPORTS="$REPO_ROOT/.github/scripts/collect-build-reports.sh"
if ! grep -Fq 'CONFIG_USE_RUST_TOOLCHAIN' "$COLLECT_REPORTS" || ! grep -Fq '$(STAGING_DIR_HOST)/bin' "$COLLECT_REPORTS"; then
	echo "FAIL: collect-build-reports.sh does not support STAGING_DIR_HOST under CONFIG_USE_RUST_TOOLCHAIN!" >&2
	exit 1
fi
W13="$TMP_DIR/w13"
mkdir -p "$W13/scripts" "$W13/staging_dir/host/bin" "$W13/build-reports"
touch "$W13/rules.mk"
printf '#!/usr/bin/env bash\nexit 0\n' > "$W13/scripts/feeds"
printf '#!/usr/bin/env bash\necho "rustc 1.99.1"\n' > "$W13/staging_dir/host/bin/rustc"
printf '#!/usr/bin/env bash\necho "cargo 1.99.1"\n' > "$W13/staging_dir/host/bin/cargo"
chmod +x "$W13/scripts/feeds" "$W13/staging_dir/host/bin/rustc" "$W13/staging_dir/host/bin/cargo"
git -C "$W13" init -q
git -C "$W13" config user.email "test@example.com"
git -C "$W13" config user.name "Test"
git -C "$W13" add rules.mk
git -C "$W13" commit -q -m "init"
printf 'CONFIG_USE_RUST_TOOLCHAIN=y\n' > "$W13/.config"
cat << EOF > "$MOCK_BIN/make"
#!/usr/bin/env bash
for arg in "\$@"; do
	if [ "\$arg" = "ci-rust-target" ]; then
		echo "aarch64-unknown-linux-musl"
		exit 0
	elif [ "\$arg" = "ci-report-paths" ]; then
		printf '%s\n%s\n' "$W13/staging_dir/host/bin" "$W13/.ccache"
		exit 0
	fi
done
if [ -n "\${MOCK_MAKE_LOG:-}" ]; then
	echo "\$*" >> "\$MOCK_MAKE_LOG"
fi
exit 0
EOF
chmod +x "$MOCK_BIN/make"
(
	cd "$W13"
	PATH="$MOCK_BIN:$PATH" GITHUB_WORKSPACE="$W13" "$BASH_BIN" "$COLLECT_REPORTS"
) >/dev/null
grep -Fq "rustc 1.99.1" "$W13/build-reports/rust-after-build.txt"
grep -Fq "cargo 1.99.1" "$W13/build-reports/rust-after-build.txt"
echo "PASS: collect-build-reports.sh generates rust-after-build.txt in core-tree mode."

# -----------------------------------------------------------------------------
# Test 14: Verify workflow YAML block-scalar indentation (prevent startup_failure)
# -----------------------------------------------------------------------------
echo "--- Test 14: Verify workflow YAML block-scalar indentation ---"
check_yaml_blocks() {
	local yaml_file="$1"
	awk '
		{
			sub(/\r$/, "", $0)
			if ($0 ~ /^[[:space:]]*$/) next
			match($0, /^ */)
			indent = RLENGTH
			stripped = substr($0, indent + 1)

			if (in_block) {
				if (indent <= run_indent) {
					# Comment lines between steps at step/job indentation end the block cleanly
					if (stripped ~ /^#/) {
						in_block = 0
						block_indent = -1
						next
					}
					# Valid YAML key: or list item "- " exits the block scalar
					if (stripped ~ /^- / || stripped ~ /^[A-Za-z0-9_.-]+:[[:space:]]*($|#|[|>])/ || stripped ~ /^[A-Za-z0-9_.-]+:[[:space:]]/) {
						in_block = 0
						block_indent = -1
					} else {
						printf("FAIL: %s:%d: line breaks YAML block scalar indentation (indent=%d <= run_indent=%d): %s\n", FILENAME, NR, indent, run_indent, $0) > "/dev/stderr"
						bad = 1
						next
					}
				} else {
					if (block_indent < 0) {
						block_indent = indent
					} else if (indent < block_indent && stripped !~ /^#/) {
						printf("FAIL: %s:%d: line indented less than block baseline (%d < %d): %s\n", FILENAME, NR, indent, block_indent, $0) > "/dev/stderr"
						bad = 1
					}
				}
			}

			if (!in_block) {
				if (stripped ~ /^[A-Za-z0-9_.-]+:[[:space:]]*[|>][0-9+-]*([[:space:]]*#.*)?$/) {
					in_block = 1
					run_indent = indent
					block_indent = -1
				}
			}
		}
		END {
			if (bad) exit 1
		}
	' "$yaml_file"
}

for wf in "$REPO_ROOT/.github/workflows"/*.yml; do
	check_yaml_blocks "$wf"
done

# Negative test: unindented heredoc inside run: | must be caught
BAD_YAML="$TMP_DIR/bad_workflow.yml"
cat << 'EOF' > "$BAD_YAML"
jobs:
  build:
    steps:
      - name: Bad Step
        run: |
          cat << 'EOF_BAD' > out.txt
CONFIG_FOO=y
EOF_BAD
EOF
if check_yaml_blocks "$BAD_YAML" 2>/dev/null; then
	echo "FAIL: check_yaml_blocks failed to reject unindented heredoc in run: |!" >&2
	exit 1
fi
echo "PASS: All workflow YAML block scalars maintain valid indentation."

# -----------------------------------------------------------------------------
# Test 15: Verify prepare-build-host.sh LLVM_SMOKE avoids predictable /tmp/wrt-bpf-smoke & cleans up
# -----------------------------------------------------------------------------
echo "--- Test 15: prepare-build-host.sh randomized LLVM_SMOKE & MESA_RUST override cleanup ---"
W15="$TMP_DIR/w15"
setup_core_tree "$W15"
cat "$REPO_ROOT/Config/IPQ60XX-WIFI-YES.txt" "$REPO_ROOT/Config/GENERAL_AX6600.txt" "$REPO_ROOT/Config/GENERAL_AX6600_PLUS.txt" > "$W15/.config"
printf 'CONFIG_MESA_RUST=y\n' >> "$W15/.config"
CUSTOM_TMP15="$TMP_DIR/custom_tmp15"
mkdir -p "$CUSTOM_TMP15"
(
	cd "$W15"
	env -u RUNNER_TEMP TMPDIR="$CUSTOM_TMP15" MOCK_CLANG_LOG="$W15/clang.log" PATH="$MOCK_BIN:$PATH" GITHUB_WORKSPACE="$W15" "$BASH_BIN" "$PREPARE_HOST"
) >/dev/null

if grep -q "^CONFIG_MESA_RUST=y" "$W15/.config"; then
	echo "FAIL: prepare-build-host.sh left stale CONFIG_MESA_RUST=y in .config!" >&2
	exit 1
fi
grep -Fxq "# CONFIG_MESA_RUST is not set" "$W15/.config"
if ! grep -Fq "$CUSTOM_TMP15/wrt-bpf-smoke." "$W15/clang.log"; then
	echo "FAIL: prepare-build-host.sh did not run BPF smoke inside randomized $CUSTOM_TMP15/wrt-bpf-smoke.*!" >&2
	cat "$W15/clang.log" >&2 || true
	exit 1
fi
if [ -n "$(find "$CUSTOM_TMP15" -mindepth 1 2>/dev/null)" ]; then
	echo "FAIL: prepare-build-host.sh left temporary LLVM_SMOKE files behind in $CUSTOM_TMP15!" >&2
	find "$CUSTOM_TMP15" -mindepth 1 >&2
	exit 1
fi
if grep -Fq '/tmp/wrt-bpf-smoke' "$PREPARE_HOST" || grep -Fq '${RUNNER_TEMP:-/tmp}/wrt-bpf-smoke' "$PREPARE_HOST"; then
	echo "FAIL: prepare-build-host.sh still uses predictable wrt-bpf-smoke path!" >&2
	exit 1
fi
echo "PASS: prepare-build-host.sh uses randomized temp dir, cleans up on exit, and strips CONFIG_MESA_RUST=y."

echo "=== All Rust Toolchain Migration & Kernel Safety Guard Tests Passed! ==="
