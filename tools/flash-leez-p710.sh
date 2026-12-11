#!/usr/bin/env bash
#============================================================
# Leez P710（RK3399）烧录脚本：支持 只烧 Loader / 只烧镜像 / 两者同时
#
# Loader 与镜像的区别:
#   Loader（MiniLoaderAll）只下载到设备 RAM 里运行，用来初始化 DDR 并建立
#   USB 通信，不写入 eMMC，掉电即失效；
#   镜像（整盘 .img）才会从 LBA 0 写入 eMMC，包含 GPT、idbloader、
#   u-boot.itb、boot 分区与 rootfs。
#
# 用法:
#   ./tools/flash-leez-p710.sh [选项]
#
# 模式（三选一，默认 all）:
#       --loader-only    只下载 boot(Loader)，不写 eMMC
#       --image-only     只写镜像，要求 loader 已经运行
#       --all            先下 loader，再写镜像（默认）
#
# 选项:
#   -i, --image FILE     整盘镜像（all / image-only 模式必填）
#   -l, --loader FILE    MiniLoaderAll（默认自动合成 rk3399_loader_v1.30.130.bin）
#   -b, --backup-dir DIR 备份目录（默认 ./backups）
#       --no-backup      跳过 eMMC 整盘备份
#       --no-verify      跳过写入后的读回校验
#   -y, --yes            跳过交互确认
#   -h, --help           显示帮助
#
# 说明:
#   1. 设备需处于 Maskrom 模式（按住 recovery 上电，lsusb 可见 2207:330c）。
#   2. USB 必须直连主板后置 USB 2.0 口，禁止经过 Hub，否则会出现
#      vendor=0x471 failed / os error 995 等链路错误。
#   3. 每次下载 boot 失败后需断电重新进入 maskrom 再试。
#============================================================

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CACHE_DIR="${SCRIPT_DIR}/.cache"
RKDT_DIR="${CACHE_DIR}/rkdeveloptool"
LOADER_DIR="${CACHE_DIR}/loader"
LOADER_NAME="rk3399_loader_v1.30.130.bin"
RKBIN_BASE="https://raw.githubusercontent.com/rockchip-linux/rkbin/master"

MODE="all"
IMAGE=""
LOADER=""
BACKUP_DIR="${SCRIPT_DIR}/../backups"
DO_BACKUP="yes"
DO_VERIFY="yes"
ASSUME_YES="no"

info()  { echo -e "\033[32m[ INFO ]\033[0m $*"; }
warn()  { echo -e "\033[33m[ WARN ]\033[0m $*"; }
error() { echo -e "\033[31m[ FAIL ]\033[0m $*" >&2; exit 1; }

usage() {
    sed -n '2,34p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'
    exit 0
}

while [[ $# -gt 0 ]]; do
    case "$1" in
        -i|--image)      IMAGE="$2"; shift 2 ;;
        -l|--loader)     LOADER="$2"; shift 2 ;;
        -b|--backup-dir) BACKUP_DIR="$2"; shift 2 ;;
        --loader-only|--boot-only) MODE="loader"; shift ;;
        --image-only)    MODE="image"; shift ;;
        --all)           MODE="all"; shift ;;
        --no-backup)     DO_BACKUP="no"; shift ;;
        --no-verify)     DO_VERIFY="no"; shift ;;
        -y|--yes)        ASSUME_YES="yes"; shift ;;
        -h|--help)       usage ;;
        *)               error "未知参数: $1（-h 查看帮助）" ;;
    esac
done

if [[ "${MODE}" != "loader" ]]; then
    [[ -n "${IMAGE}" ]] || error "${MODE} 模式必须通过 -i 指定镜像"
    [[ -f "${IMAGE}" ]] || error "镜像不存在: ${IMAGE}"
    [[ "${IMAGE}" == *.img ]] || warn "文件扩展名不是 .img，请确认已解压: ${IMAGE}"
fi

command -v curl >/dev/null 2>&1 || error "缺少 curl"
command -v python3 >/dev/null 2>&1 || error "缺少 python3"

