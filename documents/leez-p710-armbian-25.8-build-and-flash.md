# Leez P710（RK3399）Armbian 25.8 jammy 编译与烧录手册

本文记录在 x86_64 Linux 上复刻 `Armbian 25.8（jammy）` 并生成 Leez P710 镜像、通过 USB 烧录到 eMMC 的完整流程，以及对应的 CI/CD 与一键烧录脚本。

相关文件：

- 烧录脚本：`tools/flash-leez-p710.sh`
- CI 工作流：`.github/workflows/build-leez-p710-25.8.yml`
- 本仓库分支：`leez-p710-jammy`（基于 `6e670c08`，2025-07-09，此时默认内核仍为 5.15.y）

## 1. 背景与结论

- `25.8` 不是本仓库的 tag，而是 Armbian 上游（`armbian/build`）在 2025 年 8 月的版本号；本仓库只提供 `rebuild` 二次打包脚本。
- ophub 已删除 `Armbian_jammy_*` 的 25.8 基础镜像 Release，无法直接下载现成的 25.8 jammy 镜像。
- ophub 的内核仓库 `kernel_stable` 下 `5.15.187` 已被删除，当前只保留 `5.15.227`，因此"完全复刻 5.15.187"不可行，只能得到同主线的 5.15.y 最新版。
- 可行路线：用 `armbian/build` 的 `v25.8.0-trunk.460` 源码自行构建 jammy 基础镜像，再用本仓库 `rebuild` 替换为 P710 的 bootloader 与 dtb。

## 2. 环境要求

| 项目 | 要求 |
|---|---|
| 宿主 | x86_64 Linux（Ubuntu/Debian），本机实测 Ubuntu `resolute` |
| 依赖 | `docker`、`git`、`sudo`、20GB 以上可用磁盘 |
| 网络 | 可访问 GitHub 与 Docker Hub |

`armbian/build` 对宿主发行版有白名单限制，宿主不在白名单时会拒绝运行；直接使用其 Docker 流程（`./compile.sh` 自动拉起容器）可以规避。

## 3. 构建 25.8 jammy 基础镜像

```bash
git clone --depth 1 --branch v25.8.0-trunk.460 https://github.com/armbian/build.git
cd build

./compile.sh build \
  BOARD=leez-p710 \
  BRANCH=current \
  RELEASE=jammy \
  BUILD_DESKTOP=no \
  BUILD_MINIMAL=no \
  BUILD_ONLY=default \
  COMPRESS_OUTPUTIMAGE=sha \
  EXPERT=yes \
  KERNELBRANCH=tag:v6.12.40 \
  KERNEL_CONFIGURE=no
```

参数说明：

- `BOARD=leez-p710`：`v25.8.0-trunk.460` 自带 `config/boards/leez-p710.csc`（`BOOTCONFIG=leez-rk3399_defconfig`、`BOOT_FDT_FILE=rockchip/rk3399-leez-p710.dtb`、`BOARDFAMILY=rockchip64`）。**必须用这个板名**，不要用 `odroidn2` 之类的替代板，否则镜像型号错误。
- `BRANCH=current`：25.8 时期 rockchip64 的 current 分支是 6.12.y。
- `KERNELBRANCH=tag:v6.12.40`：**必须固定**。不固定时 `current` 会解析到今天最新的 6.12.121，而 `v25.8.0-trunk.460` 的内核补丁是针对 2025-08 的 6.12.x 写的，实测会报：

  ```
  Summary: kernel patching: 66 total; 63 applied; 3 failed_apply
  Error: Failed to apply 3 patches.
  ```

- `COMPRESS_OUTPUTIMAGE=sha`：只生成 `.sha` 校验文件，不额外压缩，便于后续处理。
- `EXPERT=yes`、`KERNEL_CONFIGURE=no`：跳过交互式内核配置。

构建完成后产物位于：

```
build/output/images/Armbian-unofficial_25.08.0-trunk_Leez-p710_jammy_current_6.12.40.img
```

注意：

