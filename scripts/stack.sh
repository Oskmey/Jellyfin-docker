#!/usr/bin/env bash
# Single entrypoint for the media stack helpers:
#   setup, doctor, security-check, backup, restore
# Run `scripts/stack.sh help` for usage. Sourcing this file only defines the
# helpers, so tests can exercise them without running a command.
set -Eeuo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
ENV_FILE="${REPO_ROOT}/.env"

# ---------------------------------------------------------------------------
# Logging
# ---------------------------------------------------------------------------

CURRENT_STEP="startup"
WARNINGS=0
FAILURES=0

set_colors() {
  if [[ "$1" -eq 1 ]]; then
    C_RESET='\033[0m'
    C_BOLD='\033[1m'
    C_DIM='\033[2m'
    C_RED='\033[31m'
    C_GREEN='\033[32m'
    C_YELLOW='\033[33m'
    C_BLUE='\033[34m'
    C_CYAN='\033[36m'
  else
    C_RESET=''
    C_BOLD=''
    C_DIM=''
    C_RED=''
    C_GREEN=''
    C_YELLOW=''
    C_BLUE=''
    C_CYAN=''
  fi
}

# Colour only on a terminal, and never when NO_COLOR is set (no-color.org).
if [[ -t 1 && -z "${NO_COLOR:-}" ]]; then
  set_colors 1
else
  set_colors 0
fi

log_step() {
  CURRENT_STEP="$*"
  printf "\n"
  printf "%b\n" "${C_BOLD}${C_CYAN}==> ${CURRENT_STEP}${C_RESET}"
}

log_info() {
  printf "%b %s\n" "${C_BLUE}[INFO]${C_RESET}" "$*"
}

log_ok() {
  printf "%b %s\n" "${C_GREEN}[ OK ]${C_RESET}" "$*"
}

log_skip() {
  printf "%b %s\n" "${C_DIM}[SKIP]${C_RESET}" "$*"
}

# Keep warnings separate from command output.
log_warn() {
  WARNINGS=$((WARNINGS + 1))
  printf "%b %s\n" "${C_YELLOW}[WARN]${C_RESET}" "$*" >&2
}

log_err() {
  printf "%b %s\n" "${C_RED}[ERR ]${C_RESET}" "$*" >&2
}

fail() {
  FAILURES=$((FAILURES + 1))
  log_err "$*"
  exit 1
}

# ---------------------------------------------------------------------------
# Shared helpers: Docker detection, env loading, and validation
# ---------------------------------------------------------------------------

DOCKER_BIN="${DOCKER_BIN:-}"
COMPOSE_CMD=()
COMPOSE_CMD_DISPLAY=""
REQUIRED_ENV_KEYS=(
  COMMON_PATH TZ PUID PGID WIREGUARD_ADDRESSES WIREGUARD_PRIVATE_KEY
)
CONFIG_DIRS=(
  Jellyfin/Config Jellyseerr/Config Sonarr/Config Radarr/Config
  Prowlarr/Config Bazarr/Config Qbittorrent/Config
)
MEDIA_DIRS=(Data/downloads Data/tvshows Data/movies)
STACK_DIRS=("${CONFIG_DIRS[@]}" "${MEDIA_DIRS[@]}" Jellyfin/Cache)
TERRAMASTER_DOCKER_BIN="/Volume1/@apps/DockerEngine/dockerd/bin/docker"

