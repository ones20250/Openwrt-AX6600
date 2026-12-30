#!/bin/bash
# SPDX-License-Identifier: MIT

# Shared Rust toolchain detection and core-tree .config policy helpers
# used by prepare-build-host.sh, prepare-rust.sh, and WRT-CORE.yml.

core_rust_tree_active() {
	local topdir="${1:-.}"
	[ -f "$topdir/include/rust-values.mk" ] && [ ! -f "$topdir/feeds/packages/lang/rust/rust-values.mk" ]
}

config_symbol_state() {
	local sym="$1"
	local cfg="${2:-.config}"
	[ -f "$cfg" ] || return 0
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
	' "$cfg" 2>/dev/null || true
}

config_symbol_enabled() {
	[ "$(config_symbol_state "$1" "${2:-.config}")" = "y" ]
}

config_package_selected() {
	case "$(config_symbol_state "$1" "${2:-.config}")" in
		y|m) return 0 ;;
		*) return 1 ;;
	esac
}

config_symbol_explicitly_disabled() {
	[ "$(config_symbol_state "$1" "${2:-.config}")" = "n" ]
}

find_packageinfo_rust_pkg() {
	local cfg="${1:-.config}"
	local pkginfo="${2:-tmp/.packageinfo}"
	[ -s "$cfg" ] && [ -s "$pkginfo" ] || return 0
	awk '
		{ sub(/\r$/, "", $0) }
		FNR == NR {
			if ($0 ~ /^#[[:space:]]*CONFIG_PACKAGE_[^=[:space:]]+([[:space:]]+is[[:space:]]+not[[:space:]]+set([[:space:]]|$)|=)/) {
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
			if ((has_rust || (pkg in cond_pkg)) && (pkg in selected)) {
				print pkg
				exit
			}
		}
	' "$cfg" "$pkginfo" 2>/dev/null || true
}

find_selected_rust_pkg() {
	local cfg="${1:-.config}"
	local pkginfo="${2:-tmp/.packageinfo}"
	local sym
	[ -s "$cfg" ] || return 0
	while IFS= read -r sym; do
		[ -n "$sym" ] || continue
		if config_package_selected "$sym" "$cfg"; then
			printf '%s\n' "$sym"
			return 0
		fi
	done < <(grep -oE '^CONFIG_PACKAGE_shadowsocks-rust-[^=[:space:]]+' "$cfg" 2>/dev/null | sort -u || true)
	if [ -s "$pkginfo" ]; then
		find_packageinfo_rust_pkg "$cfg" "$pkginfo"
	fi
}

detect_rust_needed() {
	local cfg="${1:-.config}"
	local pkginfo="${2:-tmp/.packageinfo}"
	local sym pkg parent pkg_match

	for sym in \
		CONFIG_USE_RUST_TOOLCHAIN \
		CONFIG_USE_RUST_PREBUILT \
		CONFIG_USE_RUST_BUILD \
		CONFIG_USE_RUST_HOST \
		CONFIG_RUST_TOOLCHAIN_PREBUILT \
		CONFIG_RUST_TOOLCHAIN_BUILD \
		CONFIG_RUST_TOOLCHAIN_HOST; do
		if config_symbol_enabled "$sym" "$cfg"; then
			return 0
		fi
	done

	while IFS= read -r sym; do
		[ -n "$sym" ] || continue
		if [[ "$sym" =~ ^(CONFIG_PACKAGE_[^=]+)_INCLUDE_ ]]; then
			parent="${BASH_REMATCH[1]}"
			if ! config_package_selected "$parent" "$cfg"; then
				continue
			fi
		fi
		if config_package_selected "$sym" "$cfg"; then
			return 0
		fi
	done < <(grep -oiE '^CONFIG_PACKAGE_[A-Za-z0-9_.+-]+' "$cfg" 2>/dev/null | grep -iE '(^|[._-])rust([._-]|$)' | sort -u || true)

	for pkg in luci-app-passwall2 luci-app-passwall; do
		if config_package_selected "CONFIG_PACKAGE_${pkg}" "$cfg"; then
			if ! config_symbol_explicitly_disabled "CONFIG_PACKAGE_${pkg}_INCLUDE_Shadowsocks_Rust_Client" "$cfg" || \
			   config_symbol_enabled "CONFIG_PACKAGE_${pkg}_INCLUDE_Shadowsocks_Rust_Server" "$cfg"; then
				return 0
			fi
		fi
	done

	pkg_match=$(find_packageinfo_rust_pkg "$cfg" "$pkginfo")
	if [ -n "$pkg_match" ]; then
		return 0
	fi

	return 1
}

write_core_rust_policy_config() {
	local mode="$1"
	local cfg="${2:-.config}"
	local tmp_cfg

	[ -f "$cfg" ] || : > "$cfg"
	tmp_cfg=$(mktemp "${cfg}.tmp.XXXXXX" 2>/dev/null || mktemp -t 'wrt-rust-cfg')

	awk '
		{
			sub(/\r$/, "", $0)
			if ($0 ~ /^(CONFIG_RUST_TOOLCHAIN|CONFIG_USE_RUST_)/) {
				next
			}
			if ($0 ~ /^(CONFIG_RUST_PREFER_DYNAMIC|CONFIG_KERNEL_RUST|CONFIG_BUILD_BINDGEN|CONFIG_USE_CBINDGEN|CONFIG_USE_CORROSION|CONFIG_MESA_RUST)(=|[[:space:]]|$)/) {
				next
			}
			if ($0 ~ /^#[[:space:]]*(CONFIG_RUST_TOOLCHAIN.*|CONFIG_USE_RUST_.*|CONFIG_RUST_PREFER_DYNAMIC|CONFIG_KERNEL_RUST|CONFIG_BUILD_BINDGEN|CONFIG_USE_CBINDGEN|CONFIG_USE_CORROSION|CONFIG_MESA_RUST)[[:space:]]+is[[:space:]]+not[[:space:]]+set[[:space:]]*$/) {
				next
			}
			print $0
		}
	' "$cfg" > "$tmp_cfg" || {
		rm -f "$tmp_cfg"
		return 1
	}
	chmod 644 "$tmp_cfg" 2>/dev/null || true
	mv -f "$tmp_cfg" "$cfg"

	case "$mode" in
		prebuilt)
			if ! config_symbol_enabled CONFIG_DEVEL "$cfg"; then
				printf 'CONFIG_DEVEL=y\n' >> "$cfg"
			fi
			cat << 'EOF_RUST_ON' >> "$cfg"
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
# CONFIG_MESA_RUST is not set
EOF_RUST_ON
			;;
		none)
			if config_symbol_enabled CONFIG_EXPERIMENTAL "$cfg" && ! config_symbol_enabled CONFIG_DEVEL "$cfg"; then
				printf 'CONFIG_DEVEL=y\n' >> "$cfg"
			fi
			cat << 'EOF_RUST_OFF' >> "$cfg"