- 文件名里的 `25.08.0` 与内部 `/etc/armbian-release` 的 `VERSION` 一致，是 `25.08.0-trunk`，与 `25.8.0` 等价。
- 构建日志会打印 `Repeat build:` 一行完整命令，可据此复现。
- 这一步耗时较长（交叉编译内核 + rootfs），CI 中通常需要 40~80 分钟。
- 宿主语言不是 `C`/`C.UTF-8` 时（例如 `zh_CN.UTF-8`），`enable_extension` 里的 `sort|comm` 会因排序规则不一致报 `comm: input is not in sorted order` 并失败，必须用 `LC_ALL=C LANG=C` 运行。
- 跨架构构建需要宿主内核注册 arm64 binfmt，否则会卡在 `arch-test arm64`：

  ```bash
  docker run --privileged --rm tonistiigi/binfmt --install arm64
  ```

## 4. 镜像结构对比与可烧录性

### 4.1 三种镜像实测对比

| 项目 | 26.11 ophub 镜像 | 25.8 armbian/build（Odroidn2，错误基底） | 25.8 armbian/build（Leez-p710，正确） |
|---|---|---|---|
| 大小 | 3.45 GiB | 3.99 GiB | 4.01 GiB |
| 分区表 | GPT | MBR | MBR |
| 分区 | boot@32768 + rootfs@1081344 | 仅 rootfs@8192 | 仅 rootfs@32768（`/boot` 在 rootfs 内） |
| 扇区 64 | idbloader | 无（Amlogic 头） | idbloader ✔ |
| 扇区 16384 | u-boot.itb（`d00dfeed`） | 无 | u-boot.itb（`d00dfeed`）✔ |
| 可直接烧录 | 是 | 否 | 是 |

结论：

- `BOARD=odroidn2` 产出的是 Amlogic 布局（单分区、镜像头无 RK3399 bootloader），**不能烧到 P710**，这也是"版本对、型号错"的根源；
- `BOARD=leez-p710` 产出的是原生 RK3399 整盘镜像：MBR + rootfs@32768 + idbloader@64 + u-boot.itb@16384，boot 文件在 rootfs 的 `/boot` 内，**可直接烧录**；
- ophub `rebuild` 会把 boot 拆成独立分区（GPT + boot@32768 + rootfs），同样可直接烧录；两种布局都通过 `tools/verify-image-layout.py` 校验。

### 4.2 可选：把外来基础镜像合并为 ophub 布局

只有当你手上是"别的板型/别的来源"的基础镜像时才需要；正常构建 leez-p710 不需要这一步。

```bash
cd ~/projects/rk3399/amlogic-s9xxx-armbian
sudo ./tools/make-leez-image.sh -s <基础镜像.img> -k 5.15.y -v 25.8.0
```

脚本会：改名放入 `build/output/images/` → 调用 `rebuild -b leez -a false -k 5.15.y` → 用 `verify-image-layout.py` 校验 → 输出 sha256 与烧录命令。宿主没有 sudo 时可加 `--docker`，在 privileged 容器内执行同一流程。

### 4.3 手工合并（与脚本等价）


把基础镜像放进本仓库的 `build/output/images/`，并改成 `rebuild` 能识别的名字（`rebuild` 只匹配 `*-trunk_*.img`，并从文件名提取版本号作为输出镜像版本）：

```bash
cd ~/projects/rk3399/amlogic-s9xxx-armbian

cp ~/projects/rk3399/armbian-build-25.8/output/images/Armbian-unofficial_25.08.0-trunk_Odroidn2_jammy_current_6.12.40.img \
   build/output/images/Armbian_25.8.0-trunk_Odroidn2_jammy_current_6.12.40.img

sudo ./rebuild -b leez -a false -k 5.15.y
```

参数说明：

- `-b leez`：**板名**，取自 `build-armbian/armbian-files/common-files/etc/model_database.conf` 中设备表第 14 列（`...:leez:yes`），不是 SoC 家族 `rk3399`。填错会报 `Missing [ KERNEL_TAGS ] settings`。
- `-a false`：关闭 `auto_kernel`。默认 `auto_kernel=true` 时，`rebuild` 会用设备表里的 `stable/6.1.y` 覆盖 `-k` 参数，导致仍然构建 6.1.y。
- `-k 5.15.y`：选择 5.15.y 主线，当前实际取到 `5.15.227`。
- `rebuild` 必须以 root 运行（脚本第 1213 行检查 `id -u`）。

