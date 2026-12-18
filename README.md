# winwright

English | [简体中文](README.zh.md)

Containerized Windows runtime for automated workloads, supporting both ephemeral and persistent environments—such as batch-deployed Windows CI runners, software testing, hardware-in-the-loop automation, and build/compile pipelines.

Built as a thin wrapper over `ghcr.io/dockur/windows`, `winwright` preserves upstream behavior unchanged when no `WINWRIGHT_*` environment variables are set.

## Container Image

Published to GitHub Container Registry (`linux/amd64`):

```text
ghcr.io/weaknonsense/winwright
```

See [Release & Base Image Sync](docs/en/release.md) for image tag conventions, release steps, and automated base image updates.

## Features & Environment Variables

All custom configuration uses the `WINWRIGHT_` prefix. Upstream `dockur/windows` variables (such as `STORAGE`, `DISK_NAME`, `DISK_SIZE`, `RAM_SIZE`, `CPU_CORES`, `ARGUMENTS`, etc.) continue to work as documented upstream.

### Copy-on-Write (CoW) Overlay Disk Boot

Derive per-container `qcow2` overlay disks from a shared read-only `base.qcow2` template using the container's built-in `qemu-img`—no host `qemu-utils` required.

| Variable | Default | Description |
| --- | --- | --- |
| `WINWRIGHT_BASE_DISK` | *(empty)* | Absolute path inside the container to a read-only `qcow2` backing disk (for example, `/template/base.qcow2`). Setting this enables CoW initialization. |
| `WINWRIGHT_BASE_STATE_DIR` | Directory of `WINWRIGHT_BASE_DISK` | Directory containing template state and firmware files (`windows.boot` required, plus `windows.ver`, `windows.base`, `windows.mode`, and firmware/TPM files). |
| `WINWRIGHT_EPHEMERAL` | `N` | When set to `Y`/`yes`/`true`/`1`, removes the existing overlay disk, `*.vars`, `*.tpm`, and `windows.mac` on each container start and derives a clean overlay. Guest-initiated reboots do not trigger a reset. |

Key behaviors:
- Each container receives its own writable copy of OVMF NVRAM (`*.vars`) and TPM state (`*.tpm`), while `windows.mac` is never copied from the template so every instance gets a unique MAC address.
- Target disk path follows upstream `${STORAGE}/${DISK_NAME}.qcow2` (default `/storage/data.qcow2`) and sets `DISK_FMT=qcow2`.
- When the base disk virtual size exceeds `DISK_SIZE` (for example, an `80G` template with the upstream default `DISK_SIZE=64G`), `DISK_SIZE` is automatically aligned to the base disk virtual size.
- Fails fast if `windows.boot` is missing, the base disk is not `qcow2`, `DEVICE` is also set, `DISK_FMT` is non-`qcow2`, or `DISK_SIZE` exceeds the base disk with `ALLOCATE=Y`.

Example:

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

### Declarative USB Device Passthrough

Attach host USB devices to the QEMU xHCI controller without hand-crafting `ARGUMENTS`.

| Variable | Default | Description |
| --- | --- | --- |
| `WINWRIGHT_USB_DEVICES` | *(empty)* | Comma-separated list of USB device rules appended to `ARGUMENTS` as `-device usb-host,...`. |

Supported rule formats (leading/trailing whitespace is trimmed; empty entries are ignored; duplicate rules are rejected):
- `port:<bus>-<portpath>` *(recommended)*: Binds by physical USB port topology (for example, `port:1-2` or `port:1-1.2` through a hub). Remains stable across device resets/re-enumeration and avoids conflicts when multiple devices share the same VID:PID. Check `lsusb -t` on the host after plugging in the device.
- `vidpid:<vendorid>:<productid>`: Binds by 4-digit hex vendor and product ID, with or without `0x` prefix (for example, `vidpid:0x1234:0x5678` or `vidpid:1234:5678`).

Container permission requirements for non-privileged USB passthrough, hotplug, and reset re-enumeration:
- Bind-mount `/dev/bus/usb` **and** grant cgroup access to USB character devices (`major 189`):
  - Docker CLI: `-v /dev/bus/usb:/dev/bus/usb --device-cgroup-rule='c 189:* rmw'`
  - Docker Compose:
    ```yaml
    volumes:
      - /dev/bus/usb:/dev/bus/usb
    device_cgroup_rules:
      - "c 189:* rmw"
    ```
- Using `--device /dev/bus/usb` alone snapshots device numbers at container creation time and breaks after USB reset re-enumeration; mounting `/dev/bus/usb` without the cgroup rule fails with `EPERM`.

Example:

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

### Declarative PCIe (VFIO) Device Passthrough

Pass dedicated host PCIe devices (such as independent NIC ports or capture cards) through to the Windows guest via VFIO with pre-flight validation, without hand-crafting QEMU `ARGUMENTS`.

| Variable | Default | Description |
| --- | --- | --- |
| `WINWRIGHT_PCI_DEVICES` | *(empty)* | Comma-separated list of PCIe BDF addresses appended to `ARGUMENTS` as `-device vfio-pci,host=<bdf>,id=winwright-pci-<idx>`. |

Supported address formats (leading/trailing whitespace is trimmed; empty entries are ignored; duplicate BDFs are rejected):
- Full BDF (`DDDD:BB:DD.F`, for example `0000:02:00.0`) or shorthand without domain (`BB:DD.F`, defaulting to `0000:`, for example `02:00.1`), normalized to lowercase `DDDD:BB:DD.F`.

Host prerequisites and container configuration:
- Enable VT-d / AMD-Vi in BIOS and IOMMU in the host kernel, and bind each target PCIe device to the `vfio-pci` driver on the host (with any non-bridge peer devices sharing its IOMMU group bound to `vfio-pci` / `pci-stub`, or unbound) before starting the container.
- Map `/dev/vfio/vfio`, each device's `/dev/vfio/<group>` node, and unlock `memlock` for VFIO DMA mapping:
  - Docker CLI: `--device /dev/vfio/vfio --device /dev/vfio/10 --ulimit memlock=-1:-1`
  - Docker Compose:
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

Pre-flight checks fail fast before launching QEMU if `/dev/vfio/vfio` or `/dev/vfio/<group>` is missing, `memlock` is below `RAM_SIZE` (default `4G`), a target device is not bound to `vfio-pci`, IOMMU is disabled, or another non-bridge device in the same IOMMU group is bound to a host driver (other than `vfio-pci` or `pci-stub`).

Example:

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

## Repository Layout

- `Dockerfile`: Container image definition.
- `cliff.toml`: Changelog generation configuration (`git-cliff`).
- `scripts/entrypoint.sh`: Container entrypoint wrapper.
- `tests/entrypoint_test.sh`: Unit tests for the entrypoint script.
- `.github/workflows/build.yml`: Lint, unit tests, SemVer tag validation, GHCR image build/publish, and automated GitHub Releases.
- `.github/workflows/upstream-sync.yml`: Automated and manual base image version tracking.
- `docs/`: Documentation (`docs/en/`, `docs/zh/`).

## Local Build & Checks

```bash
shellcheck scripts/*.sh tests/*.sh
bash tests/entrypoint_test.sh
docker build -t winwright:dev .
```

To test with a specific base image version without editing `Dockerfile`:

```bash
docker build --build-arg UPSTREAM_VERSION=6.06 -t winwright:dev .
```

## Documentation

- [Release & Base Image Sync](docs/en/release.md)

## License

[MIT](LICENSE)