CONFIG_RUST_TOOLCHAINOPTS=y
CONFIG_RUST_TOOLCHAIN_NONE=y
# CONFIG_RUST_TOOLCHAIN_BUILD is not set
# CONFIG_RUST_TOOLCHAIN_PREBUILT is not set
# CONFIG_RUST_TOOLCHAIN_HOST is not set
# CONFIG_KERNEL_RUST is not set
# CONFIG_BUILD_BINDGEN is not set
# CONFIG_USE_CBINDGEN is not set
# CONFIG_USE_CORROSION is not set
# CONFIG_MESA_RUST is not set
EOF_RUST_OFF
			;;
		*)
			echo "Unsupported Rust toolchain policy mode: $mode" >&2
			return 2
			;;
	esac
}

if [[ "${BASH_SOURCE[0]}" == "${0}" ]]; then
	set -euo pipefail
	case "${1:-}" in
		find-rust-pkg)
			find_packageinfo_rust_pkg "${2:-.config}" "${3:-tmp/.packageinfo}"
			;;
		find-selected-rust-pkg)
			find_selected_rust_pkg "${2:-.config}" "${3:-tmp/.packageinfo}"
			;;
		apply-policy)
			write_core_rust_policy_config "${2:?missing policy mode (prebuilt|none)}" "${3:-.config}"
			;;
		detect-rust-needed)
			detect_rust_needed "${2:-.config}" "${3:-tmp/.packageinfo}"
			;;
		*)
			echo "Usage: $0 {find-rust-pkg [config] [packageinfo]|find-selected-rust-pkg [config] [packageinfo]|apply-policy <prebuilt|none> [config]|detect-rust-needed [config] [packageinfo]}" >&2
			exit 2
			;;
	esac
fi
