#!/usr/bin/env python3
"""校验 RK3399 整盘镜像布局：分区表 + bootloader 偏移 + 第一个分区起始扇区。

同时支持两种布局：
  - ophub rebuild 产物：GPT，boot 分区起始 32768，u-boot.itb 在扇区 16384
  - armbian/build 原生产物：MBR，rootfs 起始 32768（boot 目录在 rootfs 内），
    idbloader 在扇区 64，u-boot.itb 在扇区 16384
"""

import os
import struct
import sys

PART_START = 32768          # 16 MiB
UBOOT_SECTOR = 16384        # u-boot.itb 落盘扇区
FIT_MAGIC = b"\xd0\x0d\xfe\xed"


def fail(msg: str) -> "NoReturn":
    print(f"FAIL: {msg}", file=sys.stderr)
    sys.exit(1)


def read_part_start(f) -> tuple:
    """返回 (分区表类型, 第一个分区起始扇区)。"""
    f.seek(0)
    mbr = f.read(512)
    f.seek(512)
    header = f.read(8)

    if header == b"EFI PART":
        f.seek(1024)                 # LBA 2，第一个 GPT 分区表项
        entry = f.read(128)
        return "GPT", struct.unpack("<Q", entry[32:40])[0]

    if mbr[510:512] == b"\x55\xaa":
        entry = mbr[446:462]
        return "MBR", struct.unpack("<I", entry[8:12])[0]

    fail("既不是 GPT 也不是 MBR 分区表")


def main(path: str) -> None:
    if not os.path.isfile(path):
        fail(f"镜像不存在: {path}")

    size = os.path.getsize(path)
    with open(path, "rb") as f:
        table, part_start = read_part_start(f)
        f.seek(UBOOT_SECTOR * 512)
        uboot_magic = f.read(4)
        f.seek(64 * 512)
        idbloader = f.read(4)

    print(f"image      : {path}")
    print(f"size       : {size} bytes / {size / 1024 ** 3:.2f} GiB")
    print(f"table      : {table}")
    print(f"part1 start: {part_start} (expect {PART_START})")
    print(f"idbloader  : {idbloader.hex()} @ sector 64 (expect non-zero)")
    print(f"uboot magic: {uboot_magic.hex()} (expect {FIT_MAGIC.hex()})")

    if part_start != PART_START:
        fail(f"第一个分区起始扇区 {part_start} != {PART_START}")
    if idbloader == b"\x00\x00\x00\x00":
        fail("扇区 64 为空，缺少 idbloader")
    if uboot_magic != FIT_MAGIC:
        fail(f"扇区 {UBOOT_SECTOR} 不是 u-boot.itb(FIT)")

    print("OK: 分区表 + idbloader@64 + u-boot.itb@16384 + 分区起始 32768")


if __name__ == "__main__":
    if len(sys.argv) != 2:
        print(f"usage: {sys.argv[0]} <image.img>", file=sys.stderr)
        sys.exit(2)
    main(sys.argv[1])
