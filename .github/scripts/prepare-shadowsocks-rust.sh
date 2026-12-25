#!/bin/bash
# SPDX-License-Identifier: MIT

set -euo pipefail

SS_MAKEFILE="${1:-feeds/packages/net/shadowsocks-rust/Makefile}"
RUST_PKG_MK="${RUST_PKG_MK:-include/rust-package.mk}"

if [ ! -f "$SS_MAKEFILE" ]; then
	echo "prepare-shadowsocks-rust: $SS_MAKEFILE not found, skipping."
	exit 0
fi

if [ ! -f "$RUST_PKG_MK" ]; then
	echo "prepare-shadowsocks-rust: $RUST_PKG_MK not found (legacy rust layout), skipping."
	exit 0
fi

if ! grep -Eq '^[[:space:]]*PKG_SOURCE_PROTO:=cargo-vendor-github([[:space:]]|$)' "$SS_MAKEFILE"; then
	if grep -Eq '^[[:space:]]*PKG_HASH:=[0-9a-f]{64}([[:space:]]|$)' "$SS_MAKEFILE"; then
		echo "prepare-shadowsocks-rust: $SS_MAKEFILE already uses verified source archive, skipping."
		exit 0
	fi
	echo "ERROR: $SS_MAKEFILE has no cargo-vendor-github and lacks a valid 64-char sha256 PKG_HASH!" >&2
	exit 1
fi

extract_mk_var() {
	local var_name="$1"
	local file="$2"
	awk -v key="$var_name" '
		{
			sub(/\r$/, "", $0)
			if (index($0, key ":=") == 1) {
				val = substr($0, length(key) + 3)
				gsub(/^[[:space:]]+|[[:space:]]+$/, "", val)
				print val
				exit
			}
		}
	' "$file"
}

VENDOR_REPO=$(extract_mk_var "PKG_VENDOR_REPO" "$SS_MAKEFILE")
VENDOR_TAG=$(extract_mk_var "PKG_VENDOR_TAG" "$SS_MAKEFILE")
VENDOR_HASH=$(extract_mk_var "PKG_VENDOR_HASH" "$SS_MAKEFILE")

if [[ ! "$VENDOR_REPO" =~ ^[A-Za-z0-9._-]+/[A-Za-z0-9._-]+$ ]]; then
	echo "ERROR: Invalid or missing PKG_VENDOR_REPO ('$VENDOR_REPO') in $SS_MAKEFILE!" >&2
	exit 1
fi

if [ -z "$VENDOR_TAG" ] || [[ "$VENDOR_TAG" =~ [[:space:]\;\&\|\`\'\"] ]]; then
	echo "ERROR: Invalid or missing PKG_VENDOR_TAG ('$VENDOR_TAG') in $SS_MAKEFILE!" >&2
	exit 1
fi

if [[ ! "$VENDOR_HASH" =~ ^[0-9a-f]{64}$ ]]; then
	echo "ERROR: Invalid or missing 64-char sha256 PKG_VENDOR_HASH ('$VENDOR_HASH') in $SS_MAKEFILE!" >&2
	exit 1
fi

if ! grep -Fqx 'include $(INCLUDE_DIR)/rust-package.mk' "$SS_MAKEFILE"; then
	echo "ERROR: Expected 'include \$(INCLUDE_DIR)/rust-package.mk' not found in $SS_MAKEFILE!" >&2
	exit 1
fi

EXPECTED_URL="https://codeload.github.com/${VENDOR_REPO}/tar.gz/${VENDOR_TAG}?"
TMP_MK="${SS_MAKEFILE}.tmp.$$"
trap 'rm -f "$TMP_MK"' EXIT

awk -v url="$EXPECTED_URL" -v hash="$VENDOR_HASH" '
	BEGIN { seen_rust_inc = 0 }
	{
		sub(/\r$/, "", $0)
		if ($0 ~ /^[[:space:]]*PKG_SOURCE:=/) {
			print "PKG_SOURCE:=$(PKG_NAME)-$(PKG_VERSION).tar.gz"
			next
		}
		if ($0 ~ /^[[:space:]]*PKG_SOURCE_URL:=/) {
			print "PKG_SOURCE_URL:=" url
			next
		}
		if ($0 ~ /^[[:space:]]*PKG_HASH:=/) {
			print "PKG_HASH:=" hash
			next
		}
		if ($0 ~ /^[[:space:]]*(PKG_SOURCE_PROTO|PKG_VENDOR_REPO|PKG_VENDOR_TAG|PKG_VENDOR_HASH|PKG_VENDOR_FILE|PKG_VENDOR_URL|PKG_VENDOR_SUBDIR|CARGO_PKG_ARGS):=/) {
			next
		}
		print $0
		if ($0 == "include $(INCLUDE_DIR)/rust-package.mk") {
			seen_rust_inc = 1
			print "CARGO_PKG_ARGS:=--locked"
		}
	}
	END {
		if (!seen_rust_inc) {
			exit 2
		}
	}
' "$SS_MAKEFILE" > "$TMP_MK"

mv -f "$TMP_MK" "$SS_MAKEFILE"

# Post-patch integrity verification
grep -Fxq 'PKG_SOURCE:=$(PKG_NAME)-$(PKG_VERSION).tar.gz' "$SS_MAKEFILE"
grep -Fxq "PKG_SOURCE_URL:=${EXPECTED_URL}" "$SS_MAKEFILE"
grep -Fxq "PKG_HASH:=${VENDOR_HASH}" "$SS_MAKEFILE"
if grep -Eq 'cargo-vendor-github|^[[:space:]]*PKG_VENDOR_' "$SS_MAKEFILE"; then
	echo "ERROR: Leftover cargo-vendor declarations remain in $SS_MAKEFILE!" >&2
	exit 1
fi

awk '
	$0 == "include $(INCLUDE_DIR)/rust-package.mk" { inc_line = NR }
	$0 == "CARGO_PKG_ARGS:=--locked" { args_line = NR; args_count++ }
	END {
		if (!inc_line || args_count != 1 || args_line <= inc_line) {
			exit 1
		}
	}
' "$SS_MAKEFILE" || {
	echo "ERROR: CARGO_PKG_ARGS:=--locked must appear exactly once after include \$(INCLUDE_DIR)/rust-package.mk in $SS_MAKEFILE!" >&2
	exit 1
}

echo "prepare-shadowsocks-rust: configured verified source tarball (${VENDOR_HASH:0:12}...) and CARGO_PKG_ARGS:=--locked in $SS_MAKEFILE."
