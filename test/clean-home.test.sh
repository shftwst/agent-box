#!/bin/bash
set -euo pipefail
root=$(cd "$(dirname "$0")/.." && pwd)
test_home=$(mktemp -d)
trap 'rm -rf "$test_home"' EXIT
export HOME="$test_home/home"
export PATH="$test_home/bin:$PATH"
export GH_TOKEN=host-only GITHUB_TOKEN=host-only OPENAI_API_KEY=host-only
export ANTHROPIC_AUTH_TOKEN=host-only AGENT_BOX_EXTRA_RUN_ARGS=--privileged
export CALLS="$test_home/argv"
mkdir -p "$HOME/.claude-box" "$test_home/bin" "$test_home/project"
cd "$test_home/project"
cat > "$test_home/bin/docker" <<'SH'
#!/bin/sh
case "$1" in
  run) printf '%s\n' "$@" >"$CALLS" ;;
  image) exit 0 ;;
  *) exit 9 ;;
esac
SH
chmod +x "$test_home/bin/docker"
for cmd in gh security ssh; do
  printf '#!/bin/sh\ntouch "$HOME/leak"\nexit 1\n' > "$test_home/bin/$cmd"
  chmod +x "$test_home/bin/$cmd"
done
echo 'touch "$HOME/leak"; exit 42' >.env.agent-box
cat >"$HOME/profile" <<'SH'
AGENT_BOX_EXTRA_RUN_ARGS=(--network=container:test)
AGENT_BOX_EXTRA_MOUNTS=(/fixture:/opt/fixture:ro)
AGENT_BOX_EXTRA_VARS=(SELECTED)
SELECTED=explicit
SH
touch "$HOME/.claude-box/.built-cage"
for box in claude-box codex-box pi-box deepseek-box; do
  touch "$HOME/.claude-box/.built-$box"
  cp .env.agent-box ".env.$box"
  "$root/$box" --clean-home
  grep -qx -- '--network=none' "$CALLS"
  grep -qx 'CAGE_ENGINE=none' "$CALLS"
  grep -qx 'NET_RAW' "$CALLS"
  grep -qx -- "$PWD:$PWD" "$CALLS"
  [[ $(grep -cx -- '-v' "$CALLS") == 1 ]]
  [[ ! -e "$HOME/leak" && ! -d "$HOME/.$box/state" ]]
  if grep -Eq 'host-only|--privileged|/\.ssh|/\.cache|/\.local/bin|docker.sock|SSH_AUTH' "$CALLS"; then
    echo "FAIL: unexpected credentials or mount in $box" >&2
    exit 1
  fi
done
"$root/codex-box" "--clean-home=$HOME/profile"
grep -qx -- '--network=container:test' "$CALLS"
grep -qx '/fixture:/opt/fixture:ro' "$CALLS"
grep -qx 'SELECTED=explicit' "$CALLS"
for option in --workers --engine=privileged-dind --engine=sysbox "--clean-home=$PWD/.env.agent-box" --clean-home=./profile; do
  if "$root/codex-box" --clean-home "$option" 2>/dev/null; then exit 1; fi
done
[[ ! -e "$HOME/leak" ]]
ln -s "$HOME" "$test_home/home-alias"
for unsafe in "$test_home/home-alias" "$test_home" /; do
  if (cd "$unsafe" && "$root/codex-box" --clean-home) 2>/dev/null; then
    echo 'FAIL: a project mount would include the home directory' >&2
    exit 1
  fi
done
touch "$HOME/.claude-box/.last-update-check-codex-box"
if "$root/codex-box" --no-ssh; then exit 1; else [[ $? == 42 ]]; fi
[[ -e "$HOME/leak" ]]
unset AGENT_BOX_EXTRA_RUN_ARGS
printf '#!/bin/sh\nexit 0\n' > "$test_home/bin/security"
echo 'AGENT_BOX_EXTRA_VARS=(SHARED_VAR)' >.env.agent-box
echo 'SHARED_VAR=normal' >.env.codex-box
CODEX_BOX_EXEC=1 "$root/codex-box" --engine none --no-ssh --no-sync -- true
grep -qx 'SHARED_VAR=normal' "$CALLS"
grep -qx "$HOME/.codex-box/state:$HOME/.codex" "$CALLS"
grep -qx "$HOME/.local/bin:$HOME/.local/bin" "$CALLS"
grep -qx 'true' "$CALLS"
echo 'PASS: clean home, explicit host config and refusal checks'
