# buddybox

A [bubblewrap](https://github.com/containers/bubblewrap) + Nix sandbox that scopes
an OpenCode agent to one repository: the agent gets that tree read-write, and
almost nothing else. It cannot see the host `$HOME`, the SSH keys or the keyring,
and its shell cannot `sudo`. It works on a desktop, so it *can* see the
compositor.

Adapted from [grigio/sandbox-bwrap-nix](https://github.com/grigio/sandbox-bwrap-nix)
(MIT), with changes that matter for a NixOS target (see *Differences* below).

This repository is a **library**. It exports one builder, `lib.mkSandbox`, which
returns the launcher; the agent that launcher starts is whatever the caller
supplies. A flake — a NixOS configuration, say — adds this repo as an input,
calls the builder with its own agent, and gets a `buddybox` command with every
store path baked in, so a launch evaluates nothing and builds nothing.

## What it is for

Managing a NixOS machine's desktop settings, ricing and packages means editing a
configuration tree and iterating on it. This gives the agent that tree — and
almost nothing else.

The intended loop:

1. The agent edits the tree and **validates it without root** —
   `nix fmt -- --ci`, `nix flake check`, and
   `nix build .#nixosConfigurations.<host>.config.system.build.toplevel`
   (which runs NixOS's own `system.checks`).
2. The **human** runs the one privileged command:
   `sudo nixos-rebuild switch --flake .#<host>`.

For behaviour a build cannot observe — a gesture, a key sequence, an
interaction — grow the check instead: the sandbox cannot see the screen, so a
flake check in the consumer's repository, driving the logic against a stub, is
what validates such a change before the human switches.

Every privileged action is the human's, and the sandbox enforces it rather than
trusting the agent to remember: there is no `sudo`; the sandbox user is not a
trusted Nix user; and bwrap's mounts are `nosuid` inside a user namespace, so a
setuid binary would grant nothing even if one were reachable.

## Using it

```nix
# flake.nix
inputs.buddybox.url = "github:ineptalchemist/buddybox";

# wherever you instantiate it — a flake-parts `perSystem`, say
inputs.buddybox.lib.mkSandbox {
  pkgs = <your nixpkgs>;
  agent = <derivation whose bin/ holds your agent entrypoint>;
  extraPathEntries = [ <store paths whose bin/ joins the sandbox PATH> ];
  hostAgent = <the same agent, on the host — for the credential copy>;
  gitIdentity = { name = "..."; email = "..."; };
  defaultRepo = "\${HOME}/Projects/<repo>";
}
```

Add the check, and the argv invariants (pty bind, read-only store, both
session-socket masks, service port, `TERM` fallback) plus the resize relay —
the one fix the argv cannot show — are pinned for you:

```nix
checks.buddybox = inputs.buddybox.lib.mkSandboxCheck {
  inherit pkgs;
  launcher = <the launcher above>;
  agentPath = <the agent derivation>;
};
```

## The builder's arguments

| argument | default | meaning |
| --- | --- | --- |
| `pkgs` | — | the nixpkgs to take `bwrap`, `coreutils`, bash and `cacert` from |
| `agent` | — | the agent entrypoint: a derivation whose `bin/` holds `agentCommand` |
| `agentCommand` | `"opencode"` | that entrypoint's name on the sandbox PATH |
| `extraPathEntries` | `[]` | further store paths whose `bin/` joins the sandbox PATH |
| `hostAgent` | `agent` | the entrypoint on the *host*, used once to export its credentials |
| `seedHome` | `null` | a directory copied into a fresh sandbox `$HOME` |
| `servicePort` | `50973` | the sandbox's own OpenCode service port |
| `gitIdentity` | `buddybox agent` | author/committer for the commits the agent makes |
| `defaultRepo` | the invocation directory | the repository exposed read-write |
| `stateDir` | `~/.local/state/buddybox` | where the sandbox's state lives; its `$HOME` is `home/` inside |
| `extraBinds` | `[]` | extra host paths bound in: `{ src; dest ? src; mode ? "rw"; }` (`mode` is `"rw"` or `"ro"`) |
| `extraEnv` | `{}` | extra environment variables set inside the sandbox |
| `name` | `"buddybox"` | the command name, and the prefix on the messages |

## Run-time knobs

All optional `SANDBOX_*` variables; the launcher's `--help` lists them:

| variable | default | meaning |
| --- | --- | --- |
| `SANDBOX_REPO` | `defaultRepo` | the repository exposed read-write |
| `SANDBOX_STATE_DIR` | `stateDir` | where the sandbox's state lives |
| `SANDBOX_REFRESH_STATE` | — | `1` = re-copy the host's OpenCode credentials |
| `SANDBOX_SERVICE_PORT` | `servicePort` | the sandbox's own OpenCode service port |
| `SANDBOX_DISPLAY` | `1` | pass Wayland / Hyprland IPC / GPU / X11 |
| `SANDBOX_ALLOW_SESSION_SOCKETS` | `0` | `1` = do **not** mask the D-Bus session bus and user systemd socket |
| `SANDBOX_STORE_RW` | `0` | `1` = bind `/nix/store` read-write (upstream behaviour) |
| `SANDBOX_NO_BIND_REPO` | `0` | `1` = do not bind a repository at all |

On first launch the host's OpenCode credentials are exported (`opencode auth
export`) and imported into the sandbox (`opencode auth import`), so the sandbox
does not need a second login. The copy is kept in the state dir; delete it, or
set `SANDBOX_REFRESH_STATE=1`, to copy it again.

## What it mounts

Read-write: the repository, and the sandbox `$HOME` (a real host directory under
the state dir, so state persists between launches).

Read-only: `/nix/store`, `/bin/sh`, bash, `resolv.conf`, hosts, nsswitch, the SSL
bundle, the machine id, fonts, `/sys`, `/dev/pts`.

Private: `/tmp`, `/dev`, `/dev/shm`, `/proc`, a synthetic `/etc/passwd` and
`/etc/group`, the environment (cleared).

Not present at all: the host `$HOME`, `/etc`, `/root`, `~/.ssh`, `~/.gnupg`. (The
parent directories of the repository are created empty, so the *path* to the repo
exists — but nothing else in the host home does.)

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

1. **No `nix develop`, no `script(1)`.** The launcher is a built store path, so a
   launch does no evaluation, and nothing allocates a pty inside the namespace to
   run a dev shell. Upstream runs the tools from a dev shell and needs `script` on
   PATH to give `nix develop` a pty — which NixOS does not guarantee (`/usr/bin`
   is nearly empty).
2. **`/nix/store` is read-only by default.** Upstream binds it read-write. With
   read-only, builds still work because the sandbox user is not a trusted Nix
   user, so they go through the host daemon. `SANDBOX_STORE_RW=1` restores
   upstream.
3. **The session bus and user systemd socket are masked** (see above).
4. **A synthetic passwd/group is minimal** — the host's other accounts are not
   named to the agent.
5. **The launcher relays `SIGWINCH` into the sandbox.** `--new-session` gives
   the sandbox its own session and no controlling terminal, so a window resize
   never signals anything inside it: the kernel signals the session that owns
   the pty, which is the host terminal's, not the sandbox's. The launcher stays
   in the terminal's foreground process group, traps the signal, and forwards
   it to the sandbox init's process group. Without this, a full-screen program
   never reflows: it keeps painting at the geometry it measured at launch.

   Relaying it means running the sandbox in the background rather than
   exec'ing it, and that costs the sandbox its stdin: POSIX assigns `/dev/null`
   to an asynchronous list's stdin when job control is disabled, and a
   non-interactive shell always has it disabled. The launcher dups the real
   stdin aside before the `&` and hands it back explicitly. Dropping that is a
   one-character edit that leaves a TUI painting to a terminal it cannot read.

NixOS-only by choice: the merged-usr compatibility binds (`/usr/bin`, `/lib64`)
and the `/usr/share` bind are gone. They are no-ops on NixOS, and the target is a
NixOS configuration; `/etc/fonts` is still bound.

## Files

```
flake.nix                    inputs, and the outputs: lib, riglets, checks
lib/mkSandbox.nix          the launcher builder — the bwrap argv
lib/mkSandboxCheck.nix     pins the load-bearing parts of that argv, and the
                             resize relay the argv cannot show
rigup.toml                   the riglet exports (`sandbox`, `opencode`)
riglets/sandbox.nix          the containment notice every buddy rig composes
riglets/opencode.nix         the harness (OpenCode v2 entrypoint) it runs
riglets/docs/                their SKILL.md files
```

## Status

The launcher was verified on a real NixOS target (a Hyprland desktop), through a
consumer's instantiation of `mkSandbox`:

- The mount set isolates as intended: inside, the host's home holds only the
  repository's path skeleton, the host's dotfiles are unreadable, `/etc/passwd` is
  the synthetic two-line file, and the session bus and user systemd socket are
  masked (`/run/user/1001/bus` reads as `/dev/null`).
- `nix store info` reports the **daemon** with `Trusted: 0`, and a build through
  it succeeds with `/nix/store` bound read-only. This is the load-bearing claim of
  the design.
- The host's credentials import on first launch (`Imported 1 credential`), the
  sandbox's service port is pinned in `service.json`, and an agent turn runs end
  to end.
- A resize reaches the sandbox: with a `WINCH` trap in a sandbox shell, each
  resize delivered to the launcher prints one line, and the launcher still
  returns the sandbox's exit status — `0` after a resize, and a real non-zero
  code unchanged. This is the relay below the TUI, exercised deterministically
  rather than by watching a frame.
- `nix flake check` builds the launcher and passes the argv check (against the
  stub agent), including the relay pin.
- The sandbox's stdin survives being backgrounded for the relay: inside, `0`, `1`
  and `2` are all the terminal's pty, rather than `0` being the `/dev/null` that
  POSIX assigns to an asynchronous list. Measured on the launcher before and
  after the fix, and with a tty, a file and a pipe as the launcher's own stdin.
  The original relay verification missed this: its stand-in command busy-waited
  and read nothing, so a severed stdin could not show up in it.

**Not verified:** a GUI tool inside the sandbox (the display binds are in place
but no client has been exercised), the OpenCode TUI's own rendering across a
resize (the relay it depends on is, above), and whether a consumer's MCP server
actually connects. The launcher's terminal handling covers
the `TERM=dumb` case (`TERM` unset arrives from bash as `dumb`, which a TUI
cannot paint) and the check pins it.
