---
name: sandbox
description: You are running inside a buddybox bubblewrap sandbox — read this before anything that needs root, the keyring, or the host's home.
---

# You are inside a buddybox sandbox

You are an OpenCode agent in a bubblewrap sandbox, scoped to a working tree.
This covers what the *containment* changes; your rig covers the work itself.

## The one hard rule: there is no `sudo`

`sudo`, `su` and `doas` do not exist here, `/nix/store` is read-only, and there
is no way to acquire root. You cannot install, activate or change the host.
End a change at the point where the human's privileged command finishes it.

## What is here

- **The working tree**, read-write, at its real path — which is also `$PWD`.
- **`/nix/store` (read-only) and `/nix/var/nix`**, so `nix` talks to the host
  daemon. You are an untrusted Nix user: builds execute on the host, and
  `nix build`, `nix eval`, `nix flake check` work normally. `nix store info`
  reports `url: daemon`. Do not try to disable the build sandbox or add a
  substituter — an untrusted user cannot, and it fails confusingly.
- **`$HOME`**, the sandbox's own directory, which persists across launches. It
  is not the host's home, and there is no copy of it here.
- **The compositor**, if the host enabled display passthrough: the Wayland and
  Hyprland sockets may be bound. No compositor CLI is supplied, though —
  `hyprctl` is not on the sandbox PATH unless a riglet adds it.

## What is not

- The host's `$HOME`, `~/.ssh`, `~/.gnupg`, `/etc/nixos`, `/root` — none of it is
  mounted. If you need to know what the host's live config says, read the
  repository, not `/etc`.
- The **D-Bus session bus** and the **user systemd socket**: both are masked, so
  the keyring (`org.freedesktop.secrets`) is unreachable and `systemctl --user`
  cannot work. If something genuinely needs either, say so rather than hunting
  for a way around it.
- **Git credentials.** `git push` will fail. Commit if the work warrants it; the
  human pushes.

The network is the host's, unfiltered. This is containment for a trusted agent —
it prevents accidental damage and credential access — and it is not a boundary
against hostile code.

## opencode, in here

- The harness runs with this rig: this notice is listed in the rig manifest, and
  this doc is read on demand. Apply it for the rest of the session.
- Credentials are not copied in from the host. Log in inside the sandbox with
  `opencode auth login`; it persists in this `$HOME`, and `opencode auth list`
  shows what is logged in.
- The managed background service is pinned to a port of its own here, so commands
  that use it work. If one ever complains that the port is in use, the escape
  hatch is a private server instead: `opencode --standalone` for the TUI, and
  `opencode run --standalone ...` for a one-shot run.
