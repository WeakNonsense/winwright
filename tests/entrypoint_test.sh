#!/usr/bin/env bash
set -Eeuo pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd -- "${SCRIPT_DIR}/.." && pwd)"
ENTRYPOINT="${REPO_ROOT}/scripts/entrypoint.sh"

# shellcheck source=scripts/entrypoint.sh
source "$ENTRYPOINT"

TESTS_RUN=0
TESTS_FAILED=0

TMP_ROOT="$(mktemp -d)"
trap 'rm -rf -- "$TMP_ROOT"' EXIT

MOCK_BIN="${TMP_ROOT}/mock-bin"
mkdir -p -- "$MOCK_BIN"

cat > "${MOCK_BIN}/qemu-img" <<'EOF'
#!/usr/bin/env bash
set -Eeuo pipefail

cmd="${1:-}"
shift || true

if [[ -n "${MOCK_QEMU_IMG_LOG:-}" ]]; then
  printf '%s %s\n' "$cmd" "$*" >> "$MOCK_QEMU_IMG_LOG"
fi

case "$cmd" in
  info)
    fmt="${MOCK_QEMU_IMG_FORMAT:-qcow2}"
    vsize="${MOCK_QEMU_IMG_VSIZE:-85899345920}"
    if [[ "${MOCK_QEMU_IMG_INFO_FAIL:-0}" == "1" ]]; then
      echo "mock qemu-img info failure" >&2
      exit 1
    fi
    printf '{"format":"%s","virtual-size":%s}\n' "$fmt" "$vsize"
    ;;
  create)
    target=""
    for arg in "$@"; do
      target="$arg"
    done
    if [[ "${MOCK_QEMU_IMG_CREATE_FAIL:-0}" == "1" ]]; then
      printf 'partial' > "$target"
      echo "mock qemu-img create failure" >&2
      exit 1
    fi
    printf 'mock-cow:%s\n' "$*" > "$target"
    ;;
  *)
    echo "unexpected qemu-img subcommand: $cmd" >&2
    exit 1
    ;;
esac
EOF
chmod +x "${MOCK_BIN}/qemu-img"

export PATH="${MOCK_BIN}:${PATH}"

fail() {
  printf 'FAIL: %s\n' "$*" >&2
  return 1
}

assert_eq() {
  local expected="$1"
  local actual="$2"
  local msg="${3:-values differ}"
  if [[ "$expected" != "$actual" ]]; then
    fail "${msg}: expected '${expected}', got '${actual}'"
  fi
}

assert_contains() {
  local haystack="$1"
  local needle="$2"
  local msg="${3:-substring not found}"
  if [[ "$haystack" != *"$needle"* ]]; then
    fail "${msg}: expected '${haystack}' to contain '${needle}'"
  fi
}

assert_file_exists() {
  local path="$1"
  if [[ ! -f "$path" ]]; then
    fail "expected file to exist: ${path}"
  fi
}

assert_file_absent() {
  local path="$1"
  if [[ -e "$path" ]]; then
    fail "expected path not to exist: ${path}"
  fi
}

assert_file_writable() {
  local path="$1"
  if [[ ! -f "$path" ]] || [[ -z "$(find "$path" -prune -perm -u+w)" ]]; then
    fail "expected regular file owner-writable bit on ${path}"
  fi
}

run_test() {
  local name="$1"
  local fn="$2"
  TESTS_RUN=$(( TESTS_RUN + 1 ))
  local case_dir="${TMP_ROOT}/case-${TESTS_RUN}"
  mkdir -p -- "$case_dir"
  local rc=0
  set +e
  (
    set -Eeuo pipefail
    "$fn" "$case_dir"
  )
  rc=$?
  set -e
  if (( rc == 0 )); then
    printf 'PASS: %s\n' "$name"
  else
    printf 'FAIL: %s (exit %d)\n' "$name" "$rc" >&2
    TESTS_FAILED=$(( TESTS_FAILED + 1 ))
  fi
}

