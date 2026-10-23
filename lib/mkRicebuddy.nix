# mkRicebuddy.nix -- build the `ricebuddy` launcher.
#
# `ricebuddy` starts an OpenCode agent inside a bubblewrap sandbox that binds one
# repository read-write and almost nothing else. Everything the launcher needs is
# baked in as store paths, so a launch evaluates nothing and builds nothing.
#
# This builder is host-agnostic; the caller supplies only the pieces that differ:
#
#   agent             the agent entrypoint: a derivation whose bin/ holds
#                     `opencode` (or `agentCommand`)
#   extraPathEntries  further store paths whose bin/ joins the sandbox PATH
#   hostAgent         the agent entrypoint on the *host*, used once to export
#                     the host's OpenCode credentials (defaults to `agent`)
#   seedHome          a directory copied into a fresh sandbox $HOME (default:
#                     none -- the caller's agent may bring its own config)
#   gitIdentity       author/committer for the commits the agent makes
#   extraBinds        extra host paths bound into the sandbox:
#                     `{ src; dest ? src; mode ? "rw"; }` (mode "rw" | "ro")
#   extraEnv          extra environment variables set in the sandbox
#
# The rest are run-time knobs (`SANDBOX_*` environment variables) with working
# defaults; `--help` lists them.
#
# Containment, not a security boundary. The network and kernel are the host's,
# /nix/store is the host store, and the compositor stays reachable -- the point
# is to work on a desktop configuration. What it stops is an agent reading
# ~/.ssh or the keyring, and an accidental `rm -rf` outside the repo.
#
# Six choices are load-bearing, and each was verified on a NixOS target rather
# than assumed:
#
#   * `--dev-bind-try /dev/pts`, not `--ro-bind-try`: bubblewrap creates file
#     binds with `nodev`, and a pty cannot be allocated on one -- `/dev/ptmx`
#     gives `EACCES`, so anything the agent spawns that wants its own terminal
#     fails. The `--dev-*` variants do not have this problem.
#   * /nix/store is read-only, and builds still work, because the sandbox user
#     is not a trusted Nix user: builds go through the host daemon, in Nix's own
#     build sandbox. `nix store info` inside says `url: daemon`.
#   * The D-Bus session bus and the user systemd socket are masked with
#     `--ro-bind /dev/null`, which is stronger than it looks (that bind is
#     `nodev`, so the mask cannot be read, not merely emptied). The compositor's
#     own sockets are left alone.
#   * The sandbox has its own OpenCode service port. OpenCode v2's background
#     server takes a fixed default port per user, the sandbox shares the host's
#     network namespace, and a host that already runs its own server holds that
#     port -- so every command that touches the service would otherwise die with
#     "port already in use". The init script pins a port of its own, once, in
#     the sandbox home.
#   * A window resize reaches the sandbox because the launcher relays SIGWINCH.
#     `--new-session` makes bubblewrap call setsid() in the process it clone()s
#     as the sandbox init -- not in bwrap's own process -- so the sandbox owns
#     no controlling terminal and the kernel never signals it: the pty belongs
#     to the host terminal's session, and only the launcher (which stays in its
#     foreground process group) is told. The launcher forwards the signal to
#     the sandbox init's process group, the init being the bwrap monitor's
#     child. Without this, every full-screen program inside keeps painting at
#     the geometry it measured at launch.
#   * The sandbox still gets the real stdin, which running it in the background
#     to relay that signal nearly cost. POSIX assigns /dev/null to an
#     asynchronous list stdin when job control is disabled, and a
#     non-interactive shell always has it disabled -- so `&` alone leaves a TUI
#     painting to a terminal it can never read, with /dev/tty unavailable as a
#     fallback because --new-session already cost it the controlling terminal.
#     Measured: `0 -> /dev/null` inside, against `1 -> /dev/pts/1`. The launcher
#     dups the real stdin aside before the `&` and restores it explicitly.
#
# The one write outside the repo is the sandbox's own state, under
# `stateDir`: its `$HOME` is `home/` inside it, and that is where the agent's
# state and its copy of the host's credentials live. On first launch the
# launcher exports the host's credentials (`opencode auth export`) and the init
# script imports them (`opencode auth import`), so the sandbox does not need a
# second login; `SANDBOX_REFRESH_STATE=1` re-copies them when the host's are
# renewed.
{ lib }:
{
  pkgs,
  name ? "ricebuddy",
  agent,
  agentCommand ? "opencode",
  extraPathEntries ? [ ],
  hostAgent ? agent,
  seedHome ? null,
  servicePort ? 50973,
  gitIdentity ? {
    name = "ricebuddy agent";
    email = "agent@ricebuddy.invalid";
  },
  defaultRepo ? null,
  stateDir ? "\${HOME}/.local/state/ricebuddy",
  # Extra host paths to bind into the sandbox (build-time). Each entry is
  # `{ src; dest ? src; mode ? "rw"; }`; `mode` is "rw" or "ro".
  extraBinds ? [ ],
  # Extra environment variables, set inside the sandbox.
  extraEnv ? { },
}:
let
  # ---- values spliced into the script ---------------------------------------
  # null means "the directory the launcher is invoked from".
  defaultRepoText = if defaultRepo == null then "$PWD" else defaultRepo;

  # The agent's own bin first, then whatever the caller bound in, then /bin
  # (which holds the two shells bound below).
  sandboxPath = lib.concatStringsSep ":" (
    [ "${agent}/bin" ] ++ map (entry: "${entry}/bin") extraPathEntries ++ [ "/bin" ]
  );

  # The sandbox's own Nix config, in place of the host's /etc/nix/nix.conf,
  # which is not bound in. `sandbox = true` is deliberately absent: an untrusted
  # user cannot set it, and the host daemon's own setting is what applies.
  # `accept-flake-config = false` stops a flake asking to trust an extra cache:
  # a prompt would hang a non-interactive agent.
  nixConfig = lib.concatStringsSep "\n" [
    "experimental-features = nix-command flakes"
    "accept-flake-config = false"
    "warn-dirty = false"
  ];

  # Build-time binds and environment. The caller (a host or a rig) knows these
  # paths; they are spliced into the argv before the run stanza, so `--print`
  # shows exactly what the sandbox will see.
  extraBindLines = lib.concatMapStrings (
    bind:
    let
      mode = bind.mode or "rw";
      flag =
        if mode == "ro" then
          "--ro-bind"
        else if mode == "rw" then
          "--bind"
        else
          throw "mkRicebuddy: extraBinds mode must be \"ro\" or \"rw\"";
    in
    "ARGS+=( ${flag} ${lib.escapeShellArg bind.src} ${lib.escapeShellArg (bind.dest or bind.src)} )\n"
  ) extraBinds;

  extraEnvLines = lib.concatMapStrings (
    key: "ARGS+=( --setenv ${lib.escapeShellArg key} ${lib.escapeShellArg extraEnv.${key}} )\n"
  ) (builtins.attrNames extraEnv);

  # Copied into a fresh sandbox $HOME, once, when the caller supplied one. The
  # copy is made writable: the source is a store path, and the agent needs to be
  # able to write what it finds there.
  seedStep =
    if seedHome == null then
      ""
    else
      ''
        if [ ! -e "$HOME/.${name}-seeded" ]; then
          cp -R ${seedHome}/. "$HOME"/ 2>/dev/null || true
          chmod -R u+w "$HOME" 2>/dev/null || true
          touch "$HOME/.${name}-seeded"
        fi
      '';

  # Runs inside the sandbox, before the agent, with HOME = the sandbox home.
  # Idempotent, and cheap after the first launch: every branch is guarded.
  initScript = pkgs.writeShellApplication {
    name = "${name}-init";
    runtimeInputs = [ ]; # everything it calls is on the sandbox PATH already
    text = ''
      # 1. Pin the agent's managed service to a port of its own -- see the
      #    comment at the top of lib/mkRicebuddy.nix.
      if [ ! -e "$HOME/.config/opencode/service.json" ]; then
        mkdir -p "$HOME/.config/opencode"
        ${agentCommand} service set port "$SANDBOX_SERVICE_PORT" >/dev/null
      fi

      ${seedStep}

      # 2. Import the credentials the launcher exported from the host, once.
      #    The export is left in place: `SANDBOX_REFRESH_STATE=1` rewrites it,
      #    which makes it newer than the marker, which re-imports it.
      credentials="$HOME/.opencode-credentials.json"
      marker="$HOME/.credentials-imported"
      if [ -f "$credentials" ] && { [ ! -e "$marker" ] || [ "$credentials" -nt "$marker" ]; }; then
        if ${agentCommand} auth import < "$credentials"; then
          touch "$marker"
        else
          echo "${name}: could not import credentials from the host" >&2
        fi
      fi
    '';
  };

  # The launcher's help text, as its own store file. Keeping it out of the
  # script body keeps prose out of ShellCheck's reach: it flags `$` and
  # backticks inside single-quoted strings (SC2016), which is exactly what
  # documentation is full of. The indentation in here does not matter.
  usageText = pkgs.writeText "${name}-usage.txt" ''
    ${name} -- run an OpenCode agent inside a bubblewrap sandbox, scoped to one
    repository.

    Usage:
      ${name}                     the agent, in the repo
      ${name} bash                a shell in the sandbox instead
      ${name} "nix flake check"   one command in the sandbox
      ${name} --print             print the bwrap argv and exit
      ${name} --help

    Environment (all optional; the defaults are shell expansions):
      SANDBOX_REPO                  repository to expose read-write
                                    (default: ${defaultRepoText})
      SANDBOX_STATE_DIR             where the sandbox's own state lives,
                                    including its home directory: `home/`
                                    inside it (default: ${stateDir})
      SANDBOX_REFRESH_STATE=1       re-copy the host's OpenCode credentials
      SANDBOX_SERVICE_PORT          port for the sandbox's own OpenCode
                                    service (default: ${toString servicePort})
      SANDBOX_DISPLAY=0             no display passthrough
      SANDBOX_ALLOW_SESSION_SOCKETS=1
                                    do NOT mask D-Bus and the user systemd
                                    socket (this is what hides the keyring)
      SANDBOX_STORE_RW=1            bind /nix/store read-write
      SANDBOX_NO_BIND_REPO=1        do not bind the repository at all

    Containment, not a security boundary: the network and the kernel are
    shared, and the compositor is reachable. See the README.
  '';

  launcher = pkgs.writeShellApplication {
    name = name;
    runtimeInputs = [
      pkgs.bubblewrap
      pkgs.coreutils # mktemp, id, mkdir, chmod, mv, wc, rm, cat -- host side only
    ];
    text = ''
      # ---- configuration --------------------------------------------------
      # Only SANDBOX_REPO is host-specific; the rest have working defaults.
      REPO=''${SANDBOX_REPO:-${defaultRepoText}}         # repository to expose
      STATE_DIR=''${SANDBOX_STATE_DIR:-${stateDir}}
      SANDBOX_HOME=$STATE_DIR/home                       # the sandbox's $HOME
      DISPLAY_PT=''${SANDBOX_DISPLAY:-1}                 # 1 = Wayland/X11/GPU
      ALLOW_SESSION_SOCKETS=''${SANDBOX_ALLOW_SESSION_SOCKETS:-0}  # 1 = keep D-Bus/systemd
      STORE_RW=''${SANDBOX_STORE_RW:-0}                  # 1 = /nix/store read-write
      NO_BIND_REPO=''${SANDBOX_NO_BIND_REPO:-0}          # 1 = no repo bind at all
      # Not necessarily the host's port: OpenCode's service default is per
      # user, and a host already running its own server holds that default.
      SERVICE_PORT=''${SANDBOX_SERVICE_PORT:-${toString servicePort}}

      # bash seeds TERM=dumb (as a shell variable) when the environment has
      # no TERM, so an unset TERM arrives here as "dumb" -- a terminal the
      # agent's TUI cannot paint. Treat it as the fallback case.
      case "''${TERM:-}" in
        "" | dumb) SANDBOX_TERM=xterm-256color ;;
        *) SANDBOX_TERM=$TERM ;;
      esac

      # The sandbox's PATH: the agent's own bin (which may prepend further
      # tools itself, for the process it execs), whatever the caller bound in,
      # and /bin.
      SANDBOX_PATH="${sandboxPath}"

      BASH_PATH=${pkgs.bashInteractive}/bin/bash
      SH_PATH=${pkgs.bashInteractive}/bin/sh
      CA_BUNDLE=${pkgs.cacert}/etc/ssl/certs/ca-bundle.crt
      HOST_AGENT=${hostAgent}/bin/${agentCommand}
      INIT_SCRIPT=${lib.getExe initScript}

      usage() {
        cat ${usageText}
        exit "''${1:-0}"
      }

      PRINT=0
      case "''${1:-}" in
        --print) PRINT=1; shift ;;
        --help | -h) usage 0 ;;
        *) ;;
      esac

      # The command for the sandbox, as a string (not an argv), so
      # `ricebuddy "nix flake check"` works. Default: the agent.
      if [ "$#" -gt 0 ]; then USER_CMD="$*"; else USER_CMD=${agentCommand}; fi

      if [ -z "''${HOME:-}" ]; then
        echo "${name}: HOME is not set; the sandbox state lives under it" >&2
        exit 1
      fi

      command -v bwrap >/dev/null 2>&1 || {
        echo "${name}: bwrap is not on PATH -- this script is broken, not the sandbox" >&2
        exit 1
      }

      if [ "$NO_BIND_REPO" != 1 ] && [ ! -d "$REPO" ]; then
        echo "${name}: repository not found: $REPO" >&2
        echo "  set SANDBOX_REPO=<path> if it lives elsewhere" >&2
        exit 1
      fi

      # ---- a synthetic /etc/passwd and /etc/group -------------------------
      # Two lines each, on purpose: the host's other accounts are not named
      # to the agent. The sandbox user reuses the host's uid and gid, so
      # files it writes stay owned by the human.
      HOST_UID=$(id -u)
      HOST_GID=$(id -g)
      SANDBOX_PASSWD=$(mktemp "''${TMPDIR:-/tmp}/${name}-passwd-XXXXXX")
      SANDBOX_GROUP=$(mktemp "''${TMPDIR:-/tmp}/${name}-group-XXXXXX")
      # `cleanup` and `relay_winch` below are reached only through traps, and
      # the run stanza ends in a top-level `exit`: shellcheck reads that as
      # "never invoked" (SC2329, a false positive there), so disable it on both.
      # shellcheck disable=SC2329
      cleanup() { rm -f "$SANDBOX_PASSWD" "$SANDBOX_GROUP"; }
      trap cleanup EXIT
      # INT and TERM used to land on bwrap itself, which the launcher exec'd.
      # Now that the launcher outlives it, they have to end the script: the
      # EXIT trap runs, and --die-with-parent takes the sandbox down. 128+N is
      # the shell's convention for dying of a signal.
      trap 'exit 130' INT
      trap 'exit 143' TERM
      {
        echo "root:x:0:0:root:/root:/bin/sh"
        echo "sandboxuser:x:$HOST_UID:$HOST_GID:sandbox user:$SANDBOX_HOME:/bin/bash"
      } > "$SANDBOX_PASSWD"
      {
        echo "root:x:0:"
        echo "sandboxuser:x:$HOST_GID:"
      } > "$SANDBOX_GROUP"

      # ---- the bwrap argv -------------------------------------------------
      if [ "$STORE_RW" = 1 ]; then STORE_MODE=--bind; else STORE_MODE=--ro-bind; fi

      CHDIR="$REPO"
      if [ "$NO_BIND_REPO" = 1 ]; then CHDIR="$SANDBOX_HOME"; fi

      ARGS=(
        bwrap
        --clearenv
        --share-net
        --unshare-pid
        --die-with-parent
        --new-session
        --unshare-uts
        "$STORE_MODE" /nix/store /nix/store
        # /nix/var/nix carries the daemon socket; the builds scratch area is
        # hidden so the sandbox cannot see or disturb concurrent builds.
        --bind /nix/var/nix /nix/var/nix
        --tmpfs /nix/var/nix/builds
        --ro-bind "$SH_PATH" /bin/sh
        --ro-bind "$BASH_PATH" /bin/bash
        --ro-bind "$SANDBOX_PASSWD" /etc/passwd
        --ro-bind "$SANDBOX_GROUP" /etc/group
        --ro-bind-try /etc/resolv.conf /etc/resolv.conf
        --ro-bind-try /etc/hosts /etc/hosts
        --ro-bind-try /etc/nsswitch.conf /etc/nsswitch.conf
        --ro-bind "$CA_BUNDLE" /etc/ssl/certs/ca-certificates.crt
        --ro-bind-try /etc/localtime /etc/localtime
        --ro-bind-try /etc/machine-id /etc/machine-id
        --ro-bind-try /var/lib/dbus/machine-id /var/lib/dbus/machine-id
        --ro-bind-try /etc/fonts /etc/fonts
        --tmpfs /tmp
        --proc /proc
        --dev /dev
        --tmpfs /dev/shm
        --dev-bind-try /dev/pts /dev/pts
        --ro-bind-try /sys /sys
        --bind "$SANDBOX_HOME" "$SANDBOX_HOME"
      )

      if [ "$NO_BIND_REPO" != 1 ]; then
        ARGS+=( --bind "$REPO" "$REPO" )
      fi

      # Caller-supplied binds and environment (build-time, so the paths are the
      # host's responsibility, not the sandbox's).
      ${extraBindLines}
      ${extraEnvLines}

      ARGS+=(
        --setenv HOME "$SANDBOX_HOME"
        --setenv PATH "$SANDBOX_PATH"
        --setenv TMPDIR /tmp
        --setenv TERM "$SANDBOX_TERM"
        --setenv SSL_CERT_FILE /etc/ssl/certs/ca-certificates.crt
        --setenv CURL_CA_BUNDLE /etc/ssl/certs/ca-certificates.crt
        # The sandbox's own Nix config -- see the comment in lib/mkRicebuddy.nix.
        --setenv NIX_CONFIG ${lib.escapeShellArg nixConfig}
        --setenv SANDBOX_SERVICE_PORT "$SERVICE_PORT"
        # The agent's entrypoint may re-export the identity it was built with;
        # these are the fallback for `ricebuddy bash`, where it never runs.
        --setenv GIT_AUTHOR_NAME ${lib.escapeShellArg gitIdentity.name}
        --setenv GIT_AUTHOR_EMAIL ${lib.escapeShellArg gitIdentity.email}
        --setenv GIT_COMMITTER_NAME ${lib.escapeShellArg gitIdentity.name}
        --setenv GIT_COMMITTER_EMAIL ${lib.escapeShellArg gitIdentity.email}
      )

      # ---- display access -------------------------------------------------
      if [ "$DISPLAY_PT" = 1 ]; then
        ARGS+=( --dev-bind-try /dev/dri /dev/dri )

        if [ -n "''${XDG_RUNTIME_DIR:-}" ] && [ -d "''${XDG_RUNTIME_DIR:-}" ]; then
          ARGS+=( --bind "$XDG_RUNTIME_DIR" "$XDG_RUNTIME_DIR" --setenv XDG_RUNTIME_DIR "$XDG_RUNTIME_DIR" )
          # XDG_RUNTIME_DIR also carries the session bus and the user systemd
          # socket. Mask both unless asked otherwise: the keyring's secret
          # service lives on the bus, and the systemd socket would let the
          # agent stop the human's session. The compositor's own sockets
          # (wayland-*, hypr/) are left alone.
          if [ "$ALLOW_SESSION_SOCKETS" != 1 ]; then
            if [ -e "$XDG_RUNTIME_DIR/bus" ]; then
              ARGS+=( --ro-bind /dev/null "$XDG_RUNTIME_DIR/bus" )
            fi
            if [ -e "$XDG_RUNTIME_DIR/systemd/private" ]; then
              ARGS+=( --ro-bind /dev/null "$XDG_RUNTIME_DIR/systemd/private" )
            fi
          fi
        fi

        if [ -n "''${WAYLAND_DISPLAY:-}" ]; then
          ARGS+=( --setenv WAYLAND_DISPLAY "$WAYLAND_DISPLAY" )
        fi
        if [ -n "''${HYPRLAND_INSTANCE_SIGNATURE:-}" ]; then
          ARGS+=( --setenv HYPRLAND_INSTANCE_SIGNATURE "$HYPRLAND_INSTANCE_SIGNATURE" )
        fi
        if [ -n "''${XDG_SESSION_TYPE:-}" ]; then
          ARGS+=( --setenv XDG_SESSION_TYPE "$XDG_SESSION_TYPE" )
        fi
        if [ -n "''${DISPLAY:-}" ]; then
          ARGS+=( --setenv DISPLAY "$DISPLAY" --ro-bind-try /tmp/.X11-unix /tmp/.X11-unix )
        fi
        XAUTH="''${XAUTHORITY:-$HOME/.Xauthority}"
        if [ -f "$XAUTH" ]; then
          ARGS+=( --ro-bind-try "$XAUTH" "$XAUTH" --setenv XAUTHORITY "$XAUTH" )
        fi
      fi

      ARGS+=( --chdir "$CHDIR" )

      if [ "$PRINT" = 1 ]; then
        # Printed as a runnable script, because that is how this gets
        # debugged when a bind is wrong.
        printf '%s\n' '# stage 1 -- sandbox init'
        printf '%q ' "''${ARGS[@]}" "$INIT_SCRIPT"
        printf '\n\n%s\n' '# stage 2 -- the command'
        printf 'exec '
        printf '%q ' "''${ARGS[@]}" /bin/bash -c "$USER_CMD"
        printf '\n'
        exit 0
      fi

      mkdir -p "$SANDBOX_HOME"

      # ---- the host's credentials, copied once ----------------------------
      CREDS_FILE=$SANDBOX_HOME/.opencode-credentials.json
      if [ ! -f "$CREDS_FILE" ] || [ "''${SANDBOX_REFRESH_STATE:-0}" = 1 ]; then
        echo "${name}: copying OpenCode credentials from the host ..." >&2
        CREDS_TMP=$CREDS_FILE.tmp
        if "$HOST_AGENT" auth export > "$CREDS_TMP" 2>/dev/null; then
          if [ "$(wc -c < "$CREDS_TMP")" -lt 10 ]; then
            echo "${name}: the host has no OpenCode credentials to copy." >&2
            echo "  Log in there ('opencode auth login'), or log in inside the sandbox." >&2
            rm -f "$CREDS_TMP"
          else
            chmod 600 "$CREDS_TMP"
            mv -f "$CREDS_TMP" "$CREDS_FILE"
          fi
        else
          rm -f "$CREDS_TMP"
          echo "${name}: 'auth export' failed on the host; continuing without credentials" >&2
        fi
      fi

      # ---- run ------------------------------------------------------------
      # The init gets its own bwrap run so the agent's command line stays
      # exactly what the human passed. Its failure must not cost the agent a
      # shell, so it only warns. (ARGS carries `bwrap` itself as its first
      # word, so these are the whole command line.)
      if ! "''${ARGS[@]}" "$INIT_SCRIPT"; then
        echo "${name}: sandbox init failed -- continuing, but the agent in there may misbehave" >&2
      fi

      # The sandbox runs in the background rather than exec'd, so this script
      # outlives it and can relay SIGWINCH.
      #
      # `--new-session` makes bubblewrap call setsid() in the process it
      # clone()s as the sandbox's init -- not in the bwrap process, and not in
      # the monitor that stays behind. That init becomes the sandbox's session
      # and process-group leader, and the agent, which bwrap forks afterwards,
      # shares its group. The kernel signals only the foreground process group
      # of the session that owns the pty on a resize -- this script's session,
      # never the sandbox's -- so the pty's dimensions still change (TIOCSWINSZ
      # is applied to the master, which knows nothing about sessions) while
      # anything full-screen inside keeps painting at the geometry it measured
      # at launch. This script does get the signal, so it relays it.
      #
      # Running it in the background costs the sandbox its stdin. POSIX: "If
      # job control is disabled, the standard input for an asynchronous list,
      # before any explicit redirections, shall be considered to be assigned to
      # /dev/null." Job control is always disabled here -- this is a
      # non-interactive shell -- so `&` alone would hand the agent /dev/null
      # while stdout and stderr stayed on the terminal, and a TUI would paint
      # and then never receive a keystroke or a mouse event. There is no
      # fallback for it either: --new-session already leaves the sandbox with no
      # controlling terminal, so /dev/tty reads ENXIO inside.
      #
      # Save the real stdin on a high fd *before* the `&`, and hand it back with
      # an explicit redirection, which is the half of that rule the caller is
      # allowed to override. Duplicating rather than reopening is what makes
      # this exact: `ricebuddy` is not always launched from a terminal, and
      # `0</dev/tty` would fail there. `3<&-` keeps the spare fd out of the
      # sandbox.
      exec 3<&0
      "''${ARGS[@]}" /bin/bash -c "$USER_CMD" 0<&3 3<&- &
      SANDBOX_PID=$!

      # The group to signal is the sandbox init's pid, not $SANDBOX_PID:
      # $SANDBOX_PID is bwrap's monitor, which stays in this script's group.
      # The init is the monitor's only child and is a group leader after
      # setsid(), so its pid doubles as the pgid. Look it up when the signal
      # arrives: it does not exist yet when bwrap is started.
      #
      # The same shellcheck false positive as above: the trap is the only call.
      # shellcheck disable=SC2329
      relay_winch() {
        local children first rest
        children=$(cat "/proc/$SANDBOX_PID/task/$SANDBOX_PID/children" 2>/dev/null) || return 0
        # The file lists the monitor's children space-separated, with a
        # trailing space, which `read` folds away. Exactly one child is the
        # sandbox init; anything else means bwrap's shape changed, and guessing
        # would signal the wrong group.
        read -r first rest <<< "$children" || return 0
        if [ -z "$first" ] || [ -n "$rest" ]; then
          return 0
        fi
        kill -WINCH "-$first" 2>/dev/null || true
      }
      trap relay_winch WINCH

      # A trapped signal cuts `wait` short with 128+N, so it has to be
      # reissued until the sandbox is really gone. errexit is on, hence
      # `|| status=$?`; status is reset before every wait so that a clean exit
      # after a resize still exits 0. The `kill -0` comes after the wait: on a
      # real exit bash has already reaped, so the pid is gone and we stop; if
      # the trap cut the wait short, bash has not reaped and we reissue.
      while :; do
        status=0
        wait "$SANDBOX_PID" || status=$?
        kill -0 "$SANDBOX_PID" 2>/dev/null || break
      done
      exit "$status"
    '';
  };
in
launcher