# Paths in .env are relative to the repository. CLI arguments use the caller's
# working directory, even when the script is invoked from another directory.
resolve_path() {
  local value="$1" base="${2:-$REPO_ROOT}"
  if [[ "${value}" == /* ]]; then
    printf '%s' "${value}"
  else
    printf '%s' "${base}/${value}"
  fi
}

resolve_cli_path() {
  resolve_path "$1" "${PWD}"
}

require_arg_value() {
  local option="$1"
  local count="$2"
  [[ "${count}" -ge 2 ]] || fail "${option} requires a value."
}

resolve_docker_bin() {
  if [[ -n "${DOCKER_BIN:-}" ]]; then
    [[ -x "${DOCKER_BIN}" ]] || fail "DOCKER_BIN is not executable: ${DOCKER_BIN}"
    return 0
  fi

  if command -v docker >/dev/null 2>&1; then
    DOCKER_BIN="$(command -v docker)"
    return 0
  fi

  if [[ -x "${TERRAMASTER_DOCKER_BIN}" ]]; then
    DOCKER_BIN="${TERRAMASTER_DOCKER_BIN}"
    return 0
  fi

  return 1
}

detect_compose_command() {
  if [[ -n "${DOCKER_COMPOSE_BIN:-}" ]]; then
    [[ -x "${DOCKER_COMPOSE_BIN}" ]] || fail "DOCKER_COMPOSE_BIN is not executable: ${DOCKER_COMPOSE_BIN}"
    COMPOSE_CMD=("${DOCKER_COMPOSE_BIN}")
  elif resolve_docker_bin && "${DOCKER_BIN}" compose version >/dev/null 2>&1; then
    COMPOSE_CMD=("${DOCKER_BIN}" compose)
  elif command -v docker-compose >/dev/null 2>&1; then
    COMPOSE_CMD=("$(command -v docker-compose)")
  elif [[ -n "${DOCKER_BIN}" && -x "$(dirname "${DOCKER_BIN}")/docker-compose" ]]; then
    COMPOSE_CMD=("$(dirname "${DOCKER_BIN}")/docker-compose")
  else
    fail "Docker Compose is not available. Set DOCKER_COMPOSE_BIN, or install docker compose/docker-compose."
  fi
  COMPOSE_CMD_DISPLAY="${COMPOSE_CMD[*]}"
}

run_compose() {
  (
    cd "${REPO_ROOT}" || exit
    "${COMPOSE_CMD[@]}" --env-file "${ENV_FILE}" "$@"
  )
}

validate_compose() {
  [[ -f "${REPO_ROOT}/gluetun/control.toml" ]] || fail "Missing gluetun/control.toml. Restore the control policy from Git."
  run_compose config >/dev/null || fail "Docker Compose configuration validation failed."
  log_ok "Compose config validates (${COMPOSE_CMD_DISPLAY})."
}

env_file_has_crlf() {
  # Here and in the normalization below, only a CR at line end is a CRLF.
  LC_ALL=C grep -q $'\r$' "$1"
}

normalize_env_file_line_endings() {
  local env_path="$1"
  local tmp_file

  tmp_file="$(mktemp "${env_path}.tmp.XXXXXX")" || fail "Failed to create temp file for ${env_path}."
  if ! sed 's/\r$//' "${env_path}" > "${tmp_file}"; then
    rm -f "${tmp_file}"
    fail "Failed to normalize line endings in ${env_path}."
  fi
  if ! mv "${tmp_file}" "${env_path}"; then
    rm -f "${tmp_file}"
    fail "Failed to replace ${env_path} after line ending normalization."
  fi

  log_warn "Detected Windows line endings in ${env_path}; converted to Unix LF."
}

env_file_permissions_are_restricted() {
  local env_path="$1"
  local mode

  [[ -f "${env_path}" ]] || return 0
  case "$(uname -s 2>/dev/null)" in
    MINGW*|MSYS*|CYGWIN*) return 0 ;;
  esac

  mode="$(stat -c '%a' "${env_path}" 2>/dev/null || true)"
  [[ -n "${mode}" ]] || return 0
  [[ "${mode}" == "600" ]]
}

ensure_env_file_permissions() {
  local env_path="$1"

  [[ -f "${env_path}" ]] || return 0
  chmod 600 "${env_path}" 2>/dev/null || log_warn "Failed to restrict permissions on ${env_path}; secure it manually."
}

# Repairs line endings and permissions when fix is 1; otherwise only warns.
prepare_env_file() {
  local env_path="$1"
  local fix="$2"

  [[ -f "${env_path}" ]] || fail "Missing env file: ${env_path}"
  if env_file_has_crlf "${env_path}"; then
    if [[ "${fix}" -eq 1 ]]; then
      normalize_env_file_line_endings "${env_path}"
    else
      log_warn "Detected Windows line endings in ${env_path}; rerun with --fix-env to convert to Unix LF."
    fi
  fi

  if ! env_file_permissions_are_restricted "${env_path}"; then
    if [[ "${fix}" -eq 1 ]]; then
      ensure_env_file_permissions "${env_path}"
    else
      log_warn "${env_path} permissions are broader than 600; rerun with --fix-env to tighten them when supported."
    fi
  fi
}

load_env_file() {
  local env_path="$1"

  [[ -f "${env_path}" ]] || fail "Missing env file: ${env_path}"
  set -a
  # shellcheck disable=SC1090
  source "${env_path}"
  set +a
}

# A CR in COMMON_PATH could select the wrong source or restore destination.
load_archive_env() {
  [[ -f "${ENV_FILE}" ]] || fail "Missing env file: ${ENV_FILE}"
  ! env_file_has_crlf "${ENV_FILE}" || fail "${ENV_FILE} has Windows line endings. Run scripts/stack.sh doctor --fix-env first."
  load_env_file "${ENV_FILE}"
  [[ -n "${COMMON_PATH:-}" ]] || fail "COMMON_PATH is missing in ${ENV_FILE}"
  COMMON_PATH="$(resolve_path "${COMMON_PATH}")"
  [[ -d "${COMMON_PATH}" ]] || fail "COMMON_PATH does not exist: ${COMMON_PATH}"
}

render_group_gid() {
  if command -v getent >/dev/null 2>&1; then
    getent group render | awk -F: '{print $3}' || true
  fi
}

detect_render_gid() {
  local named_gid
  if [[ -e /dev/dri/renderD128 ]] && stat -c '%g' /dev/dri/renderD128 2>/dev/null; then
    return
  fi
  named_gid="$(render_group_gid)"
  printf '%s' "${named_gid:-109}"
}

apply_env_defaults() {
  BIND_IP="${BIND_IP:-0.0.0.0}"
  NGINX_PORT="${NGINX_PORT:-8090}"
  JELLYSEERR_PORT="${JELLYSEERR_PORT:-5055}"
  WIREGUARD_ALLOWED_IPS="${WIREGUARD_ALLOWED_IPS:-0.0.0.0/0}"
  JELLYFIN_RENDER_GID="${JELLYFIN_RENDER_GID:-$(detect_render_gid)}"
  LOG_MAX_SIZE="${LOG_MAX_SIZE:-10m}"
  LOG_MAX_FILE="${LOG_MAX_FILE:-3}"
  SERVER_COUNTRIES="${SERVER_COUNTRIES:-Sweden}"
}

is_decimal() {
  [[ -n "$1" && "$1" != *[!0-9]* ]]
}

# The caller passes a setting name. When key=PUID, ${!key} reads the value of PUID.
validate_integer() {
  local key="$1"
  is_decimal "${!key:-}" || fail "${key} must be numeric in ${ENV_FILE}."
}

validate_port() {
  local key="$1"
  local value="${!key:-}"
  # Limit the length before arithmetic, and treat leading zeros as decimal.
  if ! is_decimal "${value}" || (( ${#value} > 5 || 10#${value} < 1 || 10#${value} > 65535 )); then
    fail "${key} must be a numeric port between 1 and 65535: ${value}"
  fi
}

# Reports every missing key before failing, then validates value formats.
validate_required_env() {
  local key
  local missing=0

  for key in "${REQUIRED_ENV_KEYS[@]}"; do
    if [[ -z "${!key:-}" ]]; then
      log_err "${key} is missing in ${ENV_FILE}"
      missing=1
    fi
  done
  [[ "${missing}" -eq 0 ]] || exit 1

  validate_integer "PUID"
  validate_integer "PGID"
  validate_integer "JELLYFIN_RENDER_GID"
  validate_port "NGINX_PORT"
  validate_port "JELLYSEERR_PORT"
}

# ---------------------------------------------------------------------------
# setup: interactive setup and env generation
# ---------------------------------------------------------------------------

SETUP_ENV_KEYS=(
  COMMON_PATH TZ PUID PGID JELLYFIN_RENDER_GID BIND_IP NGINX_PORT
  JELLYSEERR_PORT LOG_MAX_SIZE LOG_MAX_FILE SERVER_COUNTRIES
  WIREGUARD_ADDRESSES WIREGUARD_PRIVATE_KEY WIREGUARD_ALLOWED_IPS
)
SETUP_DIR_CREATED=0
SETUP_DIR_REUSED=0

setup_usage() {
  cat <<USAGE
Usage: scripts/stack.sh setup [options]

Generates or reuses .env, validates Compose, and creates only missing data and
configuration folders.

Options:
  --non-interactive   Validate and use an existing env file without prompts.
  --env-file PATH     Path to env file (default: .env in repo root).
  --force             Overwrite existing env values without reuse prompt.
  --no-color          Disable colored output (NO_COLOR=1 works too).
  -h, --help          Show this help.

Environment:
  DOCKER_BIN          Override the docker binary path.
  DOCKER_COMPOSE_BIN  Override the docker-compose binary path.
USAGE
}

setup_print_banner() {
  # Block characters keep the credit readable; it fits an 80-column terminal.
  printf "%b" "${C_BOLD}${C_CYAN}"
  cat <<'BANNER'
 ██████ ██████  ███████  █████  ████████ ███████ ██████     ██████  ██    ██
██      ██   ██ ██      ██   ██    ██    ██      ██   ██    ██   ██  ██  ██
██      ██████  █████   ███████    ██    █████   ██   ██    ██████    ████
██      ██   ██ ██      ██   ██    ██    ██      ██   ██    ██   ██    ██
 ██████ ██   ██ ███████ ██   ██    ██    ███████ ██████     ██████     ██

             ██████   ██████ ██   ██ ███    ███ ███████ ██    ██
            ██    ██ ██      ██  ██  ████  ████ ██       ██  ██
            ██    ██  █████  █████   ██ ████ ██ █████     ████
            ██    ██      ██ ██  ██  ██  ██  ██ ██         ██
             ██████  ██████  ██   ██ ██      ██ ███████    ██
BANNER
  printf "%b" "${C_RESET}"
}

setup_print_header() {
  printf "%b\n" "${C_BOLD}${C_BLUE}============================================================================${C_RESET}"
  setup_print_banner
  printf "%b\n" "${C_BOLD}${C_BLUE}============================================================================${C_RESET}"
  printf "%b\n" "${C_BOLD}${C_BLUE}  Jellyfin Docker Setup${C_RESET}"
  printf "%b\n" "${C_DIM}  Repository: ${REPO_ROOT}${C_RESET}"
  printf "%b\n" "${C_BOLD}${C_BLUE}============================================================================${C_RESET}"
  printf "\n"
}

setup_on_error() {
  local exit_code="$1"
  local line_no="$2"
  local command="$3"
  local source_file="${BASH_SOURCE[1]:-${BASH_SOURCE[0]}}"

  FAILURES=$((FAILURES + 1))
  log_err "Step failed: ${CURRENT_STEP}"
  log_err "Location: ${source_file}:${line_no}"
  log_err "Exit code: ${exit_code}"
  log_err "Command: ${command}"
}

setup_mask_value() {
  local value="$1"
  local len=${#value}
  if [[ "${len}" -le 8 ]]; then
    printf '********'
    return
  fi
  printf '%s****%s' "${value:0:4}" "${value: -4}"
}

setup_validate_env_serialization() {
  local key value
  # The same single-quoted assignments must load literally in Bash and Compose.
  for key in "${SETUP_ENV_KEYS[@]}"; do
    value="${!key-}"
    [[ "${value}" != *"'"* && "${value}" != *$'\n'* && "${value}" != *$'\r'* ]] ||
      fail "${key} cannot contain single quotes or line breaks in an env file."
  done
}

setup_prompt_value() {
  local key="$1" prompt="$1" default value
  local options=()
  default="${!key:-}"
  if [[ "${key}" == WIREGUARD_PRIVATE_KEY ]]; then
    options+=(-s)
    if [[ -n "${default}" ]]; then
      prompt+=" [$(setup_mask_value "${default}"), Enter keeps it]"
    fi
  elif [[ -n "${default}" ]]; then
    prompt+=" [${default}]"
  fi

  while true; do
    read -r "${options[@]}" -p "${prompt}: " value || fail "No answer received for ${key}."
    if [[ "${key}" == WIREGUARD_PRIVATE_KEY && -t 0 ]]; then
      printf '\n' >&2
    fi
    value="${value:-$default}"
    [[ -n "${value}" ]] && break
  done
  export "${key}=${value}"
}

setup_interactive_collect() {
  local key
  COMMON_PATH="${COMMON_PATH:-./data}"
  if [[ -z "${TZ:-}" && -r /etc/timezone ]]; then
    TZ="$(< /etc/timezone)"
  fi
  TZ="${TZ:-UTC}"
  PUID="${PUID:-$(id -u)}"
  PGID="${PGID:-$(id -g)}"

  printf "%b\n" "${C_BOLD}Environment Setup${C_RESET}"
  for key in "${SETUP_ENV_KEYS[@]}"; do
    if [[ "${key}" == WIREGUARD_ADDRESSES ]]; then
      printf "\n%b\n" "${C_BOLD}Required WireGuard Settings${C_RESET}"
    fi
    setup_prompt_value "${key}"
  done
}

setup_print_summary() {
  local key value
  printf "\n%b\n" "${C_BOLD}Configuration Summary${C_RESET}"
  for key in "${SETUP_ENV_KEYS[@]}"; do
    value="${!key}"
    case "${key}" in
      WIREGUARD_ADDRESSES|WIREGUARD_PRIVATE_KEY) value="$(setup_mask_value "${value}")" ;;
    esac
    printf "  %-24s %s\n" "${key}" "${value}"
  done
  printf "  %-24s %s\n" "COMMON_PATH (absolute)" "$(resolve_path "${COMMON_PATH}")"
}

setup_render_env() {
  local key
  printf '%s\n' '# Generated by scripts/stack.sh setup' || return 1
  for key in "${SETUP_ENV_KEYS[@]}"; do
    printf "%s='%s'\n" "${key}" "${!key}" || return 1
  done
}

setup_render_existing_env() {
  # Keep comments, local overrides and unused keys when filling a missing GID.
  awk -F= -v line="JELLYFIN_RENDER_GID='${JELLYFIN_RENDER_GID}'" '
    $1 == "JELLYFIN_RENDER_GID" { print line; found=1; next }
    { print }
    END { if (!found) print line }
  ' "${ENV_FILE}"
}

setup_write_env_file() {
  local render="$1" tmp_file
  tmp_file="$(mktemp "${ENV_FILE}.tmp.XXXXXX")" || fail "Failed to create temporary env file."
  if ! "${render}" > "${tmp_file}" || ! chmod 0600 "${tmp_file}" || ! mv "${tmp_file}" "${ENV_FILE}"; then
    rm -f "${tmp_file}"
    fail "Failed to write ${ENV_FILE}."
  fi
  log_ok "Wrote ${ENV_FILE}"
}

setup_confirm() {
  local answer
  read -r -p "$1 [Y/n]: " answer || fail "Setup cancelled."
  [[ -z "${answer}" || "${answer}" == [Yy] ]]
}

setup_configure_env() {
  local non_interactive="$1" force="$2" reuse=0 persist_gid=0
  if [[ -f "${ENV_FILE}" || "${non_interactive}" == 1 ]]; then
    prepare_env_file "${ENV_FILE}" 1
    load_env_file "${ENV_FILE}"
    if (( non_interactive )) || { (( ! force )) && setup_confirm "${ENV_FILE} exists. Reuse and validate current values?"; }; then
      reuse=1
    fi
  fi

  if (( reuse )) && [[ -z "${JELLYFIN_RENDER_GID:-}" ]]; then
    persist_gid=1
  fi
  apply_env_defaults
  if (( ! reuse )); then
    setup_interactive_collect
  fi
  validate_required_env
  setup_validate_env_serialization

  if (( ! reuse )); then
    setup_print_summary
    setup_confirm "Continue with these settings?" || fail "Setup cancelled by user."
    setup_write_env_file setup_render_env
  elif (( persist_gid )); then
    export JELLYFIN_RENDER_GID
    setup_write_env_file setup_render_existing_env
    log_ok "Stored detected JELLYFIN_RENDER_GID (${JELLYFIN_RENDER_GID})."
  fi
  log_ok "Required env values are present."
}

setup_ensure_directory() {
  local dir="$1"

  if [[ -d "${dir}" ]]; then
    SETUP_DIR_REUSED=$((SETUP_DIR_REUSED + 1))
    log_skip "Reused existing folder: ${dir}"
    return
  fi

  if [[ -e "${dir}" ]]; then
    fail "Path exists but is not a directory: ${dir}"
  fi

  mkdir -p "${dir}" || fail "Failed to create folder: ${dir}"
  chown "${PUID}:${PGID}" "${dir}" || fail "Failed to set ownership on ${dir} to ${PUID}:${PGID}"
  chmod 0770 "${dir}" || fail "Failed to set permissions on ${dir}"
  SETUP_DIR_CREATED=$((SETUP_DIR_CREATED + 1))
  log_ok "Created folder: ${dir}"
}

setup_print_final_summary() {
  printf "\n"
  printf "%b\n" "${C_BOLD}Setup Summary${C_RESET}"
  printf "  %-24s %s\n" "Directories created" "${SETUP_DIR_CREATED}"
  printf "  %-24s %s\n" "Directories reused" "${SETUP_DIR_REUSED}"
  printf "  %-24s %s\n" "Warnings" "${WARNINGS}"
  printf "  %-24s %s\n" "Failures" "${FAILURES}"
}

check_media_layout() {
  local base="$1" dir
  if [[ -d "${base}/Downloads" || -d "${base}/Sonarr/tvshows" || -d "${base}/Radarr/movies" ]]; then
    for dir in "${MEDIA_DIRS[@]}"; do
      [[ ! -d "${base}/${dir}" ]] || fail "Both legacy and Data media paths exist under ${base}. Resolve the layout before continuing."
    done
    fail "Legacy media layout detected. Move Downloads to Data/downloads, Sonarr/tvshows to Data/tvshows, and Radarr/movies to Data/movies before continuing."
  fi
}

setup_create_directories() {
  local base_path dir
  base_path="$(resolve_path "${COMMON_PATH}")"
  check_media_layout "${base_path}"
  log_info "COMMON_PATH resolved to: ${base_path}"
  setup_ensure_directory "${base_path}"
  for dir in "${STACK_DIRS[@]}"; do
    setup_ensure_directory "${base_path}/${dir}"
  done
  log_ok "Folder checks complete (${#STACK_DIRS[@]} targets)."
}

cmd_setup() {
  local non_interactive=0
  local force=0
  local example_file="${REPO_ROOT}/.env.example"

  trap 'setup_on_error $? ${LINENO} "$BASH_COMMAND"' ERR

  while [[ $# -gt 0 ]]; do
    case "$1" in
      --non-interactive)
        non_interactive=1
        shift
        ;;
      --env-file)
        require_arg_value "$1" "$#"
        ENV_FILE="$(resolve_cli_path "$2")"
        shift 2
        ;;
      --force)
        force=1
        shift
        ;;
      --no-color)
        set_colors 0
        shift
        ;;
      -h|--help)
        setup_usage
        return 0
        ;;
      *)
        fail "Unknown argument: $1 (see scripts/stack.sh setup --help)"
        ;;
    esac
  done

  [[ -f "${example_file}" ]] || fail "Missing ${example_file}"

  setup_print_header
  log_info "Environment file: ${ENV_FILE}"
  if [[ "${non_interactive}" -eq 1 ]]; then
    log_info "Mode: non-interactive"
  else
    log_info "Mode: interactive"
  fi

  log_step "Prerequisite checks"
  detect_compose_command
  log_ok "Docker Compose checks passed (${COMPOSE_CMD_DISPLAY})."

  log_step "Environment configuration"
  setup_configure_env "${non_interactive}" "${force}"

  log_step "Compose preflight"
  validate_compose

  log_step "Folder provisioning"
  setup_create_directories

  log_step "Final summary"
  setup_print_final_summary

  printf "\n"
  log_ok "Setup completed successfully."
  printf "%b\n" "${C_BOLD}Next:${C_RESET} ${COMPOSE_CMD_DISPLAY} --env-file ${ENV_FILE} up -d"
}

# ---------------------------------------------------------------------------
# doctor: read-only environment and Compose validation
# ---------------------------------------------------------------------------

doctor_usage() {
  cat <<'USAGE'
Usage: scripts/stack.sh doctor [--env-file PATH] [--fix-env]

Checks:
  - docker and compose availability (`docker compose` or `docker-compose`)
  - required settings, numeric IDs and ports
  - COMMON_PATH write access and service directory ownership
  - docker compose config validation

Read-only unless --fix-env is given, which converts CRLF line endings and
restricts the env file to mode 600.

Environment:
  DOCKER_BIN          Override the docker binary path.
  DOCKER_COMPOSE_BIN  Override the docker-compose binary path.
USAGE
}

doctor_check_data_layout() {
  local base dir path
  base="$(resolve_path "${COMMON_PATH}")"
  if [[ -e "${base}" ]]; then
    [[ -d "${base}" && -w "${base}" ]] || fail "COMMON_PATH is not a writable directory: ${base}"
  else
    [[ -w "$(dirname "${base}")" ]] || fail "Cannot create COMMON_PATH: ${base}"
  fi
  check_media_layout "${base}"
  for dir in "${STACK_DIRS[@]}"; do
    path="${base}/${dir}"
    [[ -e "${path}" ]] || continue
    [[ -d "${path}" ]] || fail "Expected directory: ${path}"
    [[ "$(stat -c '%u:%g' "${path}" 2>/dev/null)" == "${PUID}:${PGID}" ]] ||
      log_warn "Unexpected ownership on ${path}. Expected ${PUID}:${PGID}."
  done
}

doctor_check_render_gid() {
  local device_gid named_gid
  [[ -e /dev/dri/renderD128 ]] || return 0
  device_gid="$(stat -c '%g' /dev/dri/renderD128 2>/dev/null)" || return 0
  named_gid="$(render_group_gid)"
  if [[ -n "${named_gid}" && "${named_gid}" != "${device_gid}" ]]; then
    log_warn "The render group GID (${named_gid}) differs from renderD128 (${device_gid}). Use the device GID."
  fi
  [[ "${JELLYFIN_RENDER_GID}" == "${device_gid}" ]] ||
    log_warn "JELLYFIN_RENDER_GID (${JELLYFIN_RENDER_GID}) differs from renderD128 (${device_gid}). Update the env file and recreate Jellyfin."
}

doctor_check_nas_devices() {
  if [[ ! -e /dev/net/tun ]]; then
    log_warn "Missing /dev/net/tun; Gluetun cannot start until the NAS exposes the TUN device."
  fi

  if [[ ! -d /dev/dri ]]; then
    log_warn "Missing /dev/dri; Jellyfin Intel hardware acceleration will not be available."
    return
  fi

  if [[ ! -e /dev/dri/renderD128 ]]; then
    log_warn "Missing /dev/dri/renderD128; verify TerraMaster TOS exposes the Intel render device."
  fi
}

cmd_diagnostic() {
  local command="$1" fix_env=0
  shift
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --env-file)
        require_arg_value "$1" "$#"
        ENV_FILE="$(resolve_cli_path "$2")"
        shift 2
        ;;
      --fix-env)
        fix_env=1
        shift
        ;;
      -h|--help)
        if [[ "${command}" == doctor ]]; then doctor_usage; else security_usage; fi
        return 0
        ;;
      *)
        fail "Unknown argument: $1 (see scripts/stack.sh ${command} --help)"
        ;;
    esac
  done

  detect_compose_command
  prepare_env_file "${ENV_FILE}" "${fix_env}"
  load_env_file "${ENV_FILE}"
  apply_env_defaults
  validate_required_env
  validate_compose
  if [[ "${command}" == doctor ]]; then
    doctor_check_nas_devices
    doctor_check_render_gid
    doctor_check_data_layout
    log_ok "Doctor checks passed (${COMPOSE_CMD_DISPLAY}, ${WARNINGS} warnings)."
  else
    security_check_running_stack
  fi
}

# ---------------------------------------------------------------------------
# security-check: live VPN, isolation, and routing verification
# ---------------------------------------------------------------------------

SECURITY_ROUTE_CHECK_HOST="127.0.0.1"

security_usage() {
  cat <<'USAGE'
Usage: scripts/stack.sh security-check [--env-file PATH] [--fix-env]

Checks (requires jq and a running stack):
  - docker compose config validation
  - nginx syntax and local route responses
  - prefix-stripped routes redirect within their prefix
  - only nginx and Seerr publish host ports
  - Gluetun control server bound to loopback and rejecting unauthenticated status requests
  - Gluetun health
  - qBittorrent network namespace sharing with Gluetun
  - qBittorrent TCP/UDP binding to the Gluetun tunnel
  - qBittorrent DHT availability when its local API is accessible
  - Mullvad egress from Gluetun and qBittorrent
  - direct egress from Sonarr

Environment:
  DOCKER_BIN          Override the docker binary path.
  DOCKER_COMPOSE_BIN  Override the docker-compose binary path.
USAGE
}

security_set_route_check_host() {
  case "${BIND_IP}" in
    0.0.0.0)
      SECURITY_ROUTE_CHECK_HOST="127.0.0.1"
      ;;
    ::)
      SECURITY_ROUTE_CHECK_HOST="[::1]"
      ;;
    *:*)
      SECURITY_ROUTE_CHECK_HOST="[${BIND_IP}]"
      ;;
    *)
      SECURITY_ROUTE_CHECK_HOST="${BIND_IP}"
      ;;
  esac
}

security_get_service_container() {
  local service="$1"
  local container_id

  container_id="$(run_compose ps -q "${service}")" || fail "Could not inspect service: ${service}"
  [[ -n "${container_id}" ]] || fail "Service is not running: ${service}"
  printf '%s' "${container_id}"
}

security_assert_no_published_ports() {
  local label="$1"
  local container_id="$2"
  local bindings

  bindings="$("${DOCKER_BIN}" inspect --format '{{range .NetworkSettings.Ports}}{{range .}}{{println .HostIp .HostPort}}{{end}}{{end}}' "${container_id}")"
  [[ -z "${bindings}" ]] || fail "${label} unexpectedly publishes a host port: ${bindings}"
  log_ok "${label} has no published host ports."
}

# Only nginx and Seerr are meant to be reachable from the LAN.
SECURITY_PUBLISHED_SERVICES=(nginx-proxy jellyseerr)

security_assert_only_expected_published_ports() {
  local service allowed container_id services

  services="$(run_compose config --services)" || fail "Could not list Compose services."
  [[ -n "${services}" ]] || fail "Compose returned no services."

  while IFS= read -r service; do
    [[ -n "${service}" ]] || continue
    for allowed in "${SECURITY_PUBLISHED_SERVICES[@]}"; do
      [[ "${service}" == "${allowed}" ]] && continue 2
    done
    container_id="$(run_compose ps -q "${service}" < /dev/null)" || fail "Could not inspect service: ${service}"
    if [[ -z "${container_id}" ]]; then
      log_skip "${service} is not running; host port check skipped."
      continue
    fi
    security_assert_no_published_ports "${service}" "${container_id}"
  done <<< "${services}"
}

security_get_listeners() {
  "${DOCKER_BIN}" exec "$1" sh -c '
    if command -v netstat >/dev/null 2>&1; then
      netstat -lntu
    else
      ss -lntu
    fi
  ' | security_listener_endpoints
}

# netstat prints the local endpoint in column 4. ss includes a state column,
# moving it to column 5. Ignore the peer endpoint and all other columns.
security_listener_endpoints() {
  awk '
    $1 == "tcp" || $1 == "tcp6" || $1 == "udp" || $1 == "udp6" {
      local_addr = ($2 == "LISTEN" || $2 == "UNCONN") ? $5 : $4
      print $1, local_addr
    }
  '
}

security_control_listener_is_local() {
  local protocol endpoint found=0
  while read -r protocol endpoint; do
    case "${protocol}" in
      tcp|tcp6) ;;
      *) continue ;;
    esac
    [[ "${endpoint}" == *:8000 ]] || continue
    [[ "${endpoint}" == 127.0.0.1:8000 ]] || return 1
    found=1
  done
  (( found ))
}

security_check_gluetun_control_policy() {
  local gluetun_id="$1" listeners response status
  # Older v3 images grant access to several routes if the policy is missing.
  if ! "${DOCKER_BIN}" inspect --format '{{json .Mounts}}' "${gluetun_id}" |
    jq -e 'any(.[]; .Destination == "/gluetun/auth/config.toml" and .RW == false)' >/dev/null; then
    fail "Gluetun needs its read-only control policy mount."
  fi
  listeners="$(security_get_listeners "${gluetun_id}")" || fail "Cannot inspect Gluetun listeners with netstat or ss."
  # In these checks, <<< passes a captured response to a command as input.
  security_control_listener_is_local <<< "${listeners}" ||
    fail "Gluetun must listen on 127.0.0.1:8000 only."

  # wget also fails on timeouts. Require the actual HTTP denial, including
  # BusyBox versions that prefix the status line with an error message.
  if response="$("${DOCKER_BIN}" exec "${gluetun_id}" wget -S -O /dev/null -T 10 \
      http://127.0.0.1:8000/v1/vpn/status 2>&1)"; then
    fail "Gluetun permits unauthenticated VPN status requests."
  fi
  status="$(awk '
    $1 == "HTTP/1.1" || $1 == "HTTP/1.0" {print $2; exit}
    $1 == "wget:" && $5 == "HTTP/1.1" {print $6; exit}
  ' <<< "${response}")"
  [[ "${status}" == 401 || "${status}" == 403 ]] ||
    fail "Expected HTTP 401 or 403 from the Gluetun control server, received ${status:-no HTTP status}."
  log_ok "Gluetun listens only on 127.0.0.1:8000 and denies unauthenticated status requests."
}

security_fetch_json() {
  local container_id="$1" url="$2" timeout="$3"
  # shellcheck disable=SC2016  # Positional parameters belong to the container shell.
  "${DOCKER_BIN}" exec "${container_id}" sh -c '
    if command -v curl >/dev/null 2>&1; then
      curl -fsS --connect-timeout 5 --max-time "$2" "$1"
    else
      wget -qO- -T "$2" "$1"
    fi
  ' sh "${url}" "${timeout}"
}

security_fetch_container_json() {
  security_fetch_json "$1" https://am.i.mullvad.net/json 15
}

security_fetch_qbittorrent_api_json() {
  security_fetch_json "$1" "http://127.0.0.1:8080/api/v2/$2" 10
}

security_qbittorrent_recovery_hint() {
  cat >&2 <<EOF
In qBittorrent, open Settings -> Advanced and set:
  Network Interface: tun0
  Optional IP address to bind to: All IPv4 addresses
Keep DHT and PeX enabled, apply the settings, then run:
  ${COMPOSE_CMD_DISPLAY} restart qbittorrent
EOF
}

security_tunnel_ipv4() {
  local address
  address="$("${DOCKER_BIN}" exec "$1" ip -4 -o address show dev tun0 |
    awk '$3 == "inet" {print $4; exit}')" || fail "Cannot inspect Gluetun tun0."
  [[ -n "${address}" ]] || fail "Gluetun has no IPv4 address on tun0."
  printf '%s' "${address%%/*}"
}

security_qbittorrent_port() {
  local port
  # shellcheck disable=SC2016  # The container's awk reads the settings file.
  port="$("${DOCKER_BIN}" exec "$1" awk -F= '
    $1 == "Session\\Port" {session_port = $2}
    $1 == "Connection\\PortRangeMin" {fallback_port = $2}
    END {
      if (session_port != "") print session_port
      else print fallback_port
    }
  ' /config/qBittorrent/qBittorrent.conf)" || fail "Cannot read qBittorrent configuration."
  is_decimal "${port}" || fail "Cannot determine qBittorrent's listening port."
  printf '%s' "${port}"
}

security_tunnel_has_both_listeners() {
  local address="$1" port="$2" protocol endpoint tcp=0 udp=0
  while read -r protocol endpoint; do
    [[ "${endpoint}" == *:"${port}" ]] || continue
    # A second listener on the LAN or a wildcard address fails the check,
    # even when both tunnel sockets exist.
    # ss may include the interface name when the socket is bound to tun0.
    [[ "${endpoint}" == "${address}:${port}" || "${endpoint}" == "${address}%tun0:${port}" ]] || return 1
    case "${protocol}" in
      tcp) tcp=1 ;;
      udp) udp=1 ;;
    esac
  done
  (( tcp && udp ))
}

security_check_qbittorrent_tunnel_binding() {
  local gluetun_id="$1" qbittorrent_id="$2" listen_port listeners tunnel_ipv4
  tunnel_ipv4="$(security_tunnel_ipv4 "${gluetun_id}")"
  listen_port="$(security_qbittorrent_port "${qbittorrent_id}")"
  listeners="$(security_get_listeners "${qbittorrent_id}")" || fail "Cannot inspect qBittorrent listeners with netstat or ss."
  if ! security_tunnel_has_both_listeners "${tunnel_ipv4}" "${listen_port}" <<< "${listeners}"; then
    security_qbittorrent_recovery_hint
    fail "qBittorrent must listen exclusively on tun0 at ${tunnel_ipv4}:${listen_port} for both TCP and UDP."
  fi
  log_ok "qBittorrent listens on tun0 at ${tunnel_ipv4}:${listen_port} over TCP and UDP."
}

security_check_qbittorrent_dht() {
  local qbittorrent_id="$1"
  local dht_nodes
  local preferences_json
  local transfer_json
  local attempt

  if ! preferences_json="$(security_fetch_qbittorrent_api_json "${qbittorrent_id}" "app/preferences" 2>/dev/null)"; then
    log_warn "Cannot query the local qBittorrent API; skipped DHT verification after the tunnel listener passed."
    return
  fi

  if ! jq -es 'length == 1 and .[0].dht == true' <<< "${preferences_json}" >/dev/null; then
    security_qbittorrent_recovery_hint
    fail "qBittorrent DHT is disabled or its state could not be determined."
  fi

  for attempt in {0..12}; do
    if transfer_json="$(security_fetch_qbittorrent_api_json "${qbittorrent_id}" "transfer/info" 2>/dev/null)" &&
       dht_nodes="$(jq -er -s 'select(length == 1) | .[0].dht_nodes | numbers | select(. > 0 and . == floor)' <<< "${transfer_json}")"; then
      log_ok "qBittorrent DHT has ${dht_nodes} connected nodes."
      return
    fi
    if (( attempt < 12 )); then
      sleep 5
    fi
  done

  security_qbittorrent_recovery_hint
  fail "Could not verify a positive qBittorrent DHT node count within 60 seconds."
}

security_expect_mullvad_status() {
  local label="$1"
  local container_id="$2"
  local expected="$3"
  local json
  local ip

  json="$(security_fetch_container_json "${container_id}")" || fail "Failed to fetch Mullvad status from ${label}"
  # Compare JSON booleans directly so missing values and strings fail even
  # when checking a service that should exit outside the VPN.
  ip="$(jq -ers --argjson expected "${expected}" '
    select(length == 1) | .[0] | select(.mullvad_exit_ip == $expected) |
    (.ip | strings | select(length > 0)) // "unknown IP"
  ' <<< "${json}")" || fail "${label} returned invalid or unexpected Mullvad status (expected mullvad_exit_ip=${expected})."

  if [[ "${expected}" == true ]]; then
    log_ok "${label} exits via Mullvad (${ip})."
  else
    log_ok "${label} exits directly (${ip})."
  fi
}

security_http_status() {
  local url="$1"

  if command -v curl >/dev/null 2>&1; then
    curl -sS --connect-timeout 5 --max-time 15 -o /dev/null -w '%{http_code}' "${url}"
    return "$?"
  fi

  if command -v python3 >/dev/null 2>&1; then
    python3 - "$url" <<'PY'
import sys
import urllib.error
import urllib.request

class NoRedirect(urllib.request.HTTPRedirectHandler):
    def redirect_request(self, *args):
        return None

opener = urllib.request.build_opener(NoRedirect)
try:
    with opener.open(sys.argv[1], timeout=10) as response:
        print(response.status)
except urllib.error.HTTPError as exc:
    print(exc.code)
PY
    return "$?"
  fi

  fail "curl or python3 is required to probe nginx routes."
}

security_expect_route_status() {
  local path="$1" status allowed
  status="$(security_http_status "http://${SECURITY_ROUTE_CHECK_HOST}:${NGINX_PORT:-8090}${path}")" ||
    fail "Route ${path} transport probe failed."
  shift
  for allowed in "$@"; do
    if [[ "${status}" == "${allowed}" ]]; then
      log_ok "Route ${path} responds locally with ${status}."
      return
    fi
  done
  fail "Route ${path} returned ${status}. Expected one of $*."
}

security_expect_redirect_within() {
  local path="$1"
  local prefix="$2"
  local location
  local location_path

  if ! command -v curl >/dev/null 2>&1; then
    log_warn "curl is unavailable; skipped the redirect prefix check for ${path}."
    return
  fi

  location="$(curl -sS --connect-timeout 5 --max-time 15 -o /dev/null -w '%{redirect_url}' \
    "http://${SECURITY_ROUTE_CHECK_HOST}:${NGINX_PORT:-8090}${path}")" || fail "Route ${path} transport probe failed."
  [[ -n "${location}" ]] || return 0
  location_path="/${location#*://*/}"
  [[ "${location_path}" == "${prefix}"* ]] || fail "Route ${path} redirects outside ${prefix}: ${location}"
  log_ok "Route ${path} redirects within ${prefix}."
}

security_check_routes() {
  local route
  security_set_route_check_host
  security_expect_route_status /health 200
  for route in / /homepage /homepage/; do
    security_expect_route_status "${route}" 404
  done
  for route in jellyfin qbittorrent sonarr radarr prowlarr bazarr; do
    security_expect_route_status "/${route}" 302
    security_expect_route_status "/${route}/" 200 204 301 302 307 308
  done
  security_expect_redirect_within /jellyfin/ /jellyfin/
  security_expect_redirect_within /qbittorrent/ /qbittorrent/
}

security_check_vpn_containers() {
  local gluetun_id="$1" qbittorrent_id="$2" gluetun_health qbittorrent_mode

  gluetun_health="$("${DOCKER_BIN}" inspect --format '{{if .State.Health}}{{.State.Health.Status}}{{else}}{{.State.Status}}{{end}}' "${gluetun_id}")"
  [[ "${gluetun_health}" == "healthy" ]] || fail "Gluetun is not healthy: ${gluetun_health}"
  log_ok "Gluetun is healthy."

  qbittorrent_mode="$("${DOCKER_BIN}" inspect --format '{{.HostConfig.NetworkMode}}' "${qbittorrent_id}")"
  [[ "${qbittorrent_mode}" == "container:${gluetun_id}" ]] || fail "qBittorrent is not sharing Gluetun's network namespace: ${qbittorrent_mode}"
  log_ok "qBittorrent shares Gluetun's network namespace."

  security_check_gluetun_control_policy "${gluetun_id}"
}

security_check_running_stack() {
  local gluetun_id qbittorrent_id sonarr_id nginx_id
  command -v jq >/dev/null 2>&1 || fail "Install jq to check Mullvad and qBittorrent JSON responses."
  resolve_docker_bin || fail "Docker is not available. Set DOCKER_BIN or install docker."

  gluetun_id="$(security_get_service_container gluetun)"
  qbittorrent_id="$(security_get_service_container qbittorrent)"
  sonarr_id="$(security_get_service_container sonarr)"
  nginx_id="$(security_get_service_container nginx-proxy)"

  security_assert_only_expected_published_ports
  security_check_vpn_containers "${gluetun_id}" "${qbittorrent_id}"
  "${DOCKER_BIN}" exec "${nginx_id}" nginx -t > /dev/null
  log_ok "nginx syntax validation passed."

  security_expect_mullvad_status "Gluetun" "${gluetun_id}" "true"
  security_expect_mullvad_status "qBittorrent" "${qbittorrent_id}" "true"
  security_expect_mullvad_status "Sonarr" "${sonarr_id}" "false"
  security_check_qbittorrent_tunnel_binding "${gluetun_id}" "${qbittorrent_id}"
  security_check_qbittorrent_dht "${qbittorrent_id}"

  security_check_routes
  log_info "Security checks passed."
}

# ---------------------------------------------------------------------------
# backup: config-only archives
# ---------------------------------------------------------------------------

BACKUP_TEMP_ARCHIVE=""

backup_usage() {
  cat <<'USAGE'
Usage: scripts/stack.sh backup [--env-file PATH] [--output-dir PATH] [--keep N]

Creates a timestamped tar.gz archive containing only service configuration
folders from COMMON_PATH. Media, downloads, Seerr rotating logs, and .env are
excluded. Stop application writers before taking this raw filesystem backup.
Use application-supported exports for online backups.

Options:
  --output-dir PATH   Archive folder (default: COMMON_PATH/Backups).
  --keep N            After a successful backup, keep only the newest N
                      archives in the output folder and delete older ones.
USAGE
}

backup_cleanup() {
  if [[ -n "${BACKUP_TEMP_ARCHIVE}" ]]; then
    rm -f -- "${BACKUP_TEMP_ARCHIVE}"
  fi
}

# Always keep the archive we just published. Two backups in the same second
# have random suffixes, so filename order alone could delete the new one.
backup_prune() {
  local output_dir="$1" keep="$2" published="$3" archive
  local archives=("${published}")

  # Use a NUL delimiter so a newline in a path cannot split it into two paths.
  while IFS= read -r -d '' archive; do
    [[ "${archive}" -ef "${published}" ]] || archives+=("${archive}")
  done < <(find "${output_dir}" -maxdepth 1 -type f -name 'media-stack-configs-*.tar.gz' -print0 | LC_ALL=C sort -zr)

  # A count with more digits than the array length always keeps every backup.
  # Skip arithmetic with this value to avoid overflow.
  local count="${#archives[@]}"
  (( ${#keep} <= ${#count} )) || return 0
  for archive in "${archives[@]:keep}"; do
    rm -f -- "${archive}" || fail "Failed to prune old backup: ${archive}"
    log_info "Pruned old backup: ${archive}"
  done
}

cmd_backup() {
  local output_dir=""
  local keep=""

  umask 077

  while [[ $# -gt 0 ]]; do
    case "$1" in
      --env-file)
        require_arg_value "$1" "$#"
        ENV_FILE="$(resolve_cli_path "$2")"
        shift 2
        ;;
      --output-dir)
        require_arg_value "$1" "$#"
        output_dir="$(resolve_cli_path "$2")"
        shift 2
        ;;
      --keep)
        require_arg_value "$1" "$#"
        keep="$2"
        if ! is_decimal "${keep}" || [[ "${keep}" == 0* ]]; then
          fail "--keep must be a positive whole number: ${keep}"
        fi
        shift 2
        ;;
      -h|--help)
        backup_usage
        return 0
        ;;
      *)
        fail "Unknown argument: $1 (see scripts/stack.sh backup --help)"
        ;;
    esac
  done

  load_archive_env
  output_dir="${output_dir:-${COMMON_PATH}/Backups}"
  backup_create_archive "${output_dir}" "${keep}"
}

backup_create_archive() {
  local output_dir_abs="$1" keep="$2" path timestamp archive_name archive_path
  local existing_paths=()
  mkdir -p "${output_dir_abs}"
  chmod 0700 "${output_dir_abs}" || fail "Failed to restrict backup directory permissions: ${output_dir_abs}"

  log_warn "Raw configuration archives require stopped application writers; a successful tar does not prove database consistency."

  for path in "${CONFIG_DIRS[@]}"; do
    if [[ -L "${COMMON_PATH}/${path%/*}" || -L "${COMMON_PATH}/${path}" ]]; then
      fail "Backup source contains a symbolic link: ${path}"
    elif [[ -d "${COMMON_PATH}/${path}" ]]; then
      existing_paths+=("${path}")
    elif [[ -e "${COMMON_PATH}/${path}" ]]; then
      fail "Expected a configuration directory: ${COMMON_PATH}/${path}"
    else
      log_warn "Skipping missing config path: ${COMMON_PATH}/${path}"
    fi
  done

  [[ "${#existing_paths[@]}" -gt 0 ]] || fail "No config folders found under ${COMMON_PATH}."

  timestamp="$(date +%Y%m%d-%H%M%S)"
  trap backup_cleanup EXIT
  trap 'exit 130' INT
  trap 'exit 143' TERM
  BACKUP_TEMP_ARCHIVE="$(mktemp "${output_dir_abs}/.media-stack-configs-${timestamp}.XXXXXX")" || fail "Failed to create backup staging file."
  archive_name="${BACKUP_TEMP_ARCHIVE##*/}"
  archive_path="${output_dir_abs}/${archive_name#.}.tar.gz"

  # Seerr's rotating logs contain symlinks, which restore deliberately rejects.
  tar -czf "${BACKUP_TEMP_ARCHIVE}" -C "${COMMON_PATH}" --exclude=Jellyseerr/Config/logs "${existing_paths[@]}" ||
    fail "Backup creation failed. No archive was published."

  # Never prune a usable backup in favor of one restore would reject.
  archive_check_member_types "${BACKUP_TEMP_ARCHIVE}"
  chmod 0600 "${BACKUP_TEMP_ARCHIVE}" || fail "Failed to restrict archive permissions."
  # The mktemp suffix keeps same-second backups distinct. Publish on the same
  # filesystem without overwriting another archive or requiring hardlink support.
  mv -n -- "${BACKUP_TEMP_ARCHIVE}" "${archive_path}" || fail "Failed to publish backup."
  [[ ! -e "${BACKUP_TEMP_ARCHIVE}" ]] || fail "Refusing to overwrite existing backup: ${archive_path}"

  log_ok "Config backup written: ${archive_path}"
  if [[ -n "${keep}" ]]; then
    backup_prune "${output_dir_abs}" "${keep}" "${archive_path}"
  fi
}

# ---------------------------------------------------------------------------
# restore: allowlisted config restore with rollback
# ---------------------------------------------------------------------------

# Older backups also contain dashboard data. Only restore may access these.
LEGACY_GLANCES_FILE="Glances/glances.conf"
RESTORE_TARGETS=("${CONFIG_DIRS[@]}" "Homarr/AppData" "${LEGACY_GLANCES_FILE}" "Homepage/Config")
# Rollback state lives in globals because the EXIT trap reads it after
# cmd_restore has returned or exited.
RESTORE_COMMON_PATH=""
RESTORE_SELECTED=()
RESTORE_ENTRY_COUNT=0
RESTORE_STAGE_DIR=""
RESTORE_ATTEMPTED=()
RESTORE_CREATED_PARENTS=()
RESTORE_COMMITTED=0

restore_usage() {
  cat <<'USAGE'
Usage: scripts/stack.sh restore --archive PATH [--env-file PATH] [--dry-run] [--force]

Validates and restores an archive created by scripts/stack.sh backup into
COMMON_PATH. Existing non-empty configuration directories are refused unless
--force is supplied. Archived targets are replaced, not merged; destination-only
files in those targets are removed. Stop writers and back up before restoring.
This never restores .env, media libraries, or downloads.
USAGE
}

restore_path_matches_target() {
  local member="${1%/}" target="$2"
  # A legacy archive can include a single Glances file. It has no descendants.
  if [[ "${target}" == "${LEGACY_GLANCES_FILE}" ]]; then
    [[ "$1" == "${target}" ]]
  else
    [[ "${member}" == "${target}" || "${member}" == "${target}/"* ]]
  fi
}

restore_cleanup() {
  local index path target original parent rollback_failed=0
  [[ -n "${RESTORE_STAGE_DIR}" ]] || return 0
  if [[ "${RESTORE_COMMITTED}" -ne 1 ]]; then
    for ((index=${#RESTORE_ATTEMPTED[@]}-1; index>=0; index--)); do
      path="${RESTORE_ATTEMPTED[index]}"
      target="${RESTORE_COMMON_PATH}/${path}"
      original="${RESTORE_STAGE_DIR}/originals/${path}"
      if [[ -e "${original}" || ! -e "${RESTORE_STAGE_DIR}/new/${path}" ]]; then
        if [[ -e "${target}" ]] && ! mv -- "${target}" "${RESTORE_STAGE_DIR}/rejected/${path}"; then
          rollback_failed=1
          continue
        fi
        if [[ -e "${original}" ]] && ! mv -- "${original}" "${target}"; then rollback_failed=1; fi
      fi
    done
    for parent in "${RESTORE_CREATED_PARENTS[@]}"; do rmdir -- "${parent}" 2>/dev/null || true; done
  fi
  if [[ "${rollback_failed}" -eq 1 ]]; then
    printf 'ERROR: Recovery could not complete; originals retained in %s/originals\n' "${RESTORE_STAGE_DIR}" >&2
  else
    rm -rf -- "${RESTORE_STAGE_DIR}"
  fi
}

cmd_restore() {
  local archive="" force=0 dry_run=0
  local path common_device

  umask 077

  while [[ $# -gt 0 ]]; do
    case "$1" in
      --archive)
        require_arg_value "$1" "$#"
        archive="$(resolve_cli_path "$2")"
        shift 2
        ;;
      --env-file)
        require_arg_value "$1" "$#"
        ENV_FILE="$(resolve_cli_path "$2")"
        shift 2
        ;;
      --dry-run)
        dry_run=1
        shift
        ;;
      --force)
        force=1
        shift
        ;;
      -h|--help)
        restore_usage
        return 0
        ;;
      *)
        fail "Unknown argument: $1 (see scripts/stack.sh restore --help)"
        ;;
    esac
  done

  [[ -n "${archive}" ]] || fail "--archive is required."
  [[ -f "${archive}" ]] || fail "Missing backup archive: ${archive}"
  load_archive_env
  validate_integer PUID
  validate_integer PGID
  RESTORE_COMMON_PATH="$(cd -- "${COMMON_PATH}" && pwd -P)"
  common_device="$(stat -c '%d' "${RESTORE_COMMON_PATH}")"

  restore_inspect_archive "${archive}"
  for path in "${RESTORE_SELECTED[@]}"; do
    restore_check_destination "${path}" "${common_device}" "${force}"
  done
  if (( dry_run )); then
    printf 'Validated %s entries for restore into %s\n' "${RESTORE_ENTRY_COUNT}" "${RESTORE_COMMON_PATH}"
    return
  fi

  restore_stage_archive "${archive}"
  for path in "${RESTORE_SELECTED[@]}"; do
    restore_replace_target "${path}"
  done
  RESTORE_COMMITTED=1
  log_ok "Configuration restore completed: ${archive}"
}

