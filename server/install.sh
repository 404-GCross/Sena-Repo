#!/usr/bin/env bash
set -Eeuo pipefail

SERVICE_NAME="sena-repo"
DEFAULT_REPO_URL="https://github.com/404-GCross/Sena-Repo.git"
DEFAULT_REPO_REF="main"

ACTION="install"
DATA_ACTION="ask"
REQUESTED_DATA_PATH="${SENA_DATA_PATH:-}"
REQUESTED_REPO_URL="${SENA_REPO_URL:-}"
REQUESTED_REPO_REF="${SENA_REPO_REF:-}"
REQUESTED_CHANNEL="${SENA_CHANNEL:-}"
CHECK_ONLY="false"
while [ "$#" -gt 0 ]; do
  arg="$1"
  shift
  case "$arg" in
    --install)
      ACTION="install"
      ;;
    --update)
      ACTION="update"
      ;;
    --check)
      CHECK_ONLY="true"
      ;;
    --channel)
      [ "$#" -gt 0 ] || {
        printf '[sena-repo] ERROR: --channel requires a value (dev|beta|release)\n' >&2
        exit 2
      }
      REQUESTED_CHANNEL="$1"
      shift
      ;;
    --channel=*)
      REQUESTED_CHANNEL="${arg#--channel=}"
      ;;
    --uninstall)
      ACTION="uninstall"
      ;;
    --purge-data)
      [ "$DATA_ACTION" != "keep" ] || {
        printf '[sena-repo] ERROR: --keep-data and --purge-data cannot be used together\n' >&2
        exit 2
      }
      DATA_ACTION="purge"
      ;;
    --keep-data)
      [ "$DATA_ACTION" != "purge" ] || {
        printf '[sena-repo] ERROR: --keep-data and --purge-data cannot be used together\n' >&2
        exit 2
      }
      DATA_ACTION="keep"
      ;;
    -h|--help)
      cat <<'EOF'
Sena Repo server bare-metal installer.

Usage:
  sudo bash server/install.sh [--channel dev|beta|release]
  sudo bash server/install.sh --update
  sudo bash server/install.sh --check
  sudo bash server/install.sh --uninstall [--keep-data|--purge-data]

Version channels:
  --channel dev      Latest main branch (default, rolling)
  --channel release  Latest v* tag without a suffix (alias: stable)
  --channel beta     Latest v* tag with a suffix (beta/rc)
  Every interactive run (install or update) asks which channel to use; pressing
  Enter keeps the current channel. The choice is stored in the install root, so
  later `senacli update` keeps following that channel.

Update behavior:
  --update      Fetch the latest source from SENA_REPO_URL/SENA_REPO_REF,
                reuse a verified Python environment for code-only updates, then stop the
                service, switch, and run a health check. A failed update restores
                the previous release and restarts it. Use senacli update --force
                to rebuild the environment even when dependencies are unchanged.
  --check       Check the remote source revision without installing or updating.

Supported Linux package managers:
  apt-get, dnf, yum, zypper, pacman. systemd is still required.

Environment overrides:
  SENA_INSTALL_ROOT=/opt/sena-repo
  SENA_DATA_PATH=/var/lib/sena-repo
  SENA_GAMES_PATH=/srv/sena-repo/games
  SENA_PATCH_DIR=/srv/sena-repo/steam_patch
  SENA_HOST=0.0.0.0
  SENA_PORT=11451
  SENA_PYTHON_BIN=/usr/bin/python3.11
  SENA_REPO_URL=https://github.com/404-GCross/Sena-Repo.git
                 (mirrors and self-hosted git URLs work too, for example
                  https://gh-proxy.com/https://github.com/404-GCross/Sena-Repo.git)
  SENA_REPO_REF=main
  SENA_CHANNEL=dev|beta|release
  SENA_GH_MIRROR=https://gh-proxy.com/
                 (prefix used when the GitHub URL is unreachable; set it to an
                  empty value to disable the fallback)
  SENA_HIKARINAGI_CLIENT_ID=...
  SENA_HIKARINAGI_CLIENT_SECRET=...
  SENA_HIKARINAGI_SCOPE=catalog:full

Uninstall data options:
  --keep-data   Keep the database, generated data, and server configuration.
  --purge-data  Remove the database, generated data, and server configuration.
  If neither is provided, the script asks when an interactive terminal is available.
EOF
      exit 0
      ;;
    *)
      echo "Unknown argument: $arg" >&2
      exit 2
      ;;
  esac
done

INSTALL_ROOT="${SENA_INSTALL_ROOT:-/opt/sena-repo}"
APP_DIR="$INSTALL_ROOT/server"
VENV_DIR="$INSTALL_ROOT/venv"
REPO_CACHE_DIR="$INSTALL_ROOT/repo"
CONTROL_INSTALLER="$INSTALL_ROOT/install.sh"
CONTROL_UNINSTALLER="$INSTALL_ROOT/uninstall.sh"
CLI_BIN="/usr/local/bin/senacli"
VERSION_FILE="$INSTALL_ROOT/.version"
ENV_DIR="/etc/sena-repo"
ENV_FILE="$ENV_DIR/sena-repo.env"
SERVICE_FILE="/etc/systemd/system/$SERVICE_NAME.service"
DATA_PATH="${SENA_DATA_PATH:-/var/lib/sena-repo}"
GAMES_PATH="${SENA_GAMES_PATH:-/srv/sena-repo/games}"
PATCH_DIR="${SENA_PATCH_DIR:-/srv/sena-repo/steam_patch}"
HOST_VALUE="${SENA_HOST:-0.0.0.0}"
PORT_VALUE="${SENA_PORT:-11451}"
REPO_URL="${SENA_REPO_URL:-$DEFAULT_REPO_URL}"
REPO_REF="${SENA_REPO_REF:-$DEFAULT_REPO_REF}"
GH_MIRROR="${SENA_GH_MIRROR-https://gh-proxy.com/}"
VERSION_VALUE=""
PYTHON_BIN="${SENA_PYTHON_BIN:-}"
HIKARINAGI_CLIENT_ID="${SENA_HIKARINAGI_CLIENT_ID:-}"
HIKARINAGI_CLIENT_SECRET="${SENA_HIKARINAGI_CLIENT_SECRET:-}"
HIKARINAGI_SCOPE="${SENA_HIKARINAGI_SCOPE:-}"

TEMP_DIR=""
GIT_LAST_ERROR=""
TAGS_LIST=""
TAGS_FETCH_ERROR=""
NEXT_SERVER=""
NEXT_VENV=""
PREV_SERVER=""
PREV_VENV=""
PERSIST_CHANNEL=""
REUSE_VENV=false
EXPECTED_SHA="${SENA_EXPECTED_SHA:-}"
STAGING=false
ROLLBACK_DIR=""
ROLLBACK_ARMED=false
SNAPSHOT_READY=false
PREVIOUS_VERSION=""

log() {
  printf '[sena-repo] %s\n' "$*" >&2
}

die() {
  printf '[sena-repo] ERROR: %s\n' "$*" >&2
  exit 1
}

cleanup() {
  local status=$?
  trap - EXIT
  if [ "$ROLLBACK_ARMED" = true ]; then
    if rollback_update; then
      log "previous release restored and verified"
    else
      log "rollback could not be verified; recovery files kept at $ROLLBACK_DIR"
      ROLLBACK_DIR=""
    fi
    [ "$status" != 0 ] || status=1
  fi
  if [ -n "$ROLLBACK_DIR" ]; then
    rm -rf -- "$ROLLBACK_DIR"
  fi
  if [ -n "$TEMP_DIR" ] && [ -d "$TEMP_DIR" ]; then
    rm -rf "$TEMP_DIR"
  fi
  # Staged files only exist when the update aborted before the switch-over.
  if [ "$STAGING" = true ]; then
    rm -rf "$NEXT_SERVER" "$NEXT_VENV"
  fi
  exit "$status"
}
trap cleanup EXIT

