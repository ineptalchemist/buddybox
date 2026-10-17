# ricebuddy

A repeatable launch configuration for an OpenCode agent that works on a NixOS
desktop configuration — inside a [bubblewrap](https://github.com/containers/bubblewrap)
+ Nix sandbox, scoped to one repository.

Adapted from [grigio/sandbox-bwrap-nix](https://github.com/grigio/sandbox-bwrap-nix)
(MIT), with four changes that matter for a NixOS target (see *Differences* below).

## What it is for

Managing a NixOS machine's desktop settings, ricing and packages means editing a
configuration tree and iterating on it. This gives the agent that tree — and
almost nothing else. It cannot see your `$HOME`, your SSH keys, or your keyring,
and its shell cannot `sudo`. It works on a desktop, so it *can* see the
compositor.

The intended loop:

1. The agent edits the tree and **validates it without root** —
   `nix fmt -- --ci`, `nix flake check`, and
   `nix build .#nixosConfigurations.<host>.config.system.build.toplevel`
   (which runs NixOS's own `system.checks`).
2. The **human** runs the one privileged command:
   `sudo nixos-rebuild switch --flake .#<host>`.

Every privileged action is the human's. The sandbox enforces it rather than
trusting the agent to remember.

## Requirements

On the target machine:

- NixOS (tested against the shape of `nixos-26.05`); `bubblewrap` in
  `environment.systemPackages` or home-manager — `bwrap` must be on the host
  PATH, because it runs *before* anything is in the sandbox.
  NixOS allows unprivileged user namespaces by default
  (`security.allowUserNamespaces = true`), which is what `bwrap` needs.
- A one-time `nix build` of the agent environment (the `#agentEnv` output).
- Optional: `opencode auth login` once, inside the sandbox — credentials live in
  `sandbox-home/` and persist.

## Usage

```sh
./start-agent.sh                 # interactive shell inside the sandbox
./start-agent.sh opencode        # launch the agent directly
./start-agent.sh "nix flake check"
./start-agent.sh --print         # print the bwrap argv and exit
```

A shell alias is the intended ergonomic:

```sh
alias ricebuddy=/path/to/ricebuddy/start-agent.sh
```

Overrides (all optional):

| variable | default | meaning |
| --- | --- | --- |
| `SANDBOX_REPO` | `~/projects/sunflake` | the repo exposed read-write |
| `SANDBOX_DISPLAY` | `1` | pass Wayland / Hyprland IPC / GPU / X11 |
| `SANDBOX_ALLOW_SESSION_SOCKETS` | `0` | `1` = do **not** mask the D-Bus session bus and user systemd socket |
| `SANDBOX_STORE_RW` | `0` | `1` = bind `/nix/store` read-write (upstream behaviour) |
| `SANDBOX_AGENT_ENV` | — | skip `nix build`; use this store path |
| `SANDBOX_SKIP_BUILD` | — | (internal) placeholder path for `--print` |

## What it mounts

Read-write: the repo, and `sandbox-home/` (the agent's `$HOME`, a real host
directory, so state persists between launches).

Read-only: `/nix/store`, plus `/bin/sh`, bash, `nix`, `resolv.conf`, hosts,
nsswitch, the SSL bundle, fonts, `/usr/share`, `/sys`, `/dev/pts`.

Private: `/tmp`, `/dev`, `/dev/shm`, `/proc`, a synthetic `/etc/passwd` and
`/etc/group`, the environment (cleared).

Not present at all: the host `$HOME`, `/etc`, `/root`, `~/.ssh`, `~/.gnupg`.

## What it isolates, and what it does not

**Isolated.** The host filesystem (only the binds above exist), processes
(`--unshare-pid`), the environment (`--clearenv`), the hostname, and — beyond
upstream — the **D-Bus session bus and the user systemd socket**, which are
masked so the agent cannot reach `org.freedesktop.secrets` (the keyring) or
control user services. That matters here specifically because a NixOS desktop
layer enables gnome-keyring.

**Not isolated, by design.** The network (`--share-net`, no egress control), the
kernel, your uid/gid, and the **Nix store** — it is the host store, and
`/nix/var/nix` is bound read-write so the daemon socket is reachable. Builds
therefore execute **on the host, outside the sandbox**; that is inherent to using
the host daemon, and it is what makes the agent's validation real rather than
simulated.

**Bottom line.** This is containment for a trusted agent, not a boundary against
adversarial code. It stops accidental damage — `rm -rf`, a stray edit to a config
file, a credential grab from the keyring — and keeps the agent out of your home.
It will not stop a determined escape, and it can drive your compositor and read
the clipboard.

## Differences from upstream (grigio/sandbox-bwrap-nix)

1. **No `nix develop`, no `script(1)`.** The toolchain is one `buildEnv` closure
   (`#agentEnv`) bound read-only, so a launch does no evaluation and nothing
   allocates a pty inside the namespace. Upstream runs the tools from a dev shell
   and needs `script` on PATH to give `nix develop` a pty — which NixOS does not
   guarantee (`/usr/bin` is nearly empty).
2. **`/nix/store` is read-only by default.** Upstream binds it read-write. With
   read-only, builds still work because the sandbox user is not a trusted Nix
   user, so they go through the host daemon. `SANDBOX_STORE_RW=1` restores
   upstream.
3. **The session bus and user systemd socket are masked** (see above).
4. **A synthetic passwd/group is minimal** — the host's other accounts are not
   named to the agent.

## Files

```
flake.nix                 #agentEnv = the toolchain closure; opencode v2 pin
start-agent.sh            # the launcher (the bwrap argv)
sandbox-home/             # the agent's persistent $HOME
  .bashrc
  .config/nix/nix.conf               # flakes on; accept-flake-config off
  .config/opencode/opencode.json     # mcp-nixos via `uvx mcp-nixos`
  .config/opencode/AGENTS.md         # the sandbox's rules for the agent
```

`opencode` is the same v2 prebuilt pin as sunflake's `riglets/opencode.nix`
(v2 is in neither nixpkgs nor the GitHub releases); bump both together.

## Status

Written 2026-10-17.

**Verified** on the authoring machine (Ubuntu 24.04 WSL, Nix 2.35.3 multi-user —
note this is a merged-usr host, *not* NixOS):

- The mount set isolates as intended: inside, `/home/oca` contains only the two
  bind targets, `/etc/passwd` is the synthetic two-line file, and the session bus
  is masked — `/run/user/1000/bus` reads as `/dev/null`.
- `#agentEnv` builds (≈6 s, most of it already in the store), and inside the
  sandbox `opencode` (v2.0.26), `git`, `nix`, `uv`/`uvx`, `rg`, `jq`,
  `nixos-rebuild` and `curl` are all on PATH and run.
- **`nix build` works with `/nix/store` bound read-only**, through the host
  daemon: a probe derivation built, and `touch /nix/store/x` is refused. This is
  the load-bearing claim of the design.
- Against the real `sunflake` tree: `nix flake metadata` resolves every input,
  `nix eval .#nixosConfigurations.server.config.system.build.toplevel.drvPath`
  returns a drv path in ~9 s, and `nix fmt -- --ci` reports 0 files changed.

**Not verified — the next step is on the target:**

- Nothing has run on the NixOS laptop. In particular the `/usr/lib` + `/lib64`
  block is a no-op there and `/bin/bash` resolves through the store; whether that
  path behaves is expected, not tested.
- The display binds were assembled but never *used*: no GUI tool was launched,
  and no Hyprland session was involved (there is none on the authoring host).
- The OpenCode TUI was never started (only `--version`), so `opencode auth login`,
  the `mcp-nixos` connection, and whether masking the session bus breaks any
  opencode feature are all untested.
- `git push` failing without credentials is reasoned, not attempted.

Run it on the target with `SANDBOX_DISPLAY=0` first if you want to separate the
mount question from the display question.
