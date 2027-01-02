#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
#
# deploy.sh -- install erectl and deploy an EIM or an EEM on this Linux host.
#
#   curl -fsSL https://raw.githubusercontent.com/erebine/container-agents/main/deploy.sh | bash -s -- eim --service
#   curl -fsSL https://raw.githubusercontent.com/erebine/container-agents/main/deploy.sh | bash -s -- eem --service
#   curl -fsSL https://raw.githubusercontent.com/erebine/container-agents/main/deploy.sh | bash -s -- eim --shared --service
#
# It installs the latest erectl (deb, rpm, or the release binary) and runs
# `erectl deploy`, which shows its plan and asks before it changes the host.
#
# Your own EIM or EEM: the script asks for the project, an API key with the
# management scope and a region, and erectl mints the join key when the host
# needs one. It uses the project and the API key for this run and does not save
# them. After an EIM it offers an EEM on the same host, with the same answers. It
# does not ask for them when root has an erectl configuration, which
# `sudo erectl config init` makes.
#
# A shared EIM (--shared) serves the platform, not a project. erectl cannot mint
# its join key, so the script asks for the one a platform administrator made.
#
# Every other option goes to `erectl deploy`. An EIM's hardware is detected
# unless --hardware-type or --mig names it.
#
# To answer the questions in advance (with --yes, nothing is asked):
#   EREBINE_BASE_URL (https://<api host>/<project id>/v1), EREBINE_API_KEY and
#   EREBINE_REGION; with --shared, EREBINE_EIM_JOIN_KEY
set -euo pipefail

RELEASES="https://github.com/erebine"
DOCS="https://erebine.ai/docs"
API="https://api.erebine.ai"
SUDO=""
ERECTL=""
WORK=""

say() { printf '==> %s\n' "$*" >&2; }
die() { printf 'error: %s\n' "$*" >&2; exit 1; }
have() { command -v "$1" >/dev/null 2>&1; }

# ask VARIABLE PROMPT [hidden]: keep VARIABLE when the environment sets it, else
# read it from the terminal.
ask() {
  local name="$1" prompt="$2" value="${!1:-}"
  [ -n "$value" ] || [ -t 0 ] || die "no terminal to ask on: set $name"
  while [ -z "$value" ]; do
    if [ "${3:-}" = hidden ]; then
      read -rsp "$prompt (not shown): " value || die "no answer"
      echo >&2
    else
      read -rp "$prompt: " value || die "no answer"
    fi
  done
  printf -v "$name" '%s' "$value"
}

# pkg_install PACKAGE...: quietly, so that the questions stay in view. Errors show.
pkg_install() {
  if have apt-get; then
    # A fresh host may have no package lists yet.
    apt_install "$@" 2>/dev/null || { $SUDO apt-get update -qq && apt_install "$@"; }
  elif have dnf; then
    $SUDO dnf install -q -y "$@"
  else
    return 1
  fi
}
apt_install() { $SUDO env DEBIAN_FRONTEND=noninteractive apt-get install -qq "$@" >/dev/null; }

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

# podman_offered: whether this distribution has podman 4.4 or newer, the first
# that runs the systemd units erectl writes.
podman_offered() {
  local version=""
  if have apt-get; then
    version="$(apt-cache policy podman 2>/dev/null | awk '/Candidate:/ { print $2 }')"
    if [ -z "$version" ] || [ "$version" = "(none)" ]; then
      $SUDO apt-get update -qq >/dev/null 2>&1 || true
      version="$(apt-cache policy podman 2>/dev/null | awk '/Candidate:/ { print $2 }')"
    fi
  elif have dnf; then
    version="$($SUDO dnf -q list podman 2>/dev/null | awk '/^podman\./ { v = $2 } END { print v }')"
  fi
  version="${version#*:}"
  [[ "$version" == [0-9]* ]] \
    && [ "$(printf '4.4\n%s\n' "$version" | sort -V | head -n 1)" = 4.4 ]
}

