#!/usr/bin/env bash
# libcage.sh — the cage, once. Sourced by a thin per-payload wrapper
# (claude-box, codex-box, deepseek-box, pi-box). The cage owns the outer
# container, its security posture, the bounded nested engine, the ssh/colima
# relays, uid mapping, the image build, the exit-status contract, and the docker
# run assembly. The payload owns which harness command runs and which host state
# it syncs.
#
# A wrapper sets these before calling cage_run "$@":
#   BOX_LABEL         short name, e.g. claude-box / deepseek-box (logs, .env file)
#   BOX_SRC_DIR       dir holding Dockerfile.cage, entrypoint-cage.sh,
#                     userns-probe.sh, and the payload Dockerfile
#   BOX_IMAGE         payload image tag, e.g. claude-box
#   BOX_DOCKERFILE    payload Dockerfile path (FROM cage-base)
#   BOX_STATE_DIR     host state dir, e.g. ~/.claude-box/state
#   BOX_STATE_MOUNT   where the state dir mounts in-box, e.g. $HOME/.claude
#   BOX_ENV_PREFIX    env-knob prefix, e.g. CLAUDE_BOX / DEEPSEEK_BOX. Drives
#                     ${PREFIX}_EXTRA_VARS / _EXTRA_MOUNTS / _ENGINE_MODE /
#                     _DEBUG / _EXEC so each wrapper keeps its own interface.
#   BOX_FORWARD_VARS  array of extra env var names to forward (payload creds)
#   BOX_PAYLOAD_CMD   array: the harness argv the entrypoint execs (the wrapper
#                     appends the user's passthrough args to it)
#   BOX_RUN_ARGS      optional array: payload-owned docker-run arguments, such
#                     as a loopback-only published port for a browser UI
#   BOX_HERDR_AGENT   optional: the Herdr agent kind this harness reports as, and
#                     the default worker kind for --workers
#                     (claude, codex, pi, ...). Omit when Herdr has no kind for
#                     the harness.
#
# A wrapper MAY define these hooks (all optional):
#   box_parse_arg "$@"   handle a wrapper-specific flag. Set _CONSUMED to the
#                        number of args eaten and return 0; return non-zero to
#                        let the cage treat "$1" as a passthrough arg.
#   box_prepare_payload after cage/project argument parsing and env loading,
#                        before payload argv assembly. May update
#                        BOX_PAYLOAD_CMD, HARNESS_ARGS, or BOX_RUN_ARGS.
#   box_stage            after the generic mounts are built: append to
#                        override_mounts / env_args, stage relay files, seed
#                        state. Sees STATE_DIR, PROJECT_DIR, PROJECT_SLUG, etc.
#                        Seed host files with cage_seed; add any other file it
#                        writes into STATE_DIR to CAGE_FLUSH_PATHS, or a colima
#                        VM may not see it. Honour MAX_SESSIONS (empty = all
#                        history, N = newest N, 0 = none) and NO_SYNC when
#                        seeding session history.
#   box_sync_back        from the EXIT trap after the container stops: copy
#                        payload state back to the host. Use cage_cp_out (or
#                        cage_cp_out_since for files written this run) for the
#                        colima path; skip session history when NO_SYNC is set.
#
# Session history flags (generic, so every box takes them):
#   --sessions <n> / ${PREFIX}_MAX_SESSIONS   seed only the newest n sessions
#   --no-sync      / ${PREFIX}_NO_SYNC=1      no session history in or out
# Workers (BOX_WORKER) default to --sessions 0.

# ---------------------------------------------------------------------------
# Logging — identical contract to the monolith.
# log(): tty-gated progress. Must never return nonzero under set -e.
log()   { [[ ! -t 2 ]] || printf '[%s] %s\n' "${BOX_LABEL:-cage}" "$*" >&2; }
# fault(): machine-readable launcher fault, UNCONDITIONAL on the tty.
fault() { printf '%s: fault=%s detail="%s"\n' "${BOX_LABEL:-cage}" "$1" "${2:-}" >&2; return 0; }
# warn(): machine-facing warning, UNCONDITIONAL on the tty.
warn()  { printf '[%s] WARNING: %s\n' "${BOX_LABEL:-cage}" "$*" >&2; }

# Fixed cage image the probes/helpers run against (payload-independent).
CAGE_IMAGE="cage-base"

# ---------------------------------------------------------------------------
# Update check — background, silent on every failure mode.
_cage_check_update_bg() {
  (
    cd "$BOX_SRC_DIR" || exit 0
    git rev-parse --abbrev-ref '@{u}' >/dev/null 2>&1 || exit 0
    git fetch --quiet 2>/dev/null || exit 0
    if [[ $(git rev-list --count HEAD..@{u} 2>/dev/null || echo 0) -gt 0 ]]; then
      touch "$UPDATE_AVAILABLE_FILE"
    else
      rm -f "$UPDATE_AVAILABLE_FILE"
    fi
    touch "$UPDATE_CHECK_FILE"
  ) >/dev/null 2>&1 &
  disown 2>/dev/null || true
}

# ---------------------------------------------------------------------------
# Argument parsing. Generic cage flags (position-free, stripped before the
# harness sees them); a literal -- ends cage parsing. Unknown args go to the
# wrapper's box_parse_arg hook, then to the harness passthrough.
CLEAN_HOME=0
CLEAN_CONFIG=""
NO_SSH=0
WORKERS=0
WORKER_KINDS=""
UPGRADE=0
ENGINE_MODE=""
BOX_NAME=""
NAME_FILE=""
IMAGE_OVERRIDE=""
MAX_SESSIONS=""
NO_SYNC=""
declare -a _passthrough=()

# docker run options the cage drops so they never reach the harness; the place for
# them is AGENT_BOX_EXTRA_RUN_ARGS. Long options only: docker's short flags clash
# with the harnesses' own (codex -m -i -a, pi -t -e -a, claude -c -p -v ...).
# --help and --name (a cage flag) are not listed.
_DOCKER_BOOL_FLAGS=" --detach --init --interactive --no-healthcheck --oom-kill-disable
  --privileged --publish-all --quiet --read-only --rm --sig-proxy --tty --use-api-socket "
_DOCKER_VALUE_FLAGS=" --add-host --annotation --attach --blkio-weight --blkio-weight-device
  --cap-add --cap-drop --cgroup-parent --cgroupns --cidfile --cpu-period --cpu-quota
  --cpu-rt-period --cpu-rt-runtime --cpu-shares --cpus --cpuset-cpus --cpuset-mems
  --detach-keys --device --device-cgroup-rule --device-read-bps --device-read-iops
  --device-write-bps --device-write-iops --dns --dns-option --dns-search --domainname
  --entrypoint --env --env-file --expose --gpus --group-add --health-cmd --health-interval
  --health-retries --health-start-interval --health-start-period --health-timeout --hostname
  --ip --ip6 --ipc --isolation --label --label-file --link --link-local-ip --log-driver
  --log-opt --mac-address --memory --memory-reservation --memory-swap --memory-swappiness
  --mount --network --network-alias --oom-score-adj --pid --pids-limit --platform --publish
  --pull --restart --runtime --security-opt --shm-size --stop-signal --stop-timeout
  --storage-opt --sysctl --tmpfs --ulimit --user --userns --uts --volume --volume-driver
  --volumes-from --workdir "

# _docker_flag_arity <arg>: 0 for a docker boolean flag, 1 for one that takes a
# separate value, 2 for --flag=value; fails for anything else.
_docker_flag_arity() {
  local flag=" ${1%%=*} " nl=$'\n'
  [[ "${_DOCKER_BOOL_FLAGS//$nl/ }" == *"$flag"* ]] && { echo 0; return; }
  [[ "${_DOCKER_VALUE_FLAGS//$nl/ }" == *"$flag"* ]] || return 1
  [[ "$1" == *=* ]] && echo 2 || echo 1
}

