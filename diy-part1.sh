#!/bin/bash
# Apply the X1 Pro device port to the pinned ImmortalWrt source tree.
set -euo pipefail

WORKSPACE="${GITHUB_WORKSPACE:-$(cd "$(dirname "$0")" && pwd)}"
OPENWRT="${OPENWRT_DIR:-$WORKSPACE/openwrt}"

DEVICE_SOURCE="$WORKSPACE/devices/mt7981b-oray-x1-pro.dts"
DEVICE_TARGET="$OPENWRT/target/linux/mediatek/dts/mt7981b-oray-x1-pro.dts"
DEVICE_PATCH="$WORKSPACE/patches/0001-mediatek-filogic-add-oray-x1-pro.patch"

if ! git -C "$OPENWRT" rev-parse --git-dir >/dev/null 2>&1; then
	echo "ERROR: ImmortalWrt source tree not found: $OPENWRT" >&2
	exit 1
fi

install -m 0644 "$DEVICE_SOURCE" "$DEVICE_TARGET"

if git -C "$OPENWRT" apply --reverse --check "$DEVICE_PATCH" 2>/dev/null; then
	echo "X1 Pro source patch is already applied"
elif git -C "$OPENWRT" apply --check "$DEVICE_PATCH"; then
	git -C "$OPENWRT" apply "$DEVICE_PATCH"
	echo "Applied X1 Pro source patch"
else
	echo "ERROR: X1 Pro source patch does not apply to the selected source" >&2
	exit 1
fi

# ---- Aurora theme (clone single LuCI package into package/) ----
# eamonxg aurora 是单个 LuCI 包（非 feed，feed 索引器不识别根目录无子包列表的仓库），
# 需 clone 到 package/ 由 buildroot 自动扫描。若 clone 失败仅告警、不阻塞构建：
# 缺包时 make defconfig 会静默丢弃对应 CONFIG_PACKAGE_*=y 符号，固件将不带主题但仍可编译。
for pkg in luci-theme-aurora luci-app-aurora-config; do
	repo="https://github.com/eamonxg/${pkg}.git"
	target="$OPENWRT/package/${pkg}"
	rm -rf "$target"
	if git clone --depth 1 "$repo" "$target"; then
		echo "[ok] cloned ${pkg} into package/"
	else
		echo "WARNING: failed to clone ${pkg} from ${repo}; firmware will build without this theme package" >&2
	fi
done

# ---- rtp2httpd (stackia/rtp2httpd: IPTV 组播 RTP/RTSP 转 HTTP) ----
# 上游仓库不是标准 feed 布局：两个包在 openwrt-support/ 下（rtp2httpd + luci-app-rtp2httpd），
# 且默认 Makefile 用 $(CURDIR)/../../ 整仓源码编译，直接把子目录塞进 package/ 会找不到源码。
# 故 clone 后只拷两个包子目录，并换成上游给固件维护者准备的 Makefile.versioned
#（固定 RELEASE_VERSION + PKG_HASH，从 codeload 下 release tarball，构建可离线复现）。
# clone 失败直接 exit 1：否则 make defconfig 会静默丢弃 CONFIG_PACKAGE_rtp2httpd 符号，
# 少功能而不报错比构建失败更难排查。
RTP2HTTPD_SRC="$WORKSPACE/.rtp2httpd-src"
rm -rf "$RTP2HTTPD_SRC" "$OPENWRT/package/rtp2httpd" "$OPENWRT/package/luci-app-rtp2httpd"
if git clone --depth 1 https://github.com/stackia/rtp2httpd "$RTP2HTTPD_SRC"; then
	for pkg in rtp2httpd luci-app-rtp2httpd; do
		cp -a "$RTP2HTTPD_SRC/openwrt-support/$pkg" "$OPENWRT/package/$pkg"
		install -m 0644 "$OPENWRT/package/$pkg/Makefile.versioned" "$OPENWRT/package/$pkg/Makefile"
		rm -f "$OPENWRT/package/$pkg/Makefile.versioned"
	done
	rm -rf "$RTP2HTTPD_SRC"
	if [ -f "$OPENWRT/package/rtp2httpd/Makefile" ] && [ -f "$OPENWRT/package/luci-app-rtp2httpd/Makefile" ]; then
		echo "[ok] rtp2httpd + luci-app-rtp2httpd ready (versioned Makefile)"
	else
		echo "ERROR: rtp2httpd package Makefile missing after copy" >&2
		exit 1
	fi
else
	echo "ERROR: failed to clone rtp2httpd" >&2
	exit 1
fi

# ---- Fix sysupgrade failure on oray,x1pro ----
# U-Boot 未在设备树 chosen 节点设置 rootdisk 属性,
# 导致 export_fitblk_bootdev() 检测失败 → CI_METHOD 为空 → fit_do_upgrade return 1 → 固件未写入.
# 修复方式: 通过仓库 files/ overlay 覆盖 /lib/upgrade/fit.sh (见 files/lib/upgrade/fit.sh),
# 该文件已在 CI_METHOD 为空时 fallback 到 UBI 默认参数, 不依赖源码树路径探测, 更可靠.
# (早期在 diy-part1.sh 里 sed 补丁源码树 fit.sh 的方式因路径探测不稳定已弃用)

