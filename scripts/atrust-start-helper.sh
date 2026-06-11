#!/bin/bash
set -euo pipefail

ATRUST_STATE_DIR="${ATRUST_STATE_DIR:-/root/.atrust-lite}"
ATRUST_HELPER_ROOT="${ATRUST_HELPER_ROOT:-/opt/atrust-lite}"
LEGACY_STATE_DIR="/root/.homoshell-atrust"

mkdir -p "${ATRUST_STATE_DIR}"
if [[ ! -f "${ATRUST_STATE_DIR}/helper.env" && -f "${LEGACY_STATE_DIR}/helper.env" ]]; then
  cp "${LEGACY_STATE_DIR}/helper.env" "${ATRUST_STATE_DIR}/helper.env"
fi

ATRUST_HELPER_ENV_FILE="${ATRUST_HELPER_ENV_FILE:-${ATRUST_STATE_DIR}/helper.env}"
ATRUST_CONNECTED_SIGNAL_FILE="${ATRUST_CONNECTED_SIGNAL_FILE:-${ATRUST_STATE_DIR}/connected.request}"
ATRUST_SOCKS_GATE_STATE_FILE="${ATRUST_SOCKS_GATE_STATE_FILE:-${ATRUST_STATE_DIR}/socks-gate.state}"
export ATRUST_HELPER_ENV_FILE
export ATRUST_CONNECTED_SIGNAL_FILE
export ATRUST_SOCKS_GATE_STATE_FILE

pkill -x atrust-sdk-helper >/dev/null 2>&1 || true
exec "${ATRUST_HELPER_ROOT}/atrust-sdk-helper" serve