cage_parse_args() {
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --) shift; _passthrough+=("$@"); break ;;
      --clean-home) CLEAN_HOME=1 ;;
      --clean-home=) warn "--clean-home needs an absolute profile path after ="; exit 1 ;;
      --clean-home=*) CLEAN_HOME=1; CLEAN_CONFIG="${1#*=}" ;;
      --no-ssh) NO_SSH=1 ;;
      --workers) WORKERS=1 ;;
      --workers=*) WORKERS=1; WORKER_KINDS="${1#*=}" ;;
      --upgrade) UPGRADE=1 ;;
      --engine)
        shift; ENGINE_MODE="${1:-}"
        [[ -n "$ENGINE_MODE" ]] || { printf '[%s] --engine requires a mode (auto|sysbox|rootless|privileged-dind|none)\n' "$BOX_LABEL" >&2; exit 1; } ;;
      --engine=*) ENGINE_MODE="${1#*=}" ;;
      --name)
        shift; BOX_NAME="${1:-}"
        [[ -n "$BOX_NAME" ]] || { printf '[%s] --name requires a container name\n' "$BOX_LABEL" >&2; exit 1; } ;;
      --name=*) BOX_NAME="${1#*=}" ;;
      --name-file)
        shift; NAME_FILE="${1:-}"
        [[ -n "$NAME_FILE" ]] || { printf '[%s] --name-file requires a path\n' "$BOX_LABEL" >&2; exit 1; } ;;
      --name-file=*) NAME_FILE="${1#*=}" ;;
      --image)
        shift; IMAGE_OVERRIDE="${1:-}"
        [[ -n "$IMAGE_OVERRIDE" ]] || { printf '[%s] --image requires an image tag\n' "$BOX_LABEL" >&2; exit 1; } ;;
      --image=*) IMAGE_OVERRIDE="${1#*=}" ;;
      --sessions|--max-sessions)
        shift; MAX_SESSIONS="${1:-}"
        [[ "$MAX_SESSIONS" =~ ^[0-9]+$ ]] || { printf '[%s] --sessions requires a number\n' "$BOX_LABEL" >&2; exit 1; } ;;
      --sessions=*|--max-sessions=*)
        MAX_SESSIONS="${1#*=}"
        [[ "$MAX_SESSIONS" =~ ^[0-9]+$ ]] || { printf '[%s] --sessions requires a number\n' "$BOX_LABEL" >&2; exit 1; } ;;
      --no-sync) NO_SYNC=1 ;;
      *)
        _CONSUMED=0
        local _arity
        if declare -F box_parse_arg >/dev/null && box_parse_arg "$@"; then
          shift "$(( _CONSUMED > 0 ? _CONSUMED - 1 : 0 ))"
        elif _arity=$(_docker_flag_arity "$1"); then
          if [[ "$_arity" == 1 && $# -gt 1 ]]; then
            warn "ignoring docker option $1 $2 (set AGENT_BOX_EXTRA_RUN_ARGS to pass docker run options)"
            shift
          else
            warn "ignoring docker option $1 (set AGENT_BOX_EXTRA_RUN_ARGS to pass docker run options)"
          fi
        else
          _passthrough+=("$1")
        fi ;;
    esac
    shift
  done
}

# ---------------------------------------------------------------------------
# Engine posture: probes, apparmor profile, userns ladder. Ported verbatim from
# the monolith; the only change is that helper containers run CAGE_IMAGE.
_dh_slug=""
_host_docker_caps=""

_probe_device() {
  local dev="$1" cache="${HOME}/.claude-box/.device-probe-${1//\//_}-${_dh_slug}"
  if [[ ! -f "$cache" ]]; then
    if docker run --rm --entrypoint true --device "$dev" "$CAGE_IMAGE" >/dev/null 2>&1; then
      echo yes > "$cache"
    else
      echo no > "$cache"
    fi
  fi
  [[ "$(cat "$cache" 2>/dev/null)" == yes ]]
}

_USERNS_PROFILE='abi <abi/4.0>,
include <tunables/global>
profile claude-box-engine flags=(unconfined) {
  userns,
}'

_load_userns_profile() {
  printf '%s\n' "$_USERNS_PROFILE" | docker run --rm -i --privileged --pid=host \
    --entrypoint nsenter "$CAGE_IMAGE" -t 1 -m -- sh -c \
    'cat > /run/claude-box-engine.profile && apparmor_parser -Kr /run/claude-box-engine.profile' \
    >/dev/null 2>&1
}

_userns_probe() {
  docker run --rm --entrypoint /usr/local/bin/claude-box-userns-probe \
    --security-opt seccomp=unconfined "$@" "$CAGE_IMAGE" >/dev/null 2>&1
}

_resolve_userns_strategy() {
  local cache="${HOME}/.claude-box/.userns-strategy-${_dh_slug}" s="" aa=()
  if [[ -s "$cache" ]]; then cat "$cache"; return 0; fi
  [[ "$_host_docker_caps" == *apparmor* ]] && aa=(--security-opt apparmor=unconfined)
  if _userns_probe ${aa[@]+"${aa[@]}"}; then
    s="plain"
  elif [[ "$_host_docker_caps" == *apparmor* ]] && _load_userns_profile; then
    if _userns_probe --security-opt apparmor=claude-box-engine; then
      s="profile"
    elif _userns_probe --security-opt apparmor=claude-box-engine --cap-add SYS_ADMIN; then
      s="profile-cap"
    fi
  fi
  if [[ -z "$s" ]] && _userns_probe ${aa[@]+"${aa[@]}"} --cap-add SYS_ADMIN; then
    s="cap"
  fi
  if [[ -n "$s" ]]; then echo "$s" > "$cache"; echo "$s"; else echo "unsupported"; fi
}

# Session history: --no-sync > --sessions > worker (none) > ${PREFIX}_NO_SYNC >
# ${PREFIX}_MAX_SESSIONS > all. Runs after the .env files load so they can set it.
cage_resolve_history() {
  if [[ -z "$NO_SYNC" && -z "$MAX_SESSIONS" ]]; then
    if [[ -n "${BOX_WORKER:-}" ]]; then
      MAX_SESSIONS=0
    else
      local nosync_var="${BOX_ENV_PREFIX}_NO_SYNC" max_var="${BOX_ENV_PREFIX}_MAX_SESSIONS"
      NO_SYNC="${!nosync_var:-}"
      MAX_SESSIONS="${!max_var:-}"
    fi
  fi
  [[ -z "$NO_SYNC" ]] || MAX_SESSIONS=0
  [[ -z "$MAX_SESSIONS" || "$MAX_SESSIONS" =~ ^[0-9]+$ ]] \
    || { printf '[%s] %s_MAX_SESSIONS must be a number\n' "$BOX_LABEL" "$BOX_ENV_PREFIX" >&2; exit 1; }
  [[ -z "$MAX_SESSIONS" ]] || MAX_SESSIONS=$((10#$MAX_SESSIONS))
}

# The nested engine's anonymous volume is deleted by --rm only on a clean exit;
# a box removed any other way leaks it. Each launch deletes labelled engine
# volumes no container references, which never includes a running box's own.
ENGINE_VOLUME_LABEL="agent-box.engine"

engine_volume() {
  printf -- '--mount=type=volume,dst=%s,volume-label=%s=1' "$1" "$ENGINE_VOLUME_LABEL"
}

cage_sweep_engine_volumes() {
  local leaked
  leaked=$(docker volume ls -q --filter "label=${ENGINE_VOLUME_LABEL}" --filter dangling=true 2>/dev/null) || return 0
  [[ -n "$leaked" ]] || return 0
  # shellcheck disable=SC2086
  docker volume rm $leaked >/dev/null 2>&1 || true
  log "removed $(printf '%s\n' "$leaked" | wc -l | tr -d ' ') leaked engine volume(s)"
}

# Resolve ENGINE from ENGINE_MODE (CLI) / ${PREFIX}_ENGINE_MODE / auto, then
# build engine_args. Sets globals ENGINE and engine_args.
cage_resolve_engine() {
  local envmode_var="${BOX_ENV_PREFIX}_ENGINE_MODE"
  ENGINE_MODE="${ENGINE_MODE:-${!envmode_var:-auto}}"
  _host_docker_caps=""
  if [[ "$ENGINE_MODE" != "none" ]]; then
    _host_docker_caps="$(docker info --format '{{.SecurityOptions}} {{range $k, $v := .Runtimes}}{{$k}} {{end}}' 2>/dev/null || true)"
  fi
  case "$ENGINE_MODE" in
    auto)
      if [[ "$_host_docker_caps" == *sysbox-runc* ]]; then ENGINE=sysbox; else ENGINE=rootless; fi ;;
    sysbox)
      if [[ "$_host_docker_caps" != *sysbox-runc* ]]; then
        fault engine-start-failed "--engine sysbox: host docker has no sysbox-runc runtime (install sysbox first)"
        exit 126
      fi
      ENGINE=sysbox ;;
    rootless|privileged-dind|none) ENGINE="$ENGINE_MODE" ;;
    *)
      printf '[%s] unknown --engine mode: %s (want auto|sysbox|rootless|privileged-dind|none)\n' "$BOX_LABEL" "$ENGINE_MODE" >&2
      exit 1 ;;
  esac

  _dh_slug="$(printf '%s' "${DOCKER_HOST:-default}" | tr -c 'a-zA-Z0-9' '_')"
  engine_args=()
  case "$ENGINE" in
    sysbox)
      engine_args+=(--runtime sysbox-runc -e "CAGE_ENGINE=rootful" --init)
      log "engine: sysbox (rootful nested dockerd, bounded by sysbox-runc)" ;;
    rootless)
      engine_args+=(
        --security-opt seccomp=unconfined
        --security-opt systempaths=unconfined
        -e "CAGE_ENGINE=rootless"
        "$(engine_volume /var/lib/claude-box-engine)"
        --init
      )
      local strat; strat="$(_resolve_userns_strategy)"
      case "$strat" in
        plain)
          [[ "$_host_docker_caps" == *apparmor* ]] && engine_args+=(--security-opt apparmor=unconfined) ;;
        profile|profile-cap)
          _load_userns_profile || warn "apparmor profile load failed: engine may not start"
          engine_args+=(--security-opt apparmor=claude-box-engine)
          [[ "$strat" == profile-cap ]] && engine_args+=(--cap-add SYS_ADMIN) ;;
        cap)
          engine_args+=(--cap-add SYS_ADMIN) ;;
        unsupported)
          warn "this docker host cannot give an unprivileged user a capable user"
          warn "namespace, so the rootless nested engine will likely fail to start."
          warn "consider sysbox, or '--engine privileged-dind' (ADR-0041's named"
          warn "weaker posture), or '--engine none'."
          [[ "$_host_docker_caps" == *apparmor* ]] && engine_args+=(--security-opt apparmor=unconfined) ;;
      esac
      _probe_device /dev/net/tun && engine_args+=(--device /dev/net/tun)
      _probe_device /dev/fuse && engine_args+=(--device /dev/fuse)
      log "engine: rootless nested dockerd (userns strategy: ${strat})" ;;
    privileged-dind)
      warn "--engine privileged-dind is ADR-0041's named weaker posture:"
      warn "a privileged cage weakens host isolation. Prefer sysbox or rootless."
      engine_args+=(--privileged -e "CAGE_ENGINE=rootful" "$(engine_volume /var/lib/docker)" --init) ;;
    none)
      # --init here too, so all four postures agree: tini reaps zombies and
      # forwards signals uniformly even without a nested engine.
      engine_args+=(-e "CAGE_ENGINE=none" --init)
      log "engine: none (no container engine inside the box)" ;;
  esac
}

