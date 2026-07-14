#!/bin/bash
set -euo pipefail

VENDOR_LOG_DIR="${ATRUST_VENDOR_LOG_DIR:-/srv/atrust-vpn/root/.aTrust/logs}"
STATE_LOG_DIR="${ATRUST_STATE_LOG_DIR:-/srv/atrust-vpn/root/.atrust-lite}"
MAX_AGE_DAYS="${ATRUST_LOG_MAX_AGE_DAYS:-7}"
VENDOR_MAX_BYTES="${ATRUST_VENDOR_LOG_MAX_BYTES:-268435456}"
STATE_MAX_BYTES="${ATRUST_STATE_LOG_MAX_BYTES:-67108864}"
PROTECT_MINUTES="${ATRUST_LOG_PROTECT_MINUTES:-10}"

fail() {
  echo "atrust-lite-log-prune: $*" >&2
  exit 1
}

for command_name in awk date find fuser rm sort stat; do
  command -v "${command_name}" >/dev/null 2>&1 || fail "missing required command: ${command_name}"
done

for value_name in MAX_AGE_DAYS VENDOR_MAX_BYTES STATE_MAX_BYTES PROTECT_MINUTES; do
  value="${!value_name}"
  [[ "${value}" =~ ^[0-9]+$ ]] || fail "${value_name} must be a non-negative integer"
done

removed_files=0
removed_bytes=0
now_epoch="$(date +%s)"

log_bytes() {
  local root="$1"
  find "${root}" -xdev -type f -name '*.log*' -printf '%s\n' 2>/dev/null |
    awk '{ total += $1 } END { printf "%.0f\n", total + 0 }'
}

delete_closed_log() {
  local root="$1"
  local file="$2"
  local protect_recent="$3"
  local modified size

  [[ "${file}" == "${root}/"* && -f "${file}" ]] || return 1
  if [[ "${protect_recent}" == "1" && "${PROTECT_MINUTES}" -gt 0 ]]; then
    modified="$(stat -c %Y -- "${file}" 2>/dev/null || printf '%s' "${now_epoch}")"
    if (( now_epoch - modified < PROTECT_MINUTES * 60 )); then
      return 1
    fi
  fi
  fuser -s "${file}" >/dev/null 2>&1 && return 1

  size="$(stat -c %s -- "${file}" 2>/dev/null || printf '0')"
  rm -f -- "${file}"
  if [[ ! -e "${file}" ]]; then
    removed_files=$((removed_files + 1))
    removed_bytes=$((removed_bytes + size))
    return 0
  fi
  return 1
}

prune_dir() {
  local label="$1"
  local root="$2"
  local max_bytes="$3"
  local age_minutes before after total record file size

  [[ "${root}" == /* ]] || fail "${label} log directory must be absolute: ${root}"
  if [[ ! -d "${root}" ]]; then
    echo "${label}: directory is absent; nothing to prune"
    return 0
  fi

  before="$(log_bytes "${root}")"
  age_minutes=$((MAX_AGE_DAYS * 24 * 60))
  if (( age_minutes > 0 )); then
    while IFS= read -r -d '' file; do
      delete_closed_log "${root}" "${file}" 0 || true
    done < <(find "${root}" -xdev -type f -name '*.log*' -mmin "+${age_minutes}" -print0 2>/dev/null)
  fi

  total="$(log_bytes "${root}")"
  if (( max_bytes > 0 && total > max_bytes )); then
    while IFS= read -r -d '' record; do
      (( total <= max_bytes )) && break
      file="${record#* }"
      size="$(stat -c %s -- "${file}" 2>/dev/null || printf '0')"
      if delete_closed_log "${root}" "${file}" 1; then
        total=$((total - size))
      fi
    done < <(find "${root}" -xdev -type f -name '*.log*' -printf '%T@ %p\0' 2>/dev/null | sort -z -n)
  fi

  after="$(log_bytes "${root}")"
  echo "${label}: before=${before} after=${after} max=${max_bytes}"
}

prune_dir vendor "${VENDOR_LOG_DIR}" "${VENDOR_MAX_BYTES}"
prune_dir state "${STATE_LOG_DIR}" "${STATE_MAX_BYTES}"
echo "removed_files=${removed_files} removed_bytes=${removed_bytes}"
