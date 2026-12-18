#!/usr/bin/env bash
set -Eeuo pipefail

# Internal paths and settings overridable by unit tests.
_WINWRIGHT_USB_DEV_DIR="${_WINWRIGHT_USB_DEV_DIR:-/dev/bus/usb}"
_WINWRIGHT_USB_SYS_DIR="${_WINWRIGHT_USB_SYS_DIR:-/sys/bus/usb/devices}"
_WINWRIGHT_VFIO_DEV_DIR="${_WINWRIGHT_VFIO_DEV_DIR:-/dev/vfio}"
_WINWRIGHT_PCI_SYS_DIR="${_WINWRIGHT_PCI_SYS_DIR:-/sys/bus/pci/devices}"
_WINWRIGHT_MEMLOCK_LIMIT_KB="${_WINWRIGHT_MEMLOCK_LIMIT_KB:-}"
_WINWRIGHT_SKIP_CHARDEV_CHECK="${_WINWRIGHT_SKIP_CHARDEV_CHECK:-0}"

log_info() {
  printf '[winwright] %s\n' "$*"
}

log_warn() {
  printf '[winwright] WARNING: %s\n' "$*" >&2
}

log_error() {
  printf '[winwright] ERROR: %s\n' "$*" >&2
}

trim() {
  local value="$1"
  value="${value#"${value%%[![:space:]]*}"}"
  value="${value%"${value##*[![:space:]]}"}"
  printf '%s' "$value"
}

to_lower() {
  printf '%s' "$1" | tr '[:upper:]' '[:lower:]'
}

to_upper() {
  printf '%s' "$1" | tr '[:lower:]' '[:upper:]'
}

is_enabled() {
  local value
  value="$(to_lower "$(trim "${1:-}")")"
  case "$value" in
    y | yes | true | 1 | on | enable | enabled) return 0 ;;
    *) return 1 ;;
  esac
}

is_disabled() {
  local value
  value="$(to_lower "$(trim "${1:-}")")"
  case "$value" in
    n | no | none | false | 0 | off | disable | disabled) return 0 ;;
    *) return 1 ;;
  esac
}

