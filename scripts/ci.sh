#!/usr/bin/env bash
set -Eeuo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
CI_ENV_FILE=""
TEST_ROOT=""
NGINX_IMAGE=""
NGINX_TEST_CONTAINER=""

LAN_HOST_FIXTURES=(localhost 192.168.1.10 nas NAS.Local nas.lan nas.home nas.home.arpa nas.internal nas.localdomain '[fd00::1]')
PUBLIC_HOST_FIXTURES=(evil.example.com nas.example.com nas.local.example.org nas.home.arpa.example.com)

BASH_FILES=(
  "scripts/stack.sh"
  "scripts/ci.sh"
)

YAML_FILES=(
  "docker-compose.yml"
  ".github/workflows/ci.yml"
  ".yamllint.yml"
)

fail() {
  echo "ERROR: $*" >&2
  exit 1
}

cleanup() {
  if [[ -n "${CI_ENV_FILE}" && -f "${CI_ENV_FILE}" ]]; then
    rm -f "${CI_ENV_FILE}"
  fi
  if [[ -n "${TEST_ROOT}" && -d "${TEST_ROOT}" ]]; then
    rm -rf "${TEST_ROOT}"
  fi
  if [[ -n "${NGINX_TEST_CONTAINER}" ]]; then
    docker rm -f "${NGINX_TEST_CONTAINER}" >/dev/null 2>&1 || true
  fi
}

log_step() {
  echo
  echo "==> $*"
}

require_command() {
  command -v "$1" >/dev/null 2>&1 || fail "Missing required command: $1"
}

check_repo_safety() {
  log_step "Repository safety checks"

  if git -C "${REPO_ROOT}" ls-files --error-unmatch .env >/dev/null 2>&1; then
    fail ".env is tracked by git. Remove it from the index and keep secrets only in your local ignored file."
  fi

  if ! git -C "${REPO_ROOT}" check-ignore -q --no-index .env; then
    fail ".env is not ignored. Add it to .gitignore."
  fi

  local env_copy
  for env_copy in .env.tmp.ABC123 .env.bak; do
    git -C "${REPO_ROOT}" check-ignore -q --no-index "${env_copy}" || fail "${env_copy} is not ignored. Add .env.* to .gitignore."
  done
  if git -C "${REPO_ROOT}" check-ignore -q --no-index .env.example; then
    fail ".env.example is ignored. Keep !.env.example in .gitignore."
  fi

  if grep -Eq '^WIREGUARD_(PRIVATE_KEY|PUBLIC_KEY)=[^[:space:]].*$' "${REPO_ROOT}/.env.example"; then
    fail ".env.example contains a non-empty WireGuard key."
  fi
}

lint_shell() {
  log_step "Shell validation"
  (
    cd "${REPO_ROOT}"
    for file in "${BASH_FILES[@]}"; do
      bash -n "${file}"
    done
    shellcheck -x "${BASH_FILES[@]}"
  )
}

lint_yaml() {
  log_step "YAML validation"
  (
    cd "${REPO_ROOT}"
    yamllint -c .yamllint.yml "${YAML_FILES[@]}"
  )
}

validate_nginx() {
  log_step "nginx validation"
  # Variable upstreams resolve per request, so syntax checks need no running apps.
  docker run --rm -v "${REPO_ROOT}/nginx/conf.d:/etc/nginx/conf.d:ro" --entrypoint nginx "${NGINX_IMAGE}" -t
  test_nginx_behaviour "${NGINX_IMAGE}"
}

# Probes only nginx-answered routes, so no upstream or Docker DNS is needed.
test_nginx_behaviour() {
  local nginx_image="$1" host status headers attempt path

  log_step "nginx behaviour tests"
  NGINX_TEST_CONTAINER="$(docker run -d -v "${REPO_ROOT}/nginx/conf.d:/etc/nginx/conf.d:ro" "${nginx_image}")" ||
    fail "Failed to start the nginx test container."
  for attempt in {1..20}; do
    status="$(nginx_probe_status localhost /health || true)"
    [[ "${status}" != 200 ]] || break
    (( attempt < 20 )) || fail "nginx test container did not answer /health."
    sleep 0.5
  done

  for host in "${LAN_HOST_FIXTURES[@]}"; do
    status="$(nginx_probe_status "${host}:8090" /health)"
    [[ "${status}" == 200 ]] || fail "nginx rejected LAN host ${host} with ${status}."
  done
  for host in "${PUBLIC_HOST_FIXTURES[@]}"; do
    status="$(nginx_probe_status "${host}:8090" /health)"
    [[ "${status}" == 421 ]] || fail "nginx answered public host ${host} with ${status}, expected 421."
  done
  for path in / /homepage /homepage/ /assets/nas-cinema-bg.webp /unconfigured; do
    status="$(nginx_probe_status nas.local "${path}")"
    [[ "${status}" == 404 ]] || fail "nginx answered ${path} with ${status}, expected 404."
  done

  headers="$(docker exec "${NGINX_TEST_CONTAINER}" curl -sS -o /dev/null -D - -H 'Host: nas.local:8090' http://127.0.0.1/jellyfin)"
  grep -Eiq $'^location: /jellyfin/\r?$' <<< "${headers}" ||
    fail "nginx did not send a relative /jellyfin/ redirect: ${headers}"
  grep -Eiq '^x-content-type-options: nosniff' <<< "${headers}" ||
    fail "nginx did not send X-Content-Type-Options: nosniff."
  docker rm -f "${NGINX_TEST_CONTAINER}" >/dev/null
  NGINX_TEST_CONTAINER=""
}

