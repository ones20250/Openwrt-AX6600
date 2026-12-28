#!/bin/bash

#安装和更新软件包
UPDATE_PACKAGE() {
	local PKG_NAME=$1
	local PKG_REPO=$2
	local PKG_COMMIT_PIN=$3
	local PKG_SPECIAL=$4
	local PKG_LIST=("$PKG_NAME" $5)  # 第5个参数为自定义名称列表
	local REPO_NAME=${PKG_REPO#*/}

	echo " "

	# 删除本地可能存在的不同名称的软件包
	for NAME in "${PKG_LIST[@]}"; do
		# 查找匹配的目录
		echo "Search directory: $NAME"
		local FOUND_DIRS
		FOUND_DIRS=$(find ../feeds/luci/ ../feeds/packages/ -maxdepth 3 -type d -iname "*$NAME*" 2>/dev/null)

		# 删除找到的目录
		if [ -n "$FOUND_DIRS" ]; then
			while read -r DIR; do
				rm -rf "$DIR"
				echo "Delete directory: $DIR"
			done <<< "$FOUND_DIRS"
		else
			echo "Not found directory: $NAME"
		fi
	done

	# Resolve the latest upstream default-branch commit when "latest" is requested.
	# The resolved SHA is recorded below so every released build remains reproducible.
	local PKG_REPO_URL="https://github.com/$PKG_REPO.git"
	if [[ "$PKG_COMMIT_PIN" == "latest" ]]; then
		PKG_COMMIT_PIN=$(git ls-remote "$PKG_REPO_URL" HEAD | awk 'NR==1 {print $1}')
		if [[ ! "$PKG_COMMIT_PIN" =~ ^[0-9a-f]{40}$ ]]; then
			echo "::error::Could not resolve latest default-branch commit for $PKG_REPO" >&2
			return 1
		fi
		echo "Resolved latest $PKG_REPO default branch: $PKG_COMMIT_PIN"
	fi
	if [[ ! "$PKG_COMMIT_PIN" =~ ^[0-9a-f]{40}$ ]]; then
		echo "::error::Unpinned or invalid commit for $PKG_REPO: $PKG_COMMIT_PIN" >&2
		return 1
	fi
	mkdir -p "$REPO_NAME"
	git -C "$REPO_NAME" init -q
	git -C "$REPO_NAME" remote add origin "$PKG_REPO_URL"
	git -C "$REPO_NAME" fetch --depth=1 origin "$PKG_COMMIT_PIN"
	git -C "$REPO_NAME" checkout --detach FETCH_HEAD
	local ACTUAL_COMMIT
	ACTUAL_COMMIT=$(git -C "$REPO_NAME" rev-parse HEAD)
	if [[ "$ACTUAL_COMMIT" != "$PKG_COMMIT_PIN" ]]; then
		echo "::error::Commit verification failed for $PKG_REPO" >&2
		return 1
	fi

	local PKG_COMMIT="$ACTUAL_COMMIT"
	if [ -n "$GITHUB_WORKSPACE" ]; then
		echo "$PKG_NAME $PKG_REPO $PKG_COMMIT" >> "$GITHUB_WORKSPACE/package-versions.txt"
	fi

	# 处理克隆的仓库
	if [[ "$PKG_SPECIAL" == "pkg" ]]; then
		# 部分上游仓库名与内部软件包目录同名（例如 luci-theme-argon）。
		# 先复制到克隆目录之外的临时目录，再删除克隆目录，避免把软件包一并删除。
		local FOUND_PKG
		local PKG_STAGE
		FOUND_PKG=$(find "$REPO_NAME" -mindepth 1 -maxdepth 4 -type d -iname "*$PKG_NAME*" -print -quit)
		if [[ -z "$FOUND_PKG" ]]; then
			echo "::error::Package directory matching '$PKG_NAME' not found in $PKG_REPO" >&2
			rm -rf "$REPO_NAME"
			return 1
		fi
		PKG_STAGE=$(mktemp -d "../.pkg-stage-${PKG_NAME}.XXXXXX")
		cp -a "$FOUND_PKG" "$PKG_STAGE/"
		rm -rf "$REPO_NAME"
		mv "$PKG_STAGE/$(basename "$FOUND_PKG")" "./"
		rmdir "$PKG_STAGE"
	elif [[ "$PKG_SPECIAL" == "name" ]]; then
		mv -f "$REPO_NAME" "$PKG_NAME"
	fi
}

# 调用示例
# UPDATE_PACKAGE "OpenAppFilter" "destan19/OpenAppFilter" "master" "" "custom_name1 custom_name2"
# UPDATE_PACKAGE "open-app-filter" "destan19/OpenAppFilter" "master" "" "luci-app-appfilter oaf" 这样会把原有的open-app-filter，luci-app-appfilter，oaf相关组件删除，不会出现coremark错误。

# UPDATE_PACKAGE "包名" "项目地址" "项目分支" "pkg/name，可选，pkg为从大杂烩中单独提取包名插件；name为重命名为包名"
# Argon LuCI 主题：直接使用固定 ImmortalWrt 源码快照自带的 luci-theme-argon feed 包。
# Update Feeds 已安装 luci-theme-argon；不要再删除 feed 目录并重复克隆到 package/，
# 否则 feed 安装索引与本地包目录状态不一致，make defconfig 可能将其从 .config 中剔除。
#UPDATE_PACKAGE "aurora" "ones20250/luci-theme-aurora" "master"
#UPDATE_PACKAGE "aurora-config" "ones20250/luci-app-aurora-config" "master"
#UPDATE_PACKAGE "kucat" "sirpdboy/luci-theme-kucat" "master"
#UPDATE_PACKAGE "kucat-config" "sirpdboy/luci-app-kucat-config" "master"

#UPDATE_PACKAGE "homeproxy" "ones20250/homeproxy" "master"
#UPDATE_PACKAGE "momo" "nikkinikki-org/OpenWrt-momo" "main"
#UPDATE_PACKAGE "nikki" "nikkinikki-org/OpenWrt-nikki" "main"
# PassWall LuCI packages are built for both signed APK feeds; PURE selects them as m,
# while GENERAL_AX6600_PLUS.txt promotes them to y for the PLUS image.
UPDATE_PACKAGE "passwall" "Openwrt-Passwall/openwrt-passwall" "latest" "pkg"

# PassWall 一代 LuCI 插件：每次 PURE / PLUS 构建都解析上游默认分支最新提交，
	# 并将解析出的完整 SHA 写入 Packages 版本记录，确保滚动更新可追溯、可复现。
	# APK compares package versions, not Git commit SHAs. Bump release numbers for every
	# rolling build so unchanged upstream PKG_VERSION cannot leave stale packages upgradeable.
	PASSWALL_BUILD_RELEASE="${GITHUB_RUN_NUMBER:-}"
	if [[ ! "${PASSWALL_BUILD_RELEASE}" =~ ^[1-9][0-9]*$ ]]; then
		echo "::error::GITHUB_RUN_NUMBER is missing/invalid; cannot version rolling PassWall packages."
		exit 1
	fi
	PASSWALL_MK="./luci-app-passwall/Makefile"
	if [[ ! -s "$PASSWALL_MK" ]] || ! grep -q '^PKG_VERSION:=' "$PASSWALL_MK" || ! grep -q '^PKG_RELEASE:=' "$PASSWALL_MK"; then
		echo "::error::PassWall Makefile is missing PKG_VERSION/PKG_RELEASE."
		exit 1
	fi
	python3 - "$PASSWALL_MK" "$PASSWALL_BUILD_RELEASE" <<'PY'
import pathlib, re, sys
p = pathlib.Path(sys.argv[1])
release = sys.argv[2]
lines = p.read_text().splitlines()
release_hits = [i for i, line in enumerate(lines) if re.match(r'^PKG_RELEASE\s*:?=', line)]
po_hits = [i for i, line in enumerate(lines) if re.match(r'^PKG_PO_VERSION\s*:?=', line)]
if len(release_hits) != 1 or len(po_hits) != 1:
    raise SystemExit(f"Expected exactly one PKG_RELEASE and PKG_PO_VERSION in {p}")
lines[release_hits[0]] = f"PKG_RELEASE:={release}"
# LuCI's generated translation package uses PKG_PO_VERSION directly; include the
# same rolling release suffix as luci-app-passwall so language updates are visible to apk.
lines[po_hits[0]] = "PKG_PO_VERSION:=$(PKG_VERSION)-r$(PKG_RELEASE)"
p.write_text("\n".join(lines) + "\n")
PY
	echo "PassWall rolling package release: $PASSWALL_BUILD_RELEASE"
	echo "PassWall translation version rule: PKG_VERSION-rPKG_RELEASE"
	# Apply the same monotonic release to every literal-release package in the
	# PassWall runtime dependency feed. Only numeric PKG_RELEASE assignments are
	# changed; custom expressions and source versions remain intact.
	PASSWALL_DEP_RELEASE_COUNT=$(python3 - "$PASSWALL_BUILD_RELEASE" ../feeds/passwall_packages <<'PY'
import pathlib, re, sys
release, root = sys.argv[1], pathlib.Path(sys.argv[2])
if not root.is_dir():
    raise SystemExit(f"PassWall dependency feed not found: {root}")
count = 0
for p in root.rglob("Makefile"):
    if ".git" in p.parts:
        continue
    lines = p.read_text(errors="replace").splitlines()
    changed = False
    for i, line in enumerate(lines):
        if re.match(r"^PKG_RELEASE\s*:?=\s*[0-9]+\s*$", line):
            lines[i] = f"PKG_RELEASE:={release}"
            changed = True
    if changed:
        p.write_text("\n".join(lines) + "\n")
        count += 1
print(count)
PY
)
	echo "PassWall dependency package Makefiles with rolling PKG_RELEASE: $PASSWALL_DEP_RELEASE_COUNT"
	if [[ ! "$PASSWALL_DEP_RELEASE_COUNT" =~ ^[1-9][0-9]*$ ]]; then
		echo "::error::No PassWall dependency packages received rolling release numbers."
		exit 1
	fi
	if [ -n "$GITHUB_WORKSPACE" ]; then
		echo "passwall rolling release $PASSWALL_BUILD_RELEASE (app + zh-cn translation + $PASSWALL_DEP_RELEASE_COUNT dependency recipes)" >> "$GITHUB_WORKSPACE/package-versions.txt"
	fi
if [[ "${WRT_PROFILE^^}" == "PLUS" ]]; then
	# 分区扩容与网络唤醒：源码仅 PLUS 版拉取，PURE 纯净版不集成
	UPDATE_PACKAGE "partexp" "sirpdboy/luci-app-partexp" "ef79d6b8c7f1e4d476be55dabb4c34d5b7f334c5"
	UPDATE_PACKAGE "viking" "ones20250/packages" "a90d3a6ae36f3bedc26c4397c8211a4afc9d8fc5" "" "luci-app-timewol luci-app-wolplus luci-app-wolultra"
fi

#UPDATE_PACKAGE "mosdns" "sbwml/luci-app-mosdns" "v5" "" "v2dat"

#UPDATE_PACKAGE "luci-app-tailscale" "asvow/luci-app-tailscale" "main"

#UPDATE_PACKAGE "ddns-go" "sirpdboy/luci-app-ddns-go" "main"
#UPDATE_PACKAGE "diskman" "lisaac/luci-app-diskman" "master"
#UPDATE_PACKAGE "easytier" "EasyTier/luci-app-easytier" "main"
#UPDATE_PACKAGE "gecoosac" "laipeng668/luci-app-gecoosac" "main"
#UPDATE_PACKAGE "netspeedtest" "sirpdboy/netspeedtest" "main" "" "homebox speedtest"
#UPDATE_PACKAGE "openlist2" "sbwml/luci-app-openlist2" "main"
#UPDATE_PACKAGE "partexp" "sirpdboy/luci-app-partexp" "ef79d6b8c7f1e4d476be55dabb4c34d5b7f334c5"
#UPDATE_PACKAGE "qbittorrent" "sbwml/luci-app-qbittorrent" "master" "" "qt6base qt6tools rblibtorrent"
#UPDATE_PACKAGE "qmodem" "FUjr/QModem" "main"
#UPDATE_PACKAGE "quickfile" "sbwml/luci-app-quickfile" "main"
#局域网唤醒
#UPDATE_PACKAGE "viking" "ones20250/packages" "a90d3a6ae36f3bedc26c4397c8211a4afc9d8fc5" "" "luci-app-timewol luci-app-wolplus luci-app-wolultra"
#UPDATE_PACKAGE "vnt" "lmq8267/luci-app-vnt" "main"
#雅典娜的led屏
#UPDATE_PACKAGE "athena-led" "unraveloop/JDC-AX6600-Athena-LED-Controller" "main"

#更新软件包版本
UPDATE_VERSION() {
	local PKG_NAME=$1
	local PKG_MARK=${2:-false}
	local PKG_FILES=$(find ./ ../feeds/packages/ -maxdepth 3 -type f -wholename "*/$PKG_NAME/Makefile")

	if [ -z "$PKG_FILES" ]; then
		echo "$PKG_NAME not found!"
		return
	fi

	echo -e "\n$PKG_NAME version update has started!"

	for PKG_FILE in $PKG_FILES; do
		local PKG_REPO=$(grep -Po "PKG_SOURCE_URL:=https://.*github.com/\K[^/]+/[^/]+(?=.*)" $PKG_FILE)
		local PKG_TAG=$(curl -sL "https://api.github.com/repos/$PKG_REPO/releases" | jq -r "map(select(.prerelease == $PKG_MARK)) | first | .tag_name")

		local OLD_VER=$(grep -Po "PKG_VERSION:=\K.*" "$PKG_FILE")
		local OLD_URL=$(grep -Po "PKG_SOURCE_URL:=\K.*" "$PKG_FILE")
		local OLD_FILE=$(grep -Po "PKG_SOURCE:=\K.*" "$PKG_FILE")
		local OLD_HASH=$(grep -Po "PKG_HASH:=\K.*" "$PKG_FILE")

		local PKG_URL=$([[ "$OLD_URL" == *"releases"* ]] && echo "${OLD_URL%/}/$OLD_FILE" || echo "${OLD_URL%/}")

		local NEW_VER=$(echo $PKG_TAG | sed -E 's/[^0-9]+/\./g; s/^\.|\.$//g')
		local NEW_URL=$(echo $PKG_URL | sed "s/\$(PKG_VERSION)/$NEW_VER/g; s/\$(PKG_NAME)/$PKG_NAME/g")
		local NEW_HASH=$(curl -sL "$NEW_URL" | sha256sum | cut -d ' ' -f 1)

		echo "old version: $OLD_VER $OLD_HASH"
		echo "new version: $NEW_VER $NEW_HASH"

		if [[ "$NEW_VER" =~ ^[0-9].* ]] && dpkg --compare-versions "$OLD_VER" lt "$NEW_VER"; then
			sed -i "s/PKG_VERSION:=.*/PKG_VERSION:=$NEW_VER/g" "$PKG_FILE"
			sed -i "s/PKG_HASH:=.*/PKG_HASH:=$NEW_HASH/g" "$PKG_FILE"
			echo "$PKG_FILE version has been updated!"
		else
			echo "$PKG_FILE version is already the latest!"
		fi
	done
}

#UPDATE_VERSION "软件包名" "测试版，true，可选，默认为否"
#UPDATE_VERSION "sing-box"


# Every rolling build must advance package revisions for all non-kernel package
# recipes from the checked-out source tree and refreshed feeds. This makes APK
# upgrades visible even when upstream changed a recipe/feed commit without
# changing PKG_VERSION. Kernel/kmod, toolchain, bootloader, firmware and
# base-files recipes are deliberately excluded to protect kernel ABI and
# boot/system identity. Source versions still come from the selected stable
# branch/feed; this step never substitutes development/SNAPSHOT sources.
ROLLING_PACKAGE_RELEASE="${GITHUB_RUN_NUMBER:-}"
if [[ ! "$ROLLING_PACKAGE_RELEASE" =~ ^[1-9][0-9]*$ ]]; then
	echo "::error::GITHUB_RUN_NUMBER is missing/invalid; cannot roll package revisions."
	exit 1
fi
ROLLING_RELEASE_REPORT="$GITHUB_WORKSPACE/package-release-rollover.txt"
: > "$ROLLING_RELEASE_REPORT"
python3 - "$ROLLING_PACKAGE_RELEASE" "$PWD" ../feeds "$ROLLING_RELEASE_REPORT" <<'PY'
import pathlib, re, sys
run = int(sys.argv[1])
roots = [("source-package-tree", pathlib.Path(sys.argv[2])),
         ("updated-feeds", pathlib.Path(sys.argv[3]))]
excluded = {"kernel", "toolchain", "boot", "firmware", "base-files"}
pattern = re.compile(r"^(\s*PKG_RELEASE\s*:?=\s*)([0-9]+)(\s*(?:#.*)?)$")
total_files = total_revisions = 0
for label, root in roots:
    if not root.is_dir():
        raise SystemExit(f"Required package tree is missing: {root}")
    changed_files = changed_revisions = 0
    for makefile in root.rglob("Makefile"):
        parts = set(makefile.parts)
        if ".git" in parts or parts.intersection(excluded):
            continue
        try:
            lines = makefile.read_text(errors="replace").splitlines()
        except OSError as exc:
            raise SystemExit(f"Cannot read {makefile}: {exc}")
        changed = False
        for i, line in enumerate(lines):
            match = pattern.match(line)
            if not match:
                continue
            # Add the monotonically increasing Actions run number to the
            # upstream numeric release; never downgrade a high upstream value.
            next_release = int(match.group(2)) + run
            lines[i] = f"{match.group(1)}{next_release}{match.group(3)}"
            changed = True
            changed_revisions += 1
        if changed:
            makefile.write_text("\n".join(lines) + "\n")
            changed_files += 1
    print(f"{label}: {changed_files} Makefiles, {changed_revisions} PKG_RELEASE entries advanced by run {run}")
    total_files += changed_files
    total_revisions += changed_revisions
    with open(sys.argv[4], "a") as report:
        report.write(f"{label}: {changed_files} Makefiles, {changed_revisions} PKG_RELEASE entries\n")
if total_revisions == 0:
    raise SystemExit("No numeric PKG_RELEASE entries were advanced; refusing an unversioned rolling build.")
print(f"TOTAL: {total_files} Makefiles, {total_revisions} package release entries")
PY
if [[ ! -s "$ROLLING_RELEASE_REPORT" ]]; then
	echo "::error::Package release rollover report was not generated."
	exit 1
fi
cat "$ROLLING_RELEASE_REPORT"
if [ -n "$GITHUB_WORKSPACE" ]; then
	cat "$ROLLING_RELEASE_REPORT" >> "$GITHUB_WORKSPACE/package-versions.txt"
fi