产物：

```
build/output/images/Armbian_25.8.0_rockchip_leez_jammy_<kernel>_<os_type>_<date>.img
```

注意：

- 如果连基础镜像都没有，会报 `The armbian original file does not exist`；
- 内核文件由脚本从 `https://github.com/ophub/kernel` 在线下载，已存在则跳过；
- 输出镜像大小默认由 `root_mb=3000`（根分区）决定，实际约 3.4~4.0 GiB。

## 5. 烧录（USB / Maskrom）

### 5.1 前置条件

- P710 的 USB 口**直连主板后置 USB 2.0 口**，不要经过 USB Hub、扩展坞、前面板。
  实测挂在 `USB 2.0 Hub` 下时会出现：
  - Windows GUI：`Usb error: bulk write: ... (os error 995)`
  - Rust 版 RKDevTool：`Bulk read transferred 13 bytes; expected 4`
  - 命令行：`RKU_DeviceRequest-->DeviceRequest vendor=0x471 failed,err=-1`
- 换一根确认能传数据的短 USB 线（充电线经常只有电源线）。
- 设备进入 **Maskrom**：按住 recovery/maskrom 键上电，`lsusb` 应出现：

  ```
  2207:330c Fuzhou Rockchip Electronics Company RK3399 in Mask ROM mode
  ```

- 每次下载 boot 失败后，必须**断电重新进 maskrom** 再试，maskrom 在失败后会停在不可用状态。

### 5.2 loader

烧录需要 RK3399 的 MiniLoaderAll。推荐使用上游 `rockchip-linux/rkbin` 的 v1.30 组件合成：

| 组件 | 文件 |
|---|---|
| DDR 初始化 | `bin/rk33/rk3399_ddr_800MHz_v1.30.bin` |
| USB 插件 | `bin/rk33/rk3399_usbplug_v1.30.bin` |
| MiniLoader | `bin/rk33/rk3399_miniloader_v1.30.bin` |
| 配置 | `RKBOOT/RK3399MINIALL.ini` |
| 打包工具 | `tools/boot_merger` |

```bash
./boot_merger RK3399MINIALL.ini
# 生成 rk3399_loader_v1.30.130.bin（约 455 KB，头部为 BOOT，芯片 RK330C）
```

`tools/flash-leez-p710.sh` 会自动下载上述组件并缓存到 `tools/.cache/loader/`，无需手工合成。

### 5.3 三种烧录模式

Loader 只存在于设备 RAM（DDR 初始化 + USB 通信），不写 eMMC，掉电失效；镜像是整盘数据，会从 LBA 0 覆盖 eMMC。

```bash
cd ~/projects/rk3399/amlogic-s9xxx-armbian

# 只烧 Loader：进 maskrom 后下载 boot，不写盘
sudo ./tools/flash-leez-p710.sh --loader-only

# 只烧镜像：要求 loader 已经在运行（例如上一步刚做完），只做 wl 写入
sudo ./tools/flash-leez-p710.sh --image-only -i build/output/images/Armbian_25.8.0_rockchip_leez_jammy_5.15.227-ophub_2026.12.11.img -y

# 同时烧：先下 loader，再写镜像（默认模式）
sudo ./tools/flash-leez-p710.sh --all -i build/output/images/Armbian_25.8.0_rockchip_leez_jammy_5.15.227-ophub_2026.12.11.img -y
```

各模式流程：

| 模式 | 流程 |
|---|---|
| `--loader-only` | 检测 Maskrom → 合成/复用 loader → `db` → `rcb` 确认就绪 |
| `--image-only` | `rcb` 确认 loader 运行 → GPT 容量校验 → 备份（默认）→ `wl 0` → 读回 64 MiB 校验 → `rd` |
| `--all` | 以上两步合并执行 |


### 5.4 手工步骤（与脚本等价）

