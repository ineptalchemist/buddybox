# ricebuddy — agent instructions

You are an OpenCode agent running **inside a bubblewrap sandbox** on a NixOS host.
Your working directory is a checkout of a NixOS configuration repository; that
directory is the whole world you need. Read the repository's own `AGENTS.md` and
`README.md` first — they carry the tree's actual rules; this file carries only
what the sandbox changes.

## The one hard rule: you cannot use `sudo`

The sandbox is unprivileged. There is no `sudo`, no root, and no way to get one.
**Every privileged action belongs to the human**: `nixos-rebuild switch`,
`passwd`, service management, disk work, `nixos-generate-config` into `/etc`.
Do not attempt workarounds.

Your job is to get the change to the point where the human only has to run one
privileged command. End your turn by naming it.

## What you can validate (none of it needs root)

From the repository root:

```sh
git add -A                                   # first — pure eval ignores untracked files
nix fmt -- --ci                              # formatting (nixfmt, RFC 166 style)
nix flake check                              # evaluates every output
nix build .#nixosConfigurations.<host>.config.system.build.toplevel
nixos-rebuild build --flake .#<host>         # writes ./result, activates nothing
```

The `toplevel` build is the strong check: it runs NixOS's `system.checks` as
dependencies (for example `sshd -G -T` validating its own config), which is
cheaper than a VM boot and catches real breakage. Prefer building to reasoning —
"it evaluates" is not "it is correct".

**The `git add` is not optional.** A flake in a git tree is read as the *tracked*
tree, so an unstaged file is silently invisible to `nix eval`, `nix build`, and
the human's rebuild. This is the most common way an edit appears to do nothing.

## What you cannot do: push

Your `$HOME` is the sandbox's own, so the host's git credentials are not here.
You can edit and `git commit` in the working directory; `git push` will fail.
Leave pushing to the human.

## Ask mcp-nixos instead of guessing

`mcp-nixos` is wired in. Use it for real package names, NixOS and home-manager
option names, defaults, and version history — the option you "remember" is
frequently the wrong one (`hardware.nvidia.modesetting.enable`, not `modeset`).
Reach for it before writing an option you are not certain exists.

## The display is reachable; the keyring is not

You can talk to the compositor (its Wayland and Hyprland IPC sockets are bound)
and to the GPU, so `hyprctl`, screenshots and visual inspection work. The D-Bus
session bus and the user systemd socket are masked: no keyring, no
`systemctl --user`. If something genuinely needs those, say so rather than
looking for a way around it.

## Ready-made setup that is *not* here

The repository ships a [rigup](https://github.com/YPares/rigup.nix) rig
(`rigup.toml`, `riglets/`) that the host's own OpenCode is launched with. It is
not active in this sandbox — read the riglets as files if they are relevant.
