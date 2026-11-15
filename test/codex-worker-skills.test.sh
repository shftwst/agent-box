#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TEST_ROOT="$(mktemp -d)"
trap 'rm -rf "$TEST_ROOT"' EXIT

fail() {
  printf 'FAIL: %s\n' "$*" >&2
  exit 1
}

sed \
  -e "s|^BOX_SRC_DIR=.*|BOX_SRC_DIR=\"${ROOT}\"|" \
  -e '$d' \
  "${ROOT}/codex-box" > "${TEST_ROOT}/codex-box.source"

payload_for() {
  local mode="$1"
  (
    if [[ "$mode" == worker ]]; then
      export BOX_WORKER=1
    else
      unset BOX_WORKER
    fi
    source "${TEST_ROOT}/codex-box.source"
    printf '%s\n' "${BOX_PAYLOAD_CMD[@]}"
  )
}

worker_payload="$(payload_for worker)"
regular_payload="$(payload_for regular)"
setting='features.skip_host_skill_discovery=true'

[[ "$worker_payload" == *"$setting"* ]] \
  || fail "Codex worker did not skip host skill discovery"
[[ "$regular_payload" != *"$setting"* ]] \
  || fail "ordinary Codex box skipped host skill discovery"

printf 'Codex worker skill discovery OK\n'
