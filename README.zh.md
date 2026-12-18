# winwright

[English](README.md) | 简体中文

面向自动化工作负载的容器化 Windows 运行时，同时支持一次性与持久化 Windows 环境（如可批量部署的 Windows CI Runner、软件测试、硬件在环自动化与编译构建流水线等）。

`winwright` 是基于 `ghcr.io/dockur/windows` 的薄封装镜像；未设置任何 `WINWRIGHT_*` 环境变量时，行为与上游镜像完全一致。

## 容器镜像

镜像发布至 GitHub Container Registry（`linux/amd64`）：

```text
ghcr.io/weaknonsense/winwright
```

镜像标签规则、发版步骤及基础镜像自动跟踪配置，请参阅 [发版与基础镜像同步](docs/zh/release.md)。

## 扩展能力与环境变量

所有扩展配置均使用 `WINWRIGHT_` 前缀；上游 `dockur/windows` 环境变量（如 `STORAGE`、`DISK_NAME`、`DISK_SIZE`、`RAM_SIZE`、`CPU_CORES`、`ARGUMENTS` 等）保持原样生效。

### 原生 CoW 差分盘引导

使用镜像内置的 `qemu-img` 从共享只读 `base.qcow2` 模板盘为每个容器派生独立 `qcow2` 差分盘，宿主机无需安装 `qemu-utils`。

| 变量 | 默认值 | 说明 |
| --- | --- | --- |
| `WINWRIGHT_BASE_DISK` | *（空）* | 容器内只读 `qcow2` 父盘的绝对路径（如 `/template/base.qcow2`）。设置后启用 CoW 差分盘初始化。 |
| `WINWRIGHT_BASE_STATE_DIR` | `WINWRIGHT_BASE_DISK` 所在目录 | 模板配套状态与固件文件目录（需包含 `windows.boot`，以及可选的 `windows.ver`、`windows.base`、`windows.mode` 与固件/TPM 文件）。 |
| `WINWRIGHT_EPHEMERAL` | `N` | 设为 `Y`/`yes`/`true`/`1` 时，每次容器启动前清除已有差分盘、`*.vars`、`*.tpm` 与 `windows.mac` 并重新派生干净差分盘。Windows 内部重启不会触发重置。 |

关键行为：
- 每个容器按白名单获得独立可写的 OVMF NVRAM（`*.vars`）与 TPM 状态（`*.tpm`），不拷贝模板中的 `windows.mac`，确保并发实例自动拥有唯一 MAC 地址。
- 目标差分盘路径遵循上游 `${STORAGE}/${DISK_NAME}.qcow2`（默认 `/storage/data.qcow2`），并自动导出 `DISK_FMT=qcow2`。
- 当父盘虚拟容量大于 `DISK_SIZE`（例如 80G 模板盘配合上游默认 `DISK_SIZE=64G`）时，自动将 `DISK_SIZE` 对齐为父盘虚拟容量。
- 缺少 `windows.boot`、父盘非 `qcow2`、同时设置了 `DEVICE`、`DISK_FMT` 非 `qcow2`，或在 `ALLOCATE=Y` 下试图扩大 CoW 盘时快速失败并报错。

示例：

```bash
docker run -d \
  --device /dev/kvm \
  --cap-add NET_ADMIN \
  -v /path/to/template:/template:ro \
  -v /path/to/instance-storage:/storage \
  -e WINWRIGHT_BASE_DISK=/template/base.qcow2 \
  -e WINWRIGHT_EPHEMERAL=Y \
  ghcr.io/weaknonsense/winwright:latest
```

### 声明式 USB 设备透传

通过环境变量声明宿主机 USB 设备透传规则，自动挂载到 QEMU xHCI 控制器，无需手动拼接 `ARGUMENTS`。

| 变量 | 默认值 | 说明 |
| --- | --- | --- |
| `WINWRIGHT_USB_DEVICES` | *（空）* | 逗号分隔的 USB 透传规则列表，解析校验后以 `-device usb-host,...` 追加到 `ARGUMENTS`。 |

支持的匹配语法（自动裁剪前后空白、忽略空项、拒绝重复规则）：
- `port:<bus>-<portpath>` *（推荐）*：按物理 USB 端口拓扑绑定（如 `port:1-2`，或经 Hub 连接的 `port:1-1.2`）。在多台同型号 VID:PID 设备并存或设备复位重枚举时保持稳定绑定。实际路径请在接入设备后于宿主机执行 `lsusb -t` 查看。
- `vidpid:<vendorid>:<productid>`：按 4 位十六进制厂商/产品 ID 绑定，支持带或不带 `0x` 前缀（如 `vidpid:0x1234:0x5678` 或 `vidpid:1234:5678`）。

