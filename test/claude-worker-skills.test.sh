#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TEST_ROOT="$(mktemp -d)"
trap 'rm -rf "$TEST_ROOT"' EXIT

fail() {
  printf 'FAIL: %s\n' "$*" >&2
  exit 1
}

export HOME="${TEST_ROOT}/home"
mkdir -p "${HOME}/.claude/skills" "${TEST_ROOT}/state" "${TEST_ROOT}/project"

sed \
  -e "s|^BOX_SRC_DIR=.*|BOX_SRC_DIR=\"${ROOT}\"|" \
  -e '$d' \
  "${ROOT}/claude-box" > "${TEST_ROOT}/claude-box.source"
source "${TEST_ROOT}/claude-box.source"

security() {
  return 1
}

STATE_DIR="${TEST_ROOT}/state"
PROJECT_DIR="${TEST_ROOT}/project"
PROJECT_SLUG="test-project"
RELAY_DIR=""
RELAY_AGENTS=""
DOCKER_HOST="unix:///var/run/docker.sock"
BOX_WORKER=1
MAX_SESSIONS=0
NO_SYNC=1
env_args=()
override_mounts=()

box_stage >/dev/null

skills="${HOME}/.claude/skills"
mounts=" ${override_mounts[*]} "
[[ "$mounts" == *" --tmpfs ${skills} "* ]] \
  || fail "worker skills directory was not shadowed with tmpfs"
[[ "$mounts" != *" ${skills}:${skills}:ro "* ]] \
  || fail "worker skills directory was also bind-mounted"

printf 'Claude worker skills mount OK\n'