```bash
# 1) 设备检测
rkdeveloptool ld            # 显示 Maskrom

# 2) 下载 boot
rkdeveloptool db rk3399_loader_v1.30.130.bin

# 3) 确认 loader 正在运行（关键）
rkdeveloptool rcb           # 能读到 Capability 才算成功
rkdeveloptool ppt            # 能读到分区表说明 eMMC 可访问

# 4) 备份（可选但推荐）
rkdeveloptool rl 0 <总扇区数> p710-emmc-backup.img

# 5) 整盘写入
rkdeveloptool wl 0 Armbian_....img

# 6) 重启
rkdeveloptool rd
```

容量与扇区数可从 GPT 头得到：

```bash
rkdeveloptool rl 1 1 /tmp/gpt_head.bin
python3 - <<'PY'
import struct
d = open('/tmp/gpt_head.bin','rb').read()
print('sectors =', struct.unpack('<Q', d[32:40])[0] + 1)
PY
```

`upgrade_tool` 等价命令：`LD` / `DB` / `RCB` / `RFI` / `RL` / `WL` / `RD`。

### 5.5 故障对照

| 现象 | 原因 | 处理 |
|---|---|---|
| `vendor=0x471 failed,err=-1` | USB 链路（hub/线材/供电） | 直连后置 USB2、换线、断电重进 maskrom |
| `Download boot failed / please check ddr` | 上一轮失败后 maskrom 卡死，或链路不稳 | 断电重进 maskrom 后重试；换 loader 版本 |
| `等待Maskrom成功 / 测试设备开始` 卡死 | loader 已运行但响应解析失败（GUI 工具） | 换 `rkdeveloptool` |
| `Bulk read transferred 13 bytes; expected 4` | Rust 版工具协议解析 bug（13 字节是 CSW） | 换 `rkdeveloptool` / AndroidTool |
| `os error 995` | Windows 传输被中止（重新枚举、掉线） | 同上，优先排除 hub 与供电 |

## 6. CI/CD

工作流：`.github/workflows/build-leez-p710-25.8.yml`

- 触发：`workflow_dispatch` 手动触发；可选 `schedule` 定期构建。
- 可调输入：`base_tag`（armbian/build tag）、`base_kernel_tag`（内核 tag）。
- 步骤：
  1. 释放 runner 磁盘空间，注册 arm64 binfmt；
  2. 拉取 `armbian/build` 指定 tag，`LC_ALL=C` 下以 `BOARD=leez-p710` 直接构建 jammy 镜像（不再使用 odroidn2 基底）；
  3. 校验产物：GPT/MBR 任一布局但分区起始必须为 `32768`、扇区 64 有 idbloader、扇区 16384 为 `u-boot.itb`（`d00dfeed`）；
  4. 校验板型：文件名含 `Leez`，镜像内含 `rk3399-leez-p710`；
  5. 上传镜像与 sha 作为 artifact，并以 `p710-<日期时间>` 为 tag 发布 Release。
- 稳定性措施：固定 armbian/build tag、固定内核 tag、布局与板型断言、`concurrency` 防止并发覆盖、`timeout-minutes` 防止僵尸任务。
- 由于构建耗时较长（本地实测约 29 分钟），建议只在需要时手动触发，或每月定时一次，而非每次 push。

## 7. 备份与恢复

烧录前脚本默认生成整盘备份：

```
p710-emmc-backup-<date>.img     # 大小 = eMMC 总扇区数 × 512
```

恢复（同样需要 maskrom + loader）：

```bash
rkdeveloptool db rk3399_loader_v1.30.130.bin
rkdeveloptool wl 0 p710-emmc-backup-<date>.img
rkdeveloptool rd
```

## 8. 实测参数

| 项目 | 值 |
|---|---|
| eMMC | SAMSUNG，14910 MB，总扇区 30,535,680（14.56 GiB） |
| loader | `rk3399_loader_v1.30.130.bin`，454,990 字节 |
| 25.8 最终镜像（Leez-p710） | `Armbian-unofficial_25.08.0-trunk_Leez-p710_jammy_current_6.12.40.img`，4.01 GiB，sha256 `f6e39c9fbfeb897a2262daa006c2d9af222564c8e3942104f110612dcc521880` |
| 构建耗时 | 本机 Docker 内约 29 分钟 |
| 已实测烧录镜像 | `Armbian_26.11.0_rockchip_leez_resolute_6.18.66_server_2026.12.01.img`，3.45 GiB，前 64 MiB 校验通过 |
