#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
#
# deploy.sh -- install erectl and deploy an EIM or an EEM on this Linux host.
#
#   curl -fsSL https://raw.githubusercontent.com/erebine/container-agents/main/deploy.sh | bash -s -- eim --service
#   curl -fsSL https://raw.githubusercontent.com/erebine/container-agents/main/deploy.sh | bash -s -- eem --service
#
# It installs the latest erectl (deb, rpm, or the release binary), asks for the
# join key, and runs `erectl deploy`, which shows its plan and asks before it
# changes the host. Everything after eim or eem goes to `erectl deploy`. An EIM's
# hardware is detected unless --hardware-type or --mig names it.
#
# A project's join key also needs an API key with the management scope, because
# erectl reads the enrollment back through the API. The script asks for one
# unless root has an erectl configuration. A shared EIM key needs none.
#
# To answer the questions in advance (with --yes, nothing is asked):
#   EREBINE_EIM_JOIN_KEY or EREBINE_EEM_JOIN_KEY, EREBINE_API_KEY,
#   EREBINE_BASE_URL (https://<api host>/<project id>/v1)
set -euo pipefail

RELEASES="https://github.com/erebine"
DOCS="https://erebine.ai/docs"
SUDO=""
ERECTL=""
WORK=""

say() { printf '==> %s\n' "$*" >&2; }
die() { printf 'error: %s\n' "$*" >&2; exit 1; }
have() { command -v "$1" >/dev/null 2>&1; }

# ask VARIABLE PROMPT [DEFAULT] [hidden]: keep VARIABLE when the environment
# sets it, else read it from the terminal.
ask() {
  local name="$1" prompt="$2" default="${3:-}" value="${!1:-}"
  if [ -z "$value" ]; then
    [ -t 0 ] || die "no terminal to ask on: set $name"
    if [ "${4:-}" = hidden ]; then
      read -rsp "$prompt: " value && echo >&2
    else
      read -rp "$prompt${default:+ [$default]}: " value
    fi
    value="${value:-$default}"
  fi
  value="${value//[[:space:]]/}"
  [ -n "$value" ] || die "$name is empty"
  printf -v "$name" '%s' "$value"
}

pkg_install() {
  if have apt-get; then
    # A fresh host may have no package lists yet.
    $SUDO env DEBIAN_FRONTEND=noninteractive apt-get install -y "$@" \
      || { $SUDO apt-get update \
        && $SUDO env DEBIAN_FRONTEND=noninteractive apt-get install -y "$@"; }
  elif have dnf; then
    $SUDO dnf install -y "$@"
  else
    return 1
  fi
}

fetch() { curl -fL --progress-bar --retry 3 -o "$WORK/$2" "$RELEASES/$1/releases/latest/download/$2"; }

install_erectl() {
  local arch="$1" file
  if [ "$(dpkg --print-architecture 2>/dev/null)" = amd64 ]; then
    file="erectl_amd64.deb"
    say "Installing erectl ($file)"
    fetch deb "$file"
    pkg_install "$WORK/$file"
    ERECTL=/usr/bin/erectl
  elif have dnf && [ ! -e /run/ostree-booted ]; then
    file="erectl.$arch.rpm"
    say "Installing erectl ($file)"
    fetch rpm "$file"
    pkg_install "$WORK/$file"
    ERECTL=/usr/bin/erectl
  else
    file="erectl-Linux-$arch"
    say "Installing erectl ($file) to /usr/local/bin"
    fetch binaries "$file"
    $SUDO install -D -m 0755 "$WORK/$file" /usr/local/bin/erectl
    ERECTL=/usr/local/bin/erectl
  fi
  "$ERECTL" --version >/dev/null || die "$ERECTL does not run; it needs libzstd and libcurl"
}

