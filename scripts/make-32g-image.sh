#!/bin/bash
#
# 以零叁版（OrangePi Zero3）的官方 sdcard 镜像为底，产出一个「以 32G 卡为基准」的
# 鲁班猫 A1 镜像：
#   1. 把启动分区里的 uImage 换成 A1 版（由 build-a1-fit.sh 生成在当前目录）
#   2. 解包 rootfs，注入 /etc/uci-defaults 配置（首次开机自动生效）
#   3. 重新打包 squashfs
#   4. 把 MBR 里 p2 的大小改成 30 GiB —— 首次开机 OpenWrt 会用整个分区建 overlay
#
# 依赖：curl gunzip dd mcopy unsquashfs mksquashfs python3
#
set -euo pipefail

BASE_URL="${BASE_URL:-https://github.com/jym66/openWRT-OrangePiZero3/releases/download/zero3-immortalwrt-2026.09.04-0654-13/immortalwrt-sunxi-cortexa53-xunlong_orangepi-zero3-squashfs-sdcard.img.gz}"
REPO_DIR="${REPO_DIR:-$PWD}"
OUT="${OUT:-a1-32g-sdcard.img.gz}"

# 卡上的静态布局（来自镜像本身的 gen_sunxi_sdcard_img.sh）
BOOT_START=2048
BOOT_COUNT=40960
P2_START=45056
# p2 目标大小：30000 MiB = 61,440,000 扇区（约 29.3 GiB，能装进任何标称 32G 的卡）
P2_SECTORS=$((30000 * 2048))

WORK="${WORK:-$REPO_DIR/work-img}"
mkdir -p "$WORK"
cd "$WORK"

if [ ! -f uImage-a1 ]; then
  echo "ERROR: 当前目录缺少 uImage-a1（请先跑 scripts/build-a1-fit.sh）" >&2
  exit 1
fi

echo "== 1/7 下载底包 =="
if [ ! -f sd.img ]; then
  curl -fL --retry 3 -o sd.img.gz "$BASE_URL"
  gunzip -f sd.img.gz
fi
ls -l sd.img

echo "== 2/7 替换启动分区里的 uImage =="
dd if=sd.img of=boot.fat bs=512 skip=$BOOT_START count=$BOOT_COUNT status=none
echo "--- 原启动分区内容 ---"
mdir -i boot.fat ::/ || true
mcopy -o -i boot.fat uImage-a1 ::/uImage
echo "--- 替换后 ---"
mdir -i boot.fat ::/ || true
dd if=boot.fat of=sd.img bs=512 seek=$BOOT_START conv=notrunc status=none

echo "== 3/7 取出 rootfs（squashfs） =="
SQ_OFF_BYTES=$((P2_START * 512))
BYTES_USED=$(python3 - "$SQ_OFF_BYTES" <<'PY'
import struct, sys
off = int(sys.argv[1])
f = open('sd.img', 'rb')
f.seek(off)
sb = f.read(96)
magic = struct.unpack('<I', sb[0:4])[0]
if magic != 0x73717368:
    raise SystemExit("not a squashfs at offset %d (magic=0x%08X)" % (off, magic))
print(struct.unpack('<Q', sb[40:48])[0])
PY
)
echo "squashfs bytes_used=$BYTES_USED"
SQ_SECTORS=$(( (BYTES_USED + 511) / 512 ))
dd if=sd.img of=rootfs.sqfs bs=512 skip=$P2_START count=$SQ_SECTORS status=none
ls -l rootfs.sqfs

echo "== 4/7 解包 + 注入配置 =="
# 必须 root：squashfs 里有 /dev/console 这类设备节点，普通用户建不了
sudo rm -rf root
sudo unsquashfs -d root -no-progress rootfs.sqfs
sudo mkdir -p root/etc/uci-defaults
sudo cp -a "$REPO_DIR/rootfs-overlay/." root/
sudo chmod +x root/etc/uci-defaults/* 2>/dev/null || true
sudo chown -R 0:0 root
echo "--- 注入的 uci-defaults ---"
sudo ls -l root/etc/uci-defaults/

echo "== 5/7 重新打包 squashfs =="
rm -f new.sqfs
sudo mksquashfs root new.sqfs -comp xz -b 262144 -noappend -all-root -no-progress >/dev/null
NEW_SZ=$(stat -c%s new.sqfs)
echo "new squashfs = $NEW_SZ bytes (原 $BYTES_USED)"
echo "--- 校验新 squashfs ---"
sudo unsquashfs -s new.sqfs | head -6
sudo unsquashfs -l new.sqfs | grep -c . || true

echo "== 6/7 写回镜像 =="
dd if=new.sqfs of=sd.img bs=512 seek=$P2_START conv=notrunc status=none

echo "== 7/7 修改 p2 分区大小 =="
python3 - "$P2_SECTORS" <<'PY'
import struct, sys
sectors = int(sys.argv[1])
f = open('sd.img', 'r+b')
f.seek(446)
for i in range(4):
    e = 446 + i * 16
    f.seek(e)
    ent = bytearray(f.read(16))
    if ent[4] == 0:
        continue
    start = struct.unpack('<I', ent[8:12])[0]
    old = struct.unpack('<I', ent[12:16])[0]
    print("p%d: start=%d old_size=%d" % (i + 1, start, old))
    if i == 1:
        struct.pack_into('<I', ent, 12, sectors)
        f.seek(e)
        f.write(ent)
        print("p2 size -> %d sectors (%.2f GiB)" % (sectors, sectors * 512 / 1024 / 1024 / 1024))
f.close()
PY

echo "=== 最终分区表 ==="
python3 - <<'PY'
import struct
f = open('sd.img', 'rb'); mbr = f.read(512)
for i in range(4):
    e = 446 + i * 16
    t = mbr[e + 4]
    if t == 0:
        continue
    start = struct.unpack('<I', mbr[e + 8:e + 12])[0]
    size = struct.unpack('<I', mbr[e + 12:e + 16])[0]
    print("p%d: type=0x%02X start=%d size=%d -> %.2f GiB" % (i + 1, t, start, size, size * 512 / 1024**3))
PY

echo "=== 压缩产物 ==="
sync
gzip -9 -c sd.img > "$OUT"
ls -l "$OUT"
sha256sum "$OUT"
echo "DONE"