setup_template_dir() {
  local dir="$1"
  mkdir -p -- "$dir"
  printf 'base-disk' > "${dir}/base.qcow2"
  : > "${dir}/windows.boot"
  printf '11\n' > "${dir}/windows.ver"
  printf 'win11.iso\n' > "${dir}/windows.base"
  printf 'windows\n' > "${dir}/windows.mode"
  printf 'rom' > "${dir}/windows.rom"
  printf 'vars-orig' > "${dir}/windows.vars"
  printf 'tpm-orig' > "${dir}/windows.tpm"
  printf 'sec-vars-orig' > "${dir}/windows_secure.vars"
  printf 'sec-tpm-orig' > "${dir}/windows_secure.tpm"
  printf 'plain-vars-orig' > "${dir}/windows_plain.vars"
  printf '02:11:22:33:44:55\n' > "${dir}/windows.mac"
  printf 'ignored' > "${dir}/unrelated.txt"
  chmod 0444 \
    "${dir}/base.qcow2" \
    "${dir}/windows.boot" \
    "${dir}/windows.vars" \
    "${dir}/windows.tpm" \
    "${dir}/windows_secure.vars" \
    "${dir}/windows_secure.tpm" \
    "${dir}/windows_plain.vars"
}

# --- Default behavior ---

test_default_noop() {
  local dir="$1"
  unset WINWRIGHT_BASE_DISK WINWRIGHT_BASE_STATE_DIR WINWRIGHT_EPHEMERAL WINWRIGHT_USB_DEVICES
  export STORAGE="${dir}/storage"
  export ARGUMENTS="-snapshot"
  export DISK_FMT="raw"
  export DISK_SIZE="64G"
  export USB="N"
  _WINWRIGHT_USB_DEV_DIR="${dir}/nonexistent-usb"

  init_cow_disk
  init_usb_passthrough

  assert_eq "-snapshot" "$ARGUMENTS" "ARGUMENTS modified"
  assert_eq "raw" "$DISK_FMT" "DISK_FMT modified"
  assert_eq "64G" "$DISK_SIZE" "DISK_SIZE modified"
  assert_file_absent "${dir}/storage"
}

# --- USB parsing & passthrough tests ---

test_usb_parse_valid() {
  assert_eq "-device usb-host,hostbus=1,hostport=2" "$(parse_usb_device_spec "port:1-2")"
  assert_eq "-device usb-host,hostbus=1,hostport=1.2" "$(parse_usb_device_spec "port:1-1.2")"
  assert_eq "-device usb-host,hostbus=2,hostport=1.2.3" "$(parse_usb_device_spec "  port:2-1.2.3  ")"
  assert_eq "-device usb-host,vendorid=0x1234,productid=0x5678" "$(parse_usb_device_spec "vidpid:0x1234:0x5678")"
  assert_eq "-device usb-host,vendorid=0x1234,productid=0x5678" "$(parse_usb_device_spec "vidpid:1234:5678")"
  assert_eq "-device usb-host,vendorid=0xabcd,productid=0xef01" "$(parse_usb_device_spec "vidpid:0XAbCd:EF01")"
}

test_usb_parse_invalid() {
  local bad_specs=(
    ""
    "1-2"
    "0x1234:0x5678"
    "port:0-1"
    "port:1-0"
    "port:01-2"
    "port:1-02"
    "port:1-1.02"
    "port:1-1."
    "port:1-2,extra"
    "vidpid:0000:0000"
    "vidpid:0x0000:0x0000"
    "vidpid:123:5678"
    "vidpid:12345:5678"
    "vidpid:zzzz:5678"
    "unknown:1-2"
  )
  local spec
  for spec in "${bad_specs[@]}"; do
    if parse_usb_device_spec "$spec" >/dev/null 2>&1; then
      fail "expected invalid USB spec to fail: '${spec}'"
    fi
  done
}

test_usb_passthrough_multi_and_probe() {
  local dir="$1"
  mkdir -p -- "${dir}/usb" "${dir}/sys/1-2"
  printf '1234\n' > "${dir}/sys/1-2/idVendor"
  printf '5678\n' > "${dir}/sys/1-2/idProduct"
  _WINWRIGHT_USB_DEV_DIR="${dir}/usb"
  _WINWRIGHT_USB_SYS_DIR="${dir}/sys"

  export ARGUMENTS="-snapshot"
  export WINWRIGHT_USB_DEVICES=" port:1-2 , , port:1-1.2 , vidpid:1234:5678 , "
  unset USB

  local out_file="${dir}/out"
  local err_file="${dir}/err"
  init_usb_passthrough >"$out_file" 2>"$err_file"

  assert_eq \
    "-snapshot -device usb-host,hostbus=1,hostport=2 -device usb-host,hostbus=1,hostport=1.2 -device usb-host,vendorid=0x1234,productid=0x5678" \
    "$ARGUMENTS" \
    "ARGUMENTS mismatch"
  assert_contains "$(<"$out_file")" "1-2" "expected detected port log"
  assert_contains "$(<"$out_file")" "(1234:5678)" "expected sysfs vid:pid in log"
  assert_contains "$(<"$err_file")" "1-1.2" "expected missing port hotplug warning"
}

