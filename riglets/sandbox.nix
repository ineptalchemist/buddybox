# Riglet: the buddybox sandbox.
#
# Included by every buddy rig. It carries only the delta the containment makes;
# the work itself (NixOS, coding, notes) is the buddy's own riglet.
self:
{ pkgs, lib, ... }:
{
  config.riglets.sandbox = {
    meta = {
      description = "You are inside a buddybox bubblewrap sandbox: no sudo, no push, no keyring, and the host's home is not visible";
      intent = "playbook";
      # Lazy rather than eager: rigup's genManifest drops description, keywords
      # and whenToUse for an eager riglet, which leaves a cold agent without the
      # metadata that says what this is for. Lazy keeps them; the no-sudo rule
      # is already in the description above, and the doc is read on demand.
      # Revisit if rigup keeps metadata while inlining an eager doc.
      disclosure = lib.mkDefault "lazy";
      status = "experimental"; # verified against the launcher once; not battle-tested
      version = "0.1.0";
      keywords = [
        "sandbox"
        "bubblewrap"
        "buddybox"
        "sudo"
        "isolation"
        "no-root"
      ];
      whenToUse = [
        "about to run a command that needs root"
        "a command fails with a missing permission, socket, tool or credential"
        "needing to know what the sandbox can and cannot see"
      ];
    };

    docs = ./docs/sandbox;

    # The toolbelt the sandbox needs beyond the rig's own. Two reasons this is
    # here rather than in the launcher's own PATH: the sandbox has no system
    # PATH to fall back on (the whole point of the containment), and a tool
    # declared by a riglet is a tool the harness pre-allows in
    # `permission.bash` — a tool only on PATH would prompt on every use, which
    # for `sed` and `grep` is the whole of an editing session.
    #
    # Unwrapped on purpose: none of these read configuration from a rig config
    # home, so rigup's wrapper would only add indirection.
    tools.unwrapped = [
      pkgs.curl
      pkgs.diffutils # diff, cmp
      pkgs.findutils # find, xargs
      pkgs.gawk
      pkgs.gnugrep
      pkgs.gnused
      pkgs.hostname
      pkgs.jq
      pkgs.less
    ];
  };
}
