#!/usr/bin/env bash
set -euo pipefail

DEFAULT_HPC_HOST="bgsv-hpc-2.local"
DEFAULT_HPC_USER="hpc-2"
DEFAULT_HPC_PORT="22"

usage() {
  cat <<'USAGE'
Usage: start_all_services.sh [options]

Options:
  --with-dev             Include docker-compose.dev.yml overlay (development ports).
  --with-multitenant     Include docker-compose.multitenant-dev.yml overlay.
  --pull                 Run docker compose pull before starting services.
  --check-hpc            Check connectivity to the HPC farm after services start.
  --hpc-host HOST        HPC host to check (default: bgsv-hpc-2.local or ONYX_HPC_HOST).
  --hpc-user USER        HPC user for SSH handshake (default: hpc-2 or ONYX_HPC_USER).
  --hpc-port PORT        HPC TCP port to probe (default: 22 or ONYX_HPC_PORT).
  --verbose              Print detailed progress information.
  -h, --help             Show this help message and exit.

Environment variables:
  ONYX_HPC_HOST          Overrides default HPC host.
  ONYX_HPC_USER          Overrides default HPC user.
  ONYX_HPC_PORT          Overrides default HPC port.
  ONYX_HPC_PASSWORD      Optional password for automated SSH handshake.
  HOST_PORT              Overrides UI port (also read from deployment/docker_compose/.env).
USAGE
}

log() {
  printf '%s\n' "$1"
}

warn() {
  printf 'warning: %s\n' "$1" >&2
}

error() {
  printf 'error: %s\n' "$1" >&2
}