nginx_probe_status() {
  docker exec "${NGINX_TEST_CONTAINER}" curl -sS -o /dev/null -w '%{http_code}' -H "Host: $1" "http://127.0.0.1$2"
}

validate_compose() {
  local rendered_config
  log_step "Compose validation"

  CI_ENV_FILE="$(mktemp)" || fail "Failed to create temporary env file."

  cp "${REPO_ROOT}/.env.example" "${CI_ENV_FILE}"
  cat >> "${CI_ENV_FILE}" <<'EOF'
WIREGUARD_ADDRESSES=10.64.0.2/32
WIREGUARD_PRIVATE_KEY=ci-private-key
EOF

  local compose=(docker compose --env-file "${CI_ENV_FILE}" -f "${REPO_ROOT}/docker-compose.yml")
  rendered_config="$("${compose[@]}" config --format json)"
  NGINX_IMAGE="$(jq -er '.services["nginx-proxy"].image' <<< "${rendered_config}")" ||
    fail "Cannot determine the nginx-proxy image."
  jq -e '.services.gluetun.environment.WIREGUARD_PRIVATE_KEY | strings | length > 0' <<< "${rendered_config}" >/dev/null ||
    fail "Compose does not pass the Mullvad private key to Gluetun."
  jq -e '.services |
    .gluetun.environment.HTTP_CONTROL_SERVER_ADDRESS == "127.0.0.1:8000" and
    .qbittorrent.network_mode == "service:gluetun" and
    ([to_entries[] | select(.value.ports | length > 0) | .key] | sort) == ["jellyseerr", "nginx-proxy"]
  ' <<< "${rendered_config}" >/dev/null || fail "Compose network isolation changed."
  jq -e '.services | (has("homarr") or has("glances")) | not' <<< "${rendered_config}" >/dev/null ||
    fail "Compose still includes a retired dashboard service."
  local policy="${REPO_ROOT}/gluetun/control.toml"
  jq -e --arg policy "${policy}" '.services.gluetun |
    .environment.HTTP_CONTROL_SERVER_AUTH_CONFIG_FILEPATH as $target |
    any(.volumes[]; .type == "bind" and .source == $policy and .target == $target and .read_only)
  ' <<< "${rendered_config}" >/dev/null || fail "Gluetun needs its read-only control policy."
  [[ "$(grep -v '^#' "${policy}")" == 'roles = []' ]] || fail "The control policy must grant no roles."
  # Change only the disposable fixture. A missing VPN key must fail preflight.
  sed -i '/^WIREGUARD_PRIVATE_KEY=/d' "${CI_ENV_FILE}"
  if env -u WIREGUARD_PRIVATE_KEY "${compose[@]}" config --quiet >/dev/null 2>&1; then
    fail "Compose accepted a missing Mullvad WireGuard private key."
  fi
}

test_data_scripts() {
  log_step "Data and ownership script tests"
  TEST_ROOT="$(mktemp -d)" || fail "Failed to create script test directory."
  test_restore_configs
  test_backup_publication
  test_setup_env
  test_security_helpers
  test_common_env_helpers
}

