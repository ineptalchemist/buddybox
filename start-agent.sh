#!/bin/sh
# ricebuddy — run an OpenCode agent inside a bubblewrap + Nix sandbox,
# scoped to one NixOS configuration repository.
#
# Adapted from grigio's sandbox-bwrap-nix (MIT). Four deliberate differences:
#
#   * No `nix develop` and no script(1) pty dance. The toolchain is a single
#     `buildEnv` closure (flake output `agentEnv`) bound read-only, so a launch
#     does no evaluation work and nothing allocates a pty inside the namespace.
#     Upstream's `script(1)` also needs `script` on PATH, which NixOS does not
#     guarantee.
#   * /nix/store is read-only (upstream binds it read-write). Builds still work:
#     the sandbox user is not a trusted Nix user, so builds run through the host
#     daemon. Set SANDBOX_STORE_RW=1 for upstream's behaviour.
#   * The D-Bus session bus and the user systemd socket are masked by default,
#     so the agent cannot reach the keyring (org.freedesktop.secrets).
#   * Display access (Wayland + Hyprland IPC + GPU, X11 as a fallback) is on,
#     because the point is to work on a desktop configuration.
#
# Usage:
#   ./start-agent.sh                 interactive shell inside the sandbox
#   ./start-agent.sh opencode        launch the agent directly
#   ./start-agent.sh "nix flake check"
#   ./start-agent.sh --print         print the bwrap argv and exit
#
# This is containment, not a security boundary: the network and kernel are
# shared, /nix/store is the host store, and the compositor socket is reachable.
# It exists so an agent cannot touch your $HOME, ~/.ssh, or the keyring, and so
# an accidental `rm -rf` stays inside the repo. See README.md.

set -eu

SCRIPT_DIR=$(cd "$(dirname "$0")" && pwd)
SANDBOX_HOME="$SCRIPT_DIR/sandbox-home"

# ---- configuration ----------------------------------------------------------
# Only SANDBOX_REPO is host-specific.
REPO=${SANDBOX_REPO:-$HOME/projects/sunflake}   # the repo to expose read-write
DISPLAY_PT=${SANDBOX_DISPLAY:-1}                # 1 = Wayland/X11/GPU passthrough
ALLOW_SESSION_SOCKETS=${SANDBOX_ALLOW_SESSION_SOCKETS:-0}  # 1 = do NOT mask D-Bus/systemd
STORE_RW=${SANDBOX_STORE_RW:-0}                 # 1 = bind /nix/store read-write
NO_BIND_REPO=${SANDBOX_NO_BIND_REPO:-0}         # 1 = do not bind the repo at all
AGENT_ENV=${SANDBOX_AGENT_ENV:-}                # skip `nix build` with a store path

usage() {
  sed -n '2,32p' "$0" | sed 's/^#\( \|$\)//'
  exit "${1:-0}"
}

PRINT=0
case "${1:-}" in
  --print) PRINT=1; shift ;;
  --help | -h) usage 0 ;;
  *) ;;
esac

command -v bwrap >/dev/null 2>&1 || {
  echo "start-agent: bwrap not found on PATH." >&2
  echo "  On NixOS: environment.systemPackages = [ pkgs.bubblewrap ];" >&2
  exit 1
}

if [ "$NO_BIND_REPO" != 1 ] && [ ! -d "$REPO" ]; then
  echo "start-agent: repo not found: $REPO  (set SANDBOX_REPO)" >&2
  exit 1
fi

# ---- locate host tools (NixOS keeps none of these in /usr/bin) ---------------
NIX_BIN_REAL=
if command -v nix >/dev/null 2>&1; then
  NIX_BIN_REAL=$(readlink -f "$(command -v nix)")
else
  for c in /nix/var/nix/profiles/default/bin/nix "$HOME/.nix-profile/bin/nix" /run/current-system/sw/bin/nix; do
    if [ -e "$c" ]; then
      NIX_BIN_REAL=$(readlink -f "$c")
      break
    fi
  done
fi
[ -n "$NIX_BIN_REAL" ] || {
  echo "start-agent: nix not found" >&2
  exit 1
}

# Resolve bash to a real file. On NixOS that is a store path; on a merged-usr
# distro it is /usr/bin/bash. Binding the unresolved /bin/bash would copy a
# symlink whose target may not exist in the sandbox.
BASH_PATH=
if [ -e /bin/bash ]; then BASH_PATH=$(readlink -f /bin/bash); fi
if [ -z "$BASH_PATH" ] && command -v bash >/dev/null 2>&1; then BASH_PATH=$(readlink -f "$(command -v bash)"); fi
if [ -z "$BASH_PATH" ] && [ -e /bin/sh ]; then BASH_PATH=$(readlink -f /bin/sh); fi
[ -n "$BASH_PATH" ] || {
  echo "start-agent: no bash found" >&2
  exit 1
}