test_usb_passthrough_empty_arguments_and_invalid_noop() {
  local dir="$1"
  mkdir -p -- "${dir}/usb"
  _WINWRIGHT_USB_DEV_DIR="${dir}/usb"
  _WINWRIGHT_USB_SYS_DIR="${dir}/sys"
  unset USB

  export ARGUMENTS=""
  export WINWRIGHT_USB_DEVICES="port:1-2"
  init_usb_passthrough >/dev/null 2>&1
  assert_eq "-device usb-host,hostbus=1,hostport=2" "$ARGUMENTS" "should not add leading space when ARGUMENTS is empty"

  export ARGUMENTS="-snapshot"
  export WINWRIGHT_USB_DEVICES="port:1-2,invalid-entry"
  local err
  if err="$(init_usb_passthrough 2>&1)"; then
    fail "expected invalid USB entry to fail"
  fi
  assert_contains "$err" "Invalid WINWRIGHT_USB_DEVICES"
  assert_eq "-snapshot" "$ARGUMENTS" "ARGUMENTS should not be mutated on failure"
}

test_usb_passthrough_empty_items_noop() {
  local dir="$1"
  _WINWRIGHT_USB_DEV_DIR="${dir}/missing-usb"
  export ARGUMENTS=""
  export WINWRIGHT_USB_DEVICES=" , , "
  export USB="N"

  init_usb_passthrough
  assert_eq "" "$ARGUMENTS" "ARGUMENTS should remain empty"
}

test_usb_passthrough_rejects_duplicates() {
  local dir="$1"
  mkdir -p -- "${dir}/usb"
  _WINWRIGHT_USB_DEV_DIR="${dir}/usb"
  _WINWRIGHT_USB_SYS_DIR="${dir}/sys"
  unset USB

  local err
  export WINWRIGHT_USB_DEVICES="port:1-2, port:1-2"
  if err="$(init_usb_passthrough 2>&1)"; then
    fail "expected duplicate port rule to fail"
  fi
  assert_contains "$err" "Duplicate"

  export WINWRIGHT_USB_DEVICES="vidpid:1234:5678, vidpid:0x1234:0X5678"
  if err="$(init_usb_passthrough 2>&1)"; then
    fail "expected normalized duplicate vidpid rule to fail"
  fi
  assert_contains "$err" "Duplicate"
}

test_usb_passthrough_rejects_usb_disabled() {
  local dir="$1"
  mkdir -p -- "${dir}/usb"
  _WINWRIGHT_USB_DEV_DIR="${dir}/usb"
  export WINWRIGHT_USB_DEVICES="port:1-2"
  export USB="N"

  local err
  if err="$(init_usb_passthrough 2>&1)"; then
    fail "expected USB=N to fail"
  fi
  assert_contains "$err" "USB is disabled"
}

test_usb_passthrough_rejects_missing_dev_bus_usb() {
  local dir="$1"
  _WINWRIGHT_USB_DEV_DIR="${dir}/missing-usb"
  export WINWRIGHT_USB_DEVICES="port:1-2"
  unset USB

  local err
  if err="$(init_usb_passthrough 2>&1)"; then
    fail "expected missing /dev/bus/usb to fail"
  fi
  assert_contains "$err" "c 189:* rmw"
}

# --- CoW disk tests ---

test_cow_ephemeral_without_base_disk_fails() {
  unset WINWRIGHT_BASE_DISK
  export WINWRIGHT_EPHEMERAL="Y"
  local err
  if err="$(init_cow_disk 2>&1)"; then
    fail "expected WINWRIGHT_EPHEMERAL without WINWRIGHT_BASE_DISK to fail"
  fi
  assert_contains "$err" "WINWRIGHT_BASE_DISK is not set"
}