test_restore_configs() {
  local restore_env="${TEST_ROOT}/restore.env"
  local source_root="${TEST_ROOT}/backup source"
  local restore_root="${TEST_ROOT}/restore target"
  local archive
  local root_metadata
  local mode
  local bad_archive
  local mode_args=()

  log_step "Backup and restore regression tests"
  mkdir -p "${source_root}"/{Sonarr/Config,Jellyseerr/Config/logs,Glances,Homarr/AppData,Homepage/Config} "${restore_root}"
  printf '%s\n' 'original config' > "${source_root}/Sonarr/Config/config.xml"
  printf '%s\n' '{}' > "${source_root}/Jellyseerr/Config/settings.json"
  ln -s seerr-rotated.log "${source_root}/Jellyseerr/Config/logs/seerr.log"
  printf '%s\n' '[outputs]' > "${source_root}/Glances/glances.conf"
  printf '%s\n' 'legacy board' > "${source_root}/Homarr/AppData/board"
  printf '%s\n' 'legacy: retained' > "${source_root}/Homepage/Config/settings.yaml"
  printf "COMMON_PATH='%s'\nPUID='%s'\nPGID='%s'\n" "${source_root}" "$(id -u)" "$(id -g)" > "${restore_env}"
  "${REPO_ROOT}/scripts/stack.sh" backup --env-file "${restore_env}" --output-dir "${TEST_ROOT}/backups" >/dev/null 2>&1
  for archive in "${TEST_ROOT}"/backups/*.tar.gz; do
    [[ -f "${archive}" ]] || fail "Backup script did not create an archive."
  done
  printf "COMMON_PATH='%s'\nPUID='%s'\nPGID='%s'\n" "${restore_root}" "$(id -u)" "$(id -g)" > "${restore_env}"
  chmod 0770 "${restore_root}"
  root_metadata="$(stat -c '%u:%g:%a' "${restore_root}")"

  "${REPO_ROOT}/scripts/stack.sh" restore --env-file "${restore_env}" --archive "${archive}" --dry-run >/dev/null
  [[ -z "$(find "${restore_root}" -mindepth 1 -print -quit)" ]] || fail "Restore dry run created files."
  "${REPO_ROOT}/scripts/stack.sh" restore --env-file "${restore_env}" --archive "${archive}" >/dev/null
  cmp "${source_root}/Sonarr/Config/config.xml" "${restore_root}/Sonarr/Config/config.xml" || fail "Restored config contents differ."
  cmp "${source_root}/Jellyseerr/Config/settings.json" "${restore_root}/Jellyseerr/Config/settings.json" || fail "Seerr settings were lost."
  [[ ! -e "${restore_root}/Jellyseerr/Config/logs" ]] || fail "Seerr rotating logs were included."
  [[ ! -e "${restore_root}/Glances" && ! -e "${restore_root}/Homarr" ]] || fail "A new backup included retired dashboard data."

  # Older archives contain all three dashboard paths. Exercise rollback against
  # a legacy archive too, including the single-file Glances target.
  archive="${TEST_ROOT}/legacy.tar.gz"
  tar -czf "${archive}" -C "${source_root}" Sonarr/Config Homarr/AppData Glances/glances.conf Homepage/Config
  "${REPO_ROOT}/scripts/stack.sh" restore --env-file "${restore_env}" --archive "${archive}" --force >/dev/null
  cmp "${source_root}/Homarr/AppData/board" "${restore_root}/Homarr/AppData/board" || fail "Legacy Homarr archive was not restored."
  cmp "${source_root}/Glances/glances.conf" "${restore_root}/Glances/glances.conf" || fail "Restored Glances config contents differ."
  cmp "${source_root}/Homepage/Config/settings.yaml" "${restore_root}/Homepage/Config/settings.yaml" || fail "Legacy Homepage archive was not restored."
  [[ "$(stat -c '%u:%g:%a' "${restore_root}")" == "${root_metadata}" ]] || fail "Restore changed COMMON_PATH ownership or mode."
  [[ "$(stat -c '%u:%g' "${restore_root}/Sonarr/Config/config.xml")" == "$(id -u):$(id -g)" ]] || fail "Restored config ownership is incorrect."

  printf '%s\n' 'existing config' > "${restore_root}/Sonarr/Config/config.xml"
  printf '%s\n' 'stale database journal' > "${restore_root}/Sonarr/Config/stale.db-wal"
  mkdir "${restore_root}/Sonarr/Cache"
  printf '%s\n' 'keep cache' > "${restore_root}/Sonarr/Cache/keep"
  chmod 0770 "${restore_root}/Sonarr"
  local parent_metadata
  parent_metadata="$(stat -c '%u:%g:%a' "${restore_root}/Sonarr")"
  for mode in dry-run restore; do
    mode_args=()
    [[ "${mode}" != dry-run ]] || mode_args=(--dry-run)
    if "${REPO_ROOT}/scripts/stack.sh" restore --env-file "${restore_env}" --archive "${archive}" "${mode_args[@]}" >/dev/null 2>&1; then
      fail "Restore accepted a non-empty target without --force (${mode})."
    fi
  done
  [[ "$(< "${restore_root}/Sonarr/Config/config.xml")" == 'existing config' ]] || fail "Rejected restore changed existing data."

  head -c "$(( $(stat -c '%s' "${archive}") - 8 ))" "${archive}" > "${TEST_ROOT}/truncated.tar.gz"
  ln -s /etc/passwd "${source_root}/Sonarr/Config/link"
  tar -czf "${TEST_ROOT}/symlink.tar.gz" -C "${source_root}" Sonarr/Config
  rm "${source_root}/Sonarr/Config/link"
  mkfifo "${source_root}/Sonarr/Config/pipe"
  tar -czf "${TEST_ROOT}/special.tar.gz" -C "${source_root}" Sonarr/Config
  rm "${source_root}/Sonarr/Config/pipe"
  tar -czf "${TEST_ROOT}/disallowed.tar.gz" -C "${TEST_ROOT}" restore.env
  for bad_archive in truncated symlink special disallowed; do
    for mode in dry-run restore; do
      mode_args=()
      [[ "${mode}" != dry-run ]] || mode_args=(--dry-run)
      if "${REPO_ROOT}/scripts/stack.sh" restore --env-file "${restore_env}" --archive "${TEST_ROOT}/${bad_archive}.tar.gz" --force "${mode_args[@]}" >/dev/null 2>&1; then
        fail "Restore accepted ${bad_archive} archive (${mode})."
      fi
      [[ "$(< "${restore_root}/Sonarr/Config/config.xml")" == 'existing config' ]] || fail "Rejected ${bad_archive} restore changed existing data."
    done
  done
  test_restore_failures "${restore_env}" "${archive}" "${restore_root}"
  "${REPO_ROOT}/scripts/stack.sh" restore --env-file "${restore_env}" --archive "${archive}" --force --dry-run >/dev/null
  [[ -f "${restore_root}/Sonarr/Config/stale.db-wal" ]] || fail "Forced dry run changed files."
  "${REPO_ROOT}/scripts/stack.sh" restore --env-file "${restore_env}" --archive "${archive}" --force >/dev/null
  cmp "${source_root}/Sonarr/Config/config.xml" "${restore_root}/Sonarr/Config/config.xml" || fail "Forced restore did not replace existing config."
  [[ "$(stat -c '%u:%g:%a' "${restore_root}")" == "${root_metadata}" ]] || fail "Forced restore changed COMMON_PATH ownership or mode."
  [[ ! -e "${restore_root}/Sonarr/Config/stale.db-wal" ]] || fail "Forced restore retained a destination-only file."
  [[ "$(< "${restore_root}/Sonarr/Cache/keep")" == 'keep cache' ]] || fail "Forced restore changed a sibling cache."
  [[ "$(stat -c '%u:%g:%a' "${restore_root}/Sonarr")" == "${parent_metadata}" ]] || fail "Forced restore changed parent metadata."
}

test_restore_failures() {
  local restore_env="$1" archive="$2" restore_root="$3"
  local stub_dir="${TEST_ROOT}/restore-stubs" path mode link_target
  local mode_args=()

  mkdir "${stub_dir}" "${TEST_ROOT}/outside-restore"
  printf '%s\n' 'untouched' > "${TEST_ROOT}/outside-restore/keep"
  for path in Sonarr Sonarr/Config Glances/glances.conf; do
    mv "${restore_root}/${path}" "${restore_root}/${path}.ci-saved"
    link_target="${TEST_ROOT}/outside-restore"
    [[ "${path}" != Glances/glances.conf ]] || link_target="${TEST_ROOT}/missing-file"
    ln -s "${link_target}" "${restore_root}/${path}"
    for mode in dry-run restore; do
      mode_args=()
      [[ "${mode}" != dry-run ]] || mode_args=(--dry-run)
      if "${REPO_ROOT}/scripts/stack.sh" restore --env-file "${restore_env}" --archive "${archive}" --force "${mode_args[@]}" >/dev/null 2>&1; then
        fail "Restore accepted a symlink destination (${path}, ${mode})."
      fi
    done
    rm "${restore_root}/${path}"
    mv "${restore_root}/${path}.ci-saved" "${restore_root}/${path}"
  done
  [[ "$(< "${TEST_ROOT}/outside-restore/keep")" == untouched ]] || fail "Restore changed a symlink destination."

  cat > "${stub_dir}/mv" <<'EOF'
#!/usr/bin/env bash
for argument in "$@"; do
  case "${argument}" in
    */.restore-configs.*/new/Glances/glances.conf) exit 41 ;;
    */.restore-configs.*/originals/Sonarr/Config)
      # Restore uses mv -- SOURCE TARGET. Fail the recovery source, not the
      # initial move whose destination is the same preserved-original path.
      if [[ "${argument}" == "$2" && "${CI_FAIL_RECOVERY:-0}" == 1 ]]; then exit 42; fi
      ;;
  esac