SSL_CERT=/etc/ssl/certs/ca-certificates.crt
if [ -e "$SSL_CERT" ]; then SSL_CERT=$(readlink -f "$SSL_CERT"); fi

RESOLV=/etc/resolv.conf
if [ -e "$RESOLV" ]; then RESOLV=$(readlink -f "$RESOLV"); fi

# ---- a synthetic /etc/passwd and /etc/group --------------------------------
# Minimal on purpose: the host's other accounts are not named to the agent.
HOST_UID=$(id -u)
HOST_GID=$(id -g)
SANDBOX_PASSWD=$(mktemp "${TMPDIR:-/tmp}/sandbox-passwd-XXXXXX")
SANDBOX_GROUP=$(mktemp "${TMPDIR:-/tmp}/sandbox-group-XXXXXX")
cleanup() { rm -f "$SANDBOX_PASSWD" "$SANDBOX_GROUP"; }
trap cleanup EXIT INT TERM

{
  echo "root:x:0:0:root:/root:/bin/sh"
  echo "sandboxuser:x:${HOST_UID}:${HOST_GID}:sandbox user:${SANDBOX_HOME}:/bin/bash"
} > "$SANDBOX_PASSWD"
{
  echo "root:x:0:"
  echo "sandboxuser:x:${HOST_GID}:"
} > "$SANDBOX_GROUP"

mkdir -p "$SANDBOX_HOME"

# ---- the toolchain closure --------------------------------------------------
if [ -z "$AGENT_ENV" ] && [ "$PRINT" != 1 ]; then
  echo "start-agent: building the agent environment (nix build .#agentEnv) …" >&2
  AGENT_ENV=$("$NIX_BIN_REAL" build --no-link --print-out-paths "$SCRIPT_DIR#agentEnv")
fi
AGENT_ENV=${AGENT_ENV:-'<agentEnv store path>'}   # placeholder for --print

# ---- what the agent is asked to do -----------------------------------------
CHDIR="$REPO"
if [ "$NO_BIND_REPO" = 1 ]; then CHDIR="$SANDBOX_HOME"; fi
if [ "$#" -gt 0 ]; then USER_CMD="$*"; else USER_CMD=bash; fi

if [ "$STORE_RW" = 1 ]; then STORE_MODE=--bind; else STORE_MODE=--ro-bind; fi

# ---- the bwrap argv ---------------------------------------------------------
set -- \
  bwrap \
  --clearenv \
  --share-net \
  --unshare-pid \
  --die-with-parent \
  --new-session \
  --unshare-uts \
  "$STORE_MODE" /nix/store /nix/store \
  --bind /nix/var/nix /nix/var/nix \
  --tmpfs /nix/var/nix/builds \
  --ro-bind /bin/sh /bin/sh \
  --ro-bind "$BASH_PATH" /bin/bash \
  --ro-bind "$SANDBOX_PASSWD" /etc/passwd \
  --ro-bind "$SANDBOX_GROUP" /etc/group \
  --ro-bind-try "$RESOLV" /etc/resolv.conf \
  --ro-bind-try /etc/hosts /etc/hosts \
  --ro-bind-try /etc/nsswitch.conf /etc/nsswitch.conf \
  --ro-bind-try "$SSL_CERT" /etc/ssl/certs/ca-certificates.crt \
  --ro-bind-try /etc/localtime /etc/localtime \
  --ro-bind-try /etc/machine-id /etc/machine-id \
  --ro-bind-try /var/lib/dbus/machine-id /var/lib/dbus/machine-id \
  --ro-bind-try /etc/fonts /etc/fonts \
  --ro-bind-try /usr/share /usr/share \
  --tmpfs /tmp \
  --proc /proc \
  --dev /dev \
  --tmpfs /dev/shm \
  --ro-bind-try /dev/pts /dev/pts \
  --ro-bind-try /sys /sys \
  --bind "$SANDBOX_HOME" "$SANDBOX_HOME"

