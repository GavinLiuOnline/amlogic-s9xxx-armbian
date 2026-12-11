#!/usr/bin/env bash
#============================================================
# 把任意 Armbian 基础镜像合并成 Leez P710（RK3399）可烧录整盘镜像
#
# 背景:
#   armbian/build 为 odroidn2 产出的 jammy 镜像只有 1 个分区（Amlogic 布局，
#   bootloader 不在镜像头部），不能直接烧到 RK3399；而 26.x 的 ophub 镜像是
#   "GPT + idbloader(扇区 64) + u-boot.itb(扇区 16384) + boot + rootfs" 的整盘镜像。
#   本脚本调用本仓库 `rebuild` 完成合并，并校验最终布局。
#
# 用法:
#   sudo ./tools/make-leez-image.sh -s <基础镜像.img> [选项]
#
# 选项:
#   -s, --source FILE     Armbian 基础镜像（默认取 build/output/images/*-trunk_*.img）
#   -k, --kernel BRANCH   P710 内核主线（默认 5.15.y）
#   -v, --version VER     输出镜像版本标签（默认 25.8.0）
#   -b, --board NAME      目标板名（默认 leez）
#       --docker          在 privileged 容器中执行 rebuild（宿主无 sudo 时使用）
#       --keep-stage      保留放入 build/output/images 的基础镜像副本
#   -h, --help            显示帮助
#============================================================

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"
OUT_DIR="${REPO_DIR}/build/output/images"

SOURCE=""
KERNEL_BRANCH="5.15.y"
VERSION_LABEL="25.8.0"
BOARD="leez"
USE_DOCKER="no"
KEEP_STAGE="no"
DOCKER_IMAGE="ghcr.io/armbian/docker-armbian-build:armbian-ubuntu-noble-latest"

info()  { echo -e "\033[32m[ INFO ]\033[0m $*"; }
warn()  { echo -e "\033[33m[ WARN ]\033[0m $*"; }
error() { echo -e "\033[31m[ FAIL ]\033[0m $*" >&2; exit 1; }

usage() {
    sed -n '2,20p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'
    exit 0
}

while [[ $# -gt 0 ]]; do
    case "$1" in
        -s|--source)   SOURCE="$2"; shift 2 ;;
        -k|--kernel)   KERNEL_BRANCH="$2"; shift 2 ;;
        -v|--version)  VERSION_LABEL="$2"; shift 2 ;;
        -b|--board)    BOARD="$2"; shift 2 ;;
        --docker)      USE_DOCKER="yes"; shift ;;
        --keep-stage)  KEEP_STAGE="yes"; shift ;;
        -h|--help)     usage ;;
        *)             error "未知参数: $1（-h 查看帮助）" ;;
    esac
done

command -v python3 >/dev/null 2>&1 || error "缺少 python3"
mkdir -p "${OUT_DIR}"

#------------------------------------------------------------
# 1. 选择并改名基础镜像（rebuild 只识别 *-trunk_*.img）
#------------------------------------------------------------
if [[ -n "${SOURCE}" ]]; then
    [[ -f "${SOURCE}" ]] || error "基础镜像不存在: ${SOURCE}"
else
    SOURCE="$(ls -t "${OUT_DIR}"/*-trunk_*.img 2>/dev/null | head -1 || true)"
    [[ -n "${SOURCE}" ]] || error "未找到基础镜像，请用 -s 指定"
fi

src_name="$(basename "${SOURCE}")"
rest="${src_name#Armbian-unofficial_}"
rest="${rest#Armbian_}"
rest="${rest#*_}"                     # 去掉 "<version>-trunk_" 前缀
staged="${OUT_DIR}/Armbian_${VERSION_LABEL}-trunk_${rest}"

if [[ "$(readlink -f "${SOURCE}")" != "$(readlink -f "${staged}")" ]]; then
    info "基础镜像: ${SOURCE}"
    info "放入输入目录: ${staged}"
    cp -f "${SOURCE}" "${staged}"
else
    info "基础镜像已在输入目录: ${staged}"
fi

#------------------------------------------------------------
# 2. 调用 rebuild 合并为 RK3399 整盘镜像
#------------------------------------------------------------
info "开始合并（board=${BOARD}, kernel=${KERNEL_BRANCH}）"
if [[ "${USE_DOCKER}" == "yes" ]]; then
    docker run --rm --privileged \
        -v "${REPO_DIR}":/work -w /work \
        "${DOCKER_IMAGE}" \
        bash -c "./rebuild -b ${BOARD} -a false -k ${KERNEL_BRANCH}"
elif [[ "$(id -u)" -eq 0 ]]; then
    ( cd "${REPO_DIR}" && ./rebuild -b "${BOARD}" -a false -k "${KERNEL_BRANCH}" )
else
    ( cd "${REPO_DIR}" && sudo ./rebuild -b "${BOARD}" -a false -k "${KERNEL_BRANCH}" )
fi

#------------------------------------------------------------
# 3. 校验最终镜像布局
#------------------------------------------------------------
final_img="$(ls -t "${OUT_DIR}"/*_"${BOARD}"_*.img 2>/dev/null | head -1 || true)"
[[ -n "${final_img}" ]] || error "未找到 rebuild 产物（${OUT_DIR}/*_${BOARD}_*.img）"

info "校验镜像布局: ${final_img}"
python3 "${SCRIPT_DIR}/verify-image-layout.py" "${final_img}"

sha256sum "${final_img}" | tee "${final_img}.sha256"

if [[ "${KEEP_STAGE}" != "yes" && "$(readlink -f "${staged}")" != "$(readlink -f "${final_img}")" ]]; then
    rm -f "${staged}"
    info "已清理输入目录中的基础镜像副本（--keep-stage 可保留）"
fi

echo
info "可烧录镜像: ${final_img}"
info "烧录命令: ./tools/flash-leez-p710.sh -i ${final_img} --all"
