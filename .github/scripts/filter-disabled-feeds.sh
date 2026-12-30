#!/bin/bash
# SPDX-License-Identifier: MIT

set -euo pipefail

# Filter out OpenWrt feeds explicitly disabled (CONFIG_FEED_<name>=n) in the
# effective build configuration before `feeds update -a` / `feeds install -a`,
# while allowing WRT_PACKAGE or Config/PRIVATE.txt overrides (CONFIG_FEED_<name>=y).

WORKSPACE_DIR="${GITHUB_WORKSPACE:-$PWD}"
CONFIG_NAME="${WRT_CONFIG:-}"
EXTRA_CFG_SPEC="${WRT_EXTRA_CONFIG:-}"
HAS_EXTRA_CFG_ENV=0
if [ "${WRT_EXTRA_CONFIG+set}" = "set" ]; then
	HAS_EXTRA_CFG_ENV=1
fi

CONFIG_FILES=()
if [ -n "$CONFIG_NAME" ] && [ -f "$WORKSPACE_DIR/Config/$CONFIG_NAME.txt" ]; then
	CONFIG_FILES+=("$WORKSPACE_DIR/Config/$CONFIG_NAME.txt")
fi

CONFIG_NAME_LOWER=$(printf '%s' "$CONFIG_NAME" | tr '[:upper:]' '[:lower:]')
if [[ "$CONFIG_NAME_LOWER" != *"test"* ]]; then
	if [ -f "$WORKSPACE_DIR/Config/GENERAL_AX6600.txt" ]; then
		CONFIG_FILES+=("$WORKSPACE_DIR/Config/GENERAL_AX6600.txt")
	fi
	if [ "$HAS_EXTRA_CFG_ENV" -eq 1 ]; then
		if [ -n "$EXTRA_CFG_SPEC" ]; then
			case "$EXTRA_CFG_SPEC" in
				/*|[A-Za-z]:/*|[A-Za-z]:\\*) EXTRA_CFG_PATH="$EXTRA_CFG_SPEC" ;;
				*) EXTRA_CFG_PATH="$WORKSPACE_DIR/${EXTRA_CFG_SPEC#./}" ;;
			esac
			if [ -f "$EXTRA_CFG_PATH" ]; then
				CONFIG_FILES+=("$EXTRA_CFG_PATH")
			fi
		fi
	elif [ -n "${WRT_PROFILE:-}" ]; then
		PROFILE_UPPER=$(printf '%s' "$WRT_PROFILE" | tr '[:lower:]' '[:upper:]')
		if [ -f "$WORKSPACE_DIR/Config/GENERAL_AX6600_${PROFILE_UPPER}.txt" ]; then
			CONFIG_FILES+=("$WORKSPACE_DIR/Config/GENERAL_AX6600_${PROFILE_UPPER}.txt")
		fi
	fi
fi

EFFECTIVE_CFG=$(mktemp 2>/dev/null || mktemp -t 'wrt-effective-cfg')
TMP_FEEDS=""
cleanup() {
	rm -f "${EFFECTIVE_CFG:-}" "${TMP_FEEDS:-}"
}
trap cleanup EXIT

for cfg_file in "${CONFIG_FILES[@]}"; do
	cat "$cfg_file" >> "$EFFECTIVE_CFG"
	printf '\n' >> "$EFFECTIVE_CFG"
done

if [ -n "${WRT_PACKAGE:-}" ]; then
	printf '%b\n' "$WRT_PACKAGE" >> "$EFFECTIVE_CFG"
fi

if [ -f "$WORKSPACE_DIR/Config/PRIVATE.txt" ]; then
	cat "$WORKSPACE_DIR/Config/PRIVATE.txt" >> "$EFFECTIVE_CFG"
	printf '\n' >> "$EFFECTIVE_CFG"
elif [ "$WORKSPACE_DIR" != "$PWD" ] && [ -f "$PWD/Config/PRIVATE.txt" ]; then
	cat "$PWD/Config/PRIVATE.txt" >> "$EFFECTIVE_CFG"
	printf '\n' >> "$EFFECTIVE_CFG"
fi

DISABLED_FEEDS=$(awk '
	{
		sub(/\r$/, "", $0)
		if (match($0, /^[[:space:]]*CONFIG_FEED_[A-Za-z0-9_.-]+=[yn]([[:space:]]*(#.*)?)?$/)) {
			line = $0
			sub(/^[[:space:]]*CONFIG_FEED_/, "", line)
			eq = index(line, "=")
			name = substr(line, 1, eq - 1)
			val = substr(line, eq + 1, 1)
			state[name] = val
		} else if ($0 ~ /^[[:space:]]*#[[:space:]]*CONFIG_FEED_[A-Za-z0-9_.-]+[[:space:]]+is[[:space:]]+not[[:space:]]+set([[:space:]]|$)/) {
			line = $0
			sub(/^[[:space:]]*#[[:space:]]*CONFIG_FEED_/, "", line)
			sub(/[[:space:]].*$/, "", line)
			state[line] = "n"
		}
	}
	END {
		for (name in state) {
			if (state[name] == "n") {
				print name
			}
		}
	}
' "$EFFECTIVE_CFG" | sort -u)

FEEDS_TARGETS=()
[ -f "feeds.conf" ] && FEEDS_TARGETS+=("feeds.conf")
[ -f "feeds.conf.default" ] && FEEDS_TARGETS+=("feeds.conf.default")

if [ "${#FEEDS_TARGETS[@]}" -eq 0 ]; then
	if [ -z "$DISABLED_FEEDS" ]; then
		echo "filter-disabled-feeds: no feeds disabled by effective config."
	else
		echo "filter-disabled-feeds: no feeds.conf or feeds.conf.default found, skipping."
	fi
	exit 0
fi

if [ -z "$DISABLED_FEEDS" ] && ! grep -qE '^[[:space:]]*#[[:space:]]*disabled by CI \(CONFIG_FEED_' "${FEEDS_TARGETS[@]}"; then
	echo "filter-disabled-feeds: no feeds disabled by effective config."
	exit 0
fi

for feeds_file in "${FEEDS_TARGETS[@]}"; do
	TMP_FEEDS=$(mktemp "${feeds_file}.tmp.XXXXXX" 2>/dev/null || mktemp -t 'wrt-feeds-conf')
	DISABLED_FEEDS_LIST="$DISABLED_FEEDS" awk '
		BEGIN {
			n = split(ENVIRON["DISABLED_FEEDS_LIST"], arr, /\n/)
			for (i = 1; i <= n; i++) {
				if (arr[i] != "") {
					disabled[arr[i]] = 1
				}
			}
		}
		{
			sub(/\r$/, "", $0)
			if (match($0, /^[[:space:]]*#[[:space:]]*disabled by CI \(CONFIG_FEED_[A-Za-z0-9_.-]+=n\):[[:space:]]*/)) {
				prefix_len = RLENGTH
				rest = substr($0, prefix_len + 1)
				tag = substr($0, 1, prefix_len)
				sub(/^[[:space:]]*#[[:space:]]*disabled by CI \(CONFIG_FEED_/, "", tag)
				sub(/=n\):[[:space:]]*$/, "", tag)
				if (!(tag in disabled)) {
					print rest
					restored[tag] = 1
					next
				}
				print $0
				next
			}
			if ($0 !~ /^[[:space:]]*(#|$)/ && $1 ~ /^src-[A-Za-z0-9_-]+$/ && $1 != "src-include" && NF >= 2 && ($2 in disabled)) {
				print "# disabled by CI (CONFIG_FEED_" $2 "=n): " $0
				filtered[$2] = 1
			} else {
				print $0
			}
		}
		END {
			for (name in filtered) {
				printf("filter-disabled-feeds: excluded feed '\''%s'\'' in %s\n", name, FILENAME) > "/dev/stderr"
			}
			for (name in restored) {
				printf("filter-disabled-feeds: restored feed '\''%s'\'' in %s\n", name, FILENAME) > "/dev/stderr"
			}
		}
	' "$feeds_file" > "$TMP_FEEDS"
	chmod 644 "$TMP_FEEDS" 2>/dev/null || true
	mv -f "$TMP_FEEDS" "$feeds_file"
	TMP_FEEDS=""
done

while IFS= read -r feed; do
	[ -n "$feed" ] || continue
	if [[ ! "$feed" =~ ^[A-Za-z0-9_.-]+$ ]] || [ "$feed" = "." ] || [ "$feed" = ".." ]; then
		continue
	fi
	for stale in "feeds/$feed" "feeds/${feed}.index" "feeds/${feed}.targetindex" "feeds/${feed}.tmp" "package/feeds/$feed"; do
		if [ -e "$stale" ] || [ -L "$stale" ]; then
			rm -rf "$stale"
		fi
	done
done <<< "$DISABLED_FEEDS"