非特权容器支持热插拔与复位重枚举的权限配置：
- 必须同时挂载 `/dev/bus/usb` **并**放行 USB 字符设备（major `189`）的 cgroup 规则：
  - Docker CLI：`-v /dev/bus/usb:/dev/bus/usb --device-cgroup-rule='c 189:* rmw'`
  - Docker Compose：
    ```yaml
    volumes:
      - /dev/bus/usb:/dev/bus/usb
    device_cgroup_rules:
      - "c 189:* rmw"
    ```
- 仅使用 `--device /dev/bus/usb` 只会在容器创建瞬间快照设备号，设备复位重枚举后将失效；仅挂载 `/dev/bus/usb` 而不配 cgroup 规则会报 `EPERM`。

示例：

```bash
docker run -d \
  --device /dev/kvm \
  --cap-add NET_ADMIN \
  -v /dev/bus/usb:/dev/bus/usb \
  --device-cgroup-rule='c 189:* rmw' \
  -v /path/to/instance-storage:/storage \
  -e WINWRIGHT_USB_DEVICES="port:1-2,vidpid:0x1234:0x5678" \
  ghcr.io/weaknonsense/winwright:latest
```

### 声明式 PCIe (VFIO) 设备透传

通过环境变量声明宿主机独立 PCIe 设备（如独立物理网卡端口、采集卡等）的 VFIO 透传规则，在启动 QEMU 前完成容器侧预检并安全拼接参数，无需手动编写 `ARGUMENTS`。

| 变量 | 默认值 | 说明 |
| --- | --- | --- |
| `WINWRIGHT_PCI_DEVICES` | *（空）* | 逗号分隔的 PCIe BDF 地址列表，解析校验后以 `-device vfio-pci,host=<bdf>,id=winwright-pci-<idx>` 追加到 `ARGUMENTS`。 |

支持的地址格式（自动裁剪前后空白、忽略空项、拒绝重复 BDF）：
- 支持完整 BDF（`DDDD:BB:DD.F`，如 `0000:02:00.0`）及省略 domain 的简写（`BB:DD.F`，默认补全 `0000:`，如 `02:00.1`），统一规范化为小写 `DDDD:BB:DD.F`。

宿主机前置条件与容器权限配置：
- 在宿主机开启 BIOS VT-d / AMD-Vi 与内核 IOMMU，并提前将目标 PCIe 设备绑定至 `vfio-pci` 驱动（同 IOMMU 组内其他非 PCI 桥设备应绑定至 `vfio-pci` / `pci-stub` 或保持解绑状态）。
- 向容器映射 `/dev/vfio/vfio`、设备对应的 `/dev/vfio/<group>` 节点，并放开 `memlock` 限制以支持 VFIO DMA 内存锁定：
  - Docker CLI：`--device /dev/vfio/vfio --device /dev/vfio/10 --ulimit memlock=-1:-1`
  - Docker Compose：
    ```yaml
    devices:
      - /dev/kvm
      - /dev/vfio/vfio
      - /dev/vfio/10
    ulimits:
      memlock:
        soft: -1
        hard: -1
    environment:
      WINWRIGHT_PCI_DEVICES: "0000:02:00.0"
    ```

启动前预检会在拉起 QEMU 前快速失败并提示修复方案：缺失 `/dev/vfio/vfio` 或 `/dev/vfio/<group>`、`memlock` 小于 `RAM_SIZE`（默认 `4G`）、目标设备未绑定 `vfio-pci`、未启用 IOMMU，或同 IOMMU 组内存在绑定了宿主机驱动（非 `vfio-pci` / `pci-stub`）的非桥冲突设备。

示例：

```bash
docker run -d \
  --device /dev/kvm \
  --device /dev/vfio/vfio \
  --device /dev/vfio/10 \
  --ulimit memlock=-1:-1 \
  --cap-add NET_ADMIN \
  -v /path/to/instance-storage:/storage \
  -e WINWRIGHT_PCI_DEVICES="0000:02:00.0" \
  ghcr.io/weaknonsense/winwright:latest
```

## 目录结构

- `Dockerfile`：容器镜像定义。
- `cliff.toml`：变更日志生成配置（`git-cliff`）。
- `scripts/entrypoint.sh`：容器入口包装脚本。
- `tests/entrypoint_test.sh`：入口脚本单元测试。
- `.github/workflows/build.yml`：脚本校验、单元测试、SemVer 发版标签验证、GHCR 镜像构建推送及自动创建 GitHub Release。
- `.github/workflows/upstream-sync.yml`：基础镜像版本的自动检测与手动同步。
- `docs/`：项目文档（`docs/en/`、`docs/zh/`）。

## 本地构建与检查

```bash
shellcheck scripts/*.sh tests/*.sh
bash tests/entrypoint_test.sh
docker build -t winwright:dev .
```

如需在不修改 `Dockerfile` 的情况下测试指定基础镜像版本：

```bash
docker build --build-arg UPSTREAM_VERSION=6.06 -t winwright:dev .
```

## 文档

- [发版与基础镜像同步](docs/zh/release.md)

## 许可证

[MIT](LICENSE)