# recorded KIND FIELD VALUE: whether erectl's record of this kind here says so.
recorded() {
  local state=/etc/erebine/deploy/deploy-state.json
  [ "$1" = eim ] || state=/etc/erebine/deploy-eem/deploy-state.json
  $SUDO grep -Eqs "\"$2\" *: *\"$3\"" "$state"
}

# on_docker KIND: whether erectl already runs this kind on docker here. It keeps
# such a deployment on docker.
on_docker() { recorded "$1" runtime docker && recorded "$1" status up; }

# prepare_runtime KIND [OPTION...]: podman wherever it can be had. docker is for
# a host that asks for it, already runs on it, or has no podman to install.
prepare_runtime() {
  local kind="$1" runtime=podman
  shift
  case " $* " in
    *" --runtime docker "* | *" --runtime=docker "*) runtime=docker ;;
    *" --runtime podman "* | *" --runtime=podman "*) ;;
    *) ! on_docker "$kind" || runtime=docker ;;
  esac

  if [ "$runtime" = podman ] && ! have podman; then
    if podman_offered; then
      say "Installing podman"
      pkg_install podman || true
    fi
    if ! have podman; then
      case " $* " in *" --runtime"*) die "could not install podman 4.4 or newer. Install it, then run this again" ;; esac
      have docker \
        || die "could not install podman 4.4 or newer. Install it, or see $DOCS/erectl/deploy#bare-metal"
      say "No podman 4.4 or newer to install here: using docker"
      runtime=docker
    fi
  fi

  if [ "$runtime" = podman ]; then
    # erectl checks the image with skopeo when it deploys on podman.
    have skopeo && return
    say "Installing skopeo"
    pkg_install skopeo || die "install skopeo: erectl needs it on podman"
  else
    have docker || die "docker is not installed. Leave out --runtime docker to use podman"
    ! $SUDO docker compose version >/dev/null 2>&1 || return 0
    # Docker's own repository and Ubuntu's name the plugin differently.
    say "Installing the Docker Compose plugin"
    pkg_install docker-compose-plugin 2>/dev/null || pkg_install docker-compose-v2 2>/dev/null || true
    $SUDO docker compose version >/dev/null 2>&1 \
      || die "erectl needs the Docker Compose v2 plugin (docker compose). Install it, then run this again"
  fi
}

# names_project TOKEN: whether a join key (ere-join-v1_<header>.<claims>.<signature>)
# belongs to a project.
names_project() {
  local claims="${1#*.}"
  claims="$(printf '%s' "${claims%%.*}" | tr '_-' '/+')"
  while [ $((${#claims} % 4)) -ne 0 ]; do claims+="="; done
  claims="$(printf '%s' "$claims" | base64 -d 2>/dev/null)" || true
  [[ "$claims" == *'"prj"'* ]]
}

# run_deploy KIND [OPTION...]: erectl deploy, with the project and the key that
# were typed for this run, if any.
run_deploy() {
  say "Running erectl deploy $*"
  # shellcheck disable=SC2016
  $SUDO bash -c '. "$1"; shift; exec "$@"' deploy "$WORK/env" "$ERECTL" deploy "$@"
}

# offer_eem [OPTION...]: after an EIM deploy with these options, offer an EEM on
# this host, so that its project, key and region are not asked for again. The
# options that both kinds have in common carry over.
offer_eem() {
  local answer="" args=()
  case " $* " in *" --yes "* | *" --dry-run "* | *" --down "*) return 0 ;; esac
  [ -t 0 ] && recorded eim status up && ! recorded eem status up || return 0
  read -rp "Deploy an EEM on this host too, with the same project, key and region? (y/N) " answer || return 0
  case "$answer" in y | Y | yes | Yes | YES) ;; *) return 0 ;; esac

  while [ $# -gt 0 ]; do
    case "$1" in
      --service | --compose | --allow-insecure-enroll) args+=("$1") ;;
      --region=* | --runtime=* | --registry=* | --image-version=* | --enroll-endpoint=*) args+=("$1") ;;
      --region | --runtime | --registry | --image-version | --enroll-endpoint)
        args+=("$1" "$2")
        shift
        ;;
    esac
    shift
  done
  case " ${args[*]} " in
    *baremetal*) ;;
    *) prepare_runtime eem "${args[@]}" ;;
  esac
  run_deploy eem "${args[@]}"
}

