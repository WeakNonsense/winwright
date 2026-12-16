#!/usr/bin/env bash
set -Eeuo pipefail

# Internal paths overridable by unit tests.
_WINWRIGHT_USB_DEV_DIR="${_WINWRIGHT_USB_DEV_DIR:-/dev/bus/usb}"
_WINWRIGHT_USB_SYS_DIR="${_WINWRIGHT_USB_SYS_DIR:-/sys/bus/usb/devices}"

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

main() {
  init_cow_disk
  init_usb_passthrough
  exec /run/entry.sh "$@"
}

if [[ "${BASH_SOURCE[0]:-}" == "$0" ]]; then
  main "$@"
fi