# The first character of tar's verbose listing identifies the entry type.
# Stream the listing so large libraries don't need a second copy in memory.
archive_check_member_types() {
  local archive="$1"
  if ! LC_ALL=C tar -tvzf "${archive}" | awk '
    substr($0, 1, 1) == "-" { next }
    substr($0, 1, 1) == "d" { next }
    { exit 1 }
  '; then
    fail "Cannot validate archive. Only regular files and directories are allowed. Check for broken archives, links or special files."
  fi
}

restore_inspect_archive() {
  local archive="$1" archive_listing entry path
  local -A selected=()
  RESTORE_ENTRY_COUNT=0
  RESTORE_SELECTED=()
  archive_listing="$(tar -tzf "${archive}")" || fail "Failed to list backup archive; it may be truncated or corrupt."
  archive_check_member_types "${archive}"

  while IFS= read -r entry; do
    [[ -n "${entry}" ]] || continue
    [[ "${entry}" != /* ]] || fail "Archive contains an absolute path: ${entry}"
    case "/${entry}/" in
      */./*|*/../*) fail "Archive contains path traversal: ${entry}" ;;
    esac
    for path in "${RESTORE_TARGETS[@]}"; do
      if restore_path_matches_target "${entry}" "${path}"; then
        selected["${path}"]=1
        RESTORE_ENTRY_COUNT=$((RESTORE_ENTRY_COUNT + 1))
        continue 2
      fi
    done
    fail "Archive contains a path outside the configuration allowlist: ${entry}"
  done <<< "${archive_listing}"
  (( RESTORE_ENTRY_COUNT > 0 )) || fail "Archive is empty."

  # Replace and roll back in a predictable order regardless of archive order.
  for path in "${RESTORE_TARGETS[@]}"; do
    if [[ -n "${selected[$path]:-}" ]]; then
      RESTORE_SELECTED+=("${path}")
    fi
  done
}

restore_check_destination() {
  local path="$1" common_device="$2" force="$3" parent target destination first_entry
  parent="${RESTORE_COMMON_PATH}/${path%/*}"
  target="${RESTORE_COMMON_PATH}/${path}"
  [[ ! -L "${parent}" && ! -L "${target}" ]] || fail "Restore destination contains a symbolic link: ${path}"
  [[ ! -e "${parent}" || -d "${parent}" ]] || fail "Restore parent is not a directory: ${parent}"
  # Renames must stay on one filesystem; mv could otherwise copy and remove
  # files before failing on a separately mounted configuration directory.
  for destination in "${parent}" "${target}"; do
    if [[ -e "${destination}" ]]; then
      [[ "$(stat -c '%d' "${destination}")" == "${common_device}" ]] ||
        fail "Restore target is on another filesystem; use a native application restore: ${destination}"
    fi
  done
  if [[ -e "${target}" ]]; then
    if [[ "${path}" == "${LEGACY_GLANCES_FILE}" ]]; then
      [[ -f "${target}" ]] || fail "Restore target must be a regular file: ${target}"
    else
      [[ -d "${target}" ]] || fail "Restore target must be a directory: ${target}"
    fi
  fi
  [[ -e "${target}" && "${force}" -ne 1 ]] || return 0
  first_entry="$(find "${target}" -mindepth 1 -print -quit)" || fail "Cannot inspect restore target: ${target}"
  if [[ -f "${target}" || -n "${first_entry}" ]]; then
    fail "Refusing to overwrite non-empty ${target}. Stop the stack, take a fresh backup, then rerun with --force."
  fi
}

restore_stage_archive() {
  local archive="$1" path
  RESTORE_STAGE_DIR="$(mktemp -d "${RESTORE_COMMON_PATH}/.restore-configs.XXXXXX")" || fail "Failed to create restore staging directory."
  RESTORE_ATTEMPTED=()
  RESTORE_CREATED_PARENTS=()
  RESTORE_COMMITTED=0
  trap restore_cleanup EXIT
  trap 'exit 130' INT
  trap 'exit 143' TERM

  mkdir "${RESTORE_STAGE_DIR}/new" "${RESTORE_STAGE_DIR}/originals" "${RESTORE_STAGE_DIR}/rejected"
  tar -xzf "${archive}" -C "${RESTORE_STAGE_DIR}/new"
  if [[ -n "$(find "${RESTORE_STAGE_DIR}/new" -type l -print -quit)" ]]; then
    fail "Archive contains symbolic links; restore aborted."
  fi
  find "${RESTORE_STAGE_DIR}/new" -perm /6000 -exec chmod a-s {} +
  for path in "${RESTORE_SELECTED[@]}"; do
    if [[ "${path}" == "${LEGACY_GLANCES_FILE}" ]]; then
      [[ -f "${RESTORE_STAGE_DIR}/new/${path}" ]] || fail "Archived Glances config is not a regular file."
    else
      [[ -d "${RESTORE_STAGE_DIR}/new/${path}" ]] || fail "Archived configuration is not a directory: ${path}"
    fi
    chown -R "${PUID}:${PGID}" "${RESTORE_STAGE_DIR}/new/${path}" || fail "Failed to prepare ownership for ${path}."
    mkdir -p "${RESTORE_STAGE_DIR}/originals/${path%/*}" "${RESTORE_STAGE_DIR}/rejected/${path%/*}"
  done
}

restore_replace_target() {
  local path="$1" parent target
  parent="${RESTORE_COMMON_PATH}/${path%/*}"
  if [[ ! -d "${parent}" ]]; then
    mkdir "${parent}"
    RESTORE_CREATED_PARENTS+=("${parent}")
    chown "${PUID}:${PGID}" "${parent}"
    chmod 0750 "${parent}"
  fi
  target="${RESTORE_COMMON_PATH}/${path}"
  RESTORE_ATTEMPTED+=("${path}")
  if [[ -e "${target}" ]]; then
    mv -- "${target}" "${RESTORE_STAGE_DIR}/originals/${path}" || fail "Failed to preserve existing ${path}."
  fi
  mv -- "${RESTORE_STAGE_DIR}/new/${path}" "${target}" || fail "Failed to replace ${path}; rolling back."
}

# ---------------------------------------------------------------------------
# Dispatcher
# ---------------------------------------------------------------------------

usage() {
  cat <<'USAGE'
Usage: scripts/stack.sh <command> [options]

Commands:
  setup            Interactive setup and .env generation
  doctor           Read-only environment and Compose validation (--fix-env is opt-in)
  security-check   Read-only VPN, isolation, and routing checks on the running stack
  backup           Config-only backup archive under COMMON_PATH/Backups
  restore          Allowlisted config restore with dry-run and overwrite protection
  help             Show this help

Run scripts/stack.sh <command> --help for command options. Relative paths given
on the command line resolve from the current directory; COMMON_PATH in .env
resolves from the repository root.
USAGE
}

main() {
  local subcommand="${1:-}"
  [[ $# -eq 0 ]] || shift

  case "${subcommand}" in
    setup) cmd_setup "$@" ;;
    doctor|security-check) cmd_diagnostic "${subcommand}" "$@" ;;
    backup) cmd_backup "$@" ;;
    restore) cmd_restore "$@" ;;
    help|-h|--help) usage ;;
    "")
      usage >&2
      exit 1
      ;;
    *)
      log_err "Unknown command: ${subcommand}"
      usage >&2
      exit 1
      ;;
  esac
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
  main "$@"
fi
