#!/usr/bin/env bash
#
# 从 ImmortalWrt zero3 的发布镜像里取出内核，换上鲁班猫 A1 的设备树，
# 重新打包成 FIT（就是 TF 卡启动分区里那个 uImage）。
#
# 产物：uImage-a1  —— 直接覆盖 TF 卡 FAT 分区里的 uImage 即可。
#
set -euo pipefail

SRC_IMG_URL="${SRC_IMG_URL:-https://github.com/jym66/openWRT-OrangePiZero3/releases/download/zero3-immortalwrt-2026.09.04-0654-13/immortalwrt-sunxi-cortexa53-xunlong_orangepi-zero3-squashfs-sdcard.img.gz}"
KVER="${KVER:-v6.12}"
REPO_DIR="${REPO_DIR:-$PWD}"

echo "== 0/6 环境 =="
dtc --version
mkimage -V 2>&1 | head -1
cpp --version | head -1

echo "== 1/6 取内核 DTS 头文件树（linux ${KVER}） =="
git clone --depth 1 --branch "$KVER" --filter=blob:none --sparse \
    https://github.com/torvalds/linux.git linux-src
( cd linux-src && git sparse-checkout set arch/arm64/boot/dts/allwinner include/dt-bindings )

echo "== 2/6 预处理 + 编译 A1 设备树 =="
# 必须走 cpp：sun50i-h616.dtsi 里用了 GIC_CPU_MASK_SIMPLE() 这类函数式宏，
# dtc 自带的简易预处理器不展开它们。
cpp -P -nostdinc -undef -D__DTS__ -x assembler-with-cpp \
    -I linux-src/arch/arm64/boot/dts/allwinner \
    -I linux-src/include \
    -o a1.pre.dts \
    "$REPO_DIR/dts/sun50i-h618-lubancat-a1.dts"

dtc -I dts -O dtb -o lubancat-a1.dtb a1.pre.dts
ls -l lubancat-a1.dtb
echo "--- dtb 头部信息 ---"
dtdiff=""
fdtget lubancat-a1.dtb / model
fdtget lubancat-a1.dtb / compatible
echo "-------------------"

echo "== 3/6 下载参考固件 =="
curl -fL --retry 3 --retry-delay 5 -o sd.img.gz "$SRC_IMG_URL"
gunzip -f sd.img.gz
ls -l sd.img

echo "== 4/6 挂载 FAT 启动分区，取出 uImage =="
LOOPDEV="$(sudo losetup -Pf --show "$PWD/sd.img")"
echo "loop=$LOOPDEV"
sudo partx -u "$LOOPDEV" || true
sudo mkdir -p /mnt/a1boot
sudo mount -t vfat "${LOOPDEV}p1" /mnt/a1boot || sudo mount "${LOOPDEV}p1" /mnt/a1boot
ls -l /mnt/a1boot
cp /mnt/a1boot/uImage ./uImage
sudo umount /mnt/a1boot
sudo losetup -d "$LOOPDEV"
ls -l uImage

echo "== 5/6 从原 FIT 里抽出内核 =="
dumpimage -l uImage || true
dumpimage -T flat_dt -p 0 -o kernel.lzma uImage
dumpimage -T flat_dt -p 1 -o zero3-original.dtb uImage
ls -l kernel.lzma zero3-original.dtb
echo "--- 原设备树 ---"
fdtget zero3-original.dtb / model || true

echo "== 6/6 用 A1 设备树重新打包 FIT =="
cp "$REPO_DIR/fit/image.its" ./image.its
mkimage -f image.its uImage-a1
dumpimage -l uImage-a1
ls -l uImage-a1
echo "DONE"
