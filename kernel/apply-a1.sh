#!/bin/bash
# 把 LubanCat A1 接进 ImmortalWrt 源码树。
#
#   bash kernel/apply-a1.sh <openwrt-src-dir> <repo-dir>
#
# 做三件事：
#   1) 用我们的设备树覆盖 sunxi target 的 sun50i-h618-orangepi-zero3.dts
#      （文件名沿用 zero3 是有意的：H618 只有这一个 u-boot/ATF 目标可用）
#   2) 打开 kernel BTF —— honk / dae 的 eBPF CO-RE 必需
#   3) 把 rootfs-overlay 铺进镜像（静态地址、关服务、SSH 公钥）
#
# 脚本是幂等的，重复执行不会叠加内容。
set -euo pipefail

OW="${1:?用法: apply-a1.sh <openwrt-src-dir> <repo-dir>}"
REPO="${2:?用法: apply-a1.sh <openwrt-src-dir> <repo-dir>}"

DTS_SRC="$REPO/kernel/sun50i-h618-lubancat-a1.dts"
DTS_DST="$OW/target/linux/sunxi/files/arch/arm64/boot/dts/allwinner/sun50i-h618-orangepi-zero3.dts"

[ -f "$DTS_SRC" ] || { echo "找不到 DTS: $DTS_SRC" >&2; exit 1; }
[ -d "$OW/target/linux/sunxi" ] || { echo "不是 ImmortalWrt 源码树: $OW" >&2; exit 1; }

# ---- 1. 设备树 ----
mkdir -p "$(dirname "$DTS_DST")"
cp "$DTS_SRC" "$DTS_DST"
echo "==> 设备树已注入: ${DTS_DST#$OW/}"

# files/ 覆盖层是在打补丁之前铺进去的，所以任何往这个 dts 上打补丁的 patch
# 都会 hunk 失败（实测 sunxi 的 103-...add-LED-configuration-to-Orange-Pi-Ze 就是）。
# 文件已经被我们整体替换，那些补丁没有意义，直接摘掉。
PATCHDIR="$OW/target/linux/sunxi/patches-6.12"
if [ -d "$PATCHDIR" ]; then
	while IFS= read -r pf; do
		[ -n "$pf" ] || continue
		echo "==> 摘除会与 A1 设备树冲突的补丁: $(basename "$pf")"
		rm -f "$pf"
	done < <(grep -rl 'sun50i-h618-orangepi-zero3' "$PATCHDIR" 2>/dev/null || true)
fi

# ---- 2. 内核 BTF ----
KCONF="$OW/target/linux/sunxi/cortexa53/config-6.12"
[ -f "$KCONF" ] || { echo "找不到内核配置: $KCONF" >&2; exit 1; }

MARKER="# ---- LubanCat A1: BTF (honk / dae eBPF CO-RE) ----"

python3 - "$KCONF" "$MARKER" <<'PY'
import sys

path, marker = sys.argv[1], sys.argv[2]

with open(path) as fh:
    text = fh.read()

# 幂等：已注入过就先截断到标记处
if marker in text:
    text = text.split(marker)[0].rstrip() + "\n"

block = "\n".join([
    marker,
    "# CONFIG_DEBUG_INFO_NONE is not set",
    "# CONFIG_DEBUG_INFO_REDUCED is not set",
    "# CONFIG_DEBUG_INFO_SPLIT is not set",
    "# CONFIG_DEBUG_INFO_COMPRESSED_ZLIB is not set",
    "# CONFIG_DEBUG_INFO_COMPRESSED_ZSTD is not set",
    "CONFIG_DEBUG_INFO_COMPRESSED_NONE=y",
    "CONFIG_DEBUG_INFO=y",
    "CONFIG_DEBUG_INFO_BTF=y",
    "",
])

with open(path, "w") as fh:
    fh.write(text + "\n" + block)

print("==> 内核配置已追加 BTF 开关")
PY

echo "--- $KCONF 末尾 ---"
tail -10 "$KCONF"

# ---- 3. rootfs overlay ----
OVERLAY="$REPO/rootfs-overlay"
if [ -d "$OVERLAY" ]; then
	mkdir -p "$OW/files"
	cp -a "$OVERLAY/." "$OW/files/"
	# 私钥授权文件必须是 600，否则 dropbear 直接忽略
	[ -f "$OW/files/etc/dropbear/authorized_keys" ] && \
		chmod 600 "$OW/files/etc/dropbear/authorized_keys"
	echo "==> rootfs overlay 已铺入 $OW/files/"
	find "$OW/files" -type f | sed "s|$OW/||"
fi

# ---- 4. OpenClash 核心（mihomo）----
# CI 跑在 GitHub 上，下载比在路由器上快得多。预置进镜像后刷完机
# OpenClash 直接可用，不用在网页里干等下载。
# 下载失败不中断构建（OpenClash 支持运行时再下核心）。
OC_CORE_DIR="$OW/files/etc/openclash/core"
MIHOMO_VER="${MIHOMO_VER:-v1.19.34}"
mkdir -p "$OC_CORE_DIR"
if [ ! -s "$OC_CORE_DIR/clash_meta" ]; then
	if curl -fsSL --retry 3 --max-time 600 -o /tmp/clash_meta.gz \
		"https://github.com/MetaCubeX/mihomo/releases/download/${MIHOMO_VER}/mihomo-linux-arm64-${MIHOMO_VER}.gz"; then
		gunzip -f /tmp/clash_meta.gz
		mv /tmp/clash_meta "$OC_CORE_DIR/clash_meta"
		chmod +x "$OC_CORE_DIR/clash_meta"
		echo "==> OpenClash 核心已预置: mihomo ${MIHOMO_VER} ($(stat -c%s "$OC_CORE_DIR/clash_meta") 字节)"
	else
		echo "!!> OpenClash 核心下载失败，跳过（可在 OpenClash 界面里再下载）"
	fi
fi
