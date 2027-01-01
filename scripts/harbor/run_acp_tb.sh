#!/usr/bin/env bash
# Diagnostic Harbor run for Terminal-Bench 4.0 with locally built `aster-acp --unattended`.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
TB_TARGET="${TB_TARGET:-x86_64-unknown-linux-musl}"
BINARY="${ASTER_ACP_BINARY:-$ROOT/target/${TB_TARGET}/release/aster-acp}"
CONFIG="${ASTER_CONFIG:-$HOME/.aster/config.acl}"
DATASET="${ASTER_TB_DATASET:-terminal-bench/terminal-bench@4.0.0}"

TASK_FILTER=()
if [[ -n "${ASTER_TB_INCLUDE_TASK:-}" ]]; then
  for task_name in ${ASTER_TB_INCLUDE_TASK//,/ }; do
    if [[ "$task_name" == */* ]]; then
      TASK_FILTER+=(-i "$task_name")
    else
      TASK_FILTER+=(-i "terminal-bench/${task_name}")
    fi
  done
fi

if [[ ! -x "$BINARY" ]]; then
  echo "missing aster-acp binary: $BINARY" >&2
  echo "build with:" >&2
  echo "  cargo zigbuild --locked --target ${TB_TARGET} --release -p aster-acp --bin aster-acp" >&2
  exit 1
fi
if [[ ! -f "$CONFIG" ]]; then
  echo "missing ASTER_CONFIG: $CONFIG" >&2
  exit 1
fi

export PATH="${HOME}/.local/bin:${PATH}"
export ASTER_ACP_BINARY="$BINARY"
export ASTER_CONFIG="$CONFIG"
export PYTHONPATH="$ROOT/scripts/terminal_bench${PYTHONPATH:+:$PYTHONPATH}"
export ASTER_TERMINAL_BENCH_MAX_EXECUTION_MS="${ASTER_TERMINAL_BENCH_MAX_EXECUTION_MS:-28800000}"
export ASTER_LLM_STREAM_IDLE_TIMEOUT_MS="${ASTER_LLM_STREAM_IDLE_TIMEOUT_MS:-120000}"
export ASTER_ACP_GOAL_CONTINUATION="${ASTER_ACP_GOAL_CONTINUATION:-0}"

if ! python3 "$ROOT/scripts/harbor/ensure_logs_trust_patch.py" >/dev/null; then
  echo "warning: ensure_logs_trust_patch.py failed; separate verifiers may not score" >&2
fi

N_CONCURRENT="${ASTER_TB_N:-1}"
N_ATTEMPTS="${ASTER_TB_K:-1}"

exec harbor run \
  -d "$DATASET" \
  -a aster_acp_agent:AsterCodeAcpAgent \
  "${TASK_FILTER[@]}" \
  -n "$N_CONCURRENT" \
  -k "$N_ATTEMPTS" \
  -y \
  "$@"