# Host compatibility: /usr/bin, libraries and the dynamic loader. NixOS has
# almost none of this (/usr/bin holds only `env`; binaries are store paths with
# store interpreters, and /bin/bash is a symlink into the store which the
# /nix/store bind resolves), so these are close to no-ops on the target. They
# exist for a merged-usr host, where without /lib64 an `execvp` of a host binary
# fails with a bare "No such file or directory" — the ELF interpreter is missing,
# not the binary.
#
# `nix` itself is deliberately not bound in here: it is inside the agentEnv
# closure and on PATH, and a file cannot be added to an already-bound read-only
# directory anyway.
if [ -d /usr/bin ]; then set -- "$@" --ro-bind /usr/bin /usr/bin; fi
set -- "$@" --ro-bind-try /etc/ld.so.cache /etc/ld.so.cache
if [ -d /usr/lib ]; then
  set -- "$@" --ro-bind /usr/lib /usr/lib --symlink /usr/lib /lib
fi
if [ -d /usr/lib64 ]; then
  set -- "$@" --ro-bind /usr/lib64 /usr/lib64 --symlink /usr/lib64 /lib64
fi

if [ "$NO_BIND_REPO" != 1 ]; then
  set -- "$@" --bind "$REPO" "$REPO"
fi

set -- "$@" \
  --setenv HOME "$SANDBOX_HOME" \
  --setenv PATH "$AGENT_ENV/bin:/usr/bin:/bin" \
  --setenv TMPDIR /tmp \
  --setenv TERM "${TERM:-xterm-256color}" \
  --setenv SSL_CERT_FILE "$SSL_CERT" \
  --setenv CURL_CA_BUNDLE "$SSL_CERT" \
  --setenv GIT_AUTHOR_NAME "${SANDBOX_GIT_NAME:-ricebuddy agent}" \
  --setenv GIT_AUTHOR_EMAIL "${SANDBOX_GIT_EMAIL:-agent@ricebuddy.invalid}" \
  --setenv GIT_COMMITTER_NAME "${SANDBOX_GIT_NAME:-ricebuddy agent}" \
  --setenv GIT_COMMITTER_EMAIL "${SANDBOX_GIT_EMAIL:-agent@ricebuddy.invalid}"

# ---- display access ---------------------------------------------------------
if [ "$DISPLAY_PT" = 1 ]; then
  set -- "$@" --dev-bind-try /dev/dri /dev/dri

  if [ -n "${XDG_RUNTIME_DIR:-}" ] && [ -d "${XDG_RUNTIME_DIR:-}" ]; then
    set -- "$@" --bind "$XDG_RUNTIME_DIR" "$XDG_RUNTIME_DIR" --setenv XDG_RUNTIME_DIR "$XDG_RUNTIME_DIR"
    # XDG_RUNTIME_DIR also carries the session bus and the user systemd socket.
    # Mask both unless asked otherwise, so the agent cannot reach the keyring or
    # stop user services. The compositor's own sockets (wayland-*, hypr/) stay.
    if [ "$ALLOW_SESSION_SOCKETS" != 1 ]; then
      if [ -e "$XDG_RUNTIME_DIR/bus" ]; then
        set -- "$@" --ro-bind /dev/null "$XDG_RUNTIME_DIR/bus"
      fi
      if [ -e "$XDG_RUNTIME_DIR/systemd/private" ]; then
        set -- "$@" --ro-bind /dev/null "$XDG_RUNTIME_DIR/systemd/private"
      fi
    fi
  fi

  if [ -n "${WAYLAND_DISPLAY:-}" ]; then set -- "$@" --setenv WAYLAND_DISPLAY "$WAYLAND_DISPLAY"; fi
  if [ -n "${HYPRLAND_INSTANCE_SIGNATURE:-}" ]; then
    set -- "$@" --setenv HYPRLAND_INSTANCE_SIGNATURE "$HYPRLAND_INSTANCE_SIGNATURE"
  fi
  if [ -n "${XDG_SESSION_TYPE:-}" ]; then set -- "$@" --setenv XDG_SESSION_TYPE "$XDG_SESSION_TYPE"; fi
  if [ -n "${DISPLAY:-}" ]; then
    set -- "$@" --setenv DISPLAY "$DISPLAY" --ro-bind-try /tmp/.X11-unix /tmp/.X11-unix
  fi
  XAUTH="${XAUTHORITY:-${HOME}/.Xauthority}"
  if [ -f "$XAUTH" ]; then set -- "$@" --ro-bind-try "$XAUTH" "$XAUTH" --setenv XAUTHORITY "$XAUTH"; fi
fi

set -- "$@" --chdir "$CHDIR" /bin/bash -c "$USER_CMD"

if [ "$PRINT" = 1 ]; then
  printf 'argv:\n'
  for a in "$@"; do printf '  %s\n' "$a"; done
  exit 0
fi

exec "$@"