done
exec "${CI_REAL_MV}" "$@"
EOF
  chmod +x "${stub_dir}/mv"
  printf '%s\n' 'old glances' > "${restore_root}/Glances/glances.conf"
  if CI_REAL_MV="$(command -v mv)" PATH="${stub_dir}:${PATH}" \
    "${REPO_ROOT}/scripts/stack.sh" restore --env-file "${restore_env}" --archive "${archive}" --force >/dev/null 2>&1; then
    fail "Restore succeeded despite an injected replacement failure."
  fi
  [[ "$(< "${restore_root}/Sonarr/Config/config.xml")" == 'existing config' ]] || fail "Failed restore did not roll back an earlier replacement."
  [[ -f "${restore_root}/Sonarr/Config/stale.db-wal" ]] || fail "Failed restore lost the original journal."
  [[ "$(< "${restore_root}/Glances/glances.conf")" == 'old glances' ]] || fail "Failed restore did not restore a displaced file."
  [[ -z "$(find "${restore_root}" -maxdepth 1 -name '.restore-configs.*' -print -quit)" ]] || fail "Successful recovery left restore staging files."

  local fresh_root="${TEST_ROOT}/fresh restore" failure_root="${TEST_ROOT}/recovery failure" original
  local failure_env="${TEST_ROOT}/failure.env"
  mkdir -p "${fresh_root}/Glances"
  printf '%s\n' 'old glances' > "${fresh_root}/Glances/glances.conf"
  printf "COMMON_PATH='%s'\nPUID='%s'\nPGID='%s'\n" "${fresh_root}" "$(id -u)" "$(id -g)" > "${failure_env}"
  if CI_REAL_MV="$(command -v mv)" PATH="${stub_dir}:${PATH}" \
    "${REPO_ROOT}/scripts/stack.sh" restore --env-file "${failure_env}" --archive "${archive}" --force >/dev/null 2>&1; then
    fail "Fresh restore succeeded despite an injected failure."
  fi
  [[ ! -e "${fresh_root}/Sonarr" ]] || fail "Failed restore left a previously absent target installed."
  [[ "$(< "${fresh_root}/Glances/glances.conf")" == 'old glances' ]] || fail "Fresh restore lost the existing config."

  cp -a "${restore_root}" "${failure_root}"
  printf "COMMON_PATH='%s'\nPUID='%s'\nPGID='%s'\n" "${failure_root}" "$(id -u)" "$(id -g)" > "${failure_env}"
  if CI_FAIL_RECOVERY=1 CI_REAL_MV="$(command -v mv)" PATH="${stub_dir}:${PATH}" \
    "${REPO_ROOT}/scripts/stack.sh" restore --env-file "${failure_env}" --archive "${archive}" --force > "${TEST_ROOT}/recovery.log" 2>&1; then
    fail "Restore succeeded despite failed recovery."
  fi
  original="$(find "${failure_root}" -path '*/originals/Sonarr/Config/config.xml' -print -quit)"
  [[ -n "${original}" && "$(< "${original}")" == 'existing config' ]] || fail "Failed recovery removed the preserved original."
  grep -q 'originals retained' "${TEST_ROOT}/recovery.log" || fail "Failed recovery did not report its recovery path."
}

