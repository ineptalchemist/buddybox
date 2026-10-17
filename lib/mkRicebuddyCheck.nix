# mkRicebuddyCheck.nix -- pin the launcher's load-bearing argv.
#
# `--print` touches nothing under $HOME (the print branch is before every
# write), so this runs in a build sandbox. It pins the pieces a future edit
# could quietly break: the pty bind, the read-only store, the two
# session-socket masks, the agent the sandbox gets, the service port, and the
# TERM fallback.
{ lib }:
{
  pkgs,
  launcher,
  agentPath,
  name ? "ricebuddy",
  port ? 50973,
}:
pkgs.runCommand "${name}-launcher-check" { } ''
  # A stand-in XDG_RUNTIME_DIR: the display section -- and with it the masks --
  # only appears in the argv when one exists.
  mkdir -p "$TMPDIR/run/systemd"
  touch "$TMPDIR/run/bus" "$TMPDIR/run/systemd/private"

  # TERM=dumb is bash's own seed for an unset TERM, so an argv that carries
  # xterm-256color here proves the fallback treats it as unset.
  TERM=dumb HOME=$TMPDIR SANDBOX_REPO=$TMPDIR XDG_RUNTIME_DIR=$TMPDIR/run \
    ${lib.getExe launcher} --print > argv

  grep -q -- '--dev-bind-try /dev/pts /dev/pts' argv
  grep -q -- '--ro-bind /nix/store /nix/store' argv
  grep -q -- "--ro-bind /dev/null $TMPDIR/run/bus" argv
  grep -q -- "--ro-bind /dev/null $TMPDIR/run/systemd/private" argv
  grep -q -- '${agentPath}/bin' argv
  grep -q -- "--setenv SANDBOX_SERVICE_PORT ${toString port}" argv
  grep -q -- '--setenv TERM xterm-256color' argv

  cp argv $out
''