test_cow_invalid_ephemeral_value_fails() {
  unset WINWRIGHT_BASE_DISK
  export WINWRIGHT_EPHEMERAL="maybe"
  local err
  if err="$(init_cow_disk 2>&1)"; then
    fail "expected invalid WINWRIGHT_EPHEMERAL to fail"
  fi
  assert_contains "$err" "Invalid WINWRIGHT_EPHEMERAL"
}

test_cow_relative_and_comma_paths_fail() {
  local dir="$1"
  export STORAGE="${dir}/storage"
  local err

  export WINWRIGHT_BASE_DISK="relative/base.qcow2"
  if err="$(init_cow_disk 2>&1)"; then
    fail "expected relative base disk path to fail"
  fi
  assert_contains "$err" "absolute path"

  export WINWRIGHT_BASE_DISK="/template/base,1.qcow2"
  if err="$(init_cow_disk 2>&1)"; then
    fail "expected comma in base disk path to fail"
  fi
  assert_contains "$err" "commas"
}

test_cow_conflicts_with_device() {
  local dir="$1"
  setup_template_dir "${dir}/tpl"
  export STORAGE="${dir}/storage"
  export WINWRIGHT_BASE_DISK="${dir}/tpl/base.qcow2"
  export DEVICE="/dev/vdb"

  local err
  if err="$(init_cow_disk 2>&1)"; then
    fail "expected conflict with DEVICE to fail"
  fi
  assert_contains "$err" "DEVICE"
}

test_cow_missing_base_disk_fails() {
  local dir="$1"
  export STORAGE="${dir}/storage"
  export WINWRIGHT_BASE_DISK="${dir}/tpl/missing.qcow2"

  local err
  if err="$(init_cow_disk 2>&1)"; then
    fail "expected missing base disk to fail"
  fi
  assert_contains "$err" "does not exist"
}

test_cow_self_reference_fails() {
  local dir="$1"
  mkdir -p -- "${dir}/storage"
  printf 'disk' > "${dir}/storage/data.qcow2"
  ln -s "${dir}/storage/data.qcow2" "${dir}/link.qcow2"

  export STORAGE="${dir}/storage"
  export WINWRIGHT_BASE_DISK="${dir}/link.qcow2"

  local err
  if err="$(init_cow_disk 2>&1)"; then
    fail "expected self-reference via symlink to fail"
  fi
  assert_contains "$err" "self-reference"
}

test_cow_non_qcow2_base_fails() {
  local dir="$1"
  setup_template_dir "${dir}/tpl"
  export STORAGE="${dir}/storage"
  export WINWRIGHT_BASE_DISK="${dir}/tpl/base.qcow2"
  export MOCK_QEMU_IMG_FORMAT="raw"

  local err
  if err="$(init_cow_disk 2>&1)"; then
    fail "expected non-qcow2 base disk to fail"
  fi
  assert_contains "$err" "must be a qcow2"
}

test_cow_disk_fmt_raw_conflict_fails() {
  local dir="$1"
  setup_template_dir "${dir}/tpl"
  export STORAGE="${dir}/storage"
  export WINWRIGHT_BASE_DISK="${dir}/tpl/base.qcow2"
  export DISK_FMT="raw"

  local err
  if err="$(init_cow_disk 2>&1)"; then
    fail "expected DISK_FMT=raw conflict to fail"
  fi
  assert_contains "$err" "DISK_FMT=qcow2"
}

test_cow_existing_raw_disk_conflict_fails() {
  local dir="$1"
  setup_template_dir "${dir}/tpl"
  mkdir -p -- "${dir}/storage"
  printf 'old-raw' > "${dir}/storage/data.img"

  export STORAGE="${dir}/storage"
  export WINWRIGHT_BASE_DISK="${dir}/tpl/base.qcow2"
  export DISK_SIZE="80G"

  local err
  if err="$(init_cow_disk 2>&1)"; then
    fail "expected existing data.img conflict to fail"
  fi
  assert_contains "$err" "conflicts with CoW target"
}