read_env_value() {
  local file="$1"
  local key="$2"
  local value=""

  if [[ -f "$file" ]]; then
    value="$(sed -n -E "s/^[[:space:]]*${key}=([^#]*).*/\\1/p" "$file" | tail -n 1 | tr -d '\r' | xargs)"
  fi

  printf '%s' "$value"
}

check_tcp_connectivity() {
  local host="$1"
  local port="$2"

  if command -v nc >/dev/null 2>&1; then
    nc -z -w5 "$host" "$port"
    return $?
  fi

  if command -v timeout >/dev/null 2>&1; then
    timeout 5 bash -c "</dev/tcp/${host}/${port}" >/dev/null 2>&1
    return $?
  fi

  bash -c "</dev/tcp/${host}/${port}" >/dev/null 2>&1
}

check_hpc_connection() {
  local host="$1"
  local user="$2"
  local port="$3"
  local verbose="$4"

  log "Checking connectivity to HPC endpoint ${host}:${port} ..."
  if check_tcp_connectivity "$host" "$port"; then
    log "TCP connectivity to ${host}:${port} verified."
  else
    error "Unable to reach ${host}:${port}."
    return 2
  fi

  if [[ -n "$user" ]] && command -v ssh >/dev/null 2>&1; then
    local target="${user}@${host}"
    [[ "$verbose" == true ]] && log "Preparing SSH options for ${target}."
    log "Attempting SSH handshake with ${target} ..."

    local ssh_opts=(
      -q
      -o StrictHostKeyChecking=accept-new
      -o PreferredAuthentications=password,keyboard-interactive,publickey
      -o ConnectTimeout=5
      -p "$port"
    )

    if command -v sshpass >/dev/null 2>&1; then
      local password="${ONYX_HPC_PASSWORD:-}"
      if [[ -z "$password" ]]; then
        read -sr -p "Enter password for ${target}: " password
        printf '\n'
      fi

      if sshpass -p "$password" ssh "${ssh_opts[@]}" "$target" "exit 0"; then
        log "SSH connectivity to ${target} verified."
      else
        warn "SSH handshake to ${target} failed. Verify credentials or network access."
        return 3
      fi
      unset password
    else
      warn "sshpass not available; falling back to interactive ssh. Enter password if prompted."
      if ssh "${ssh_opts[@]}" "$target" "exit 0"; then
        log "SSH connectivity to ${target} verified."
      else
        warn "SSH handshake to ${target} failed. Verify credentials or network access."
        return 3
      fi
    fi
  elif [[ -n "$user" ]]; then
    warn "ssh command not available; skipping SSH handshake."
  fi
}

main() {
  local script_dir
  script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
  local compose_dir="${script_dir}/deployment/docker_compose"
  if [[ ! -d "$compose_dir" ]]; then
    error "Expected directory ${compose_dir} not found. Run this script from the repo root."
    exit 1
  fi

  local compose_files=("${compose_dir}/docker-compose.yml")
  local run_pull=false
  local check_hpc=false
  local verbose=false
  local hpc_host="${ONYX_HPC_HOST:-$DEFAULT_HPC_HOST}"
  local hpc_user="${ONYX_HPC_USER:-$DEFAULT_HPC_USER}"
  local hpc_port="${ONYX_HPC_PORT:-$DEFAULT_HPC_PORT}"

  while [[ $# -gt 0 ]]; do
    case "$1" in
      --with-dev)
        compose_files+=("${compose_dir}/docker-compose.dev.yml")
        shift
        ;;
      --with-multitenant)
        compose_files+=("${compose_dir}/docker-compose.multitenant-dev.yml")
        shift
        ;;
      --pull)
        run_pull=true
        shift
        ;;
      --check-hpc)
        check_hpc=true
        shift
        ;;
      --hpc-host)
        if [[ $# -lt 2 ]]; then
          error "--hpc-host requires a value."
          exit 1
        fi
        hpc_host="$2"
        shift 2
        ;;
      --hpc-user)
        if [[ $# -lt 2 ]]; then
          error "--hpc-user requires a value."
          exit 1
        fi
        hpc_user="$2"
        shift 2
        ;;
      --hpc-port)
        if [[ $# -lt 2 ]]; then
          error "--hpc-port requires a value."
          exit 1
        fi
        hpc_port="$2"
        shift 2
        ;;
      --verbose)
        verbose=true
        shift
        ;;
      -h|--help)
        usage
        exit 0
        ;;
      *)
        error "Unknown option: $1"
        usage >&2
        exit 1
        ;;
    esac
  done

  if [[ -z "$hpc_port" ]]; then
    hpc_port="$DEFAULT_HPC_PORT"
  fi

  if [[ ! "$hpc_port" =~ ^[0-9]+$ ]]; then
    error "HPC port must be numeric."
    exit 1
  fi

  if ! command -v docker >/dev/null 2>&1; then
    error "docker command not found in PATH."
    exit 1
  fi

  local -a docker_compose_cmd
  if docker compose version >/dev/null 2>&1; then
    docker_compose_cmd=(docker compose)
  elif command -v docker-compose >/dev/null 2>&1; then
    docker_compose_cmd=(docker-compose)
  else
    error "docker compose CLI is not available. Install Docker Compose v2."
    exit 1
  fi

  local compose_file
  for compose_file in "${compose_files[@]}"; do
    if [[ ! -f "$compose_file" ]]; then
      error "Compose file not found: $compose_file"
      exit 1
    fi
  done

  if [[ ! -f "${compose_dir}/.env" ]]; then
    warn "${compose_dir}/.env not found. Default values from compose files will be used."
  fi

  local -a compose_args=()
  for compose_file in "${compose_files[@]}"; do
    compose_args+=(-f "$compose_file")
  done

  if [[ "$verbose" == true ]]; then
    log "Using compose files: ${compose_args[*]}"
    log "Docker Compose command: ${docker_compose_cmd[*]}"
  fi

  if [[ "$run_pull" == true ]]; then
    log "Pulling Docker images ..."
    [[ "$verbose" == true ]] && log "Running: ${docker_compose_cmd[*]} ${compose_args[*]} pull"
    "${docker_compose_cmd[@]}" "${compose_args[@]}" pull
  fi

  log "Starting Onyx services ..."
  [[ "$verbose" == true ]] && log "Running: ${docker_compose_cmd[*]} ${compose_args[*]} up -d --remove-orphans"
  "${docker_compose_cmd[@]}" "${compose_args[@]}" up -d --remove-orphans
  log "Onyx services are up."

  local host_port_override="${HOST_PORT:-}"
  local host_port="${host_port_override:-}"
  if [[ -z "$host_port" ]]; then
    host_port="$(read_env_value "${compose_dir}/.env" "HOST_PORT")"
  fi
  if [[ -z "$host_port" ]]; then
    host_port="3000"
  fi

  if [[ "$verbose" == true ]]; then
    log "Determined UI port: ${host_port}"
  fi

  log "Access the Onyx web UI at http://localhost:${host_port}"
  log "If nginx also exposes port 80, http://localhost may work as well."

  if [[ "$check_hpc" == true ]]; then
    if [[ -z "$hpc_host" ]]; then
      error "HPC host is required when --check-hpc is used. Provide --hpc-host or set ONYX_HPC_HOST."
      exit 1
    fi

    if ! check_hpc_connection "$hpc_host" "$hpc_user" "$hpc_port" "$verbose"; then
      exit 2
    fi
  fi

  log "All tasks completed."
}

main "$@"