# ---- Rust host-compile fix (merged from diy-part2.sh — that script is NOT called by the workflow) ----
# rustc 1.94.0's bootstrap fetches a prebuilt CI LLVM tarball; the URL 404s because
# old CI artifacts get pruned from ci-artifacts.rust-lang.org. Disable download-ci-llvm
# so bootstrap builds LLVM from source instead. Matched string in the rust Makefile:
#   --set=llvm.download-ci-llvm=true   ->   --set=llvm.download-ci-llvm=false
RUST_MK="$OPENWRT/feeds/packages/lang/rust/Makefile"
if [ -f "$RUST_MK" ]; then
	if grep -q 'download-ci-llvm=true' "$RUST_MK"; then
		sed -i 's/download-ci-llvm=true/download-ci-llvm=false/g' "$RUST_MK"
		echo "[ok] disabled download-ci-llvm in rust Makefile (was 404-ing on ci-artifacts.rust-lang.org)"
	else
		echo "[info] rust Makefile has no download-ci-llvm=true (already patched or upstream changed)"
	fi
else
	echo "WARNING: rust Makefile not found at $RUST_MK; rust host-compile may fail with 404" >&2
fi

# ---- Fix: dl/ 缓存被上游改版污染后无法自愈（包版本升级触发过一次）----
# download.pl 遇到「本地已有同名文件、但 hash 与 Makefile 要求不一致」时，正确行为是
# 删除旧文件后重新下载。immortalwrt 25.12 系列这份脚本把 die 写在了 unlink 之前：
#     die "Hash of the local file ... does not match - deleting download.\n";
#     unlink "$target/$filename";        ← 位于 die 之后，永远不会执行
# 于是坏文件永远留在 dl/（由 Actions cache 恢复而来），每次 make 都在同一处 Error 2
# 且无法自愈（OpenWrt 官方是 unlink 在 die 之前，重跑一次即可恢复）。
# 这里把 die 降级为 print STDERR：本次就删除旧文件并重新下载，无需重跑整轮编译。
DL_PL="$OPENWRT/scripts/download.pl"
if [ -f "$DL_PL" ]; then
	if grep -q 'die "Hash of the local file' "$DL_PL"; then
		perl -0pi -e 's/\bdie "Hash of the local file/print STDERR "Hash of the local file/' "$DL_PL"
		echo "[ok] download.pl: hash 不匹配时改为删除旧文件并重新下载（原 die 会跳过 unlink）"
	else
		echo "[info] download.pl 无需修补（已是删除后重试，或上游已修复）"
	fi
else
	echo "WARNING: scripts/download.pl not found at $DL_PL" >&2
fi

# ---- Build date in firmware filename (merged from diy-part2.sh) ----
IMG_MK="$OPENWRT/include/image.mk"
if [ -f "$IMG_MK" ] && ! grep -q 'BUILD_DATE := $(shell date' "$IMG_MK"; then
	sed -i -e '/^IMG_PREFIX:=/i BUILD_DATE := $(shell date +%Y%m%d)' \
	       -e '/^IMG_PREFIX:=/ s/\($(SUBTARGET)\)/\1-$(BUILD_DATE)/' "$IMG_MK"
	echo "[ok] added BUILD_DATE to firmware filename prefix"
fi

# ---- Fix: 上游 netifd 把 /sbin/ifdown 的符号链接提交成了 4 字节普通文件 ----
# immortalwrt 25.12（以及 24.10）的 package/network/config/netifd/files/sbin/ifdown
# 在 git 里就是普通文件（内容为目标字符串 "ifup"，且无执行权限）。镜像里
# /sbin/ifdown 因此是个 4 字节文本文件，任何 `ifdown xxx` 都在 "Permission denied"
# 后静默失败 —— usbwan-watch 的 ifdown wan/wan6 切换动作
# 全部失效，而且不会有任何报错。
# ifup 脚本本身按 $0 判别身份（case "$0" in *ifdown) modes=down），所以直接复制
# 一份同名可执行副本即可，不依赖符号链接（避免再有环节把它展平）。
IFDOWN_DIR="$OPENWRT/package/network/config/netifd/files/sbin"
if [ ! -d "$IFDOWN_DIR" ]; then
	IFDOWN_DIR="$(find "$OPENWRT/package" -type d -path '*netifd/files/sbin' 2>/dev/null | head -1 || true)"
fi
if [ -n "$IFDOWN_DIR" ] && [ -f "$IFDOWN_DIR/ifup" ]; then
	IFDOWN_F="$IFDOWN_DIR/ifdown"
	IFUP_F="$IFDOWN_DIR/ifup"
	need_fix=0
	if [ ! -e "$IFDOWN_F" ]; then
		need_fix=1
	elif [ -L "$IFDOWN_F" ]; then
		[ "$(readlink "$IFDOWN_F")" = "ifup" ] || need_fix=1
	elif [ ! -x "$IFDOWN_F" ] || [ "$(head -c 2 "$IFDOWN_F" 2>/dev/null || true)" != "#!" ]; then
		need_fix=1
	fi
	if [ "$need_fix" = "1" ]; then
		rm -f "$IFDOWN_F"
		cp -f "$IFUP_F" "$IFDOWN_F"
		chmod 755 "$IFDOWN_F"
		echo "[ok] netifd ifdown: 已替换为 ifup 的可执行副本（原文件是 4 字节非执行文本）"
	else
		echo "[info] netifd ifdown: 正常，跳过"
	fi
	# 强制校验：修完必须可执行且是脚本，否则让 CI 当场失败
	if [ ! -x "$IFDOWN_F" ] || [ "$(head -c 2 "$IFDOWN_F")" != "#!" ]; then
		echo "ERROR: ifdown 修复未生效: $IFDOWN_F" >&2
		exit 1
	fi
else
	echo "WARNING: 未找到 netifd files/sbin/ifup，跳过 ifdown 修复" >&2
fi