test_cow_missing_windows_boot_fails() {
  local dir="$1"
  mkdir -p -- "${dir}/tpl" "${dir}/storage"
  printf 'base' > "${dir}/tpl/base.qcow2"

  export STORAGE="${dir}/storage"
  export WINWRIGHT_BASE_DISK="${dir}/tpl/base.qcow2"
  export DISK_SIZE="80G"

  local err
  if err="$(init_cow_disk 2>&1)"; then
    fail "expected missing windows.boot to fail"
  fi
  assert_contains "$err" "windows.boot"
}

test_cow_disk_size_alignment_and_allocate_guard() {
  local dir="$1"
  setup_template_dir "${dir}/tpl"
  export STORAGE="${dir}/storage"
  export WINWRIGHT_BASE_DISK="${dir}/tpl/base.qcow2"
  export MOCK_QEMU_IMG_VSIZE="85899345920" # 80G
  export DISK_SIZE="64G"
  unset ALLOCATE DISK_FMT

  init_cow_disk
  assert_eq "80G" "$DISK_SIZE" "DISK_SIZE should align to 80G"
  assert_eq "qcow2" "$DISK_FMT" "DISK_FMT should export as qcow2"

  # Larger DISK_SIZE with ALLOCATE=Y must fail.
  export STORAGE="${dir}/storage2"
  export DISK_SIZE="100G"
  export ALLOCATE="Y"
  local err
  if err="$(init_cow_disk 2>&1)"; then
    fail "expected DISK_SIZE > base with ALLOCATE=Y to fail"
  fi
  assert_contains "$err" "ALLOCATE"

  # Larger DISK_SIZE with ALLOCATE=N is allowed.
  export ALLOCATE="N"
  init_cow_disk
  assert_eq "100G" "$DISK_SIZE" "DISK_SIZE should stay 100G when ALLOCATE=N"

  # Sub-GiB alignment (100 MiB) should format with M unit, never B or bare integer.
  export STORAGE="${dir}/storage3"
  export MOCK_QEMU_IMG_VSIZE="104857600" # 100M
  export DISK_SIZE="64M"
  init_cow_disk
  assert_eq "100M" "$DISK_SIZE" "DISK_SIZE should align to 100M"
}

test_cow_normal_derivation_and_state_copy() {
  local dir="$1"
  setup_template_dir "${dir}/tpl"
  mkdir -p -- "${dir}/state"
  cp "${dir}/tpl"/windows.* "${dir}/tpl"/windows_* "${dir}/tpl/unrelated.txt" "${dir}/state/"
  chmod 0444 \
    "${dir}/state/windows.vars" \
    "${dir}/state/windows.tpm" \
    "${dir}/state/windows_secure.vars" \
    "${dir}/state/windows_secure.tpm" \
    "${dir}/state/windows_plain.vars"

  export STORAGE="${dir}/storage"
  export WINWRIGHT_BASE_DISK="${dir}/tpl/base.qcow2"
  export WINWRIGHT_BASE_STATE_DIR="${dir}/state"
  export DISK_NAME="system"
  export DISK_FMT="QCOW2"
  export DISK_SIZE="64G"
  export MOCK_QEMU_IMG_LOG="${dir}/qemu.log"

  init_cow_disk

  assert_eq "qcow2" "$DISK_FMT"
  assert_eq "80G" "$DISK_SIZE"
  assert_file_exists "${dir}/storage/system.qcow2"
  assert_file_exists "${dir}/storage/windows.boot"
  assert_file_exists "${dir}/storage/windows.ver"
  assert_file_exists "${dir}/storage/windows.base"
  assert_file_exists "${dir}/storage/windows.mode"
  assert_file_exists "${dir}/storage/windows.rom"
  assert_file_exists "${dir}/storage/windows.vars"
  assert_file_exists "${dir}/storage/windows.tpm"
  assert_file_exists "${dir}/storage/windows_secure.vars"
  assert_file_exists "${dir}/storage/windows_secure.tpm"
  assert_file_exists "${dir}/storage/windows_plain.vars"
  assert_file_absent "${dir}/storage/windows.mac"
  assert_file_absent "${dir}/storage/unrelated.txt"

  assert_file_writable "${dir}/storage/windows.vars"
  assert_file_writable "${dir}/storage/windows.tpm"
  assert_file_writable "${dir}/storage/windows_secure.vars"
  assert_file_writable "${dir}/storage/windows_secure.tpm"
  assert_file_writable "${dir}/storage/windows_plain.vars"

  assert_contains "$(<"${dir}/qemu.log")" "create -f qcow2 -b ${dir}/tpl/base.qcow2 -F qcow2 -- ${dir}/storage/system.qcow2"

  # Second run without WINWRIGHT_EPHEMERAL must preserve existing overlay & state.
  printf 'custom-overlay' > "${dir}/storage/system.qcow2"
  printf 'custom-vars' > "${dir}/storage/windows.vars"
  printf '02:aa:bb:cc:dd:ee\n' > "${dir}/storage/windows.mac"
  : > "${dir}/qemu.log"

  init_cow_disk
  assert_eq "custom-overlay" "$(<"${dir}/storage/system.qcow2")" "persistent overlay should be kept"
  assert_eq "custom-vars" "$(<"${dir}/storage/windows.vars")" "persistent vars should be kept"
  assert_file_exists "${dir}/storage/windows.mac"
  if grep -q '^create ' "${dir}/qemu.log"; then
    fail "qemu-img create should not run when overlay already exists"
  fi
}