# claims TOKEN: the JSON claims of a join key (ere-join-v1_<header>.<claims>.<signature>).
claims() {
  local body="${1#*.}"
  body="$(printf '%s' "${body%%.*}" | tr '_-' '/+')"
  while [ $((${#body} % 4)) -ne 0 ]; do body+="="; done
  printf '%s' "$body" | base64 -d 2>/dev/null | sed 's#\\/#/#g' || true
}

# claim NAME JSON: the claim's string value, or its first when it is a list.
claim() {
  local pattern="\"$1\"[[:space:]]*:[[:space:]]*\\[?[[:space:]]*\"([^\"]+)\""
  if [[ "$2" =~ $pattern ]]; then printf '%s' "${BASH_REMATCH[1]}"; fi
}

main() {
  local kind="${1:-}" arch label key_name token project origin base=""
  case "$kind" in
    -h | --help)
      echo "usage: deploy.sh eim|eem [erectl deploy options]   ($DOCS/erectl/deploy)"
      return
      ;;
  esac
  [ $# -eq 0 ] || shift

  [ "$(uname -s)" = Linux ] \
    || die "erectl deploys on Linux only. On a Mac, see $DOCS/eim/macos"
  arch="$(uname -m)"
  case "$arch" in x86_64 | aarch64) ;; *) die "no erectl build for $arch" ;; esac

  if [ -z "$kind" ]; then ask kind "Deploy an eim (inference) or an eem (execution)?"; fi
  case "$kind" in
    eim) label=EIM key_name=EREBINE_EIM_JOIN_KEY ;;
    eem) label=EEM key_name=EREBINE_EEM_JOIN_KEY ;;
    *) die "'$kind' is not a kind: say eim or eem" ;;
  esac

  if [ "$(id -u)" -ne 0 ]; then
    have sudo || die "run this as root, or install sudo"
    SUDO=sudo
  fi
  WORK="$(mktemp -d)"
  trap 'rm -rf "$WORK"' EXIT

  # Refuse before installing anything when the deploy could not start.
  case " $* " in
    *baremetal*) ;;
    *)
      have podman || have docker \
        || die "neither podman nor docker is installed. Install one, or see $DOCS/erectl/deploy#bare-metal"
      # erectl checks the image with skopeo when it deploys on podman.
      if have podman && ! have skopeo; then
        say "Installing skopeo"
        pkg_install skopeo || die "install skopeo: erectl needs it on podman"
      fi
      ;;
  esac

  install_erectl "$arch"

  ask "$key_name" "$label join key (not shown)" "" hidden
  token="${!key_name}"
  (umask 077 && printf '%s\n' "$token" >"$WORK/join-key" && : >"$WORK/env")

  # Only a shared EIM key, one that names no project, deploys without the API.
  token="$(claims "$token")"
  project="$(claim prj "$token")"
  if [ "$kind" = eim ] && [ -z "$project" ] && [ -n "$(claim jti "$token")" ]; then
    :
  elif [ -n "${EREBINE_API_KEY:-}" ] || ! $SUDO test -s "$($SUDO "$ERECTL" config path)"; then
    say "This join key belongs to a project, so erectl also needs the project's API"
    # The API key is sent to this address: it comes from the join key, so show it.
    origin="$(claim htp "$token" | sed -E 's#^(https?://[^/]+).*#\1#')"
    [ -z "$origin" ] || [ -z "$project" ] || base="$origin/$project/v1"
    ask EREBINE_BASE_URL "API base URL" "$base"
    ask EREBINE_API_KEY "API key with the management scope (not shown)" "" hidden
    printf 'export EREBINE_BASE_URL=%q EREBINE_API_KEY=%q\n' \
      "$EREBINE_BASE_URL" "$EREBINE_API_KEY" >"$WORK/env"
  fi

  # An EIM deploy must be told the hardware, or told to detect it.
  if [ "$kind" = eim ]; then
    case " $* " in
      *" --hardware-type"* | *" --auto-hardware-detect "* | *" --mig "*) ;;
      *) set -- --auto-hardware-detect "$@" ;;
    esac
  fi

  say "Running erectl deploy $kind${*:+ $*}"
  # Both keys go through files only root and this user can read, so neither
  # shows in the process list.
  # shellcheck disable=SC2016
  $SUDO bash -c '. "$1"; shift; exec "$@"' deploy "$WORK/env" \
    "$ERECTL" deploy "$kind" --join-key-file "$WORK/join-key" "$@"
}

# Under `curl ... | bash` standard input is this script, so read the terminal.
if { : </dev/tty; } 2>/dev/null; then
  main "$@" </dev/tty
else
  main "$@" </dev/null
fi
