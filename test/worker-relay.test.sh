#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
source "${ROOT}/libcage.sh"

fail() {
  printf 'FAIL: %s\n' "$*" >&2
  exit 1
}

uname() {
  printf 'Darwin\n'
}

cage_relay_unix_socket() {
  _CAGE_RELAY_PORT=43123
}

env_args=(sentinel)
override_mounts=(sentinel)
_CAGE_HOST_GATEWAY=0

cage_expose_worker_socket /tmp/host-worker.sock

[[ " ${env_args[*]} " == *" CAGE_WORKER_RELAY_PORT=43123 "* ]] \
  || fail "macOS worker socket did not use the TCP relay"
[[ " ${override_mounts[*]} " != *"/tmp/host-worker.sock:/tmp/box-worker.sock"* ]] \
  || fail "macOS worker socket was bind-mounted into the VM"

printf 'worker relay transport OK\n'
