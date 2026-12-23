#!/bin/bash
# SPDX-License-Identifier: MIT
# Copyright (C) 2026 VIKINGYFY

set -euo pipefail

if ! command -v go >/dev/null 2>&1; then
	for candidate in /usr/local/go/bin "$HOME/go/bin"; do
		if [ -x "$candidate/go" ]; then
			export PATH="$candidate:$PATH"
			break
		fi
	done
fi

GO_ROOT=$(go env GOROOT)
test -x "$GO_ROOT/bin/go"

# Use the runner's Go to bootstrap the feed's pinned host compiler.
sed -i '/^CONFIG_GOLANG_BUILD_BOOTSTRAP=/d; /^# CONFIG_GOLANG_BUILD_BOOTSTRAP is not set$/d; /^CONFIG_GOLANG_EXTERNAL_BOOTSTRAP_ROOT=/d' .config
printf '# CONFIG_GOLANG_BUILD_BOOTSTRAP is not set\nCONFIG_GOLANG_EXTERNAL_BOOTSTRAP_ROOT="%s"\n' "$GO_ROOT" >> .config

# PGO is unnecessary for the build host; keep target Python flags intact.
PYTHON_MAKEFILE=feeds/packages/lang/python/python3/Makefile
if [ -f "$PYTHON_MAKEFILE" ]; then
	sed -i '/^HOST_CONFIGURE_ARGS[[:space:]]*+=/,/^$/s/--enable-optimizations/--disable-optimizations/' "$PYTHON_MAKEFILE"
	HOST_PYTHON_ARGS=$(make --no-print-directory -s \
		-C feeds/packages/lang/python/python3 -f Makefile -f - TOPDIR="$PWD" ci-host-python-args <<'MAKE'
.PHONY: ci-host-python-args
ci-host-python-args:
	@printf '%s\n' '$(HOST_CONFIGURE_ARGS)'
MAKE
)
	case " $HOST_PYTHON_ARGS " in
		*" --enable-optimizations "*)
			echo "failed to disable host Python PGO" >&2
			exit 1
			;;
		*" --disable-optimizations "*) ;;
		*)
			echo "host Python configure arguments do not expose an optimization setting" >&2
			exit 1
			;;
	esac
fi

LLVM_ROOT=$(llvm-config --prefix)
for tool in clang llc opt llvm-dis llvm-strip; do
	test -x "$LLVM_ROOT/bin/$tool"
done
LLVM_SMOKE="${RUNNER_TEMP:-/tmp}/wrt-bpf-smoke"
mkdir -p "$LLVM_SMOKE"
printf 'int wrt_bpf_smoke(void) { return 0; }\n' > "$LLVM_SMOKE/smoke.c"
"$LLVM_ROOT/bin/clang" --target=bpfel -O2 -emit-llvm -c \
	"$LLVM_SMOKE/smoke.c" -o "$LLVM_SMOKE/smoke.bc"
"$LLVM_ROOT/bin/opt" -O2 -mtriple=bpfel \
	< "$LLVM_SMOKE/smoke.bc" > "$LLVM_SMOKE/smoke.opt"
"$LLVM_ROOT/bin/llvm-dis" \
	< "$LLVM_SMOKE/smoke.opt" > "$LLVM_SMOKE/smoke.S"
"$LLVM_ROOT/bin/llc" -march=bpfel -mcpu=v3 -filetype=obj \
	-o "$LLVM_SMOKE/smoke.o" < "$LLVM_SMOKE/smoke.S"
"$LLVM_ROOT/bin/llvm-strip" --strip-debug "$LLVM_SMOKE/smoke.o"

# Use one host LLVM installation for every BPF build tool on all targets.
sed -i '/^CONFIG_BPF_TOOLCHAIN_/d; /^# CONFIG_BPF_TOOLCHAIN_.* is not set$/d' .config
printf 'CONFIG_BPF_TOOLCHAIN_HOST=y\nCONFIG_BPF_TOOLCHAIN_HOST_PATH="%s"\n' "$LLVM_ROOT" >> .config

config_symbol_state() {
	local sym="$1"
	awk -v sym="$sym" '
		BEGIN { state = ""; n = length(sym) }
		{
			sub(/\r$/, "", $0)
			if (substr($0, 1, 1) == "#") {
				line = substr($0, 2)
				sub(/^[[:space:]]+/, "", line)
				if (substr(line, 1, n) == sym) {
					rest = substr(line, n + 1)
					if (rest ~ /^(=|[[:space:]]|$)/) state = "n"
				}
			} else if (substr($0, 1, n) == sym) {
				rest = substr($0, n + 1)
				if (rest ~ /^=y([[:space:]]|$)/) state = "y"
				else if (rest ~ /^=m([[:space:]]|$)/) state = "m"
				else if (rest ~ /^=/) state = "n"
			}
		}
		END { print state }
	' .config 2>/dev/null || true
}

config_symbol_enabled() {
	[ "$(config_symbol_state "$1")" = "y" ]
}

config_package_selected() {
	case "$(config_symbol_state "$1")" in
		y|m) return 0 ;;
		*) return 1 ;;
	esac
}

config_symbol_explicitly_disabled() {
	[ "$(config_symbol_state "$1")" = "n" ]
}

