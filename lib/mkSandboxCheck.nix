# mkSandboxCheck.nix -- pin the launcher's load-bearing argv, the resize
# relay, and the stdin the relay nearly cost.
#
# `--print` touches nothing under $HOME (that branch is ahead of every write),
# so this runs in a build sandbox. It pins the pieces a future edit could quietly
# break: the pty bind, the read-only store, the two session-socket masks, the
# agent the sandbox gets, the service port, the TERM fallback, and that the
# removed host credential copy stays gone -- and the SIGWINCH relay and its
# stdin, which the argv cannot show, because `--print` exits before the run
# stanza that installs them.
{ lib }:
{
  pkgs,
  launcher,
  agentPath,
  name ? "buddybox",
  port ? 50973,
  extraBinds ? [ ],
  extraEnv ? { },
}:
pkgs.runCommand "${name}-launcher-check" { } ''
  # Every path the argv points at is fixed under /tmp -- not $TMPDIR, whose
  # value is the build system's business and can differ between builds. The
  # paths land in the output, so they have to be stable (see the sed at the end).
  mkdir -p /tmp/check/run/systemd /tmp/check/home /tmp/check/repo
  touch /tmp/check/run/bus /tmp/check/run/systemd/private

  # A stand-in XDG_RUNTIME_DIR: the display section -- and with it the two
  # session-socket masks -- only appears in the argv when one exists. TERM=dumb
  # is bash's own seed for an unset TERM, so an argv that carries
  # xterm-256color here proves the fallback treats that as unset.
  TERM=dumb TMPDIR=/tmp/check HOME=/tmp/check/home SANDBOX_REPO=/tmp/check/repo \
    XDG_RUNTIME_DIR=/tmp/check/run \
    ${lib.getExe launcher} --print > argv

  grep -q -- '--dev-bind-try /dev/pts /dev/pts' argv
  grep -q -- '--ro-bind /nix/store /nix/store' argv
  grep -q -- '--ro-bind /dev/null /tmp/check/run/bus' argv
  grep -q -- '--ro-bind /dev/null /tmp/check/run/systemd/private' argv
  grep -q -- '${agentPath}/bin' argv
  grep -q -- "--setenv SANDBOX_SERVICE_PORT ${toString port}" argv
  grep -q -- '--setenv TERM xterm-256color' argv

  # Caller-supplied binds and env. Paths and values here are simple (no spaces),
  # so `%q` in the printed argv leaves them literal.
  ${lib.concatMapStrings (bind: ''
    grep -q -- '${
      if (bind.mode or "rw") == "ro" then "--ro-bind" else "--bind"
    } ${bind.src} ${bind.dest or bind.src}' argv
  '') extraBinds}
  ${lib.concatMapStrings (key: ''
    grep -q -- '--setenv ${key} ${extraEnv.${key}}' argv
  '') (builtins.attrNames extraEnv)}

  # The credential copy is gone for good: the launcher runs as the sandbox
  # owner, which cannot read the human's OpenCode credentials, so the export
  # only ever warned. Pin its absence -- including the old refresh knob -- so a
  # future edit does not reintroduce a host-to-sandbox credential path.
  if grep -qE 'auth export|opencode-credentials|SANDBOX_REFRESH_STATE' ${lib.getExe launcher}; then
    echo "launcher still references the removed host credential copy" >&2
    exit 1
  fi

  # SIGWINCH relay. --new-session leaves the sandbox with no controlling
  # terminal, so it never learns about a resize on its own and every full-screen
  # program inside keeps painting at its launch geometry. This is the one fix
  # the argv cannot show -- `--print` exits before the run stanza -- so pin the
  # launcher text itself, including that the signal goes to the sandbox init's
  # group rather than to bwrap's monitor pid, which is a different process.
  grep -q -- 'trap relay_winch WINCH' ${lib.getExe launcher}
  grep -q -- 'kill -WINCH "-$first"' ${lib.getExe launcher}

  # The relay costs the sandbox its stdin unless it is given back. POSIX gives
  # an asynchronous list /dev/null on stdin when job control is disabled, and a
  # non-interactive shell always has it disabled, so the `&` that makes the relay
  # possible leaves the agent painting to a terminal it cannot read -- measured
  # as `0 -> /dev/null` inside. There is no /dev/tty fallback either, because
  # --new-session has already taken away the controlling terminal. Pin the
  # restore: dropping the redirection is a one-character edit that reinstates it.
  grep -q -- '0<&3 3<&- &' ${lib.getExe launcher}

  # The synthetic passwd/group are mktemp names, so their suffixes differ every
  # build. Fold them, so the output is reproducible and `nix build --rebuild`
  # -- and any cache that compares outputs -- agrees with the first build.
  sed -E \
    -e "s#${name}-passwd-[A-Za-z0-9]+#${name}-passwd-@tmp@#g" \
    -e "s#${name}-group-[A-Za-z0-9]+#${name}-group-@tmp@#g" \
    argv > $out
''