parse_disk_size_bytes() {
  local raw="${1:-}"
  local normalized
  normalized="${raw//[[:space:]]/}"
  if [[ -z "$normalized" ]]; then
    return 1
  fi

  normalized="$(to_upper "$normalized")"

  # Match upstream disk.sh: bare numbers default to GiB.
  if [[ "$normalized" =~ ^[0-9]+(\.[0-9]+)?$ ]]; then
    normalized="${normalized}G"
  fi

  normalized="${normalized%IB}"
  normalized="${normalized%B}"

  local size_re='^([0-9]+)(\.([0-9]+))?([KMGTPE])$'
  if [[ ! "$normalized" =~ $size_re ]]; then
    return 1
  fi

  local int_part="${BASH_REMATCH[1]}"
  local frac_part="${BASH_REMATCH[3]}"
  local unit="${BASH_REMATCH[4]}"
  local mult=1

  case "$unit" in
    K) mult=1024 ;;
    M) mult=1048576 ;;
    G) mult=1073741824 ;;
    T) mult=1099511627776 ;;
    P) mult=1125899906842624 ;;
    E) mult=1152921504606846976 ;;
    *) return 1 ;;
  esac

  local max_int64=9223372036854775807
  local trimmed_int="${int_part#"${int_part%%[!0]*}"}"
  if [[ -z "$trimmed_int" ]]; then
    trimmed_int="0"
  fi
  # mult >= 1024, so max_int64 / mult is at most 16 digits (9007199254740991).
  if (( ${#trimmed_int} > 16 )); then
    return 1
  fi

  local max_units=$(( max_int64 / mult ))
  local bytes
  if [[ -z "$frac_part" ]]; then
    if (( trimmed_int > max_units )); then
      return 1
    fi
    bytes=$(( trimmed_int * mult ))
  else
    if (( trimmed_int >= max_units )); then
      return 1
    fi
    bytes="$(LC_ALL=C awk -v v="${trimmed_int}.${frac_part}" -v m="$mult" 'BEGIN { printf "%.0f\n", int(v * m) }')"
  fi

  if [[ ! "$bytes" =~ ^[0-9]+$ ]] || (( bytes <= 0 )); then
    return 1
  fi

  printf '%s\n' "$bytes"
}

format_iec_size() {
  local bytes="${1:-}"
  if [[ ! "$bytes" =~ ^[0-9]+$ ]] || (( bytes <= 0 )); then
    return 1
  fi

  if (( bytes % 1099511627776 == 0 )); then
    printf '%sT\n' "$(( bytes / 1099511627776 ))"
  elif (( bytes % 1073741824 == 0 )); then
    printf '%sG\n' "$(( bytes / 1073741824 ))"
  elif (( bytes % 1048576 == 0 )); then
    printf '%sM\n' "$(( bytes / 1048576 ))"
  elif (( bytes % 1024 == 0 )); then
    printf '%sK\n' "$(( bytes / 1024 ))"
  elif (( bytes % 512 == 0 )); then
    printf '%s.5K\n' "$(( bytes / 1024 ))"
  else
    return 1
  fi
}

parse_usb_device_spec() {
  local spec
  spec="$(trim "${1:-}")"
  if [[ -z "$spec" ]]; then
    return 1
  fi

  local port_re='^port:([1-9][0-9]*)-([1-9][0-9]*(\.[1-9][0-9]*)*)$'
  local vidpid_re='^vidpid:(0[xX])?([0-9a-fA-F]{4}):(0[xX])?([0-9a-fA-F]{4})$'

  if [[ "$spec" =~ $port_re ]]; then
    local bus="${BASH_REMATCH[1]}"
    local portpath="${BASH_REMATCH[2]}"
    printf '%s\n' "-device usb-host,hostbus=${bus},hostport=${portpath}"
    return 0
  fi

  if [[ "$spec" =~ $vidpid_re ]]; then
    local vid pid
    vid="0x$(to_lower "${BASH_REMATCH[2]}")"
    pid="0x$(to_lower "${BASH_REMATCH[4]}")"
    if [[ "$vid" == "0x0000" && "$pid" == "0x0000" ]]; then
      return 1
    fi
    printf '%s\n' "-device usb-host,vendorid=${vid},productid=${pid}"
    return 0
  fi

  return 1
}

parse_pci_device_spec() {
  local spec
  spec="$(trim "${1:-}")"
  if [[ -z "$spec" ]]; then
    return 1
  fi

  local bdf_re='^(([0-9a-fA-F]{4}):)?([0-9a-fA-F]{2}):([01][0-9a-fA-F])\.([0-7])$'
  if [[ "$spec" =~ $bdf_re ]]; then
    local domain="${BASH_REMATCH[2]:-0000}"
    local bus="${BASH_REMATCH[3]}"
    local dev="${BASH_REMATCH[4]}"
    local fn="${BASH_REMATCH[5]}"
    printf '%s\n' "$(to_lower "${domain}:${bus}:${dev}.${fn}")"
    return 0
  fi

  return 1
}

_vfio_node_accessible() {
  local node="$1"
  if [[ "${_WINWRIGHT_SKIP_CHARDEV_CHECK:-0}" == "1" ]]; then
    [[ ( -c "$node" || -f "$node" ) && -r "$node" && -w "$node" ]]
  else
    [[ -c "$node" && -r "$node" && -w "$node" ]]
  fi
}

_read_symlink_basename() {
  local link_path="$1"
  if [[ ! -L "$link_path" ]]; then
    return 1
  fi
  local target
  if ! target="$(readlink -- "$link_path" 2>/dev/null)"; then
    return 1
  fi
  while [[ "$target" != "/" && "$target" == */ ]]; do
    target="${target%/}"
  done
  local base="${target##*/}"
  if [[ -z "$base" ]]; then
    return 1
  fi
  printf '%s\n' "$base"
}

init_cow_disk() {
  local base_disk="${WINWRIGHT_BASE_DISK:-}"
  local ephemeral_raw
  ephemeral_raw="$(trim "${WINWRIGHT_EPHEMERAL:-}")"

  local ephemeral=0
  if [[ -n "$ephemeral_raw" ]]; then
    if is_enabled "$ephemeral_raw"; then
      ephemeral=1
    elif is_disabled "$ephemeral_raw"; then
      ephemeral=0
    else
      log_error "Invalid WINWRIGHT_EPHEMERAL value '${WINWRIGHT_EPHEMERAL}'; expected Y/N (or true/false, 1/0)."
      return 1
    fi
  fi

  if [[ -z "$base_disk" ]]; then
    if (( ephemeral == 1 )); then
      log_error "WINWRIGHT_EPHEMERAL is enabled but WINWRIGHT_BASE_DISK is not set."
      return 1
    fi
    return 0
  fi

  if [[ "$base_disk" != /* ]]; then
    log_error "WINWRIGHT_BASE_DISK must be an absolute path: '${base_disk}'."
    return 1
  fi

  if [[ "$base_disk" == *,* ]]; then
    log_error "WINWRIGHT_BASE_DISK must not contain commas: '${base_disk}'."
    return 1
  fi

  if [[ -n "$(trim "${DEVICE:-}")" ]]; then
    log_error "WINWRIGHT_BASE_DISK cannot be used together with DEVICE='${DEVICE}'."
    return 1
  fi

  if [[ ! -f "$base_disk" || ! -r "$base_disk" ]]; then
    log_error "Base disk does not exist or is not readable: '${base_disk}'."
    return 1
  fi

  local fmt_lower
  fmt_lower="$(to_lower "$(trim "${DISK_FMT:-}")")"
  if [[ -n "$fmt_lower" && "$fmt_lower" != "qcow2" ]]; then
    log_error "WINWRIGHT_BASE_DISK requires DISK_FMT=qcow2 (got DISK_FMT='${DISK_FMT}')."
    return 1
  fi
  export DISK_FMT="qcow2"

  local storage="${STORAGE:-/storage}"
  while [[ "$storage" != "/" && "$storage" == */ ]]; do
    storage="${storage%/}"
  done

  if [[ ! -d "$storage" ]]; then
    if ! mkdir -p -- "$storage"; then
      log_error "Failed to create storage directory: '${storage}'."
      return 1
    fi
  fi

  if [[ ! -w "$storage" ]]; then
    log_error "Storage directory is not writable: '${storage}'."
    return 1
  fi

  local disk_name
  disk_name="$(trim "${DISK_NAME:-}")"
  if [[ -z "$disk_name" ]]; then
    disk_name="data"
  fi

  local target_disk="${storage%/}/${disk_name}.qcow2"
  local raw_disk="${storage%/}/${disk_name}.img"

  if [[ -e "$target_disk" && ! -f "$target_disk" ]]; then
    log_error "Target disk path '${target_disk}' exists and is not a regular file."
    return 1
  fi

  local base_real storage_real target_real
  base_real="$(realpath -- "$base_disk")"
  storage_real="$(realpath -- "$storage")"
  if [[ -e "$target_disk" ]]; then
    target_real="$(realpath -- "$target_disk")"
  else
    target_real="${storage_real%/}/${disk_name}.qcow2"
  fi

  if [[ "$base_real" == "$target_real" ]]; then
    log_error "WINWRIGHT_BASE_DISK resolves to the target disk path '${target_real}' (self-reference is not allowed)."
    return 1
  fi

  local info_json
  if ! info_json="$(qemu-img info -U --output=json -- "$base_disk")"; then
    log_error "Failed to inspect base disk with qemu-img: '${base_disk}'."
    return 1
  fi

  local base_format virtual_size
  base_format="$(jq -r '.format // empty' <<< "$info_json")"
  virtual_size="$(jq -r '.["virtual-size"] // empty' <<< "$info_json")"

  if [[ "$base_format" != "qcow2" ]]; then
    log_error "WINWRIGHT_BASE_DISK must be a qcow2 image (detected format: '${base_format:-unknown}')."
    return 1
  fi

  if [[ ! "$virtual_size" =~ ^[0-9]+$ ]] || (( virtual_size <= 0 )); then
    log_error "Failed to determine virtual size of base disk '${base_disk}'."
    return 1
  fi

  local aligned_size
  if ! aligned_size="$(format_iec_size "$virtual_size")"; then
    log_error "Base disk virtual size (${virtual_size} bytes) cannot be represented as an IEC size."
    return 1
  fi

  local allocate_enabled=0
  if [[ -n "$(trim "${ALLOCATE:-}")" ]] && ! is_disabled "${ALLOCATE:-}"; then
    allocate_enabled=1
  fi

  local disk_size_raw disk_size_lower
  disk_size_raw="$(trim "${DISK_SIZE:-}")"
  disk_size_lower="$(to_lower "$disk_size_raw")"

  if [[ -z "$disk_size_raw" ]]; then
    export DISK_SIZE="$aligned_size"
  elif [[ "$disk_size_lower" == "max" || "$disk_size_lower" == "half" ]]; then
    if (( allocate_enabled == 1 )); then
      log_error "DISK_SIZE='${disk_size_raw}' with ALLOCATE enabled is not supported for CoW disks."
      return 1
    fi
  else
    local requested_bytes
    if ! requested_bytes="$(parse_disk_size_bytes "$disk_size_raw")"; then
      log_error "Invalid DISK_SIZE value '${DISK_SIZE}'."
      return 1
    fi

    if (( virtual_size > requested_bytes )); then
      log_info "Aligning DISK_SIZE from '${disk_size_raw}' to '${aligned_size}' to match base disk virtual size."
      export DISK_SIZE="$aligned_size"
    elif (( requested_bytes > virtual_size && allocate_enabled == 1 )); then
      log_error "DISK_SIZE (${disk_size_raw}) exceeds base disk virtual size (${aligned_size}) with ALLOCATE enabled; preallocating a CoW disk is not allowed."
      return 1
    fi
  fi

  local state_dir
  if [[ -n "${WINWRIGHT_BASE_STATE_DIR:-}" ]]; then
    state_dir="$WINWRIGHT_BASE_STATE_DIR"
    if [[ ! -d "$state_dir" ]]; then
      log_error "WINWRIGHT_BASE_STATE_DIR does not exist or is not a directory: '${state_dir}'."
      return 1
    fi
  else
    state_dir="$(dirname "$base_disk")"
  fi

  local state_real
  state_real="$(realpath -- "$state_dir")"
  if [[ "$state_real" == "$storage_real" ]]; then
    log_error "Template state directory '${state_real}' must not be the same as STORAGE '${storage_real}'."
    return 1
  fi

  if [[ ! -f "${storage%/}/windows.boot" && ! -f "${state_dir%/}/windows.boot" ]]; then
    log_error "Missing required 'windows.boot' in '${storage}' and '${state_dir}'; refusing to boot to avoid triggering a fresh Windows installation."
    return 1
  fi

  if [[ -f "$raw_disk" ]] && { (( ephemeral == 1 )) || [[ ! -f "$target_disk" ]]; }; then
    log_error "Existing raw disk '${raw_disk}' conflicts with CoW target '${target_disk}'."
    return 1
  fi

  if (( ephemeral == 1 )); then
    log_info "WINWRIGHT_EPHEMERAL enabled; resetting CoW disk, NVRAM/TPM state, and MAC address."
    rm -f -- \
      "$target_disk" \
      "${storage%/}/windows.vars" \
      "${storage%/}/windows_secure.vars" \
      "${storage%/}/windows_plain.vars" \
      "${storage%/}/windows.tpm" \
      "${storage%/}/windows_secure.tpm" \
      "${storage%/}/windows.mac"
  fi

  if [[ ! -f "$target_disk" ]]; then
    log_info "Creating CoW overlay disk '${target_disk}' backed by '${base_disk}'."
    if ! qemu-img create -f qcow2 -b "$base_disk" -F qcow2 -- "$target_disk"; then
      rm -f -- "$target_disk" || true
      log_error "Failed to create CoW overlay disk '${target_disk}'."
      return 1
    fi
  else
    log_info "Reusing existing CoW overlay disk '${target_disk}'."
  fi

  local state_files=(
    windows.boot
    windows.ver
    windows.base
    windows.mode
    windows.old
    windows.bios
    windows.rom
    windows.vars
    windows.tpm
    windows_secure.rom
    windows_secure.vars
    windows_secure.tpm
    windows_plain.rom
    windows_plain.vars
  )

  local file src dst
  for file in "${state_files[@]}"; do
    src="${state_dir%/}/${file}"
    dst="${storage%/}/${file}"
    if [[ ! -e "$dst" && -f "$src" ]]; then
      cp -- "$src" "$dst"
      case "$file" in
        *.vars | *.tpm)
          chmod -- u+w "$dst"
          ;;
      esac
    fi
  done

  return 0
}

init_usb_passthrough() {
  local raw_devices="${WINWRIGHT_USB_DEVICES:-}"
  if [[ -z "$(trim "$raw_devices")" ]]; then
    return 0
  fi

  local specs=()
  local remaining="$raw_devices"
  local item trimmed
  while true; do
    if [[ "$remaining" == *,* ]]; then
      item="${remaining%%,*}"
      remaining="${remaining#*,}"
    else
      item="$remaining"
      remaining=""
    fi

    trimmed="$(trim "$item")"
    if [[ -n "$trimmed" ]]; then
      specs+=("$trimmed")
    fi

    if [[ -z "$remaining" ]]; then
      break
    fi
  done

  if (( ${#specs[@]} == 0 )); then
    return 0
  fi

  if is_disabled "${USB:-}"; then
    log_error "WINWRIGHT_USB_DEVICES cannot be used when USB is disabled (USB='${USB}')."
    return 1
  fi

  if [[ ! -d "$_WINWRIGHT_USB_DEV_DIR" ]]; then
    log_error "Host USB device tree '${_WINWRIGHT_USB_DEV_DIR}' not found. Mount it with '-v /dev/bus/usb:/dev/bus/usb' and grant device access with \"--device-cgroup-rule='c 189:* rmw'\" (or Compose 'device_cgroup_rules: [\"c 189:* rmw\"]')."
    return 1
  fi

  local usb_args=()
  local spec parsed existing
  local port_re='^port:([1-9][0-9]*)-([1-9][0-9]*(\.[1-9][0-9]*)*)$'

  for spec in "${specs[@]}"; do
    if ! parsed="$(parse_usb_device_spec "$spec")"; then
      log_error "Invalid WINWRIGHT_USB_DEVICES entry '${spec}'. Expected 'port:<bus>-<portpath>' or 'vidpid:<vendor>:<product>'."
      return 1
    fi

    if (( ${#usb_args[@]} > 0 )); then
      for existing in "${usb_args[@]}"; do
        if [[ "$existing" == "$parsed" ]]; then
          log_error "Duplicate WINWRIGHT_USB_DEVICES rule detected: '${spec}' (${parsed})."
          return 1
        fi
      done
    fi

    if [[ "$spec" =~ $port_re ]]; then
      local sys_node="${_WINWRIGHT_USB_SYS_DIR}/${BASH_REMATCH[1]}-${BASH_REMATCH[2]}"
      if [[ -d "$sys_node" ]]; then
        local dev_info="" vid="" pid=""
        if { read -r vid <"${sys_node}/idVendor" && read -r pid <"${sys_node}/idProduct"; } 2>/dev/null; then
          if [[ -n "$vid" && -n "$pid" ]]; then
            dev_info=" (${vid}:${pid})"
          fi
        fi
        log_info "USB port '${BASH_REMATCH[1]}-${BASH_REMATCH[2]}' detected at '${sys_node}'${dev_info}."
      else
        log_warn "USB port '${BASH_REMATCH[1]}-${BASH_REMATCH[2]}' not currently present at '${sys_node}'; continuing to allow hotplug."
      fi
    fi

    usb_args+=("$parsed")
  done

  local appended="${ARGUMENTS:-}"
  local arg
  for arg in "${usb_args[@]}"; do
    if [[ -n "$appended" ]]; then
      appended+=" ${arg}"
    else
      appended="${arg}"
    fi
  done

  export ARGUMENTS="$appended"
  log_info "Configured ${#usb_args[@]} USB passthrough rule(s)."
  return 0
}

init_pci_passthrough() {
  local raw_devices="${WINWRIGHT_PCI_DEVICES:-}"
  if [[ -z "$(trim "$raw_devices")" ]]; then
    return 0
  fi

  local specs=()
  local remaining="$raw_devices"
  local item trimmed
  while true; do
    if [[ "$remaining" == *,* ]]; then
      item="${remaining%%,*}"
      remaining="${remaining#*,}"
    else
      item="$remaining"
      remaining=""
    fi

    trimmed="$(trim "$item")"
    if [[ -n "$trimmed" ]]; then
      specs+=("$trimmed")
    fi

    if [[ -z "$remaining" ]]; then
      break
    fi
  done

  if (( ${#specs[@]} == 0 )); then
    return 0
  fi

  local bdfs=()
  local spec bdf existing
  for spec in "${specs[@]}"; do
    if ! bdf="$(parse_pci_device_spec "$spec")"; then
      log_error "Invalid WINWRIGHT_PCI_DEVICES entry '${spec}'. Expected PCI BDF format 'DDDD:BB:DD.F' or 'BB:DD.F'."
      return 1
    fi

    if (( ${#bdfs[@]} > 0 )); then
      for existing in "${bdfs[@]}"; do
        if [[ "$existing" == "$bdf" ]]; then
          log_error "Duplicate WINWRIGHT_PCI_DEVICES entry detected: '${spec}' (${bdf})."
          return 1
        fi
      done
    fi

    bdfs+=("$bdf")
  done

  local vfio_dir="${_WINWRIGHT_VFIO_DEV_DIR%/}"
  local vfio_ctl="${vfio_dir}/vfio"
  if ! _vfio_node_accessible "$vfio_ctl"; then
    log_error "VFIO control device '${vfio_ctl}' is missing or not accessible. Pass '--device /dev/vfio/vfio', '--device /dev/vfio/<group>', and '--ulimit memlock=-1:-1' (or Compose equivalents)."
    return 1
  fi

  local memlock_override memlock_limit
  memlock_override="$(trim "${_WINWRIGHT_MEMLOCK_LIMIT_KB:-}")"
  if [[ -n "$memlock_override" ]]; then
    memlock_limit="$memlock_override"
  else
    memlock_limit="$(trim "$(ulimit -l 2>/dev/null || true)")"
  fi

  local memlock_lower
  memlock_lower="$(to_lower "$memlock_limit")"
  if [[ "$memlock_lower" != "unlimited" ]]; then
    if [[ "$memlock_limit" =~ ^[0-9]+$ ]]; then
      local ml_val="${memlock_limit#"${memlock_limit%%[!0]*}"}"
      if [[ -z "$ml_val" ]]; then
        ml_val="0"
      fi

      local ram_size_raw ram_bytes=0
      ram_size_raw="$(trim "${RAM_SIZE:-4G}")"
      if [[ -z "$ram_size_raw" ]]; then
        ram_size_raw="4G"
      fi
      # parse_disk_size_bytes() treats bare numbers as GiB (matching disk.sh),
      # whereas QEMU -m defaults bare numbers to MiB; only convert RAM_SIZE with an explicit unit.
      if [[ ! "$ram_size_raw" =~ ^[0-9]+(\.[0-9]+)?$ ]]; then
        if ram_bytes="$(parse_disk_size_bytes "$ram_size_raw")"; then
          :
        else
          ram_bytes=0
        fi
      fi

      local memlock_ok=1
      if (( ${#ml_val} <= 18 )); then
        if (( ml_val < 65536 )); then
          memlock_ok=0
        elif (( ram_bytes > 0 )); then
          local required_kb=$(( (ram_bytes / 1024) + (ram_bytes % 1024 > 0 ? 1 : 0) ))
          if (( ml_val < required_kb )); then
            memlock_ok=0
          fi
        fi
      fi

      if (( memlock_ok == 0 )); then
        log_error "Locked memory limit (memlock=${memlock_limit} KiB) is insufficient for VFIO DMA mapping (RAM_SIZE=${ram_size_raw}). Configure '--ulimit memlock=-1:-1' (Compose: 'ulimits: { memlock: { soft: -1, hard: -1 } }')."
        return 1
      fi
    elif [[ -n "$memlock_limit" ]]; then
      log_warn "Unable to parse memlock limit '${memlock_limit}'; skipping memlock size check."
    else
      log_warn "Unable to determine memlock limit from 'ulimit -l'; skipping memlock size check."
    fi
  fi

  local pci_sys_dir="${_WINWRIGHT_PCI_SYS_DIR%/}"
  if [[ -d "$pci_sys_dir" ]]; then
    local dev_dir driver_name group group_node group_devices_dir
    local peer_path peer_bdf peer_dir peer_class peer_driver
    local vid did vid_did in_requested
    local conflicts=()
    local conflict_list

    for bdf in "${bdfs[@]}"; do
      dev_dir="${pci_sys_dir}/${bdf}"
      if [[ ! -d "$dev_dir" ]]; then
        log_error "PCIe device '${bdf}' not found in sysfs ('${dev_dir}')."
        return 1
      fi

      if ! driver_name="$(_read_symlink_basename "${dev_dir}/driver")"; then
        driver_name="none"
      fi
      if [[ "$driver_name" != "vfio-pci" ]]; then
        log_error "PCIe device '${bdf}' is bound to driver '${driver_name}', expected 'vfio-pci'. Bind the device to 'vfio-pci' on the host before starting the container."
        return 1
      fi

      if ! group="$(_read_symlink_basename "${dev_dir}/iommu_group")" || [[ ! "$group" =~ ^[0-9]+$ ]]; then
        log_error "PCIe device '${bdf}' has no valid IOMMU group in sysfs ('${dev_dir}/iommu_group'). Enable VT-d/AMD-Vi in BIOS and IOMMU in the host kernel."
        return 1
      fi

      group_node="${vfio_dir}/${group}"
      if ! _vfio_node_accessible "$group_node"; then
        log_error "VFIO IOMMU group device '${group_node}' for PCIe device '${bdf}' is missing or not accessible. Pass '--device /dev/vfio/${group}'."
        return 1
      fi

      group_devices_dir="${dev_dir}/iommu_group/devices"
      if [[ -d "$group_devices_dir" && -r "$group_devices_dir" && -x "$group_devices_dir" ]]; then
        conflicts=()
        for peer_path in "${group_devices_dir}"/*; do
          [[ -e "$peer_path" || -L "$peer_path" ]] || continue
          peer_bdf="$(to_lower "${peer_path##*/}")"

          in_requested=0
          for existing in "${bdfs[@]}"; do
            if [[ "$existing" == "$peer_bdf" ]]; then
              in_requested=1
              break
            fi
          done
          if (( in_requested == 1 )); then
            continue
          fi

          peer_dir="$peer_path"
          if [[ ! -d "$peer_dir" && -d "${pci_sys_dir}/${peer_bdf}" ]]; then
            peer_dir="${pci_sys_dir}/${peer_bdf}"
          fi

          peer_class=""
          if [[ -r "${peer_dir}/class" ]]; then
            read -r peer_class <"${peer_dir}/class" 2>/dev/null || true
            peer_class="$(to_lower "$(trim "$peer_class")")"
          fi
          # Skip PCI bridges (Host: 0x0600, PCI-to-PCI: 0x0604, CardBus: 0x0607)
          # which Linux VFIO exempts from group driver ownership.
          case "$peer_class" in
            0x0600* | 0x0604* | 0x0607*)
              continue
              ;;
          esac

          if ! peer_driver="$(_read_symlink_basename "${peer_dir}/driver")"; then
            peer_driver="none"
          fi
          case "$peer_driver" in
            vfio-pci | pci-stub)
              ;;
            none)
              log_warn "IOMMU group ${group} for PCIe device '${bdf}' contains unbound non-bridge peer '${peer_bdf}' (driver=none); consider binding it to 'vfio-pci' or 'pci-stub' to prevent host driver reprobe."
              ;;
            *)
              conflicts+=("${peer_bdf} (driver=${peer_driver})")
              ;;
          esac
        done

        if (( ${#conflicts[@]} > 0 )); then
          conflict_list="$(printf '%s, ' "${conflicts[@]}")"
          conflict_list="${conflict_list%, }"
          log_error "IOMMU group ${group} for PCIe device '${bdf}' contains non-bridge device(s) bound to host driver(s): ${conflict_list}. Bind them to 'vfio-pci' or 'pci-stub' (or unbind them), or isolate the device in its own IOMMU group."
          return 1
        fi
      fi

      vid=""
      did=""
      vid_did=""
      if [[ -r "${dev_dir}/vendor" && -r "${dev_dir}/device" ]]; then
        if { read -r vid <"${dev_dir}/vendor" && read -r did <"${dev_dir}/device"; } 2>/dev/null; then
          vid="$(trim "$vid")"
          did="$(trim "$did")"
          if [[ -n "$vid" && -n "$did" ]]; then
            vid_did=" (${vid}:${did})"
          fi
        fi
      fi
      log_info "PCIe VFIO device '${bdf}'${vid_did} verified (driver=vfio-pci, iommu_group=${group})."
    done
  else
    log_warn "PCI sysfs directory '${pci_sys_dir}' not found; skipping per-device driver and IOMMU group checks."
    local found_group=0
    local entry name
    for entry in "${vfio_dir}"/*; do
      [[ -e "$entry" ]] || continue
      name="${entry##*/}"
      if [[ "$name" =~ ^[0-9]+$ ]] && _vfio_node_accessible "$entry"; then
        found_group=1
        break
      fi
    done
    if (( found_group == 0 )); then
      log_error "No accessible VFIO IOMMU group device found under '${vfio_dir}'. Pass '--device /dev/vfio/<group>'."
      return 1
    fi
  fi

  local appended="${ARGUMENTS:-}"
  local idx=0
  local arg
  for bdf in "${bdfs[@]}"; do
    arg="-device vfio-pci,host=${bdf},id=winwright-pci-${idx}"
    if [[ -n "$appended" ]]; then
      appended+=" ${arg}"
    else
      appended="${arg}"
    fi
    idx=$(( idx + 1 ))
  done

  export ARGUMENTS="$appended"
  log_info "Configured ${#bdfs[@]} PCIe VFIO passthrough device(s)."
  return 0
}

main() {
  init_cow_disk
  init_usb_passthrough
  init_pci_passthrough
  exec /run/entry.sh "$@"
}

if [[ "${BASH_SOURCE[0]:-}" == "$0" ]]; then
  main "$@"
fi