#------------------------------------------------------------
# 1. 准备 rkdeveloptool
#------------------------------------------------------------
find_rkdeveloptool() {
    if command -v rkdeveloptool >/dev/null 2>&1; then
        RKDT="$(command -v rkdeveloptool)"
        return
    fi

    if [[ -x "${RKDT_DIR}/rkdeveloptool" ]]; then
        RKDT="${RKDT_DIR}/rkdeveloptool"
        return
    fi

    info "未找到 rkdeveloptool，开始从源码编译到 ${RKDT_DIR}"
    local need=()
    pkg-config --exists libusb-1.0 2>/dev/null || need+=(libusb-1.0-0-dev)
    command -v autoreconf >/dev/null 2>&1 || need+=(autoconf automake)
    if [[ ${#need[@]} -gt 0 ]]; then
        info "安装编译依赖: ${need[*]}"
        sudo apt-get update -qq
        sudo apt-get install -y --no-install-recommends build-essential pkg-config "${need[@]}"
    fi

    mkdir -p "${CACHE_DIR}"
    rm -rf "${RKDT_DIR}"
    git clone --depth 1 https://github.com/rockchip-linux/rkdeveloptool.git "${RKDT_DIR}"
    (
        cd "${RKDT_DIR}"
        autoreconf -i
        ./configure
        make -j"$(nproc)"
    ) >/dev/null
    RKDT="${RKDT_DIR}/rkdeveloptool"
    [[ -x "${RKDT}" ]] || error "rkdeveloptool 编译失败"
}

#------------------------------------------------------------
# 2. 准备 loader（MiniLoaderAll）
#------------------------------------------------------------
build_loader() {
    local work="${LOADER_DIR}/rkbin"
    mkdir -p "${work}/bin/rk33"
    cd "${work}"

    info "下载 rkbin 组件（仅首次需要，之后使用缓存）"
    curl -fsSL "${RKBIN_BASE}/RKBOOT/RK3399MINIALL.ini" -o RK3399MINIALL.ini
    curl -fsSL "${RKBIN_BASE}/tools/boot_merger" -o boot_merger
    chmod +x boot_merger
    for f in rk3399_ddr_800MHz_v1.30.bin rk3399_usbplug_v1.30.bin rk3399_miniloader_v1.30.bin; do
        curl -fsSL "${RKBIN_BASE}/bin/rk33/${f}" -o "bin/rk33/${f}"
    done

    ./boot_merger RK3399MINIALL.ini >/dev/null
    [[ -s "${LOADER_NAME}" ]] || error "loader 合成失败"
    cp -f "${LOADER_NAME}" "${LOADER_DIR}/${LOADER_NAME}"
}

ensure_loader() {
    if [[ -n "${LOADER}" ]]; then
        [[ -f "${LOADER}" ]] || error "loader 不存在: ${LOADER}"
        LOADER="$(cd "$(dirname "${LOADER}")" && pwd)/$(basename "${LOADER}")"
        info "使用指定 loader: ${LOADER}"
        return
    fi

    mkdir -p "${LOADER_DIR}"
    if [[ ! -s "${LOADER_DIR}/${LOADER_NAME}" ]]; then
        build_loader
    fi

    LOADER="${LOADER_DIR}/${LOADER_NAME}"
    info "使用 loader: ${LOADER}（$(stat -c%s "${LOADER}") 字节）"
}

#------------------------------------------------------------
# 3. 设备检测
#------------------------------------------------------------
wait_maskrom() {
    local timeout="${1:-120}" waited=0
    info "等待设备进入 Maskrom（${timeout}s）..."
    while (( waited < timeout )); do
        if "${RKDT}" ld 2>/dev/null | grep -qi maskrom; then
            info "已发现 Maskrom 设备"
            return 0
        fi
        sleep 1
        waited=$((waited + 1))
    done
    error "未发现 Maskrom 设备，请按住 recovery 键上电后重试"
}

download_boot() {
    info "下载 boot（loader）..."
    if ! "${RKDT}" db "${LOADER}" 2>&1 | tee /dev/stderr | grep -q "succeeded"; then
        error "下载 boot 失败：请断电重新进入 maskrom、直连 USB2 口并换线后重试"
    fi
}

wait_loader_ready() {
    local timeout="${1:-60}" waited=0
    info "等待 loader 运行 ..."
    while (( waited < timeout )); do
        if "${RKDT}" rcb >/dev/null 2>&1; then
            info "loader 已就绪（Capability 可读）"
            return 0
        fi
        sleep 1
        waited=$((waited + 1))
    done
    error "loader 未响应，请断电重新进入 maskrom 后重试"
}

read_total_sectors() {
    local tmp
    tmp="$(mktemp)"
    "${RKDT}" rl 1 1 "${tmp}" >/dev/null 2>&1
    TOTAL_SECTORS="$(python3 - "${tmp}" <<'PY'
import struct, sys
d = open(sys.argv[1], 'rb').read()
if d[:8] != b'EFI PART':
    print(0)
else:
    print(struct.unpack('<Q', d[32:40])[0] + 1)
PY
)"
    rm -f "${tmp}"
    [[ "${TOTAL_SECTORS:-0}" -gt 0 ]] || error "无法读取 GPT 头，eMMC 分区表异常"
}

#------------------------------------------------------------
# 4. 备份 / 写入 / 校验
#------------------------------------------------------------
do_backup() {
    mkdir -p "${BACKUP_DIR}"
    local file="${BACKUP_DIR}/p710-emmc-backup-$(date +%Y%m%d-%H%M%S).img"
    info "备份 eMMC 到 ${file}（${TOTAL_SECTORS} 扇区）"
    "${RKDT}" rl 0 "${TOTAL_SECTORS}" "${file}"
    local size
    size="$(stat -c%s "${file}")"
    [[ "${size}" -eq $((TOTAL_SECTORS * 512)) ]] || error "备份文件大小异常: ${size}"
    info "备份完成: ${file}"
}

do_write() {
    info "开始写入镜像: ${IMAGE}"
    "${RKDT}" wl 0 "${IMAGE}"
}

do_verify() {
    local tmp sha_dev sha_img
    tmp="$(mktemp)"
    info "读回前 64 MiB 校验 ..."
    "${RKDT}" rl 0 131072 "${tmp}" >/dev/null 2>&1
    sha_dev="$(sha256sum "${tmp}" | awk '{print $1}')"
    sha_img="$(head -c 67108864 "${IMAGE}" | sha256sum | awk '{print $1}')"
    rm -f "${tmp}"
    if [[ "${sha_dev}" == "${sha_img}" ]]; then
        info "校验通过: ${sha_dev}"
    else
        error "校验失败: device=${sha_dev} image=${sha_img}"
    fi
}

#------------------------------------------------------------
# 主流程
#------------------------------------------------------------
find_rkdeveloptool
[[ "$(id -u)" -eq 0 ]] || warn "当前非 root，若设备访问被拒绝请使用 sudo 运行"

case "${MODE}" in
    loader)
        ensure_loader
        wait_maskrom 120
        download_boot
        wait_loader_ready 60
        info "Loader 已加载到设备 RAM，未写入 eMMC。掉电后失效。"
        exit 0
        ;;
    image)
        wait_loader_ready 10 || error "loader 未运行：请先执行 --loader-only，或改用 --all"
        ;;
    all)
        ensure_loader
        wait_maskrom 120
        download_boot
        wait_loader_ready 60
        ;;
esac

read_total_sectors

IMG_BYTES="$(stat -c%s "${IMAGE}")"
IMG_SECTORS=$(( (IMG_BYTES + 511) / 512 ))
info "eMMC: ${TOTAL_SECTORS} 扇区 / 镜像: ${IMG_SECTORS} 扇区"
(( IMG_SECTORS <= TOTAL_SECTORS )) || error "镜像大于 eMMC 容量，拒绝写入"

if [[ "${ASSUME_YES}" != "yes" ]]; then
    echo
    warn "即将整盘覆盖 eMMC（LBA 0 起，原分区表与数据将丢失）"
    read -r -p "确认继续？输入 yes 继续: " answer
    [[ "${answer}" == "yes" ]] || error "已取消"
fi

[[ "${DO_BACKUP}" == "yes" ]] && do_backup
do_write
[[ "${DO_VERIFY}" == "yes" ]] && do_verify

info "重启设备 ..."
"${RKDT}" rd

echo
info "烧录完成。若首次启动较慢属正常现象（rootfs 扩容、SSH key 生成）。"
info "备份与日志目录: ${BACKUP_DIR}"