main() {
  local kind="${1:-}" arch arg shared="" unsaved="" args=()
  case "$kind" in
    -h | --help)
      echo "usage: deploy.sh eim|eem [--shared] [erectl deploy options]   ($DOCS/erectl/deploy)"
      return
      ;;
  esac
  [ $# -eq 0 ] || shift

  [ "$(uname -s)" = Linux ] \
    || die "erectl deploys on Linux only. On a Mac, see $DOCS/eim/macos"
  arch="$(uname -m)"
  case "$arch" in x86_64 | aarch64) ;; *) die "no erectl build for $arch" ;; esac

  if [ -z "$kind" ]; then ask kind "Deploy an eim (inference) or an eem (execution)?"; fi
  case "$kind" in eim | eem) ;; *) die "'$kind' is not a kind: say eim or eem" ;; esac

  for arg in "$@"; do
    if [ "$arg" = --shared ]; then shared=1; else args+=("$arg"); fi
  done
  set -- ${args[@]+"${args[@]}"}
  [ -z "$shared" ] || [ "$kind" = eim ] || die "an EEM belongs to a project: --shared is for an eim"

  if [ "$(id -u)" -ne 0 ]; then
    have sudo || die "run this as root, or install sudo"
    SUDO=sudo
  fi
  WORK="$(mktemp -d)"
  trap 'rm -rf "$WORK"' EXIT

  # Settle the runtime first: refuse before asking anything when the deploy
  # could not start.
  case " $* " in
    *baremetal*) ;;
    *) prepare_runtime "$kind" "$@" ;;
  esac

  install_erectl "$arch"

  # Secrets go to erectl in files only root and this user can read, so none
  # shows in the process list.
  (umask 077 && : >"$WORK/env" && : >"$WORK/join-key")
  if [ -n "$shared" ]; then
    ask EREBINE_EIM_JOIN_KEY "Shared EIM join key" hidden
    ! names_project "$EREBINE_EIM_JOIN_KEY" \
      || die "this join key belongs to a project. Run again without --shared: erectl mints the key"
    printf '%s\n' "$EREBINE_EIM_JOIN_KEY" >"$WORK/join-key"
    set -- --join-key-file "$WORK/join-key" "$@"
  else
    if [ -n "${EREBINE_API_KEY:-}" ] || ! $SUDO test -s "$($SUDO "$ERECTL" config path)"; then
      ask EREBINE_BASE_URL "Project ID (proj_...), or the base URL of your own router"
      case "$EREBINE_BASE_URL" in
        *://*) ;;
        *) EREBINE_BASE_URL="$API/$EREBINE_BASE_URL/v1" ;;
      esac
      ask EREBINE_API_KEY "API key with the management scope" hidden
      printf 'export EREBINE_BASE_URL=%q EREBINE_API_KEY=%q\n' \
        "$EREBINE_BASE_URL" "$EREBINE_API_KEY" >"$WORK/env"
      unsaved=1
    fi
    case " $* " in
      *" --region"*) ;;
      *)
        ask EREBINE_REGION "Region, a name for where this host is (such as us-east)"
        set -- --region "$EREBINE_REGION" "$@"
        ;;
    esac
  fi

  # An EIM deploy must be told the hardware, or told to detect it.
  if [ "$kind" = eim ]; then
    case " $* " in
      *" --hardware-type"* | *" --auto-hardware-detect "* | *" --mig "*) ;;
      *) set -- --auto-hardware-detect "$@" ;;
    esac
  fi

  run_deploy "$kind" "$@"

  if [ -n "$unsaved" ]; then
    [ "$kind" != eim ] || offer_eem "$@"
    say "The API key was not saved. To run other erectl commands here as root, such as the"
    say "one that revokes the join key, save it first: ${SUDO:+sudo }erectl config init"
  fi
}

# Under `curl ... | bash` standard input is this script, so read the terminal.
if { : </dev/tty; } 2>/dev/null; then
  main "$@" </dev/tty
else
  main "$@" </dev/null
fi