test_cow_ephemeral_reset() {
  local dir="$1"
  setup_template_dir "${dir}/tpl"
  export STORAGE="${dir}/storage"
  export WINWRIGHT_BASE_DISK="${dir}/tpl/base.qcow2"
  export DISK_SIZE="80G"
  export MOCK_QEMU_IMG_LOG="${dir}/qemu.log"

  init_cow_disk
  printf 'dirty-overlay' > "${dir}/storage/data.qcow2"
  printf 'dirty-vars' > "${dir}/storage/windows.vars"
  printf 'dirty-sec-vars' > "${dir}/storage/windows_secure.vars"
  printf 'dirty-plain-vars' > "${dir}/storage/windows_plain.vars"
  printf 'dirty-tpm' > "${dir}/storage/windows.tpm"
  printf 'dirty-sec-tpm' > "${dir}/storage/windows_secure.tpm"
  printf '02:aa:bb:cc:dd:ee\n' > "${dir}/storage/windows.mac"
  : > "${dir}/qemu.log"

  export WINWRIGHT_EPHEMERAL="true"
  init_cow_disk

  assert_contains "$(<"${dir}/storage/data.qcow2")" "mock-cow:" "overlay should be recreated"
  assert_eq "vars-orig" "$(<"${dir}/storage/windows.vars")" "windows.vars should be refreshed"
  assert_eq "sec-vars-orig" "$(<"${dir}/storage/windows_secure.vars")" "windows_secure.vars should be refreshed"
  assert_eq "plain-vars-orig" "$(<"${dir}/storage/windows_plain.vars")" "windows_plain.vars should be refreshed"
  assert_eq "tpm-orig" "$(<"${dir}/storage/windows.tpm")" "windows.tpm should be refreshed"
  assert_eq "sec-tpm-orig" "$(<"${dir}/storage/windows_secure.tpm")" "windows_secure.tpm should be refreshed"
  assert_file_absent "${dir}/storage/windows.mac"
  assert_file_writable "${dir}/storage/windows.vars"
  assert_file_writable "${dir}/storage/windows.tpm"
  assert_contains "$(<"${dir}/qemu.log")" "create -f qcow2"
}

test_cow_ephemeral_raw_conflict_preserves_state() {
  local dir="$1"
  setup_template_dir "${dir}/tpl"
  mkdir -p -- "${dir}/storage"
  printf 'old-raw' > "${dir}/storage/data.img"
  printf 'existing-vars' > "${dir}/storage/windows.vars"
  printf 'existing-tpm' > "${dir}/storage/windows.tpm"
  printf '02:aa:bb:cc:dd:ee\n' > "${dir}/storage/windows.mac"

  export STORAGE="${dir}/storage"
  export WINWRIGHT_BASE_DISK="${dir}/tpl/base.qcow2"
  export WINWRIGHT_EPHEMERAL="Y"
  export DISK_SIZE="80G"

  local err
  if err="$(init_cow_disk 2>&1)"; then
    fail "expected raw disk conflict with WINWRIGHT_EPHEMERAL=Y to fail"
  fi
  assert_contains "$err" "conflicts with CoW target"
  assert_eq "existing-vars" "$(<"${dir}/storage/windows.vars")" "windows.vars should not be deleted on conflict"
  assert_eq "existing-tpm" "$(<"${dir}/storage/windows.tpm")" "windows.tpm should not be deleted on conflict"
  assert_file_exists "${dir}/storage/windows.mac"
}