# ---------------------------------------------------------------------------
# Add the host-gateway alias once, however many relays below ask for it.
_CAGE_HOST_GATEWAY=0
cage_add_host_gateway() {
  [[ $_CAGE_HOST_GATEWAY -eq 0 ]] || return 0
  _CAGE_HOST_GATEWAY=1
  env_args+=(--add-host "host.docker.internal:host-gateway")
}

# A macOS VM-backed box cannot reach an arbitrary host unix socket: its file
# sharing carries the socket path, not live connections. Relay one onto a
# loopback TCP port the box dials through
# host.docker.internal, and socat turns it back into a socket in there.
# Sets _CAGE_RELAY_PORT, empty when the relay did not come up, and records the
# relay pid for cage_cleanup. Deliberately not echoed: read through $(...) the
# backgrounded relay would hold the substitution's pipe open and hang it, and
# the pid would land in a subshell and never be killed. Its stdout goes nowhere
# (it never writes any) so a backgrounded relay can never hold a caller's pipe
# open; stderr is left attached so a failure is still visible.
_CAGE_RELAY_PIDS=()
_CAGE_RELAY_PORT=""
cage_relay_unix_socket() {
  local src="$1" port_file port="" i
  port_file=$(mktemp /tmp/claude-box-relay.XXXXXX)
  python3 -c '
import socket, sys, threading, signal
src, port_file = sys.argv[1], sys.argv[2]
server = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
server.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
server.bind(("127.0.0.1", 0))
with open(port_file, "w") as f:
    f.write(str(server.getsockname()[1]))
server.listen(8)
signal.signal(signal.SIGTERM, lambda *_: sys.exit(0))
def relay(a, b):
    try:
        while d := a.recv(4096): b.sendall(d)
    except: pass
    finally: a.close(); b.close()
while True:
    c, _ = server.accept()
    u = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
    u.connect(src)
    threading.Thread(target=relay, args=(c, u), daemon=True).start()
    threading.Thread(target=relay, args=(u, c), daemon=True).start()
' "$src" "$port_file" >/dev/null &
  _CAGE_RELAY_PIDS+=($!)
  for i in $(seq 1 30); do
    [[ -s "$port_file" ]] && { port=$(<"$port_file"); break; }
    sleep 0.1
  done
  rm -f "$port_file"
  _CAGE_RELAY_PORT="$port"
}

cage_expose_worker_socket() {
  local sock="$1"
  if [[ "$(uname -s)" == Darwin ]]; then
    cage_relay_unix_socket "$sock"
    local port="$_CAGE_RELAY_PORT"
    if [[ -z "$port" ]]; then
      warn "--workers: broker relay failed to start; no workers"
      return 1
    fi
    env_args+=(-e "CAGE_WORKER_RELAY_PORT=${port}")
    cage_add_host_gateway
  else
    override_mounts+=(-v "${sock}:/tmp/box-worker.sock")
    env_args+=(-e "CAGE_WORKER_SOCKET=/tmp/box-worker.sock")
  fi
}

