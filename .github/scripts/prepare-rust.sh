#!/bin/bash
# SPDX-License-Identifier: MIT
# Copyright (C) 2026 VIKINGYFY

set -euo pipefail

RUST_FEED="$PWD/feeds/packages/lang/rust"
RUST_VALUES="$RUST_FEED/rust-values.mk"
RUST_MAKEFILE="$RUST_FEED/Makefile"
CORE_RUST_VALUES="$PWD/include/rust-values.mk"
SCRIPT_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
REPORT_DIR="${GITHUB_WORKSPACE:-$PWD}/build-reports"
mkdir -p "$REPORT_DIR"

if [ -f .config ] && grep -q '^CONFIG_KERNEL_RUST=y' .config; then
	echo "CONFIG_KERNEL_RUST=y is prohibited for AX6600 kernel builds" >&2
	exit 1
fi
if [ -f .config ] && grep -qE '^CONFIG_(BUILD_BINDGEN|USE_CBINDGEN|USE_CORROSION)=y' .config; then
	echo "Unwanted Rust host tools (bindgen/cbindgen/corrosion) are prohibited for AX6600 builds" >&2
	exit 1
fi

if [ -f .config ] && grep -q '^CONFIG_USE_RUST_TOOLCHAIN=y' .config; then
	RUST_VERSION=""
	RUST_TARGET=""
	if [ -f "$CORE_RUST_VALUES" ]; then
		RUST_VERSION=$(sed -n 's/^RUST_VERSION:=//p' "$CORE_RUST_VALUES" | head -n 1)
		if [ -f "$PWD/rules.mk" ]; then
			RUST_TARGET=$(make --no-print-directory -s -f - TOPDIR="$PWD" ci-rust-target 2>/dev/null <<'MAKE' || true
include $(TOPDIR)/rules.mk
include $(TOPDIR)/include/rust-values.mk
.PHONY: ci-rust-target
ci-rust-target:
	@printf '%s\n' '$(RUSTC_TARGET_ARCH)'
MAKE
)
		fi
	fi

	RUST_MODE="unknown"
	if grep -q '^CONFIG_USE_RUST_PREBUILT=y' .config; then
		RUST_MODE="prebuilt"
	elif grep -q '^CONFIG_USE_RUST_BUILD=y' .config; then
		RUST_MODE="build"
	elif grep -q '^CONFIG_USE_RUST_HOST=y' .config; then
		RUST_MODE="host"
	fi

	{
		printf 'Rust toolchain: core-tree (%s)\n' "$RUST_MODE"
		[ -n "$RUST_VERSION" ] && printf 'Rust version: %s\n' "$RUST_VERSION"
		[ -n "$RUST_TARGET" ] && printf 'Rust target: %s\n' "$RUST_TARGET"
		printf 'Kernel Rust: disabled\n'
	} | tee "$REPORT_DIR/rust-toolchain.txt"
	exit 0
fi

