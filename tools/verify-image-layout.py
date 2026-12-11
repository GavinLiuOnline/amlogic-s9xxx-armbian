#!/usr/bin/env python3
"""校验 RK3399 整盘镜像布局：GPT + bootloader 偏移 + boot 分区起始扇区。"""

import os
import struct
import sys

BOOT_PART_START = 32768       # 16 MiB，rebuild 的 skip_mb=16
UBOOT_SECTOR = 16384          # u-boot.itb 落盘扇区
FIT_MAGIC = b"\xd0\x0d\xfe\xed"


def fail(msg: str) -> "NoReturn":
    print(f"FAIL: {msg}", file=sys.stderr)
    sys.exit(1)


def main(path: str) -> None:
    if not os.path.isfile(path):
        fail(f"镜像不存在: {path}")

    size = os.path.getsize(path)
    with open(path, "rb") as f:
        f.seek(512)
        header = f.read(92)
        if header[:8] != b"EFI PART":
            fail("扇区 1 不是 GPT 头（EFI PART）")

        f.seek(1024)  # LBA 2，第一个分区表项
        entry = f.read(128)
        part_start = struct.unpack("<Q", entry[32:40])[0]

        f.seek(UBOOT_SECTOR * 512)
        uboot_magic = f.read(4)

    print(f"image      : {path}")
    print(f"size       : {size} bytes / {size / 1024 ** 3:.2f} GiB")
    print(f"part1 start: {part_start} (expect {BOOT_PART_START})")
    print(f"uboot magic: {uboot_magic.hex()} (expect {FIT_MAGIC.hex()})")

    if part_start != BOOT_PART_START:
        fail(f"boot 分区起始扇区 {part_start} != {BOOT_PART_START}")
    if uboot_magic != FIT_MAGIC:
        fail(f"扇区 {UBOOT_SECTOR} 不是 u-boot.itb(FIT)")

    print("OK: GPT + bootloader offsets + boot 分区布局正确")


if __name__ == "__main__":
    if len(sys.argv) != 2:
        print(f"usage: {sys.argv[0]} <image.img>", file=sys.stderr)
        sys.exit(2)
    main(sys.argv[1])