# ---------------------------------------------------------------------------
# SSH mounts + colima ssh-agent relay. Appends to override_mounts / env_args.
cage_setup_ssh() {
  if [[ $NO_SSH -ne 0 ]]; then
    log "ssh disabled (--no-ssh): no key mount, no agent forwarding"
    return 0
  fi
  [[ -d "${HOME}/.ssh" ]] && override_mounts+=(-v "${HOME}/.ssh:${HOME}/.ssh:ro")
  [[ -n "${SSH_AUTH_SOCK:-}" && -S "$SSH_AUTH_SOCK" ]] || return 0
  if [[ "${DOCKER_HOST:-}" == */.colima/* ]]; then
    cage_relay_unix_socket "$SSH_AUTH_SOCK"
    local port="$_CAGE_RELAY_PORT"
    if [[ -z "$port" ]]; then
      warn "SSH agent relay failed to start: signing will not work"
    else
      env_args+=(-e "CAGE_SSH_RELAY_PORT=${port}")
      cage_add_host_gateway
    fi
  elif [[ "$SSH_AUTH_SOCK" == /private/tmp/com.apple.launchd.* ]]; then
    override_mounts+=(-v "/run/host-services/ssh-auth.sock:/run/host-services/ssh-auth.sock")
    env_args+=(-e "SSH_AUTH_SOCK=/run/host-services/ssh-auth.sock")
  else
    override_mounts+=(-v "${SSH_AUTH_SOCK}:${SSH_AUTH_SOCK}")
    env_args+=(-e "SSH_AUTH_SOCK=${SSH_AUTH_SOCK}")
  fi
}

# ---------------------------------------------------------------------------
# Worker broker (opt-in: --workers). Starts herdr-worker-broker on the HOST, in
# the Herdr pane this was typed in, and relays only the broker's OWN socket into
# the box. Herdr's socket never crosses and no HERDR_* variable is forwarded, so
# the box can ask for a worker but can never say what a worker runs. The pane,
# project dir and agent kind are settled here, before the box exists.
# See docs/herdr-worker-broker.md.
cage_setup_workers() {
  # A worker never opens workers of its own, even when the project's .env sets
  # AGENT_BOX_WORKERS=1.
  [[ $WORKERS -eq 1 || ( "${AGENT_BOX_WORKERS:-}" == 1 && -z "${BOX_WORKER:-}" ) ]] || return 0

  if [[ "${HERDR_ENV:-}" != "1" || -z "${HERDR_PANE_ID:-}" ]]; then
    warn "--workers: this shell is not inside a Herdr pane; no workers"
    return 0
  fi
  if [[ -z "${BOX_HERDR_AGENT:-}" ]]; then
    warn "--workers: ${BOX_LABEL} has no Herdr agent kind; no workers"
    return 0
  fi
  local broker="${BOX_SRC_DIR}/herdr-worker-broker"
  if [[ ! -x "$broker" ]]; then
    warn "--workers: ${broker} is missing or not executable; no workers"
    return 0
  fi

  # The kinds a worker may be, fixed here and never taken from the box. Each
  # must have a wrapper in this repo, so every worker is itself a cage.
  local kinds="${WORKER_KINDS:-${AGENT_BOX_WORKER_KINDS:-$BOX_HERDR_AGENT}}"
  local allow=() kind launcher
  for kind in $(printf '%s' "$kinds" | tr ',' ' '); do
    launcher="${BOX_SRC_DIR}/${kind}-box"
    if [[ ! -x "$launcher" ]]; then
      warn "--workers: no wrapper for kind '${kind}' at ${launcher}; skipping it"
      continue
    fi
    allow+=(--allow "${kind}=${launcher}")
  done
  if [[ ${#allow[@]} -eq 0 ]]; then
    warn "--workers: no usable agent kinds; no workers"
    return 0
  fi

  local dir="${HOME}/.${BOX_LABEL}/brokers"
  local key="${HERDR_PANE_ID//[^a-zA-Z0-9]/_}"
  local sock="${dir}/${key}.sock" logfile="${dir}/${key}.log"
  mkdir -p "$dir"

  # One box per orchestrator pane: a live socket means another box already owns
  # this pane's dock, and a second registry over it would fight the first.
  if cage_socket_live "$sock"; then
    warn "--workers: a worker broker is already running for pane ${HERDR_PANE_ID}; no workers"
    return 0
  fi
  # A dead broker leaves its socket behind. Remove it before starting the new
  # broker so Docker cannot bind-mount the stale socket inode.
  rm -f "$sock"

  # The broker reads its tunables (AGENT_BOX_WORKER_LIMIT and the rest) from the
  # environment, which the .env files sourced above are exported into.
  "$broker" \
    --pane "$HERDR_PANE_ID" \
    --project "$PROJECT_DIR" \
    "${allow[@]}" \
    --socket "$sock" \
    --log "$logfile" &
  local broker_pid=$!
  _CAGE_RELAY_PIDS+=("$broker_pid")

  local i
  for i in $(seq 1 40); do
    cage_socket_live "$sock" && break
    kill -0 "$broker_pid" 2>/dev/null || break
    sleep 0.1
  done
  if ! cage_socket_live "$sock"; then
    warn "--workers: broker did not come up; no workers (see ${logfile})"
    return 0
  fi

  cage_expose_worker_socket "$sock" || return 0

  _CAGE_WORKERS_ACTIVE=1
  _CAGE_WORKER_KINDS="$kinds"
  log "workers enabled: box-worker spawn/ask/read/poll/close/list, kinds ${kinds}"
}

# Brief injected into the orchestrator's harness instructions when workers are
# active, so it knows box-worker exists and what local models it can point a
# worker at, without being told each session. The model catalogue is a curated
# host file (WORKER_MODELS_FILE); its absence just omits that section.
WORKER_MODELS_FILE="${WORKER_MODELS_FILE:-${HOME}/.config/agent-box/worker-models.md}"

cage_worker_brief() {
  cat <<EOF

## Delegating to worker agents

This box was launched with \`--workers\`, so you can open and drive caged
sub-agents with \`box-worker\` (already on your PATH). A worker is a full caged
agent; kinds available here: ${_CAGE_WORKER_KINDS}. Use them to delegate
self-contained subtasks and to run work in parallel.

- \`box-worker spawn <name> [--kind K]\` opens a worker (default kind is the first listed)
- \`box-worker ask <name> "<text>" [--timeout MS]\` prompts it; returns once it goes idle
- \`box-worker read <name> [--lines N]\` reads its screen
- \`box-worker poll <name>\` / \`box-worker list\` for status
- \`box-worker close <name>\` shuts it down

Pick the kind from the model: a GPT model is a \`codex\` worker (\`--profile\`
picks a non-default model); an Anthropic or local model is a \`claude\` worker.

- Anthropic: \`box-worker spawn <name> --model claude-opus-5-5\`
- Local: \`box-worker spawn <name> --model "\$LOCAL_MODEL" --base-url "\$LOCAL_BASE_URL" --auth-token "\$LOCAL_API_KEY"\`

A claude worker's model and endpoint come only from \`spawn\`, never from the
project's .env files. Without \`--base-url\` and \`--auth-token\` it runs on the
Claude subscription.

Names are yours ([a-z][a-z0-9_-]{0,31}) and refer only to workers you created.
\`ask\` blocks until the worker finishes, then \`read\` its output. Spawning is slow
(a cold cage), so reuse a worker across asks. Run \`box-worker\` with no args for
full usage.
EOF
  if [[ -f "$WORKER_MODELS_FILE" ]]; then
    printf '\n'
    cat "$WORKER_MODELS_FILE"
  fi
}

_BRIEF_BEGIN="<!-- agent-box:workers:begin (managed, do not edit) -->"
_BRIEF_END="<!-- agent-box:workers:end -->"

# Insert/refresh the worker brief in a harness instruction file, delimited by
# markers so it is idempotent, removed when workers are off, and leaves any
# surrounding user content untouched.
cage_inject_brief() {
  local file="$1" dir
  [[ -n "$file" ]] || return 0
  dir="$(dirname "$file")"
  [[ -d "$dir" ]] || mkdir -p "$dir"
  if [[ -f "$file" ]]; then
    local tmp="${file}.brief.$$"
    awk -v b="$_BRIEF_BEGIN" -v e="$_BRIEF_END" '
      $0==b {skip=1; next} $0==e {skip=0; next} !skip {print}' "$file" > "$tmp" && mv "$tmp" "$file"
  fi
  [[ "${_CAGE_WORKERS_ACTIVE:-0}" == 1 ]] || return 0
  { printf '\n%s\n' "$_BRIEF_BEGIN"; cage_worker_brief; printf '\n%s\n' "$_BRIEF_END"; } >> "$file"
}

# True when something is listening on a unix socket, so a stale file from a
# broker that died does not block the next launch.
cage_socket_live() {
  [[ -S "$1" ]] || return 1
  python3 -c '
import socket, sys
s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
try:
    s.connect(sys.argv[1])
except OSError:
    sys.exit(1)
finally:
    s.close()
' "$1" 2>/dev/null
}

# ---------------------------------------------------------------------------
# Generic relay staging: the cage-owned relay dir under the state volume. The
# AGENTS.md merge is a payload concern (the payload writes ${RELAY_AGENTS} in
# box_stage), named per launch because every box on this state dir shares it.
RELAY_DIR=""
RELAY_AGENTS=""
cage_stage_relay() {
  RELAY_DIR="${STATE_DIR}/.cage-relay"
  mkdir -p "$RELAY_DIR" 2>/dev/null || true
  # If a prior run left the relay dir owned by a subuid the host user can't write
  # (rootless-engine uid mapping), skip the relay rather than abort the launch.
  # entrypoint-cage.sh tolerates missing relay files; box_stage checks RELAY_DIR.
  if [[ ! -w "$RELAY_DIR" ]]; then
    warn "relay dir not writable (${RELAY_DIR}); skipping host->box AGENTS.md relay"
    RELAY_DIR=""
    return 0
  fi
  RELAY_AGENTS="${RELAY_DIR}/AGENTS-${CONTAINER_NAME}.md"
  # Older images copied a relayed gitconfig over ~/.gitconfig, now a mount.
  rm -f "${RELAY_DIR}/gitconfig"
}

# Host git config, read-only at its host paths: the box reads the same identity,
# signing and global ignores as the host and cannot change them. Box-only
# settings layer on top as GIT_CONFIG_* env.
cage_mount_gitconfig() {
  [[ -f "${HOME}/.gitconfig" ]] && cage_mount_once "${HOME}/.gitconfig" ro
  [[ -d "${HOME}/.config/git" ]] && cage_mount_once "${HOME}/.config/git" ro
  local settings=(
    "safe.directory=*"
    "url.https://github.com/.insteadOf=git@github.com:"
    "credential.helper=!gh auth git-credential"
  )
  # Without ~/.ssh the box has no signing key, so a signed commit would fail.
  [[ $NO_SSH -eq 0 ]] || settings+=("commit.gpgsign=false" "tag.gpgsign=false")
  local i
  git_env_args=(-e "GIT_CONFIG_COUNT=${#settings[@]}")
  for i in "${!settings[@]}"; do
    git_env_args+=(-e "GIT_CONFIG_KEY_${i}=${settings[$i]%%=*}" -e "GIT_CONFIG_VALUE_${i}=${settings[$i]#*=}")
  done
}

# Extra CA certificates from AGENT_BOX_CA_CERTS (host PEM files): bundle them in
# the relay for the entrypoint to add to the system trust store, and point the
# tools that ignore that store at it. Node only reads extra roots from
# NODE_EXTRA_CA_CERTS; SSL_CERT_FILE and REQUESTS_CA_BUNDLE get the full system
# bundle, which the entrypoint has updated by the time the payload starts.
# The relay dir is shared by every box on this state dir, so each launch writes
# its own bundle; another launch can then never delete it from a running box.
CAGE_CA_BUNDLE_FILE=""
cage_stage_ca_certs() {
  [[ -n "$RELAY_DIR" ]] || return 0
  local name="ca-certs-${CONTAINER_NAME}.pem" f n=0
  local bundle="${RELAY_DIR}/${name}"
  rm -f "$bundle"
  for f in "${AGENT_BOX_CA_CERTS[@]+"${AGENT_BOX_CA_CERTS[@]}"}"; do
    if grep -q -- '-----BEGIN CERTIFICATE-----' "$f" 2>/dev/null; then
      { cat "$f"; echo; } >> "$bundle"
      n=$((n + 1))
    else
      warn "AGENT_BOX_CA_CERTS: ${f} is not a readable PEM certificate; skipped"
    fi
  done
  [[ $n -gt 0 ]] || return 0
  if [[ ! -s "$bundle" ]]; then
    fault ca-bundle-write-failed "could not write ${bundle}"
    exit 1
  fi
  CAGE_CA_BUNDLE_FILE="$bundle"
  local in_box="${BOX_STATE_MOUNT}/.cage-relay/${name}" system=/etc/ssl/certs/ca-certificates.crt
  env_args+=(
    -e "CAGE_CA_BUNDLE=${in_box}"
    -e "NODE_EXTRA_CA_CERTS=${in_box}"
    -e "SSL_CERT_FILE=${system}"
    -e "REQUESTS_CA_BUNDLE=${system}"
  )
  log "trusting extra CA certs from ${n} file(s)"
}

# cage_mount_once <dir> [mode]: bind-mount <dir> at its host path unless the
# project mount already shows it or it is already mounted (Docker rejects
# duplicate mount points).
cage_mount_once() {
  local m
  [[ "$1" != "$PROJECT_DIR" && "$1" != "$PROJECT_DIR"/* ]] || return 0
  for m in "${override_mounts[@]+"${override_mounts[@]}"}"; do
    [[ "$m" != "${1}:${1}" && "$m" != "${1}:${1}:"* ]] || return 0
  done
  override_mounts+=(-v "${1}:${1}${2:+:$2}")
}

# cage_mount_link_targets <mode> <dir>...: bind-mount, at their host paths, the
# parent dirs of the symlinks directly inside each <dir>, so links that point
# outside the mounted tree (e.g. skills linked from a repo checkout) resolve.
cage_mount_link_targets() {
  local mode="$1" dir
  shift
  while IFS= read -r dir; do
    cage_mount_once "$dir" "$mode"
  done < <(
    find "$@" -maxdepth 1 -type l 2>/dev/null | while IFS= read -r link; do
      target=$(readlink "$link") || continue
      [[ "$target" == /* ]] || target="$(dirname "$link")/${target}"
      (cd "$(dirname "$target")" 2>/dev/null && pwd)
    done | sort -u
  )
}

# Shared agent config: ~/.agents (AGENTS.md, skills, style guides) read-only at
# its host path, plus the targets of its linked skills. The payload's merged AGENTS.md
# (global + project chain, staged in the relay) shadows ~/.agents/AGENTS.md
# read-only, so the box sees the merge and can never overwrite the host file.
# Workers get an empty skills dir, as with ~/.claude/skills.
cage_mount_agents() {
  local agents="${HOME}/.agents" merged="$RELAY_AGENTS"
  if [[ -d "$agents" ]]; then
    cage_mount_once "$agents" ro
    if [[ -n "${BOX_WORKER:-}" ]]; then
      [[ ! -d "${agents}/skills" ]] || override_mounts+=(--tmpfs "${agents}/skills")
    else
      cage_mount_link_targets ro "$agents" "${agents}/skills"
    fi
  fi
  # Without a host AGENTS.md, Docker would create an empty one on the host as the
  # mount point; the harness still reads the project's AGENTS.md natively.
  if [[ -s "$merged" ]] && { [[ ! -d "$agents" ]] || [[ -f "${agents}/AGENTS.md" ]]; }; then
    override_mounts+=(-v "${merged}:${agents}/AGENTS.md:ro")
  fi
}

# ---------------------------------------------------------------------------
# Colima helpers, used by cage_sync_back / box_sync_back.
_CID=""
# cage_cp_out <rel-under-state>: on colima pull the path out of the state volume
# through docker I/O; elsewhere the host already sees the bind-mounted state dir.
cage_cp_out() {
  [[ -n "$_CID" ]] || return 0
  docker cp "${_CID}:/_state/${1}" "${STATE_DIR}/${1}" 2>/dev/null || true
}

# cage_cp_out_since <rel>...: on colima pull out only the files under these state
# paths written since this run's flush stamped the VM (everything if the stamp is
# missing, e.g. the flush failed). Elsewhere the host already sees the state dir.
cage_cp_out_since() {
  [[ "${DOCKER_HOST:-}" == */.colima/* ]] || return 0
  # The VM's stamp visible on the host means the VM shares the state dir (a
  # virtiofs home mount): its writes are already here.
  [[ ! -e "${STATE_DIR}/${CAGE_RUN_STAMP}" ]] || return 0
  docker run --rm --entrypoint sh -v "${STATE_DIR}:/_state" "${CAGE_IMAGE}" -c '
    cd /_state || exit 1
    stamp=$1; shift
    if [ -f "$stamp" ]; then find "$@" -type f -newer "$stamp" -print0
    else find "$@" -type f -print0; fi 2>/dev/null | tar --null -T - -cf -
  ' sh "$CAGE_RUN_STAMP" "$@" 2>/dev/null | tar -xf - -C "${STATE_DIR}" 2>/dev/null || true
}

# cage_seed <host-root> <rel> [rsync-arg...]: copy <host-root>/<rel> (a file, a
# dir, or "." for the whole root) into STATE_DIR/<rel> and queue each file rsync
# actually copied for the colima flush; unchanged files are already in the VM.
# Pass -u for newer-wins, or -L --delete for an exact mirror.
cage_seed() {
  local root="$1" rel="$2" parent="" _f
  shift 2
  [[ -e "${root}/${rel}" ]] || return 0
  [[ "$rel" == . || "$rel" != */* ]] || parent="${rel%/*}/"
  local src="./${rel##*/}"
  [[ "$rel" != . ]] || src="./"
  mkdir -p "${STATE_DIR}/${parent}"
  while IFS= read -r _f; do
    [[ -z "$_f" || "$_f" == */ ]] || CAGE_FLUSH_PATHS+=("${parent}${_f}")
  done < <(cd "${root}/${parent}" && rsync -a --out-format='%n' "$@" "$src" "${STATE_DIR}/${parent}" 2>/dev/null)
}