if [ ! -f "$RUST_VALUES" ] || [ ! -f "$RUST_MAKEFILE" ]; then
	if [ -f "$CORE_RUST_VALUES" ] && [ -f .config ]; then
		MISSING_RUST_PKG=""
		if grep -qE '^CONFIG_PACKAGE_shadowsocks-rust-[^=]+=(y|m)([[:space:]]|$)' .config; then
			MISSING_RUST_PKG=$(grep -E '^CONFIG_PACKAGE_shadowsocks-rust-[^=]+=(y|m)([[:space:]]|$)' .config | head -n 1 | cut -d= -f1)
		elif [ -f tmp/.packageinfo ]; then
			MISSING_RUST_PKG=$(awk '
				FNR == NR {
					sub(/\r$/, "", $0)
					if ($0 ~ /^#[[:space:]]*CONFIG_PACKAGE_[^=[:space:]]+/) {
						s = $0
						sub(/^#[[:space:]]*CONFIG_PACKAGE_/, "", s)
						sub(/[[:space:]].*$/, "", s)
						sub(/=.*$/, "", s)
						delete selected[s]
					} else if ($0 ~ /^CONFIG_PACKAGE_[^=]+=(y|m)([[:space:]]|$)/) {
						s = $0
						sub(/^CONFIG_PACKAGE_/, "", s)
						sub(/=.*$/, "", s)
						selected[s] = 1
					} else if ($0 ~ /^CONFIG_PACKAGE_[^=]+=/) {
						s = $0
						sub(/^CONFIG_PACKAGE_/, "", s)
						sub(/=.*$/, "", s)
						delete selected[s]
					}
					next
				}
				/^Source-Makefile:/ {
					has_rust = 0
					delete cond_pkg
				}
				/^Build-Depends(\/host)?:/ {
					n = split($0, toks, /[[:space:]]+/)
					for (i = 2; i <= n; i++) {
						tok = toks[i]
						if (tok ~ /(^|:)(libstd-rust|rust\/host)$/) {
							if (tok ~ /^\+?PACKAGE_[^:]+:/) {
								dep = tok
								sub(/^\+?PACKAGE_/, "", dep)
								sub(/:.*$/, "", dep)
								if (dep in selected) {
									cond_pkg[dep] = 1
								}
							} else {
								has_rust = 1
							}
						}
					}
				}
				/^Package:[[:space:]]+/ {
					pkg = $2
					sub(/\r$/, "", pkg)
					if ((has_rust || (pkg in cond_pkg)) && (pkg in selected)) {
						print pkg
						exit
					}
				}
			' .config tmp/.packageinfo 2>/dev/null || true)
		fi
		if [ -n "$MISSING_RUST_PKG" ]; then
			echo "Rust package ($MISSING_RUST_PKG) selected without CONFIG_USE_RUST_TOOLCHAIN=y and $RUST_VALUES is absent" >&2
			exit 1
		fi
	fi
	printf 'Rust toolchain: disabled (not required; %s absent)\n' "$RUST_VALUES" | tee "$REPORT_DIR/rust-toolchain.txt"
	exit 0
fi

# Ask the feed for its target triple so CI and OpenWrt use the same mapping.
RUST_TARGET=$(make --no-print-directory -s -f - TOPDIR="$PWD" ci-rust-target <<'MAKE'
include $(TOPDIR)/rules.mk
include $(TOPDIR)/feeds/packages/lang/rust/rust-values.mk
.PHONY: ci-rust-target
ci-rust-target:
	@printf '%s\n' '$(RUSTC_TARGET_ARCH)'
MAKE
)
RUSTUP_BIN=$(command -v rustup || true)
if [ -z "$RUSTUP_BIN" ]; then
	for candidate in "$HOME/.cargo/bin/rustup" /usr/bin/rustup; do
		if [ -x "$candidate" ]; then RUSTUP_BIN=$candidate; break; fi
	done
fi
if [ -z "$RUSTUP_BIN" ]; then
	echo "rustup is missing from the GitHub runner" >&2
	exit 1
fi
PATH="$(dirname "$RUSTUP_BIN"):$PATH"
export PATH
RUST_TOOLCHAIN=$(rustup show active-toolchain | awk '{print $1}')
printf 'Rust toolchain: %s\nRust target: %s\n' "$RUST_TOOLCHAIN" "$RUST_TARGET" | tee "$REPORT_DIR/rust-toolchain.txt"

rustup target add --toolchain "$RUST_TOOLCHAIN" "$RUST_TARGET"
RUST_ROOT=$(rustup run "$RUST_TOOLCHAIN" rustc --print sysroot)
test -d "$RUST_ROOT/lib/rustlib/$RUST_TARGET/lib"
for tool in cargo rustc rustdoc; do
	test -x "$RUST_ROOT/bin/$tool"
done

# Replace the source bootstrap before OpenWrt expands its host build rules.
{
	printf 'CI_RUST_ROOT:=%s\n' "$RUST_ROOT"
	cat "$SCRIPT_DIR/rust-prebuilt.mk"
} > "$RUST_FEED/ci-prebuilt.mk"
# shellcheck disable=SC2016 # Match the literal Make expression.
sed -i '/^include \.\/ci-prebuilt\.mk$/d; /^$(eval $(call HostBuild))$/i include ./ci-prebuilt.mk' "$RUST_MAKEFILE"
grep -Fxq 'include ./ci-prebuilt.mk' "$RUST_MAKEFILE"

"$RUST_ROOT/bin/rustc" --version | tee -a "$REPORT_DIR/rust-toolchain.txt"
echo "Using runner Rust $RUST_TOOLCHAIN for $RUST_TARGET" | tee -a "$REPORT_DIR/rust-toolchain.txt"
sha256sum "$RUST_MAKEFILE" >> "$REPORT_DIR/rust-toolchain.txt"