require_root() {
  if [ "$(id -u)" -ne 0 ]; then
    die "please run this installer as root, for example: sudo bash server/install.sh"
  fi
}

require_systemd() {
  command -v systemctl >/dev/null 2>&1 || die "systemctl not found; this installer currently requires systemd"
  [ -d /run/systemd/system ] || die "systemd is not running; this installer currently requires systemd"
}

validate_paths() {
  local normalized_install_root normalized_data_path
  case "$INSTALL_ROOT" in
    /*) ;;
    *) die "SENA_INSTALL_ROOT must be an absolute path: $INSTALL_ROOT" ;;
  esac
  case "$DATA_PATH" in
    /*) ;;
    *) die "SENA_DATA_PATH must be an absolute path: $DATA_PATH" ;;
  esac

  normalized_install_root="$(realpath -m -- "$INSTALL_ROOT")"
  normalized_data_path="$(realpath -m -- "$DATA_PATH")"
  case "$normalized_install_root" in
    ""|"/"|"/opt"|"/usr"|"/usr/local"|"/var"|"/srv"|"/etc")
      die "unsafe SENA_INSTALL_ROOT: $INSTALL_ROOT"
      ;;
  esac
  case "$normalized_data_path" in
    ""|"/"|"/opt"|"/usr"|"/usr/local"|"/var"|"/srv"|"/etc")
      die "unsafe SENA_DATA_PATH: $DATA_PATH"
      ;;
  esac

  INSTALL_ROOT="$normalized_install_root"
  DATA_PATH="$normalized_data_path"
  APP_DIR="$INSTALL_ROOT/server"
  VENV_DIR="$INSTALL_ROOT/venv"
  REPO_CACHE_DIR="$INSTALL_ROOT/repo"
  CONTROL_INSTALLER="$INSTALL_ROOT/install.sh"
  CONTROL_UNINSTALLER="$INSTALL_ROOT/uninstall.sh"
  CLI_BIN="/usr/local/bin/senacli"
  VERSION_FILE="$INSTALL_ROOT/.version"
  NEXT_SERVER="$INSTALL_ROOT/server.next"
  NEXT_VENV="$INSTALL_ROOT/venv.next"
  PREV_SERVER="$INSTALL_ROOT/server.prev"
  PREV_VENV="$INSTALL_ROOT/venv.prev"
}

data_exists() {
  [ -d "$DATA_PATH" ] || [ -f "$DATA_PATH" ] || [ -d "$ENV_DIR" ] || [ -f "$ENV_FILE" ]
}

load_existing_data_path() {
  local saved_data_path
  if [ -n "$REQUESTED_DATA_PATH" ] || [ ! -f "$ENV_FILE" ]; then
    return
  fi
  saved_data_path="$(sed -n 's/^SENA_DATA_PATH=//p' "$ENV_FILE" | head -n 1)"
  if [ -n "$saved_data_path" ]; then
    DATA_PATH="$saved_data_path"
  fi
}

load_service_port() {
  [ -f "$ENV_FILE" ] || return 0
  local port
  port="$(sed -nE 's/^[[:space:]]*SENA_PORT[[:space:]]*=[[:space:]]*(.*)$/\1/p' "$ENV_FILE" | tail -n 1)"
  [ -n "$port" ] || return 0
  port="$(printf '%s' "$port" | sed -E "s/[[:space:]]+$//; s/^\"(.*)\"$/\\1/; s/^'(.*)'$/\\1/")"
  if [[ "$port" =~ ^[0-9]{1,5}$ ]] && (( 10#$port >= 1 && 10#$port <= 65535 )); then
    PORT_VALUE="$((10#$port))"
  else
    die "invalid SENA_PORT in the service environment: $ENV_FILE"
  fi
}

load_existing_source_config() {
  local saved_repo_url saved_repo_ref
  if [ -n "$REQUESTED_REPO_URL" ] || [ -n "$REQUESTED_REPO_REF" ] || [ ! -f "$VERSION_FILE" ]; then
    return
  fi
  saved_repo_url="$(sed -n 's/^SOURCE_URL=//p' "$VERSION_FILE" | head -n 1)"
  saved_repo_ref="$(sed -n 's/^SOURCE_REF=//p' "$VERSION_FILE" | head -n 1)"
  if [ -n "$saved_repo_url" ]; then
    REPO_URL="$saved_repo_url"
  fi
  if [ -n "$saved_repo_ref" ]; then
    REPO_REF="$saved_repo_ref"
  fi
}

deployment_exists() {
  [ -e "$APP_DIR" ] || [ -e "$VENV_DIR" ] || [ -e "$SERVICE_FILE" ] || [ -f "$VERSION_FILE" ]
}

deployment_complete() {
  [ -x "$VENV_DIR/bin/python" ] || return 1
  [ -x "$APP_DIR/senacli.py" ] || return 1
  [ -x "$CLI_BIN" ] || return 1
  [ -f "$SERVICE_FILE" ] || return 1
  systemctl is-enabled "$SERVICE_NAME.service" >/dev/null 2>&1 || return 1
  return 0
}

installed_source_sha() {
  [ -f "$VERSION_FILE" ] || return 0
  sed -n 's/^SOURCE_SHA=//p' "$VERSION_FILE" | head -n 1
}

git_ls_remote() {
  local err_file output
  err_file="${TMPDIR:-/tmp}/sena-repo-git.$$.err"
  if command -v timeout >/dev/null 2>&1; then
    if ! output="$(timeout 30 git ls-remote "$@" 2>"$err_file")"; then
      GIT_LAST_ERROR="$(head -n 1 "$err_file" 2>/dev/null || true)"
      rm -f "$err_file"
      return 1
    fi
  elif ! output="$(git ls-remote "$@" 2>"$err_file")"; then
    GIT_LAST_ERROR="$(head -n 1 "$err_file" 2>/dev/null || true)"
    rm -f "$err_file"
    return 1
  fi
  rm -f "$err_file"
  printf '%s\n' "$output"
}

remote_source_sha() {
  local sha ref
  if command -v git >/dev/null 2>&1; then
    # Annotated tags need the peeled ref to match the installed commit sha.
    for ref in "${REPO_REF}^{}" "$REPO_REF"; do
      sha="$(git_ls_remote "$REPO_URL" "$ref" 2>/dev/null \
        | awk 'NR == 1 { print $1; exit }' || true)"
      if [ -n "$sha" ]; then
        printf '%s\n' "$sha"
        return 0
      fi
    done
  fi
  remote_ref_sha_via_http "$REPO_REF"
}

repo_url_reachable() {
  if ! command -v git >/dev/null 2>&1; then
    GIT_LAST_ERROR="git is not installed"
    return 1
  fi
  git_ls_remote "$REPO_URL" "${REPO_REF:-main}" >/dev/null 2>&1
}

git_https_helper_ok() {
  command -v git >/dev/null 2>&1 || return 1
  local exec_path
  exec_path="$(git --exec-path 2>/dev/null)" || return 1
  [ -n "$exec_path" ] && [ -x "$exec_path/git-remote-https" ]
}

switch_to_gh_mirror() {
  [ -n "$GH_MIRROR" ] || return 1
  case "$REPO_URL" in
    "$GH_MIRROR"*) return 1 ;;
  esac
  REPO_URL="${GH_MIRROR%/}/$REPO_URL"
  return 0
}

ensure_repo_url() {
  if repo_url_reachable; then
    return 0
  fi
  if [ -z "$REQUESTED_REPO_URL" ] && switch_to_gh_mirror; then
    log "unable to reach $DEFAULT_REPO_URL directly; using mirror $GH_MIRROR"
    if repo_url_reachable; then
      return 0
    fi
    log "warning: mirror $GH_MIRROR is not reachable either (${GIT_LAST_ERROR:-network error})"
  else
    log "warning: unable to reach $REPO_URL (${GIT_LAST_ERROR:-network error})"
  fi
  case "$GIT_LAST_ERROR" in
    *"git is not installed"*)
      log "warning: git is not installed; the source will be fetched as an archive instead"
      ;;
    *remote-https*|*"not a git command"*)
      log "warning: this git cannot use HTTPS (exec-path=$(git --exec-path 2>/dev/null || echo '?'), GIT_EXEC_PATH=${GIT_EXEC_PATH:-unset}); install a distro git or fix GIT_EXEC_PATH; the update will use the archive"
      ;;
  esac
  return 1
}

normalize_channel() {
  case "${1:-}" in
    stable) printf 'release\n' ;;
    dev|beta|release) printf '%s\n' "$1" ;;
    *) return 1 ;;
  esac
}

validate_channel() {
  normalize_channel "$1" >/dev/null \
    || die "unknown channel: $1 (expected dev, beta, or release)"
}

channel_from_ref() {
  case "${REPO_REF:-}" in
    main|master) printf 'dev\n' ;;
    v*-*) printf 'beta\n' ;;
    v*) printf 'release\n' ;;
    *) printf '\n' ;;
  esac
}

remote_tags_via_http() {
  local refs
  command -v curl >/dev/null 2>&1 || return 1
  case "$REPO_URL" in
    http://*|https://*) ;;
    *) return 1 ;;
  esac
  refs="$(curl -fsSL --retry 2 --max-time 30 \
    "$REPO_URL/info/refs?service=git-upload-pack" 2>/dev/null \
    | tr -d '\0' \
    | tr '\n' '|' || true)"
  [ -n "$refs" ] || return 1
  printf '%s' "$refs" \
    | grep -aoE 'refs/tags/v[^|^]*' \
    | sed 's#refs/tags/##' \
    | sort -u \
    | sort -rV
}

load_remote_tags() {
  local tags
  TAGS_LIST=""
  TAGS_FETCH_ERROR=""
  tags="$(git_ls_remote --tags --refs --sort=-v:refname "$REPO_URL" 'v*' 2>/dev/null \
    | sed -n 's#.*refs/tags/##p' || true)"
  if [ -n "$tags" ]; then
    TAGS_LIST="$tags"
    return 0
  fi
  if tags="$(remote_tags_via_http)"; then
    TAGS_LIST="$tags"
    return 0
  fi
  TAGS_FETCH_ERROR="${GIT_LAST_ERROR:-network error}"
  return 1
}

die_no_tags() {
  if [ -n "$TAGS_FETCH_ERROR" ]; then
    die "could not list release tags from $REPO_URL ($TAGS_FETCH_ERROR); retry, set SENA_REPO_URL/SENA_GH_MIRROR, or use --channel dev / --ref <tag>"
  fi
  die "no release tags on $REPO_URL yet; use --channel dev or --ref <tag>"
}

resolve_channel_ref() {
  local channel candidate tag
  channel="$(normalize_channel "${1:-}")" \
    || die "unknown channel: ${1:-} (expected dev, beta, or release)"
  case "$channel" in
    dev)
      printf 'main\n'
      ;;
    release)
      load_remote_tags || true
      tag=""
      while IFS= read -r candidate; do
        [ -n "$candidate" ] || continue
        case "$candidate" in *-*) continue ;; esac
        tag="$candidate"
        break
      done <<< "$TAGS_LIST"
      if [ -z "$tag" ]; then
        if [ -n "$TAGS_LIST" ]; then
          die "no release tag yet (no v* tag without a suffix); use --channel dev or --ref <tag>"
        fi
        die_no_tags
      fi
      printf '%s\n' "$tag"
      ;;
    beta)
      load_remote_tags || true
      tag=""
      while IFS= read -r candidate; do
        [ -n "$candidate" ] || continue
        tag="$candidate"
        break
      done <<< "$TAGS_LIST"
      [ -n "$tag" ] || die_no_tags
      case "$tag" in
        *-*) printf '%s\n' "$tag" ;;
        *) die "no pre-release available (the newest v* tag is a release: $tag); use --channel release or --ref <tag>" ;;
      esac
      ;;
  esac
}

describe_ref_channel() {
  case "$REPO_REF" in
    main|master) printf '开发版（%s）' "$REPO_REF" ;;
    v*-*) printf '测试版（%s）' "$REPO_REF" ;;
    v*) printf '稳定版（%s）' "$REPO_REF" ;;
    *) printf '%s' "$REPO_REF" ;;
  esac
}

prompt_for_channel() {
  local answer current
  [ -r /dev/tty ] || return 1
  current="$(describe_ref_channel)"
  {
    printf '\n[sena-repo] 当前通道：%s\n' "$current"
    printf '请选择要使用的版本通道：\n'
    printf '  1) 稳定版（最新正式版 tag）\n'
    printf '  2) 测试版（最新预发布 beta/rc tag）\n'
    printf '  3) 开发版（main，滚动最新）\n'
    printf '直接回车保持当前通道，通道 [回车=%s]: ' "$current"
  } > /dev/tty
  if ! IFS= read -r answer < /dev/tty; then
    return 1
  fi
  case "$answer" in
    1|stable|release) printf 'release\n' ;;
    2|beta) printf 'beta\n' ;;
    3|dev) printf 'dev\n' ;;
    *) printf '\n' ;;
  esac
}

source_project_version() {
  local source_dir="$1" value="" version_file
  for version_file in "$source_dir/../VERSION" "$source_dir/VERSION"; do
    [ -f "$version_file" ] || continue
    value="$(head -c 256 "$version_file" | tr -d '\r\n')"
    value="${value#v}"
    if [ "${#value}" -le 128 ] && [[ "$value" =~ ^[0-9]+\.[0-9]+\.[0-9]+(-[0-9A-Za-z]+([.-][0-9A-Za-z]+)*)?(\+[0-9A-Za-z]+([.-][0-9A-Za-z]+)*)?$ ]]; then
      printf '%s\n' "$value"
      return 0
    fi
  done
}

installed_version_value() {
  local source_dir="$1" sha
  case "$REPO_REF" in
    v*) printf '%s\n' "$REPO_REF"; return 0 ;;
  esac
  sha="$(git -C "$source_dir" rev-parse --short=7 HEAD 2>/dev/null || true)"
  if [ -z "$sha" ] && [ -f "$REPO_CACHE_DIR/.sena-source-sha" ]; then
    sha="$(head -n 1 "$REPO_CACHE_DIR/.sena-source-sha" 2>/dev/null | cut -c1-7 || true)"
  fi
  if [ -n "$sha" ]; then
    printf 'dev-%s\n' "$sha"
  else
    printf '%s\n' "$REPO_REF"
  fi
}

prompt_firewall_open() {
  local name="$1" command_text="$2" answer
  if [ -r /dev/tty ]; then
    printf '\n[sena-repo] %s 正在运行，但端口 %s/tcp 未放行。是否现在放行？[y/N] ' "$name" "$PORT_VALUE" > /dev/tty
    if IFS= read -r answer < /dev/tty; then
      case "$answer" in
        y|Y|yes|YES) return 0 ;;
      esac
    fi
    printf '[sena-repo] 已跳过；如需手动放行：%s\n' "$command_text" > /dev/tty
    return 1
  fi
  log "warning: $name is running but port $PORT_VALUE/tcp is not open; run: $command_text"
  return 1
}

ensure_firewall_port() {
  if command -v firewall-cmd >/dev/null 2>&1 && firewall-cmd --state >/dev/null 2>&1; then
    if firewall-cmd --query-port="$PORT_VALUE/tcp" >/dev/null 2>&1; then
      log "firewall: port $PORT_VALUE/tcp is already open (firewalld)"
      return 0
    fi
    if prompt_firewall_open "firewalld" "firewall-cmd --permanent --add-port=$PORT_VALUE/tcp && firewall-cmd --reload"; then
      firewall-cmd --permanent --add-port="$PORT_VALUE/tcp" >/dev/null 2>&1 || true
      firewall-cmd --reload >/dev/null 2>&1 || true
      log "firewall: opened $PORT_VALUE/tcp (firewalld)"
    fi
    return 0
  fi
  if command -v ufw >/dev/null 2>&1 && ufw status 2>/dev/null | grep -q "Status: active"; then
    if ufw status 2>/dev/null | grep -q "^$PORT_VALUE/tcp"; then
      log "firewall: port $PORT_VALUE/tcp is already allowed (ufw)"
      return 0
    fi
    if prompt_firewall_open "ufw" "ufw allow $PORT_VALUE/tcp"; then
      ufw allow "$PORT_VALUE/tcp" >/dev/null 2>&1 || true
      log "firewall: allowed $PORT_VALUE/tcp (ufw)"
    fi
  fi
}

check_remote_update() {
  local current_sha remote_sha
  current_sha="$(installed_source_sha)"
  if [ -z "$current_sha" ]; then
    log "installed source revision is unknown; update is required to record it"
    return 1
  fi

  remote_sha="$(remote_source_sha || true)"
  if [ -z "$remote_sha" ]; then
    log "unable to check the remote source revision"
    return 2
  fi
  if [ "$current_sha" = "$remote_sha" ]; then
    log "Sena Repo server is already up to date ($current_sha) at $INSTALL_ROOT"
    return 0
  fi

  log "update available: $current_sha -> $remote_sha"
  return 1
}

check_installation() {
  require_root
  load_existing_data_path
  load_existing_source_config
  validate_paths
  if ! deployment_exists; then
    log "Sena Repo server is not installed at $INSTALL_ROOT"
    log "run install.sh without --check to install it"
    return 1
  fi

  local saved_channel resolved_channel
  saved_channel="$(sed -n 's/^SOURCE_CHANNEL=//p' "$VERSION_FILE" 2>/dev/null | head -n 1)"
  if [ -z "$REQUESTED_REPO_REF" ] && [ -n "$saved_channel" ]; then
    # Follow the recorded channel so a release install is compared with the
    # newest release tag instead of the tag it was installed from.
    resolved_channel="$(resolve_channel_ref "$saved_channel" 2>/dev/null || true)"
    if [ -n "$resolved_channel" ]; then
      REPO_REF="$resolved_channel"
    fi
  fi

  local check_status=0
  check_remote_update || check_status=$?
  case "$check_status" in
    0)
      return 0
      ;;
    1)
      return 1
      ;;
    *)
      return 2
      ;;
  esac
}

detect_arch() {
  local machine
  machine="$(uname -m)"
  case "$machine" in
    x86_64|amd64)
      log "detected architecture: amd64"
      ;;
    aarch64|arm64)
      log "detected architecture: arm64"
      ;;
    armv7l|armv7*|armhf)
      log "detected architecture: arm32; using bare-metal Python deployment"
      ;;
    armv6l|armv6*)
      log "detected architecture: armv6; install will try, but this is not officially supported"
      ;;
    *)
      log "detected architecture: $machine; install will try, but this is not officially supported"
      ;;
  esac
}

install_system_dependencies() {
  if command -v apt-get >/dev/null 2>&1; then
    export DEBIAN_FRONTEND=noninteractive
    local missing=0 pkg
    for pkg in ca-certificates curl git python3 python3-venv python3-pip \
      python3-dev build-essential pkg-config libffi-dev libssl-dev \
      libxml2-dev libxslt1-dev zlib1g-dev; do
      dpkg -s "$pkg" >/dev/null 2>&1 || missing=1
    done
    if [ "$missing" = "0" ]; then
      log "system dependencies already installed"
    else
      log "installing system dependencies with apt-get"
      apt-get -qq update
      apt-get -qq install -y --no-install-recommends \
        ca-certificates \
        curl \
        git \
        python3 \
        python3-venv \
        python3-pip \
        python3-dev \
        build-essential \
        pkg-config \
        libffi-dev \
        libssl-dev \
        libxml2-dev \
        libxslt1-dev \
        zlib1g-dev
    fi
    apt-get -qq install -y --no-install-recommends p7zip-full || true
  elif command -v dnf >/dev/null 2>&1; then
    log "installing system dependencies with dnf"
    dnf install -y \
      ca-certificates \
      curl \
      git \
      python3 \
      python3-pip \
      python3-devel \
      gcc \
      gcc-c++ \
      make \
      pkgconf-pkg-config \
      libffi-devel \
      openssl-devel \
      libxml2-devel \
      libxslt-devel \
      zlib-devel
    dnf install -y 7zip || dnf install -y p7zip p7zip-plugins || true
  elif command -v yum >/dev/null 2>&1; then
    log "installing system dependencies with yum"
    yum install -y \
      ca-certificates \
      curl \
      git \
      python3 \
      python3-pip \
      python3-devel \
      gcc \
      gcc-c++ \
      make \
      pkgconfig \
      libffi-devel \
      openssl-devel \
      libxml2-devel \
      libxslt-devel \
      zlib-devel
    yum install -y p7zip p7zip-plugins || true
  elif command -v zypper >/dev/null 2>&1; then
    log "installing system dependencies with zypper"
    zypper --non-interactive refresh || true
    zypper --non-interactive install --no-recommends \
      ca-certificates \
      curl \
      git \
      python3 \
      python3-pip \
      python3-devel \
      gcc \
      gcc-c++ \
      make \
      pkg-config \
      libffi-devel \
      libopenssl-devel \
      libxml2-devel \
      libxslt-devel \
      zlib-devel
    zypper --non-interactive install --no-recommends 7zip \
      || zypper --non-interactive install --no-recommends p7zip \
      || true
  elif command -v pacman >/dev/null 2>&1; then
    log "installing system dependencies with pacman"
    pacman -Sy --needed --noconfirm \
      ca-certificates \
      curl \
      git \
      python \
      python-pip \
      base-devel \
      pkgconf \
      libffi \
      openssl \
      libxml2 \
      libxslt \
      zlib \
      p7zip
  else
    log "no supported package manager found; continuing without automatic dependency installation"
    log "please ensure Python 3.10+, pip, venv, git, curl, build tools, OpenSSL/libffi/libxml2/libxslt/zlib headers, and 7z are installed"
  fi

  ensure_python_runtime
  warn_if_archive_tool_missing
}

python_version_ok() {
  "$1" - <<'PY' >/dev/null 2>&1
import sys
raise SystemExit(0 if sys.version_info >= (3, 10) else 1)
PY
}

ensure_python_runtime() {
  if [ -n "$PYTHON_BIN" ]; then
    command -v "$PYTHON_BIN" >/dev/null 2>&1 || die "SENA_PYTHON_BIN not found: $PYTHON_BIN"
    python_version_ok "$PYTHON_BIN" || die "SENA_PYTHON_BIN must point to Python 3.10 or newer: $PYTHON_BIN"
    return
  fi

  local candidate
  for candidate in python3.12 python3.11 python3.10 python3; do
    if command -v "$candidate" >/dev/null 2>&1 && python_version_ok "$candidate"; then
      PYTHON_BIN="$(command -v "$candidate")"
      log "using Python runtime: $PYTHON_BIN"
      return
    fi
  done

  die "Python 3.10 or newer is required; install it or set SENA_PYTHON_BIN=/path/to/python3"
}

archive_tool_available() {
  command -v 7zz >/dev/null 2>&1 \
    || command -v 7z >/dev/null 2>&1 \
    || command -v 7za >/dev/null 2>&1
}

warn_if_archive_tool_missing() {
  if archive_tool_available; then
    return
  fi
  log "warning: 7z was not found; .rar/.7z Steam patch archive inspection will be unavailable until 7z/p7zip is installed"
  log "warning: on RHEL/Rocky/Alma/openEuler, you may need to enable EPEL or install the 7zip/p7zip package manually"
}

local_server_dir() {
  local script_dir
  script_dir="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" >/dev/null 2>&1 && pwd -P || true)"
  if [ -n "$script_dir" ] && [ -f "$script_dir/requirements.txt" ] && [ -f "$script_dir/main.py" ]; then
    printf '%s\n' "$script_dir"
    return 0
  fi
  return 1
}

run_git_source_fetch() {
  if command -v timeout >/dev/null 2>&1; then
    timeout 300 git -C "$REPO_CACHE_DIR" fetch --quiet --depth 1 origin "$REPO_REF"
  else
    git -C "$REPO_CACHE_DIR" fetch --quiet --depth 1 origin "$REPO_REF"
  fi
}

run_git_source_clone() {
  if command -v timeout >/dev/null 2>&1; then
    timeout 300 git clone --quiet --depth 1 --branch "$REPO_REF" "$REPO_URL" "$REPO_CACHE_DIR"
  else
    git clone --quiet --depth 1 --branch "$REPO_REF" "$REPO_URL" "$REPO_CACHE_DIR"
  fi
}

archive_url_for_ref() {
  local ref="$1" base="$REPO_URL"
  case "$base" in
    *.git) base="${base%.git}" ;;
  esac
  case "$base" in
    *github.com/*) ;;
    *) return 1 ;;
  esac
  printf '%s/archive/%s.tar.gz\n' "$base" "$ref"
}

remote_ref_sha_via_http() {
  local ref="$1" refs sha
  command -v curl >/dev/null 2>&1 || return 1
  case "$REPO_URL" in
    http://*|https://*) ;;
    *) return 1 ;;
  esac
  refs="$(curl -fsSL --retry 2 --max-time 30 \
    "$REPO_URL/info/refs?service=git-upload-pack" 2>/dev/null \
    | tr '\n' '|' \
    | grep -aoE '[0-9a-f]{40} refs/(heads|tags)/[^|]*' || true)"
  [ -n "$refs" ] || return 1
  sha="$(printf '%s\n' "$refs" | awk -v ref="$ref" '
    $2 == "refs/tags/" ref "^{}" { peeled = $1 }
    $2 == "refs/tags/" ref || $2 == "refs/heads/" ref { plain = $1 }
    END { if (peeled) print peeled; else if (plain) print plain }
  ')"
  [ -n "$sha" ] || return 1
  printf '%s\n' "$sha"
}

fetch_source_via_archive() {
  local ref="$1" url tmp sha
  command -v curl >/dev/null 2>&1 || return 1
  command -v tar >/dev/null 2>&1 || return 1
  url="$(archive_url_for_ref "${EXPECTED_SHA:-$ref}")" || return 1
  tmp="$(mktemp -d)"
  if ! curl -fsSL --retry 2 --max-time 600 "$url" -o "$tmp/source.tar.gz"; then
    rm -rf "$tmp"
    return 1
  fi
  if [ -n "$EXPECTED_SHA" ] && ! "$PYTHON_BIN" - "$tmp/source.tar.gz" "$EXPECTED_SHA" <<'PY'
import sys, tarfile
with tarfile.open(sys.argv[1], 'r:gz') as archive:
    root = archive.next()
    commit = archive.pax_headers.get('comment')
    matches = commit == sys.argv[2] if commit else root and root.isdir() and root.name.endswith('-' + sys.argv[2])
    sys.exit(0 if matches else 1)
PY
  then
    log "archive does not identify the confirmed commit; running server unchanged"
    rm -rf "$tmp"
    return 1
  fi
  rm -rf "$REPO_CACHE_DIR"
  mkdir -p "$REPO_CACHE_DIR"
  if ! tar -xzf "$tmp/source.tar.gz" -C "$REPO_CACHE_DIR" --strip-components=1; then
    rm -rf "$tmp" "$REPO_CACHE_DIR"
    return 1
  fi
  rm -rf "$tmp"
  sha="${EXPECTED_SHA:-$(remote_ref_sha_via_http "$ref" || true)}"
  if [ -n "$sha" ]; then
    printf '%s\n' "$sha" > "$REPO_CACHE_DIR/.sena-source-sha"
  fi
  return 0
}

remote_server_dir() {
  mkdir -p "$INSTALL_ROOT"
  local attempt source_ok="false"
  if ! git_https_helper_ok; then
    log "warning: git cannot use HTTPS (exec-path=$(git --exec-path 2>/dev/null || echo '?'), GIT_EXEC_PATH=${GIT_EXEC_PATH:-unset}); using the archive download"
    if [ -z "$REQUESTED_REPO_URL" ]; then
      # Keep the archive fallback on the same mirror the git path would use.
      switch_to_gh_mirror >/dev/null 2>&1 || true
    fi
  elif [ -z "$EXPECTED_SHA" ] && ! ensure_repo_url; then
    log "warning: git cannot reach $REPO_URL; using the archive download"
  else
  # git transport is usable; fetch or clone the source.
  if [ -d "$REPO_CACHE_DIR/.git" ]; then
    log "updating cached source from $REPO_URL ($REPO_REF)"
    for attempt in 1 2 3; do
      git -C "$REPO_CACHE_DIR" remote set-url origin "$REPO_URL"
      if run_git_source_fetch && git -C "$REPO_CACHE_DIR" -c advice.detachedHead=false checkout --quiet --force FETCH_HEAD; then
        source_ok="true"
        break
      fi
      log "source fetch failed (attempt $attempt/3)"
      switch_to_gh_mirror && log "switched source to mirror $GH_MIRROR" || true
      sleep 3
    done
  else
    log "cloning source from $REPO_URL ($REPO_REF)"
    for attempt in 1 2 3; do
      rm -rf "$REPO_CACHE_DIR"
      if run_git_source_clone; then
        source_ok="true"
        break
      fi
      log "source clone failed (attempt $attempt/3)"
      switch_to_gh_mirror && log "switched source to mirror $GH_MIRROR" || true
      sleep 3
    done
  fi
  fi

  if [ "$source_ok" != "true" ]; then
    log "warning: git could not fetch the source; falling back to the archive download"
    fetch_source_via_archive "$REPO_REF" \
      || die "failed to fetch $REPO_REF from $REPO_URL; set SENA_REPO_URL to another mirror or check the network"
  fi

  [ -f "$REPO_CACHE_DIR/server/requirements.txt" ] || die "server requirements not found in the fetched source"
  if [ -n "$EXPECTED_SHA" ] && [ "$source_ok" = true ]; then
    [ "$(git -C "$REPO_CACHE_DIR" rev-parse HEAD)" = "$EXPECTED_SHA" ] \
      || die "the remote ref changed after confirmation; running server unchanged, rerun senacli update"
  fi
  printf '%s\n' "$REPO_CACHE_DIR/server"
}

resolve_source_server_dir() {
  if [ "$ACTION" = "update" ]; then
    log "update requested; ignoring local source tree and fetching the latest remote source"
    remote_server_dir
  elif local_server_dir >/dev/null 2>&1; then
    local_server_dir
  else
    remote_server_dir
  fi
}

stop_service_if_exists() {
  if [ -f "$SERVICE_FILE" ] || systemctl is-active --quiet "$SERVICE_NAME.service"; then
    systemctl stop "$SERVICE_NAME.service"
  fi
}

can_reuse_venv() {
  [ "$ACTION" = update ] && [ "${SENA_REBUILD_VENV:-0}" != 1 ] || return 1
  [ -x "$VENV_DIR/bin/python" ] && cmp -s "$APP_DIR/requirements.txt" "$NEXT_SERVER/requirements.txt" || return 1
  local runtime version
  runtime="$(realpath "$PYTHON_BIN")" && [ "$(realpath "$VENV_DIR/bin/python")" = "$runtime" ] || return 1
  version="$("$PYTHON_BIN" -c 'import platform; print(platform.python_version())')" || return 1
  grep -Fxq "version = $version" "$VENV_DIR/pyvenv.cfg" || return 1
  "$VENV_DIR/bin/python" -m pip --isolated check >/dev/null 2>&1 &&
    "$VENV_DIR/bin/python" -m pip --isolated install --dry-run --no-index --disable-pip-version-check \
      -r "$NEXT_SERVER/requirements.txt" >/dev/null 2>&1 &&
    "$VENV_DIR/bin/python" -I -c 'import fastapi, uvicorn, sqlalchemy, aiosqlite, bcrypt, cryptography, PIL.Image, lxml.etree' >/dev/null 2>&1
}

prepare_next_tree() {
  local source_dir="$1"

  log "staging the next release in $NEXT_SERVER"
  STAGING=true
  rm -rf "$NEXT_SERVER" "$NEXT_VENV" || return 1
  mkdir -p "$NEXT_SERVER" || return 1
  cp -a "$source_dir/." "$NEXT_SERVER/" || return 1
  local project_version
  project_version="$(source_project_version "$source_dir")"
  if [ -n "$project_version" ]; then
    printf '%s\n' "$project_version" > "$NEXT_SERVER/VERSION" || return 1
  fi

  local started=$SECONDS pip_log="$INSTALL_ROOT/pip-install.log"
  if [ "$ACTION" = update ]; then
    log "checking the existing Python environment (service keeps running)"
    if can_reuse_venv; then
      REUSE_VENV=true
      log "Python environment verified in $((SECONDS - started))s; skipping dependency installation"
      return 0
    fi
  fi
  log "preparing a new Python environment (service keeps running); dependency log: $pip_log"
  "$PYTHON_BIN" -m venv "$NEXT_VENV" || return 1
  : >"$pip_log"
  chmod 600 "$pip_log" 2>/dev/null || true
  if ! "$NEXT_VENV/bin/python" -m pip install --upgrade pip setuptools wheel \
      --disable-pip-version-check >"$pip_log" 2>&1; then
    log "Python bootstrap failed; last 40 lines of $pip_log:"
    tail -n 40 "$pip_log" >&2
    return 1
  fi
  if ! "$NEXT_VENV/bin/python" -m pip install --no-input --disable-pip-version-check \
      --progress-bar off -r "$NEXT_SERVER/requirements.txt" >>"$pip_log" 2>&1; then
    log "Python dependency installation failed; last 40 lines of $pip_log:"
    tail -n 40 "$pip_log" >&2
    return 1
  fi
  log "Python environment ready in $((SECONDS - started))s (log: $pip_log)"
}

activate_next_tree() {
  log "switching to the staged release"
  if [ -e "$APP_DIR" ]; then
    mv "$APP_DIR" "$PREV_SERVER"
  fi
  if [ "$REUSE_VENV" != true ]; then
    if [ -e "$VENV_DIR" ]; then
      mv "$VENV_DIR" "$PREV_VENV"
    fi
    mv "$NEXT_VENV" "$VENV_DIR"
  fi
  mv "$NEXT_SERVER" "$APP_DIR"
}

update_snapshot() {
  "$PYTHON_BIN" -I -B "$ROLLBACK_DIR/update_files.py" "$1" "$ROLLBACK_DIR" "$DATA_PATH" \
    "$ENV_FILE" "$SERVICE_FILE" "$CONTROL_INSTALLER" "$CONTROL_UNINSTALLER" "$CLI_BIN" "$VERSION_FILE"
}

prepare_switch() {
  ROLLBACK_DIR="$(mktemp -d "$INSTALL_ROOT/.switch-XXXXXXXX")"
  PREV_SERVER="$ROLLBACK_DIR/server"
  PREV_VENV="$ROLLBACK_DIR/venv"
  local helper="$NEXT_SERVER/services/update_files.py"
  [ -f "$helper" ] || helper="$APP_DIR/services/update_files.py"
  if [ -f "$helper" ]; then
    cp "$helper" "$ROLLBACK_DIR/update_files.py"
  elif [ -d "$APP_DIR" ]; then
    die "missing update snapshot helper; the running installation was not touched"
  fi
  if [ -d "$APP_DIR" ]; then
    exec 7>>"$INSTALL_ROOT/.update-gate"
    flock -n 7 || die "a write is still active; retry the update when it has finished"
    check_update_locks
    if [ -f "$ENV_FILE" ]; then
      PREVIOUS_VERSION="$(sed -n 's/^SENA_VERSION=//p' "$ENV_FILE" | tail -n 1 | tr -d '\042\047\r')"
    fi
  fi
  stop_service_if_exists
  if [ -d "$APP_DIR" ]; then
    ROLLBACK_ARMED=true
    update_snapshot backup
    SNAPSHOT_READY=true
    if [ -f "$APP_DIR/config.yaml" ]; then
      cp -a --remove-destination "$APP_DIR/config.yaml" "$NEXT_SERVER/config.yaml"
    fi
  fi
}

cleanup_previous_release() {
  if [ -e "$PREV_SERVER" ]; then
    rm -rf -- "$INSTALL_ROOT/server.prev"
    mv -- "$PREV_SERVER" "$INSTALL_ROOT/server.prev"
    log "previous release kept at $INSTALL_ROOT/server.prev"
  fi
}

rollback_update() {
  log "restoring the previous release"
  [ -d "$ROLLBACK_DIR" ] || return 1
  if [ -e "$PREV_SERVER" ]; then
    stop_service_if_exists || return 1
    if [ -e "$APP_DIR" ]; then mv -- "$APP_DIR" "$ROLLBACK_DIR/server.failed" || return 1; fi
    mv -- "$PREV_SERVER" "$APP_DIR" || return 1
    if [ -e "$PREV_VENV" ]; then
      if [ -e "$VENV_DIR" ]; then mv -- "$VENV_DIR" "$ROLLBACK_DIR/venv.failed" || return 1; fi
      mv -- "$PREV_VENV" "$VENV_DIR" || return 1
    fi
    if [ "$SNAPSHOT_READY" = true ]; then
      update_snapshot restore || return 1
    fi
  fi
  start_service && wait_for_health "$PREVIOUS_VERSION"
}

check_health_response() {
  if [ -f "$ROLLBACK_DIR/update_files.py" ]; then
    "$PYTHON_BIN" -I -B "$ROLLBACK_DIR/update_files.py" health "$1"
  else
    # An older release selected for a fresh install predates the snapshot helper.
    "$PYTHON_BIN" -I -B -c 'import json, sys
body = json.load(sys.stdin)
sys.exit(0 if body.get("status") == "ok" and body.get("version") == sys.argv[1] else 1)' "$1"
  fi
}

wait_for_health() {
  local deadline url response expected="${1:-}"
  url="http://127.0.0.1:$PORT_VALUE/api/health"
  log "waiting for service health on port $PORT_VALUE"
  if ! command -v curl >/dev/null 2>&1 && [ -z "$expected" ]; then
    deadline=$((SECONDS + 30))
    while [ "$SECONDS" -lt "$deadline" ]; do
      if systemctl is-active --quiet "$SERVICE_NAME.service"; then
        return 0
      fi
      sleep 1
    done
    return 1
  fi
  deadline=$((SECONDS + 120))
  while [ "$SECONDS" -lt "$deadline" ]; do
    if response="$(curl -fsS --noproxy '*' --max-time 3 "$url" 2>/dev/null)"; then
      if [ -z "$expected" ]; then return 0; fi
      if check_health_response "$expected" <<<"$response" 2>/dev/null &&
        systemctl is-active --quiet "$SERVICE_NAME.service"; then return 0; fi
    fi
    sleep 1
  done
  return 1
}

service_log_tail() {
  if command -v journalctl >/dev/null 2>&1; then
    journalctl -u "$SERVICE_NAME.service" -n 40 --no-pager 2>&1 || true
    return 0
  fi
  systemctl --no-pager -n 40 -l status "$SERVICE_NAME.service" 2>&1 || true
}

check_update_locks() {
  local lock="$DATA_PATH/.restore.lock"
  [ -e "$lock" ] || return 0
  command -v flock >/dev/null 2>&1 || return 0
  if ! ( exec 9>>"$lock"; flock -n 9 ) 2>/dev/null; then
    die "a restore is running ($lock); wait for it to finish, then run the update again"
  fi
}

install_control_scripts() {
  local name
  log "installing persistent control scripts to $INSTALL_ROOT"
  for name in install.sh uninstall.sh; do
    install -m 0755 "$APP_DIR/$name" "$ROLLBACK_DIR/$name.new"
    mv -f -- "$ROLLBACK_DIR/$name.new" "$INSTALL_ROOT/$name"
  done
}

install_cli_command() {
  log "installing senacli to $CLI_BIN"
  chmod 0755 "$APP_DIR/senacli.py"
  cat > "$CLI_BIN" <<EOF
#!/usr/bin/env bash
if [ "\$(id -u)" -ne 0 ]; then
  if [ -t 0 ] && command -v sudo >/dev/null 2>&1; then
    exec sudo -- "\$0" "\$@"
  fi
  printf '[senacli] 需要管理员权限，请使用：sudo senacli %s\n' "\$*" >&2
  exit 2
fi
exec "$VENV_DIR/bin/python" "$APP_DIR/senacli.py" "\$@"
EOF
  chmod 0755 "$CLI_BIN"
}

remove_cli_command() {
  if [ -L "$CLI_BIN" ]; then
    local target
    target="$(readlink "$CLI_BIN" 2>/dev/null || true)"
    if [ "$target" = "$APP_DIR/senacli.py" ]; then
      rm -f -- "$CLI_BIN"
    fi
    return
  fi
  if [ -f "$CLI_BIN" ] && grep -Fq "$APP_DIR/senacli.py" "$CLI_BIN" 2>/dev/null; then
    rm -f -- "$CLI_BIN"
  fi
}

write_version_metadata() {
  local source_dir="$1"
  local source_sha metadata_tmp channel project_version
  project_version="$(source_project_version "$source_dir")"
  source_sha="$(git -C "$source_dir" rev-parse HEAD 2>/dev/null || true)"
  if [ -z "$source_sha" ] && [ -f "$REPO_CACHE_DIR/.sena-source-sha" ]; then
    source_sha="$(head -n 1 "$REPO_CACHE_DIR/.sena-source-sha" 2>/dev/null || true)"
  fi
  [ -n "$source_sha" ] || return 0

  channel="${PERSIST_CHANNEL:-}"
  if [ -z "$channel" ]; then
    channel="$(channel_from_ref)"
  fi

  metadata_tmp="$VERSION_FILE.tmp"
  umask 022
  {
    printf 'SOURCE_SHA=%s\n' "$source_sha"
    printf 'SOURCE_VERSION=%s\n' "$project_version"
    printf 'SOURCE_URL=%s\n' "$REPO_URL"
    printf 'SOURCE_REF=%s\n' "$REPO_REF"
    printf 'SOURCE_CHANNEL=%s\n' "$channel"
  } > "$metadata_tmp"
  mv -f -- "$metadata_tmp" "$VERSION_FILE"
}

update_env_version() {
  [ -n "$VERSION_VALUE" ] || return 0
  [ -f "$ENV_FILE" ] || return 0
  local current tmp
  current="$(sed -n 's/^SENA_VERSION=//p' "$ENV_FILE" | head -n 1)"
  [ "$current" = "$VERSION_VALUE" ] && return 0
  tmp="$ENV_FILE.tmp"
  (
    umask 077
    { grep -v '^SENA_VERSION=' "$ENV_FILE" || true; } > "$tmp"
    printf 'SENA_VERSION=%s\n' "$VERSION_VALUE" >> "$tmp"
  )
  mv -f -- "$tmp" "$ENV_FILE"
  log "updated SENA_VERSION=$VERSION_VALUE in $ENV_FILE"
}

write_environment_file() {
  mkdir -p "$ENV_DIR" "$DATA_PATH" "$GAMES_PATH" "$PATCH_DIR"

  if [ -f "$ENV_FILE" ]; then
    log "keeping existing environment file: $ENV_FILE"
    update_env_version
    return
  fi

  log "writing environment file: $ENV_FILE"
  (
    umask 077
    {
      printf 'SENA_HOST=%s\n' "$HOST_VALUE"
      printf 'SENA_PORT=%s\n' "$PORT_VALUE"
      printf 'SENA_DATA_PATH=%s\n' "$DATA_PATH"
      printf 'SENA_GAMES_PATH=%s\n' "$GAMES_PATH"
      printf 'SENA_PATCH_DIR=%s\n' "$PATCH_DIR"
      printf 'SENA_VERSION=%s\n' "$VERSION_VALUE"
      if [ -n "$HIKARINAGI_CLIENT_ID" ]; then
        printf 'SENA_HIKARINAGI_CLIENT_ID=%s\n' "$HIKARINAGI_CLIENT_ID"
      fi
      if [ -n "$HIKARINAGI_CLIENT_SECRET" ]; then
        printf 'SENA_HIKARINAGI_CLIENT_SECRET=%s\n' "$HIKARINAGI_CLIENT_SECRET"
      fi
      if [ -n "$HIKARINAGI_SCOPE" ]; then
        printf 'SENA_HIKARINAGI_SCOPE=%s\n' "$HIKARINAGI_SCOPE"
      fi
    } > "$ENV_FILE"
  )
}

write_systemd_service() {
  log "writing systemd service: $SERVICE_FILE"
  cat > "$SERVICE_FILE" <<EOF
[Unit]
Description=Sena Repo Server
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
WorkingDirectory=$APP_DIR
EnvironmentFile=$ENV_FILE
ExecStart=$VENV_DIR/bin/python -m uvicorn main:app --host \${SENA_HOST} --port \${SENA_PORT} --loop asyncio
Restart=on-failure
RestartSec=5

[Install]
WantedBy=multi-user.target
EOF
}

start_service() {
  log "starting $SERVICE_NAME"
  systemctl daemon-reload || return 1
  systemctl enable --now "$SERVICE_NAME.service" || return 1
  systemctl --no-pager --full status "$SERVICE_NAME.service" || true
}

lock_install_root() {
  mkdir -p "$INSTALL_ROOT"
  command -v flock >/dev/null 2>&1 || die "flock is required to safely update the server"
  exec 8>>"$INSTALL_ROOT/.install.lock"
  flock -n 8 || die "another server update is active"
}

configure_update_access() {
  [ -f "$APP_DIR/cli/update_access.py" ] || return 0
  SENA_INSTALL_ROOT="$INSTALL_ROOT" SENA_DATA_PATH="$DATA_PATH" \
    "$VENV_DIR/bin/python" -I -B -c '
import sys
from pathlib import Path
sys.path.insert(0, sys.argv[1])
from cli import update_access
if hasattr(update_access, "install_access"):
    update_access.install_access(Path(sys.argv[2]), interactive=sys.argv[3] != "1", locked=True)
' "$APP_DIR" "$DATA_PATH" "${SENA_UPDATE_NONINTERACTIVE:-0}" \
    || log "warning: unable to configure client update access; rerun the installer to retry"
}

install_or_update() {
  local source_dir
  require_root
  require_systemd
  validate_paths
  lock_install_root
  detect_arch
  install_system_dependencies
  source_dir="$(resolve_source_server_dir)"
  VERSION_VALUE="$(installed_version_value "$source_dir")"
  if [ "$ACTION" = "update" ]; then
    log "updating Sena Repo server from $REPO_URL ($REPO_REF)"
  else
    log "installing Sena Repo server"
  fi

  check_update_locks
  # Everything that can fail on the network or on disk happens while the old
  # release is still running and untouched.
  prepare_next_tree "$source_dir" \
    || die "failed to prepare the new release; the running server was not touched"

  prepare_switch
  activate_next_tree
  write_environment_file
  install_control_scripts
  install_cli_command
  write_systemd_service
  if start_service && wait_for_health "$VERSION_VALUE"; then
    write_version_metadata "$source_dir"
    ROLLBACK_ARMED=false
    exec 7>&-
    configure_update_access
    cleanup_previous_release
    ensure_firewall_port
    log "done"
    log "server URL: http://$(hostname -I 2>/dev/null | awk '{print $1}'):$PORT_VALUE"
    log "config file: $ENV_FILE"
    return 0
  fi

  service_log_tail >&2 || true
  die "service start or health check failed. See: journalctl -u $SERVICE_NAME -n 100"
}

uninstall_service() {
  require_root
  load_existing_data_path
  load_existing_source_config
  validate_paths
  lock_install_root
  local program_exists="false"
  if [ -e "$APP_DIR" ] || [ -e "$VENV_DIR" ] || [ -e "$SERVICE_FILE" ]; then
    program_exists="true"
  fi

  if [ "$program_exists" = "false" ] && data_exists; then
    log "server program files are already absent, but database or configuration data remain"
  fi

  log "stopping $SERVICE_NAME"
  if [ -f /etc/systemd/system/sena-repo-updater.socket ]; then
    systemctl disable --now sena-repo-updater.socket >/dev/null 2>&1 || true
    rm -f /etc/systemd/system/sena-repo-updater.{socket,service}
  fi
  rm -f "$INSTALL_ROOT/.update-state.json" "$INSTALL_ROOT/.update-gate"
  systemctl stop "$SERVICE_NAME.service" >/dev/null 2>&1 || true
  systemctl disable "$SERVICE_NAME.service" >/dev/null 2>&1 || true
  rm -f "$SERVICE_FILE"
  systemctl daemon-reload >/dev/null 2>&1 || true
  remove_cli_command
  rm -f "$INSTALL_ROOT/.install.lock"
  rm -rf "$APP_DIR" "$VENV_DIR" "$REPO_CACHE_DIR"

  case "$DATA_ACTION" in
    ask)
      if data_exists; then
        if [ -t 0 ] && [ -t 1 ]; then
          printf '[sena-repo] Delete database, generated data, and server configuration? [y/N] '
          local answer
          read -r answer
          case "$answer" in
            y|Y|yes|YES|Yes)
              DATA_ACTION="purge"
              ;;
            *)
              DATA_ACTION="keep"
              ;;
          esac
        else
          log "non-interactive uninstall: keeping database and configuration"
          log "run again with --purge-data to remove them"
          DATA_ACTION="keep"
        fi
      else
        DATA_ACTION="keep"
      fi
      ;;
  esac

  if [ "$DATA_ACTION" = "purge" ]; then
    case "$DATA_PATH" in
      ""|"/"|"/opt"|"/usr"|"/usr/local"|"/var"|"/srv"|"/etc")
        die "refusing to remove unsafe data path: $DATA_PATH"
        ;;
    esac
    log "removing database and generated data: $DATA_PATH"
    rm -rf -- "$DATA_PATH"
    rm -rf -- "$INSTALL_ROOT/update-backups"
    rm -f -- "$INSTALL_ROOT/.update-access.json"
    log "removing server configuration: $ENV_DIR"
    rm -rf -- "$ENV_DIR"
    rm -f -- "$CONTROL_INSTALLER" "$CONTROL_UNINSTALLER"
    rmdir "$INSTALL_ROOT" >/dev/null 2>&1 || true
  else
    log "uninstalled server program files; data and config were kept"
    log "kept data: $DATA_PATH"
    log "kept config: $ENV_FILE"
    log "uninstaller kept at: $CONTROL_UNINSTALLER"
  fi
}

# The independent updater sources only the staging helpers.
if [[ "${BASH_SOURCE[0]:-$0}" != "$0" ]]; then
  return 0
fi

case "$ACTION" in
  install|update)
    if [ "$CHECK_ONLY" = "true" ]; then
      [ "$ACTION" = "install" ] || die "--check cannot be combined with --update"
      [ "$DATA_ACTION" = "ask" ] || die "--check cannot be combined with uninstall data options"
      check_installation
      exit $?
    fi
    if [ "$DATA_ACTION" != "ask" ]; then
      die "--keep-data and --purge-data can only be used with --uninstall"
    fi
    require_root
    load_existing_data_path
    load_existing_source_config
    load_service_port
    validate_paths
    if [ -n "$REQUESTED_CHANNEL" ]; then
      validate_channel "$REQUESTED_CHANNEL"
      REQUESTED_CHANNEL="$(normalize_channel "$REQUESTED_CHANNEL")"
    fi
    if [ -n "$EXPECTED_SHA" ]; then
      [[ "$ACTION" = update && "$EXPECTED_SHA" =~ ^[0-9a-f]{40}$ ]] || die "invalid expected update commit"
    else
      ensure_repo_url || true
    fi
    selected_channel=""
    if [ -n "$REQUESTED_CHANNEL" ]; then
      selected_channel="$REQUESTED_CHANNEL"
    elif [ -z "$REQUESTED_REPO_REF" ]; then
      selected_channel="$(prompt_for_channel || true)"
    fi
    if [ -n "$selected_channel" ] && [ -z "$REQUESTED_REPO_REF" ]; then
      REPO_REF="$(resolve_channel_ref "$selected_channel")"
      log "selected channel: $selected_channel ($REPO_REF)"
    fi
    if [ -n "$selected_channel" ]; then
      PERSIST_CHANNEL="$selected_channel"
    fi
    if [ "$ACTION" = "install" ] && deployment_exists; then
      local_check_status=0
      check_remote_update || local_check_status=$?
      if [ "$local_check_status" -eq 0 ]; then
        if deployment_complete; then
          lock_install_root
          configure_update_access
          exit 0
        fi
        log "installation at $INSTALL_ROOT is incomplete; repairing it"
      elif [ "$local_check_status" -eq 2 ]; then
        die "version check failed; use --update to force an update"
      fi
      ACTION="update"
    fi
    install_or_update
    ;;
  uninstall)
    [ "$CHECK_ONLY" = "false" ] || die "--check cannot be combined with --uninstall"
    uninstall_service
    ;;
esac