# Flush host-written state into the colima VM through docker I/O so the VM sees
# fresh host files at mount time, and stamp the VM with this run's start (VM
# clock) for cage_cp_out_since. Only CAGE_FLUSH_PATHS (what box_stage seeded or
# wrote) plus the cage's own relay and brief go; everything else under the state
# dir is box-written and already in the VM. No-op off colima.
cage_flush_state_to_vm() {
  [[ "${DOCKER_HOST:-}" == */.colima/* ]] || return 0
  local -a _members=(.cage-relay "${CAGE_FLUSH_PATHS[@]+"${CAGE_FLUSH_PATHS[@]}"}") _present=()
  [[ "${BOX_BRIEF_FILE:-}" != "${STATE_DIR}/"* ]] || _members+=("${BOX_BRIEF_FILE#"${STATE_DIR}/"}")
  # tar aborts on a missing member, so drop paths that don't exist.
  local _m
  for _m in "${_members[@]}"; do [[ -e "${STATE_DIR}/${_m}" ]] && _present+=("$_m"); done
  [[ ${#_present[@]} -gt 0 ]] || return 0
  log "flushing state for colima (${#_present[@]} paths)..."
  # Members go via stdin: a first full seed can list more files than ARG_MAX.
  { printf '%s\n' "${_present[@]}" | tar --no-xattrs -cf - -C "${STATE_DIR}" -T - 2>/dev/null || true; } \
    | docker run --rm -i --entrypoint sh -v "${STATE_DIR}:/_state" "${CAGE_IMAGE}" -c '
        tar --no-same-owner -xf - -C /_state || exit 1
        mkdir -p /_state/.cage-stamps && touch "/_state/$1"
        find /_state/.cage-stamps -type f -mtime +7 -delete
      ' sh "$CAGE_RUN_STAMP" 2>/dev/null || true
}

_LAUNCHED=0
_SYNCED=0
cage_sync_back() {
  [[ "${_LAUNCHED:-0}" == 1 && "${_SYNCED:-0}" == 0 ]] || return 0
  _SYNCED=1
  set +euo pipefail
  # Never copy out from a container still writing to the state volume.
  if docker inspect "$CONTAINER_NAME" >/dev/null 2>&1; then
    docker stop -t 2 "$CONTAINER_NAME" >/dev/null 2>&1 || true
  fi
  _CID=""
  if [[ "${DOCKER_HOST:-}" == */.colima/* ]]; then
    _CID=$(docker create --entrypoint sleep -v "${STATE_DIR}:/_state:rw" "${CAGE_IMAGE}" 1 2>/dev/null)
  fi
  declare -F box_sync_back >/dev/null && box_sync_back
  [[ -n "$_CID" ]] && docker rm -f "$_CID" >/dev/null 2>&1 || true
}

cage_cleanup() {
  local pid
  for pid in "${_CAGE_RELAY_PIDS[@]+"${_CAGE_RELAY_PIDS[@]}"}"; do
    kill "$pid" 2>/dev/null || true
    wait "$pid" 2>/dev/null || true
  done
  [[ -n "$NAME_FILE" ]] && rm -f "$NAME_FILE"
  [[ -n "$CAGE_CA_BUNDLE_FILE" ]] && rm -f "$CAGE_CA_BUNDLE_FILE"
  [[ -n "$RELAY_AGENTS" ]] && rm -f "$RELAY_AGENTS"
  return 0
}

# ---------------------------------------------------------------------------
# Image build: cage-base first (from its own inputs), then the payload image.
cage_build_images() {
  local cage_df="${BOX_SRC_DIR}/Dockerfile.cage"
  local cage_entry="${BOX_SRC_DIR}/entrypoint-cage.sh"
  local probe="${BOX_SRC_DIR}/userns-probe.sh"
  local client="${BOX_SRC_DIR}/box-worker"
  local cage_marker="${HOME}/.claude-box/.built-cage"

  local need=0
  if ! docker image inspect "$CAGE_IMAGE" &>/dev/null; then need=1
  elif [[ "$cage_df" -nt "$cage_marker" || "$cage_entry" -nt "$cage_marker" \
        || "$probe" -nt "$cage_marker" || "$client" -nt "$cage_marker" ]]; then need=1; fi
  if [[ $need -eq 1 ]]; then
    log "building cage-base image..."
    if ! docker build -f "$cage_df" -t "$CAGE_IMAGE" "$BOX_SRC_DIR"; then
      fault image-missing "docker build failed for image '${CAGE_IMAGE}'"
      exit 125
    fi
    mkdir -p "$(dirname "$cage_marker")"; touch "$cage_marker"
  fi

  local marker="${HOME}/.claude-box/.built-${BOX_LABEL}"
  need=0
  if ! docker image inspect "$BOX_IMAGE" &>/dev/null; then need=1
  elif [[ "${FORCE_PAYLOAD_BUILD:-0}" -eq 1 ]]; then need=1
  elif [[ "$BOX_DOCKERFILE" -nt "$marker" || "$cage_marker" -nt "$marker" ]]; then need=1
  else
    # Extra build inputs the payload Dockerfile COPYs (payload-init, theme, ...):
    # a change to any must force a rebuild too, since the Dockerfile itself is
    # unchanged. BOX_BUILD_INPUTS is a wrapper-set array of absolute paths.
    local _in
    for _in in "${BOX_BUILD_INPUTS[@]+"${BOX_BUILD_INPUTS[@]}"}"; do
      [[ "$_in" -nt "$marker" ]] && { need=1; break; }
    done
  fi
  if [[ $need -eq 1 ]]; then
    # BOX_BUILD_ARGS (wrapper-set "KEY=VALUE" entries) become --build-arg pairs, so
    # a box can pin its harness version and bust the relevant layer on upgrade.
    local _bargs=() _ba
    for _ba in "${BOX_BUILD_ARGS[@]+"${BOX_BUILD_ARGS[@]}"}"; do _bargs+=(--build-arg "$_ba"); done
    log "building ${BOX_LABEL} image..."
    if ! docker build -f "$BOX_DOCKERFILE" "${_bargs[@]+"${_bargs[@]}"}" -t "$BOX_IMAGE" "$BOX_SRC_DIR"; then
      fault image-missing "docker build failed for image '${BOX_IMAGE}'"
      exit 125
    fi
    mkdir -p "$(dirname "$marker")"; touch "$marker"
  fi

  if ! docker image inspect "$BOX_IMAGE" >/dev/null 2>&1; then
    fault image-missing "image '${BOX_IMAGE}' is not present (build it or check the docker daemon)"
    exit 125
  fi
}

# ---------------------------------------------------------------------------
# Herdr agent hint. Herdr works out which harness owns a pane from the foreground
# process's environment as it stood at exec time, so exporting here would be
# invisible to it: re-exec once with the variable already in place, which also
# puts it on `docker run` and everything below. Kinds are listed at
# https://herdr.dev/docs/agents/.
cage_herdr_hint() {
  [[ -n "${BOX_HERDR_AGENT:-}" && -z "${HERDR_AGENT:-}" ]] || return 0
  export HERDR_AGENT="$BOX_HERDR_AGENT"
  if [[ -x "$0" ]]; then
    exec "$0" "$@"
  fi
}

# ---------------------------------------------------------------------------
# Main entry.
cage_run() {
  cage_herdr_hint "$@"
  cage_parse_args "$@"
  set -- "${_passthrough[@]+"${_passthrough[@]}"}"

  if [[ -n "$BOX_NAME" && ! "$BOX_NAME" =~ ^[a-zA-Z0-9][a-zA-Z0-9_.-]*$ ]]; then
    printf '[%s] --name: invalid container name (allowed: [a-zA-Z0-9][a-zA-Z0-9_.-]*)\n' "$BOX_LABEL" >&2
    exit 1
  fi

  # Plain assignment: inside a function an unqualified assignment is global,
  # which is what we want, and it stays bash-3.2-safe (no `declare -g`).
  HARNESS_ARGS=("$@")
  local -a PAYLOAD_CMD

  if [[ $CLEAN_HOME == 1 && ( $UPGRADE == 1 || $WORKERS == 1 || -n "${BOX_WORKER:-}" || -n "$IMAGE_OVERRIDE" || -n "$NAME_FILE" ) ]]; then
    warn "--clean-home cannot upgrade, start workers or use image or name-file overrides"
    exit 1
  fi
  mkdir -p "${HOME}/.claude-box"
  UPDATE_CHECK_FILE="${HOME}/.claude-box/.last-update-check-${BOX_LABEL}"
  UPDATE_AVAILABLE_FILE="${HOME}/.claude-box/.update-available-${BOX_LABEL}"

  if [[ $UPGRADE -eq 1 ]]; then
    log "upgrading ${BOX_LABEL} at ${BOX_SRC_DIR}..."
    git -C "$BOX_SRC_DIR" pull --ff-only || exit $?
    # Refresh the harness itself (box-specific, e.g. pin the latest claude-code)
    # and rebuild the images so the new version is baked in, not just the repo.
    declare -F box_upgrade >/dev/null && box_upgrade
    cage_build_images
    rm -f "$UPDATE_AVAILABLE_FILE"; touch "$UPDATE_CHECK_FILE"; exit 0
  fi
  [[ -e "$UPDATE_AVAILABLE_FILE" ]] && log "update available — run '${BOX_LABEL} --upgrade' to pull latest"
  if [[ $CLEAN_HOME == 0 ]] && { [[ ! -f "$UPDATE_CHECK_FILE" ]] || [[ -z "$(find "$UPDATE_CHECK_FILE" -mtime -1 2>/dev/null)" ]]; }; then
    _cage_check_update_bg
  fi

  PROJECT_DIR="$(pwd)"
  local home_real project_real
  home_real="$(cd -P "$HOME" && pwd -P)"
  project_real="$(pwd -P)"
  if [[ "$project_real" == / || "$project_real" == "$home_real" || "$home_real" == "$project_real"/* ]]; then
    printf '[%s] refusing to launch from %s\n' "$BOX_LABEL" "$PROJECT_DIR" >&2
    printf '[%s] this would bind-mount your entire home directory (%s) into the box.\n' "$BOX_LABEL" "$home_real" >&2
    printf '[%s] cd into a specific project directory and run %s from there.\n' "$BOX_LABEL" "$BOX_LABEL" >&2
    exit 1
  fi

  cage_build_images

  CONTAINER_NAME="${BOX_NAME:-${BOX_LABEL}-$(basename "$PROJECT_DIR")-$$}"
  if [[ $CLEAN_HOME == 1 ]]; then
    cage_prepare_clean_home
  else
    cage_prepare_shared_home
  fi
  cage_launch
}

cage_prepare_clean_home() {
  # Nothing sourced from the workspace and no host session state in either direction.
  local config var exec_var="${BOX_ENV_PREFIX}_EXEC"
  unset AGENT_BOX_EXTRA_VARS AGENT_BOX_EXTRA_MOUNTS
  AGENT_BOX_EXTRA_RUN_ARGS=(--network=none)
  if [[ -n "$CLEAN_CONFIG" ]]; then
    [[ "$CLEAN_CONFIG" = /* && -f "$CLEAN_CONFIG" && -O "$CLEAN_CONFIG" && ! -L "$CLEAN_CONFIG" ]] ||
      { warn "use an absolute, owned regular file for --clean-home"; exit 1; }
    config="$(cd -P "$(dirname "$CLEAN_CONFIG")" && pwd)/$(basename "$CLEAN_CONFIG")"
    [[ "$config" != "$(pwd -P)/"* ]] || { warn "keep the launcher configuration outside the project"; exit 1; }
    # shellcheck disable=SC1090
    source "$config"
  fi

  ENGINE_MODE="${ENGINE_MODE:-none}"
  case "$ENGINE_MODE" in
    rootless|none) ;;
    *) warn "--clean-home supports only rootless or none"; exit 1 ;;
  esac
  cage_resolve_engine
  BOX_STATE_MOUNT=""
  state_args=()
  git_env_args=()
  override_mounts=()
  BOX_RUN_ARGS=(--cap-drop NET_RAW)
  env_args=()
  for var in TERM COLORFGBG "${AGENT_BOX_EXTRA_VARS[@]+"${AGENT_BOX_EXTRA_VARS[@]}"}"; do
    [[ -z "${!var:-}" ]] || env_args+=(-e "${var}=${!var}")
  done
  for var in "${AGENT_BOX_EXTRA_MOUNTS[@]+"${AGENT_BOX_EXTRA_MOUNTS[@]}"}"; do
    override_mounts+=(-v "$var")
  done
  if [[ -n "${!exec_var:-}" ]]; then
    PAYLOAD_CMD=("${HARNESS_ARGS[@]}")
  else
    PAYLOAD_CMD=("${BOX_PAYLOAD_CMD[@]}" "${HARNESS_ARGS[@]+"${HARNESS_ARGS[@]}"}")
  fi
}

cage_prepare_shared_home() {
  STATE_DIR="$BOX_STATE_DIR"
  mkdir -p "$STATE_DIR"
  # 777 lets the in-box user (any uid) write to the state volume. Tolerate a
  # failure: after a prior run the entrypoint's chown can leave the dir owned by
  # a subuid the host user can't chmod (rootless-engine uid mapping) — it stays
  # writable regardless, so this is not worth aborting the launch for.
  chmod 777 "$STATE_DIR" 2>/dev/null || true

  state_args=(-v "${STATE_DIR}:${BOX_STATE_MOUNT}")
  # Per-container, so concurrent boxes on one state dir don't move each other's.
  CAGE_RUN_STAMP=".cage-stamps/${CONTAINER_NAME}"

  trap 'cage_sync_back; cage_cleanup' EXIT
  trap 'exit' INT TERM HUP

  # Per-project overrides. A shared .env.agent-box applies to every box (one file
  # for keys/config common to claude/codex/pi/...); the per-label .env.<label> is
  # sourced after, so a box-specific value wins over the shared one on conflict.
  # A worker's model and endpoint come only from its spawn, so an orchestrator on
  # a local endpoint can still open a subscription worker in the same project.
  local _ef _v _spawn_env=()
  local _spawn_vars=(ANTHROPIC_MODEL ANTHROPIC_SMALL_FAST_MODEL ANTHROPIC_BASE_URL ANTHROPIC_AUTH_TOKEN)
  if [[ -n "${BOX_WORKER:-}" ]]; then
    for _v in "${_spawn_vars[@]}"; do
      [[ -n "${!_v+x}" ]] && _spawn_env+=("${_v}=${!_v}")
    done
  fi
  for _ef in "${PROJECT_DIR}/.env.agent-box" "${PROJECT_DIR}/.env.${BOX_LABEL}"; do
    if [[ -f "$_ef" ]]; then
      set -a; # shellcheck disable=SC1090
      source "$_ef"; set +a
    fi
  done
  if [[ -n "${BOX_WORKER:-}" ]]; then
    unset "${_spawn_vars[@]}"
    for _v in "${_spawn_env[@]+"${_spawn_env[@]}"}"; do export "$_v"; done
  fi

  cage_resolve_history

  # Optional payload image override: run a project-built image instead of the
  # default box image, so a project can bake its own deps (a JDK, custom tooling)
  # into an image FROM ${BOX_IMAGE}. --image wins over ${PREFIX}_IMAGE (settable in
  # .env.<label>). This repo owns only the launch; building and rebuilding the
  # image is the project's job, and it MUST descend FROM ${BOX_IMAGE} so the cage
  # entrypoint and env contract still hold.
  local _img_var="${BOX_ENV_PREFIX}_IMAGE" _img="${IMAGE_OVERRIDE:-}"
  [[ -n "$_img" ]] || _img="${!_img_var:-}"
  if [[ -n "$_img" && "$_img" != "$BOX_IMAGE" ]]; then
    if ! docker image inspect "$_img" >/dev/null 2>&1; then
      fault image-missing "image override '${_img}' not found; build it FROM ${BOX_IMAGE} first (this repo does not build project images)"
      exit 125
    fi
    log "using project image '${_img}' (override; must descend FROM ${BOX_IMAGE})"
    BOX_IMAGE="$_img"
  fi

  cage_resolve_engine
  cage_sweep_engine_volumes

  # Env forwarding: generic base + the payload's extras + the wrapper's
  # ${PREFIX}_EXTRA_VARS. TERM/COLORFGBG only when set (never synthesize).
  local extra_vars_name="${BOX_ENV_PREFIX}_EXTRA_VARS"
  local FORWARD_VARS
  FORWARD_VARS=(
    GITHUB_TOKEN GITHUB_PERSONAL_ACCESS_TOKEN TERM COLORFGBG
    ANTHROPIC_MODEL ANTHROPIC_SMALL_FAST_MODEL ANTHROPIC_BASE_URL ANTHROPIC_AUTH_TOKEN
    BOX_WORKER
    "${BOX_FORWARD_VARS[@]+"${BOX_FORWARD_VARS[@]}"}"
    "${AGENT_BOX_EXTRA_VARS[@]+"${AGENT_BOX_EXTRA_VARS[@]}"}"
  )
  # Append the array named by $extra_vars_name (dynamic name). bash 3.2 has no
  # namerefs, so indirect via eval, guarded so an unset var is a no-op under set -u.
  if eval "[ -n \"\${${extra_vars_name}[*]+x}\" ]" 2>/dev/null; then
    eval "FORWARD_VARS+=( \"\${${extra_vars_name}[@]}\" )"
  fi
  env_args=()
  local var
  for var in "${FORWARD_VARS[@]}"; do
    [[ -n "${!var:-}" ]] && env_args+=(-e "${var}=${!var}")
  done
  # ${PREFIX}_DEBUG -> generic CAGE_DEBUG the entrypoint reads.
  local dbg_var="${BOX_ENV_PREFIX}_DEBUG"
  [[ -n "${!dbg_var:-}" ]] && env_args+=(-e "CAGE_DEBUG=1")

  # ${PREFIX}_EXEC: run the passthrough args as a bare command instead of the
  # payload (the generic form of the old CLAUDE_BOX_EXEC acceptance hook).
  local exec_var="${BOX_ENV_PREFIX}_EXEC"
  # BOX_PAYLOAD_CMD is the base harness argv (e.g. `claude --dangerously-skip-
  # permissions`); the cage appends the user's passthrough args. The exec hook
  # replaces the whole command with the bare passthrough args.
  if [[ -n "${!exec_var:-}" ]]; then
    PAYLOAD_CMD=("${HARNESS_ARGS[@]+"${HARNESS_ARGS[@]}"}")
    log "exec hook (${exec_var}): running passthrough args as the in-box command"
  else
    declare -F box_prepare_payload >/dev/null && box_prepare_payload
    PAYLOAD_CMD=("${BOX_PAYLOAD_CMD[@]}" "${HARNESS_ARGS[@]+"${HARNESS_ARGS[@]}"}")
  fi

  # gh token so `gh` works in-box without re-auth.
  if [[ -z "${GH_TOKEN:-}" ]]; then
    log "fetching gh auth token..."
    GH_TOKEN=$(gh auth token 2>/dev/null) && env_args+=(-e "GH_TOKEN=${GH_TOKEN}") || true
  fi

  override_mounts=()
  CAGE_FLUSH_PATHS=()
  cage_setup_ssh
  cage_setup_workers
  cage_stage_relay
  cage_mount_gitconfig
  cage_stage_ca_certs

  # Share XDG cache and ~/.local/bin across boxes (generic).
  mkdir -p "${HOME}/.cache"; override_mounts+=(-v "${HOME}/.cache:${HOME}/.cache")
  mkdir -p "${HOME}/.local/bin"; override_mounts+=(-v "${HOME}/.local/bin:${HOME}/.local/bin")

  PROJECT_SLUG="${PROJECT_DIR//\//-}"

  # Per-project extra mounts from ${PREFIX}_EXTRA_MOUNTS (dynamic name; indirect
  # via eval for bash 3.2, guarded so an unset var is a no-op under set -u).
  local extra_mounts_name="${BOX_ENV_PREFIX}_EXTRA_MOUNTS"
  local spec
  if eval "[ -n \"\${${extra_mounts_name}[*]+x}\" ]" 2>/dev/null; then
    eval "for spec in \"\${${extra_mounts_name}[@]}\"; do override_mounts+=( -v \"\$spec\" ); done"
  fi
  # Shared, label-agnostic mounts from .env.agent-box (fixed name, no eval needed).
  local _mspec
  for _mspec in "${AGENT_BOX_EXTRA_MOUNTS[@]+"${AGENT_BOX_EXTRA_MOUNTS[@]}"}"; do
    override_mounts+=(-v "$_mspec")
  done

  # Payload staging: its own mounts, relay files (AGENTS.md), state seeding.
  declare -F box_stage >/dev/null && box_stage

  # Orchestrator brief: each box points BOX_BRIEF_FILE at its harness's native
  # global instructions (claude CLAUDE.md, codex/pi AGENTS.md). Managed between
  # markers, so it clears itself when workers are off and never clobbers content.
  [[ -n "${BOX_BRIEF_FILE:-}" ]] && cage_inject_brief "$BOX_BRIEF_FILE"

  cage_mount_agents
  cage_flush_state_to_vm
}

cage_launch() {
  # Terminal title.
  [[ -t 2 ]] && printf '\e]0;%s: %s\a' "$BOX_LABEL" "$(basename "$PROJECT_DIR")" >&2

  TTY_FLAGS=()
  if [[ -t 0 || -p /dev/stdin || -f /dev/stdin || -S /dev/stdin ]]; then TTY_FLAGS+=(-i); fi
  if [[ -t 1 && -t 2 ]]; then TTY_FLAGS+=(-t); fi

  log "starting container..."
  _LAUNCHED=1
  local rc=0

  if [[ -n "$NAME_FILE" ]]; then
    printf '%s\n' "$CONTAINER_NAME" > "$NAME_FILE" || warn "--name-file: could not write ${NAME_FILE}"
  fi

  docker run --rm ${TTY_FLAGS[@]+"${TTY_FLAGS[@]}"} \
    --name "$CONTAINER_NAME" \
    ${BOX_RUN_ARGS[@]+"${BOX_RUN_ARGS[@]}"} \
    ${AGENT_BOX_EXTRA_RUN_ARGS[@]+"${AGENT_BOX_EXTRA_RUN_ARGS[@]}"} \
    -e "HOST_UID=$(id -u)" \
    -e "HOST_GID=$(id -g)" \
    -e "HOME=${HOME}" \
    -e "CAGE_STATE_MOUNT=${BOX_STATE_MOUNT}" \
    ${git_env_args[@]+"${git_env_args[@]}"} \
    -v "${PROJECT_DIR}:${PROJECT_DIR}" \
    ${state_args[@]+"${state_args[@]}"} \
    ${override_mounts[@]+"${override_mounts[@]}"} \
    ${engine_args[@]+"${engine_args[@]}"} \
    ${env_args[@]+"${env_args[@]}"} \
    -w "${PROJECT_DIR}" \
    "$BOX_IMAGE" \
    "${PAYLOAD_CMD[@]}" || rc=$?

  case "$rc" in
    125) fault engine-start-failed "docker could not create/start the container (check --engine posture and host runtime)"; rc=126 ;;
    126|127) fault harness-not-executable "the container could not exec the harness (not found or not executable)"; rc=127 ;;
  esac
  exit "$rc"
}