test_cow_state_dir_same_as_storage_fails() {
  local dir="$1"
  setup_template_dir "${dir}/shared"

  export STORAGE="${dir}/shared"
  export WINWRIGHT_BASE_DISK="${dir}/shared/base.qcow2"
  export WINWRIGHT_EPHEMERAL="Y"
  export DISK_SIZE="80G"

  local err
  if err="$(init_cow_disk 2>&1)"; then
    fail "expected state_dir == STORAGE to fail"
  fi
  assert_contains "$err" "must not be the same as STORAGE"
  assert_file_exists "${dir}/shared/windows.vars"
  assert_file_exists "${dir}/shared/windows.tpm"

  # Explicit WINWRIGHT_BASE_STATE_DIR pointing to STORAGE must also fail.
  setup_template_dir "${dir}/tpl"
  export WINWRIGHT_BASE_DISK="${dir}/tpl/base.qcow2"
  export WINWRIGHT_BASE_STATE_DIR="${dir}/shared"
  if err="$(init_cow_disk 2>&1)"; then
    fail "expected explicit WINWRIGHT_BASE_STATE_DIR == STORAGE to fail"
  fi
  assert_contains "$err" "must not be the same as STORAGE"
}

test_cow_target_disk_non_regular_file_fails() {
  local dir="$1"
  setup_template_dir "${dir}/tpl"
  mkdir -p -- "${dir}/storage/data.qcow2"

  export STORAGE="${dir}/storage"
  export WINWRIGHT_BASE_DISK="${dir}/tpl/base.qcow2"
  export DISK_SIZE="80G"

  local err
  if err="$(init_cow_disk 2>&1)"; then
    fail "expected directory at target_disk to fail"
  fi
  assert_contains "$err" "not a regular file"
}

test_cow_missing_state_dir_fails() {
  local dir="$1"
  setup_template_dir "${dir}/tpl"

  export STORAGE="${dir}/storage"
  export WINWRIGHT_BASE_DISK="${dir}/tpl/base.qcow2"
  export WINWRIGHT_BASE_STATE_DIR="${dir}/does-not-exist"
  export DISK_SIZE="80G"

  local err
  if err="$(init_cow_disk 2>&1)"; then
    fail "expected missing WINWRIGHT_BASE_STATE_DIR to fail"
  fi
  assert_contains "$err" "WINWRIGHT_BASE_STATE_DIR"
}

test_cow_disk_size_edge_cases() {
  local dir="$1"
  setup_template_dir "${dir}/tpl"
  export WINWRIGHT_BASE_DISK="${dir}/tpl/base.qcow2"
  export MOCK_QEMU_IMG_VSIZE="85899345920" # 80G

  # Empty DISK_SIZE aligns to base virtual size.
  export STORAGE="${dir}/s-empty"
  export DISK_SIZE=""
  unset ALLOCATE
  init_cow_disk >/dev/null
  assert_eq "80G" "$DISK_SIZE" "empty DISK_SIZE should align to 80G"

  # Fractional DISK_SIZE smaller than base aligns to base virtual size.
  export STORAGE="${dir}/s-frac"
  export DISK_SIZE="64.5G"
  init_cow_disk >/dev/null
  assert_eq "80G" "$DISK_SIZE" "fractional 64.5G should align to 80G"

  # Dynamic max/half with ALLOCATE=N is allowed; with ALLOCATE=Y fails.
  export STORAGE="${dir}/s-max"
  export DISK_SIZE="max"
  export ALLOCATE="N"
  init_cow_disk >/dev/null
  assert_eq "max" "$DISK_SIZE"

  export STORAGE="${dir}/s-half-alloc"
  export DISK_SIZE="half"
  export ALLOCATE="Y"
  local err
  if err="$(init_cow_disk 2>&1)"; then
    fail "expected DISK_SIZE=half with ALLOCATE=Y to fail"
  fi
  assert_contains "$err" "ALLOCATE"

  # Invalid and overflowing DISK_SIZE values must fail.
  unset ALLOCATE
  local bad_sizes=("abc" "0G" "100B" "17E" "8E" "99999999999999999999G" "9999999999999999999G")
  local sz
  for sz in "${bad_sizes[@]}"; do
    export STORAGE="${dir}/s-bad"
    export DISK_SIZE="$sz"
    if err="$(init_cow_disk 2>&1)"; then
      fail "expected invalid/overflow DISK_SIZE='${sz}' to fail"
    fi
    assert_contains "$err" "Invalid DISK_SIZE"
  done
}