detect_rust_needed() {
	local sym pkg parent pkg_match
	for sym in \
		CONFIG_USE_RUST_TOOLCHAIN \
		CONFIG_USE_RUST_PREBUILT \
		CONFIG_USE_RUST_BUILD \
		CONFIG_USE_RUST_HOST \
		CONFIG_RUST_TOOLCHAIN_PREBUILT \
		CONFIG_RUST_TOOLCHAIN_BUILD \
		CONFIG_RUST_TOOLCHAIN_HOST; do
		if config_symbol_enabled "$sym"; then
			return 0
		fi
	done

	while IFS= read -r sym; do
		[ -n "$sym" ] || continue
		if [[ "$sym" =~ ^(CONFIG_PACKAGE_[^=]+)_INCLUDE_ ]]; then
			parent="${BASH_REMATCH[1]}"
			if ! config_package_selected "$parent"; then
				continue
			fi
		fi
		if config_package_selected "$sym"; then
			return 0
		fi
	done < <(grep -oiE '^CONFIG_PACKAGE_[A-Za-z0-9_+-]+' .config 2>/dev/null | grep -iE '(^|[_-])rust([_-]|$)' | sort -u || true)

	for pkg in luci-app-passwall2 luci-app-passwall; do
		if config_package_selected "CONFIG_PACKAGE_${pkg}"; then
			if ! config_symbol_explicitly_disabled "CONFIG_PACKAGE_${pkg}_INCLUDE_Shadowsocks_Rust_Client" || \
			   config_symbol_enabled "CONFIG_PACKAGE_${pkg}_INCLUDE_Shadowsocks_Rust_Server"; then
				return 0
			fi
		fi
	done

	if [ -f tmp/.packageinfo ] && [ -f .config ]; then
		pkg_match=$(awk '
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
		if [ -n "$pkg_match" ]; then
			return 0
		fi
	fi

	return 1
}

# Configure core-tree Rust toolchain policy when feeds/packages/lang/rust has been removed.
CORE_RUST_MODE="feed-managed"
if [ -f include/rust-values.mk ] && [ ! -f feeds/packages/lang/rust/rust-values.mk ]; then
	sed -i \
		-e '/^CONFIG_RUST_TOOLCHAIN/d' \
		-e '/^# CONFIG_RUST_TOOLCHAIN.* is not set$/d' \
		-e '/^CONFIG_USE_RUST_/d' \
		-e '/^# CONFIG_USE_RUST_.* is not set$/d' \
		-e '/^CONFIG_RUST_PREFER_DYNAMIC/d' \
		-e '/^# CONFIG_RUST_PREFER_DYNAMIC is not set$/d' \
		-e '/^CONFIG_KERNEL_RUST/d' \
		-e '/^# CONFIG_KERNEL_RUST is not set$/d' \
		-e '/^CONFIG_BUILD_BINDGEN/d' \
		-e '/^# CONFIG_BUILD_BINDGEN is not set$/d' \
		-e '/^CONFIG_USE_CBINDGEN/d' \
		-e '/^# CONFIG_USE_CBINDGEN is not set$/d' \
		-e '/^CONFIG_USE_CORROSION/d' \
		-e '/^# CONFIG_USE_CORROSION is not set$/d' \
		.config

	if detect_rust_needed; then
		if ! config_symbol_enabled CONFIG_DEVEL; then
			printf 'CONFIG_DEVEL=y\n' >> .config
		fi
		cat << 'EOF_RUST_ON' >> .config
CONFIG_RUST_TOOLCHAINOPTS=y
# CONFIG_RUST_TOOLCHAIN_NONE is not set
# CONFIG_RUST_TOOLCHAIN_BUILD is not set
CONFIG_RUST_TOOLCHAIN_PREBUILT=y
# CONFIG_RUST_TOOLCHAIN_HOST is not set
# CONFIG_RUST_PREFER_DYNAMIC is not set
# CONFIG_KERNEL_RUST is not set
# CONFIG_BUILD_BINDGEN is not set
# CONFIG_USE_CBINDGEN is not set
# CONFIG_USE_CORROSION is not set
EOF_RUST_ON
		CORE_RUST_MODE="prebuilt (core-tree, static-libstd, kernel-rust=n)"
	else
		if config_symbol_enabled CONFIG_EXPERIMENTAL && ! config_symbol_enabled CONFIG_DEVEL; then
			printf 'CONFIG_DEVEL=y\n' >> .config
		fi
		cat << 'EOF_RUST_OFF' >> .config
CONFIG_RUST_TOOLCHAINOPTS=y
CONFIG_RUST_TOOLCHAIN_NONE=y
# CONFIG_RUST_TOOLCHAIN_BUILD is not set
# CONFIG_RUST_TOOLCHAIN_PREBUILT is not set
# CONFIG_RUST_TOOLCHAIN_HOST is not set
# CONFIG_KERNEL_RUST is not set
# CONFIG_BUILD_BINDGEN is not set
# CONFIG_USE_CBINDGEN is not set
# CONFIG_USE_CORROSION is not set
EOF_RUST_OFF
		CORE_RUST_MODE="none (not required)"
	fi
fi

REPORT_DIR="${GITHUB_WORKSPACE:-$PWD}/build-reports"
mkdir -p "$REPORT_DIR"
{
	"$GO_ROOT/bin/go" version
	printf 'Go bootstrap root: %s\n' "$GO_ROOT"
	if [ -n "${HOST_PYTHON_ARGS:-}" ]; then
		printf 'Host Python PGO: disabled\n'
	else
		printf 'Host Python PGO: not applicable\n'
	fi
	printf 'BPF LLVM prefix: %s\n' "$LLVM_ROOT"
	"$LLVM_ROOT/bin/clang" --version
	printf 'Core Rust toolchain: %s\n' "$CORE_RUST_MODE"
} | tee "$REPORT_DIR/host-toolchains.txt"