test_backup_publication() {
  local stub_dir="${TEST_ROOT}/backup-stubs" backup_env="${TEST_ROOT}/publication.env"
  local output_dir="${TEST_ROOT}/publication archives" archive
  local archives=()

  log_step "Backup publication regression tests"
  mkdir "${stub_dir}"
  printf "COMMON_PATH='%s'\n" "${TEST_ROOT}/backup source" > "${backup_env}"
  cat > "${stub_dir}/date" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' 20260101-000000
EOF
  chmod +x "${stub_dir}/date"
  PATH="${stub_dir}:${PATH}" "${REPO_ROOT}/scripts/stack.sh" backup --env-file "${backup_env}" --output-dir "${output_dir}" >/dev/null 2>&1
  PATH="${stub_dir}:${PATH}" "${REPO_ROOT}/scripts/stack.sh" backup --env-file "${backup_env}" --output-dir "${output_dir}" >/dev/null 2>&1
  archives=("${output_dir}"/*.tar.gz)
  [[ "${#archives[@]}" -eq 2 ]] || fail "Same-second backups overwrote each other."
  for archive in "${archives[@]}"; do
    tar -tzf "${archive}" >/dev/null || fail "Published backup is not a valid archive."
    [[ "$(stat -c '%a' "${archive}")" == 600 ]] || fail "Published backup permissions are not restricted."
  done
  [[ -z "$(find "${output_dir}" -name '.media-stack-configs-*' -print -quit)" ]] || fail "Backup left a temporary archive."

  # A suffix that sorts last must not displace the newest same-second backup.
  mv "${archives[0]}" "${output_dir}/media-stack-configs-20260101-000000.zzzzzzz.tar.gz"
  printf '%s\n' 'latest' > "${TEST_ROOT}/backup source/Sonarr/Config/config.xml"
  PATH="${stub_dir}:${PATH}" "${REPO_ROOT}/scripts/stack.sh" backup --env-file "${backup_env}" \
    --output-dir "${output_dir}/" --keep 1 >/dev/null 2>&1
  archives=("${output_dir}"/*.tar.gz)
  [[ "${#archives[@]}" -eq 1 ]] || fail "Backup retention did not keep exactly one archive."
  [[ "$(tar -xOzf "${archives[0]}" Sonarr/Config/config.xml)" == latest ]] || fail "Backup retention removed the newest archive."

  ln -s config.xml "${TEST_ROOT}/backup source/Sonarr/Config/link"
  if "${REPO_ROOT}/scripts/stack.sh" backup --env-file "${backup_env}" --output-dir "${output_dir}" --keep 1 >/dev/null 2>&1; then
    fail "Backup published a configuration containing a symlink."
  fi
  unlink "${TEST_ROOT}/backup source/Sonarr/Config/link"
  [[ -f "${archives[0]}" ]] || fail "A failed backup pruned the last good archive."

  ln -s Sonarr "${TEST_ROOT}/backup source/Radarr"
  if "${REPO_ROOT}/scripts/stack.sh" backup --env-file "${backup_env}" --output-dir "${output_dir}" --keep 1 >/dev/null 2>&1; then
    fail "Backup followed a symlinked service directory."
  fi
  unlink "${TEST_ROOT}/backup source/Radarr"
  [[ -f "${archives[0]}" ]] || fail "A symlinked service pruned the last good archive."

  mkdir "${TEST_ROOT}/backup source/Radarr"
  touch "${TEST_ROOT}/backup source/Radarr/Config"
  if "${REPO_ROOT}/scripts/stack.sh" backup --env-file "${backup_env}" --output-dir "${output_dir}" --keep 1 >/dev/null 2>&1; then
    fail "Backup accepted a file where a configuration directory was required."
  fi
  unlink "${TEST_ROOT}/backup source/Radarr/Config"
  [[ -f "${archives[0]}" ]] || fail "An invalid configuration pruned the last good archive."

  cat > "${stub_dir}/tar" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' 'partial archive' > "$2"
exit 23
EOF
  chmod +x "${stub_dir}/tar"
  if PATH="${stub_dir}:${PATH}" "${REPO_ROOT}/scripts/stack.sh" backup --env-file "${backup_env}" \
    --output-dir "${TEST_ROOT}/failed archives" >/dev/null 2>&1; then
    fail "Backup succeeded despite an injected tar failure."
  fi
  [[ -z "$(find "${TEST_ROOT}/failed archives" -type f -print -quit)" ]] || fail "Failed backup left a partial archive."
}

test_setup_env() {
  local setup_env="${TEST_ROOT}/setup.env"
  local common_path="${TEST_ROOT}/media library"
  # shellcheck disable=SC2016
  local countries='United States $literal \n "quoted" #country'
  local invalid_value
  local index
  local mode path

  log_step "Setup env serialization regression tests"
  cp "${REPO_ROOT}/.env.example" "${setup_env}"
  cat >> "${setup_env}" <<EOF
COMMON_PATH='${common_path}'
PUID='$(id -u)'
PGID='$(id -g)'
SERVER_COUNTRIES='${countries}'
WIREGUARD_ADDRESSES='10.64.0.2/32'
WIREGUARD_PRIVATE_KEY='ci-private-key'
EOF
  # Accept all fourteen settings, then confirm the summary.
  for ((index=0; index<15; index++)); do printf '\n'; done > "${TEST_ROOT}/setup.answers"
  "${REPO_ROOT}/scripts/stack.sh" setup --env-file "${setup_env}" --force --no-color < "${TEST_ROOT}/setup.answers" > "${TEST_ROOT}/setup.log" 2>&1 || {
    cat "${TEST_ROOT}/setup.log"
    fail "Setup failed to generate an env file with spaces and literal characters."
  }
  [[ "$(stat -c '%a' "${setup_env}")" == 600 ]] || fail "Generated env file is not mode 0600."
  for path in Homarr Glances Gluetun/Auth; do
    [[ ! -e "${common_path}/${path}" ]] || fail "Setup provisioned retired ${path}."
  done
  if grep -E '^(HOMARR_|GLANCES_|GLUETUN_CONTROL_API_KEY=|JELLYSEERR_EXTERNAL_URL=)' "${setup_env}" >/dev/null; then
    fail "Setup wrote retired dashboard settings."
  fi
  (
    set -a
    # shellcheck disable=SC1090
    source "${setup_env}"
    # shellcheck disable=SC2153
    [[ "${COMMON_PATH}" == "${common_path}" && "${SERVER_COUNTRIES}" == "${countries}" ]] || fail "Generated env values did not reload literally in Bash."
  )
  env -u COMMON_PATH -u SERVER_COUNTRIES docker compose --env-file "${setup_env}" -f "${REPO_ROOT}/docker-compose.yml" config --environment > "${TEST_ROOT}/compose.env"
  grep -Fx "COMMON_PATH=${common_path}" "${TEST_ROOT}/compose.env" >/dev/null || fail "Compose changed COMMON_PATH."
  grep -Fx "SERVER_COUNTRIES=${countries}" "${TEST_ROOT}/compose.env" >/dev/null || fail "Compose changed SERVER_COUNTRIES."

  cp "${setup_env}" "${TEST_ROOT}/setup.saved"
  for invalid_value in "United 'States" $'United\nStates' $'United\rStates'; do
    cp "${TEST_ROOT}/setup.saved" "${setup_env}"
    # Double quotes let Bash load the single quote and line breaks.
    printf 'SERVER_COUNTRIES="%s"\n' "${invalid_value}" >> "${setup_env}"
    cp "${setup_env}" "${TEST_ROOT}/setup.expected"
    for mode in --force --non-interactive; do
      if "${REPO_ROOT}/scripts/stack.sh" setup --env-file "${setup_env}" "${mode}" --no-color < "${TEST_ROOT}/setup.answers" > "${TEST_ROOT}/setup.log" 2>&1; then
        fail "Setup accepted single quotes or line breaks (${mode})."
      fi
      cmp "${setup_env}" "${TEST_ROOT}/setup.expected" || fail "Invalid env serialization changed the existing file."
    done
  done
  cp "${TEST_ROOT}/setup.saved" "${setup_env}"
  {
    for ((index=0; index<6; index++)); do printf '\n'; done
    printf '%s\n' 'invalid-port'
    for ((index=0; index<12; index++)); do printf '\n'; done
  } > "${TEST_ROOT}/invalid.answers"
  if "${REPO_ROOT}/scripts/stack.sh" setup --env-file "${setup_env}" --force --no-color < "${TEST_ROOT}/invalid.answers" > "${TEST_ROOT}/setup.log" 2>&1; then
    fail "Setup accepted an invalid port."
  fi
  cmp "${setup_env}" "${TEST_ROOT}/setup.saved" || fail "Invalid settings changed the existing env file."

  # Missing defaults must not be persisted until all values are valid.
  grep -v '^JELLYFIN_RENDER_GID=' "${TEST_ROOT}/setup.saved" > "${setup_env}"
  printf "%s\n" "NGINX_PORT='65536'" >> "${setup_env}"
  cp "${setup_env}" "${TEST_ROOT}/setup.expected"
  if "${REPO_ROOT}/scripts/stack.sh" setup --env-file "${setup_env}" --non-interactive --no-color > "${TEST_ROOT}/setup.log" 2>&1; then
    fail "Non-interactive setup accepted an invalid port."
  fi
  cmp "${setup_env}" "${TEST_ROOT}/setup.expected" || fail "Setup wrote defaults before validating settings."

  grep -Ev '^(JELLYFIN_RENDER_GID|WIREGUARD_ALLOWED_IPS)=' \
    "${TEST_ROOT}/setup.saved" > "${setup_env}"
  "${REPO_ROOT}/scripts/stack.sh" setup --env-file "${setup_env}" --non-interactive --no-color > "${TEST_ROOT}/setup.log" 2>&1 || {
    cat "${TEST_ROOT}/setup.log"
    fail "Setup failed to fill in missing defaults."
  }
  [[ "$(stat -c '%a' "${setup_env}")" == 600 ]] || fail "Updated env file is not mode 0600."
  [[ -z "$(find "${TEST_ROOT}" -name 'setup.env.tmp.*' -print -quit)" ]] || fail "Setup left temporary env files behind."
  test_setup_preflight "${setup_env}"
}

test_setup_preflight() {
  local setup_env="$1" failing_env="${TEST_ROOT}/preflight.env"
  local stub="${TEST_ROOT}/failing-compose" expected_gid

  if [[ -e /dev/dri/renderD128 ]]; then
    expected_gid="$(stat -c '%g' /dev/dri/renderD128)"
  elif command -v getent >/dev/null && getent group render >/dev/null; then
    expected_gid="$(getent group render | awk -F: '{print $3}')"
  else
    expected_gid=109
  fi
  grep -Fx "JELLYFIN_RENDER_GID='${expected_gid}'" "${setup_env}" >/dev/null || fail "Setup did not persist the detected render GID."
  cat >> "${setup_env}" <<'EOF'
WIREGUARD_PUBLIC_KEY='legacy-unused-key'
WIREGUARD_ENDPOINT='legacy-unused-endpoint'
HOMARR_BASE_URL='unused'
GLUETUN_CONTROL_API_KEY='retired'
EOF
  cp "${setup_env}" "${TEST_ROOT}/legacy.expected"
  "${REPO_ROOT}/scripts/stack.sh" setup --env-file "${setup_env}" --non-interactive --no-color > "${TEST_ROOT}/setup.log" 2>&1 || fail "Setup rejected legacy keys."
  cmp "${setup_env}" "${TEST_ROOT}/legacy.expected" || fail "Setup rewrote legacy settings during reuse."

  awk '!/^COMMON_PATH=/' "${setup_env}" > "${failing_env}"
  printf "COMMON_PATH='%s'\n" "${TEST_ROOT}/unprovisioned" >> "${failing_env}"
  cat > "${stub}" <<'EOF'
#!/usr/bin/env bash
exit 1
EOF
  chmod +x "${stub}"
  if DOCKER_COMPOSE_BIN="${stub}" "${REPO_ROOT}/scripts/stack.sh" setup --env-file "${failing_env}" --non-interactive --no-color > "${TEST_ROOT}/setup.log" 2>&1; then
    fail "Setup ignored a failing Compose preflight."
  fi
  [[ ! -e "${TEST_ROOT}/unprovisioned" ]] || fail "Setup provisioned directories before failing preflight."
}

test_security_helpers() {
  local expected_repo="${REPO_ROOT}"
  log_step "Diagnostic regression tests"
  # Sourcing stack.sh only defines its helpers, so stubs can exercise policy
  # checks without Docker daemon access, live configuration, or network requests.
  (
    # shellcheck source=scripts/stack.sh
    source "${REPO_ROOT}/scripts/stack.sh"
    # shellcheck disable=SC2030 # Deliberately local to this test subshell.
    REPO_ROOT="${expected_repo}"
    # shellcheck disable=SC2317,SC2329 # Called indirectly through COMPOSE_CMD.
    compose_stub() {
      [[ "${PWD}" == "${expected_repo}" ]] || return 1
      printf '%s\n' fixture-container
    }
    # shellcheck disable=SC2034 # Read by the sourced run_compose function.
    COMPOSE_CMD=(compose_stub)
    cd "${TEST_ROOT}"
    [[ "$(security_get_service_container sonarr)" == fixture-container ]] || fail "Diagnostics resolved Compose from the caller directory."

    # shellcheck disable=SC2317,SC2329 # Called by the sourced HTTP probe.
    curl() {
      [[ "$*" == *'--connect-timeout 5'* && "$*" == *'--max-time 15'* ]] || fail "HTTP probe has no timeout."
      # On timeout curl reports status 000 and an empty redirect URL.
      if [[ "$*" == *'%{http_code}'* ]]; then printf '%s' 000; fi
      return 28
    }
    if security_http_status http://example.invalid >/dev/null; then fail "HTTP probe swallowed a transport failure."; fi
    if (security_expect_redirect_within /jellyfin/ /jellyfin/) >/dev/null 2>&1; then
      fail "Redirect check swallowed a transport failure."
    fi

    # shellcheck disable=SC2317,SC2329 # Called by the sourced redirect check.
    curl() {
      [[ "$*" == *'--connect-timeout 5'* && "$*" == *'--max-time 15'* ]] || fail "Redirect probe has no timeout."
      printf '%s' "${fixture_location}"
    }
    fixture_location='http://127.0.0.1:8090/jellyfin/web/'
    security_expect_redirect_within /jellyfin/ /jellyfin/ >/dev/null
    fixture_location=''
    security_expect_redirect_within /jellyfin/ /jellyfin/ >/dev/null
    fixture_location='http://127.0.0.1:8090/web/'
    if (security_expect_redirect_within /jellyfin/ /jellyfin/) >/dev/null 2>&1; then
      fail "Diagnostics accepted a redirect that escapes the Jellyfin prefix."
    fi

    # shellcheck disable=SC2317,SC2329 # Called indirectly through COMPOSE_CMD.
    compose_stub() {
      case "$*" in
        *'config --services') printf '%s\n' gluetun nginx-proxy jellyseerr sonarr flaresolverr ;;
        *'ps -q flaresolverr') ;;
        *'ps -q '*) printf 'id-%s\n' "${*: -1}" ;;
      esac
    }
    # Allowed services always publish; fixture_published adds one that must not.
    # shellcheck disable=SC2317,SC2329 # Called through DOCKER_BIN.
    docker_stub() {
      case "${*: -1}" in
        id-nginx-proxy|id-jellyseerr|"id-${fixture_published}") printf '%s\n' '0.0.0.0 8090' ;;
      esac
    }
    # shellcheck disable=SC2034 # Read by the sourced port check.
    DOCKER_BIN=docker_stub
    fixture_published=none
    security_assert_only_expected_published_ports >/dev/null
    fixture_published=sonarr
    if (security_assert_only_expected_published_ports) >/dev/null 2>&1; then
      fail "Port check accepted a published Sonarr port."
    fi

    test_vpn_diagnostics
  )
}

# Use the real parsers with container responses supplied by these fixtures.
test_vpn_diagnostics() {
  local fixture_json invalid
  # shellcheck disable=SC2317,SC2329 # Invoked by the sourced security checks.
  security_fetch_container_json() { printf '%s\n' "${fixture_json}"; }
  fixture_json=$'{\n  "ip": "192.0.2.1", "mullvad_exit_ip": true\n}'
  security_expect_mullvad_status gluetun fixture true >/dev/null
  fixture_json='{"ip":"192.0.2.2","mullvad_exit_ip":false}'
  security_expect_mullvad_status sonarr fixture false >/dev/null
  for invalid in 'invalid' '{}' '{"mullvad_exit_ip":"true"}' '{"nested":{"mullvad_exit_ip":true}}' '{"mullvad_exit_ip":false}'; do
    fixture_json="${invalid}"
    if (security_expect_mullvad_status gluetun fixture true) >/dev/null 2>&1; then
      fail "Mullvad check trusted a missing, invalid or false VPN flag."
    fi
  done

  # shellcheck disable=SC2317,SC2329 # Invoked by the sourced DHT check.
  security_fetch_qbittorrent_api_json() {
    case "$2" in
      app/preferences) printf '%s\n' "${fixture_json}" ;;
      transfer/info) printf '%s\n' '{ "dht_nodes": 12 }' ;;
    esac
  }
  fixture_json='{ "dht": true }'
  security_check_qbittorrent_dht fixture >/dev/null
  fixture_json='{"dht":"true"}'
  if (security_check_qbittorrent_dht fixture) >/dev/null 2>&1; then
    fail "DHT check accepted a string instead of a boolean."
  fi

  local loopback='tcp 0 0 127.0.0.1:8000 0.0.0.0:* LISTEN'
  security_listener_endpoints <<< "${loopback}" | security_control_listener_is_local ||
    fail "Loopback control listener was rejected."
  for invalid in 'tcp 0 0 0.0.0.0:8000 0.0.0.0:* LISTEN' 'tcp 0 0 :::8000 :::* LISTEN'; do
    if printf '%s\n' "${loopback}" "${invalid}" | security_listener_endpoints | security_control_listener_is_local; then
      fail "Control server check accepted a wildcard listener."
    fi
  done
  if security_listener_endpoints <<< 'tcp 0 0 127.0.0.1:8001 0.0.0.0:* LISTEN' | security_control_listener_is_local; then
    fail "Control server check accepted a missing listener."
  fi

  local http_result mount_writable=false
  # shellcheck disable=SC2317,SC2329 # Used in place of docker exec.
  control_probe_stub() {
    if [[ "$1" == inspect ]]; then
      printf '[{"Destination":"/gluetun/auth/config.toml","RW":%s}]\n' "${mount_writable}"
    elif [[ "$3" == sh ]]; then
      printf '%s\n' "${loopback}"
    else
      printf '%s\n' "${http_result}" >&2
      return 1
    fi
  }
  DOCKER_BIN=control_probe_stub
  http_result='HTTP/1.1 401 Unauthorized'
  security_check_gluetun_control_policy fixture >/dev/null
  if (mount_writable=true security_check_gluetun_control_policy fixture) >/dev/null 2>&1; then
    fail "Gluetun check accepted a writable policy."
  fi
  http_result='wget: download timed out'
  if (security_check_gluetun_control_policy fixture) >/dev/null 2>&1; then
    fail "Gluetun probe mistook a connection failure for an authentication denial."
  fi

  local tcp='tcp LISTEN 0 128 192.0.2.1%tun0:4500 0.0.0.0:*'
  local udp='udp UNCONN 0 0 192.0.2.1%tun0:4500 0.0.0.0:*'
  local endpoints
  endpoints="$(printf '%s\n' "${tcp}" "${udp}" | security_listener_endpoints)"
  security_tunnel_has_both_listeners 192.0.2.1 4500 <<< "${endpoints}" ||
    fail "Tunnel check rejected matching TCP and UDP sockets."
  if security_tunnel_has_both_listeners 192.0.2.1 450 <<< "${endpoints}"; then
    fail "Tunnel check accepted a partial port match."
  fi
  for invalid in 'tcp LISTEN 0 128 192.0.2.2%eth0:4500 *:*' 'udp 0 0 0.0.0.0:4500 0.0.0.0:*' 'tcp6 0 0 :::4500 :::* LISTEN'; do
    endpoints="$(printf '%s\n' "${tcp}" "${udp}" "${invalid}" | security_listener_endpoints)"
    if security_tunnel_has_both_listeners 192.0.2.1 4500 <<< "${endpoints}"; then
      fail "Tunnel check accepted a second listener outside the VPN."
    fi
  done
}

test_common_env_helpers() {
  local env_file="${TEST_ROOT}/crlf.env"
  # shellcheck disable=SC2031 # The helper test changes REPO_ROOT only in its own subshell.
  local common_lib="${REPO_ROOT}/scripts/stack.sh"

  log_step "Shared env helper regression tests"
  printf "COMMON_PATH='/srv/media'\r\nTZ='UTC'\r\n" > "${env_file}"
  chmod 0644 "${env_file}"
  (
    # shellcheck source=scripts/stack.sh
    source "${common_lib}"
    prepare_env_file "${env_file}" 0 2>/dev/null
    env_file_has_crlf "${env_file}" || fail "Read-only env preparation changed line endings."
    [[ "$(stat -c '%a' "${env_file}")" == 644 ]] || fail "Read-only env preparation changed permissions."
    prepare_env_file "${env_file}" 1 2>/dev/null
    ! env_file_has_crlf "${env_file}" || fail "Env repair left Windows line endings."
    [[ "$(stat -c '%a' "${env_file}")" == 600 ]] || fail "Env repair did not restrict permissions."
    load_env_file "${env_file}"
    [[ "${COMMON_PATH}" == /srv/media && "${TZ}" == UTC ]] || fail "Repaired env file did not load cleanly."
  )
}

main() {
  require_command git
  require_command bash
  require_command jq
  require_command shellcheck
  require_command yamllint
  require_command docker

  check_repo_safety
  lint_shell
  lint_yaml
  validate_compose
  validate_nginx
  test_data_scripts

  echo
  echo "CI checks passed."
}

trap cleanup EXIT

main "$@"