test_cow_qemu_img_failures() {
  local dir="$1"
  setup_template_dir "${dir}/tpl"
  export STORAGE="${dir}/storage"
  export WINWRIGHT_BASE_DISK="${dir}/tpl/base.qcow2"
  export DISK_SIZE="80G"

  local err
  export MOCK_QEMU_IMG_INFO_FAIL="1"
  if err="$(init_cow_disk 2>&1)"; then
    fail "expected qemu-img info failure to fail"
  fi
  assert_contains "$err" "Failed to inspect base disk"
  unset MOCK_QEMU_IMG_INFO_FAIL

  export MOCK_QEMU_IMG_CREATE_FAIL="1"
  if err="$(init_cow_disk 2>&1)"; then
    fail "expected qemu-img create failure to fail"
  fi
  assert_contains "$err" "Failed to create CoW overlay disk"
  assert_file_absent "${dir}/storage/data.qcow2"
}

run_test "default_noop" test_default_noop
run_test "usb_parse_valid" test_usb_parse_valid
run_test "usb_parse_invalid" test_usb_parse_invalid
run_test "usb_passthrough_multi_and_probe" test_usb_passthrough_multi_and_probe
run_test "usb_passthrough_empty_arguments_and_invalid_noop" test_usb_passthrough_empty_arguments_and_invalid_noop
run_test "usb_passthrough_empty_items_noop" test_usb_passthrough_empty_items_noop
run_test "usb_passthrough_rejects_duplicates" test_usb_passthrough_rejects_duplicates
run_test "usb_passthrough_rejects_usb_disabled" test_usb_passthrough_rejects_usb_disabled
run_test "usb_passthrough_rejects_missing_dev_bus_usb" test_usb_passthrough_rejects_missing_dev_bus_usb
run_test "cow_ephemeral_without_base_disk_fails" test_cow_ephemeral_without_base_disk_fails
run_test "cow_invalid_ephemeral_value_fails" test_cow_invalid_ephemeral_value_fails
run_test "cow_relative_and_comma_paths_fail" test_cow_relative_and_comma_paths_fail
run_test "cow_conflicts_with_device" test_cow_conflicts_with_device
run_test "cow_missing_base_disk_fails" test_cow_missing_base_disk_fails
run_test "cow_self_reference_fails" test_cow_self_reference_fails
run_test "cow_non_qcow2_base_fails" test_cow_non_qcow2_base_fails
run_test "cow_disk_fmt_raw_conflict_fails" test_cow_disk_fmt_raw_conflict_fails
run_test "cow_existing_raw_disk_conflict_fails" test_cow_existing_raw_disk_conflict_fails
run_test "cow_missing_windows_boot_fails" test_cow_missing_windows_boot_fails
run_test "cow_disk_size_alignment_and_allocate_guard" test_cow_disk_size_alignment_and_allocate_guard
run_test "cow_normal_derivation_and_state_copy" test_cow_normal_derivation_and_state_copy
run_test "cow_ephemeral_reset" test_cow_ephemeral_reset
run_test "cow_ephemeral_raw_conflict_preserves_state" test_cow_ephemeral_raw_conflict_preserves_state
run_test "cow_state_dir_same_as_storage_fails" test_cow_state_dir_same_as_storage_fails
run_test "cow_target_disk_non_regular_file_fails" test_cow_target_disk_non_regular_file_fails
run_test "cow_missing_state_dir_fails" test_cow_missing_state_dir_fails
run_test "cow_disk_size_edge_cases" test_cow_disk_size_edge_cases
run_test "cow_qemu_img_failures" test_cow_qemu_img_failures

printf '\nRan %d tests, %d failed.\n' "$TESTS_RUN" "$TESTS_FAILED"
(( TESTS_FAILED == 0 ))
