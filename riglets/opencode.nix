# Riglet: OpenCode, this rig's harness.
#
# Two halves. First the binary: v2 is in neither nixpkgs (which is on the v1
# line) nor this repo's GitHub releases (also v1) — it ships from the vendor CDN,
# the same asset the Homebrew tap uses. Version and hash are pinned here and were
# verified by downloading; 2.0.30 is the newest published, so bumping is a
# two-line change. The prebuilt binary is Bun-compiled and its interpreter is
# /lib64/ld-linux-x86-64.so.2, which NixOS does not have — hence autoPatchelfHook.
#
# Second the entrypoint: a wrapper that launches OpenCode with a config generated
# from the rig — the RIG.md manifest as `instructions`, read access limited to the
# rig's own store roots, `bash` pre-allowed for exactly the tools the rig ships,
# and whatever MCP servers, LSP servers and prompt commands other riglets declare.
#
# No credentials, deliberately: the generated config carries no provider, model or
# auth material, so a fresh host needs `opencode auth login` once (or a local
# model). Tools and configuration only.
self:
{
  pkgs,
  lib,
  config,
  riglib,
  ...
}:
let
  opencodeVersion = "2.0.26";

  opencode = pkgs.stdenv.mkDerivation {
    pname = "opencode";
    version = opencodeVersion;

    src = pkgs.fetchurl {
      url = "https://opencode.ai/files/bin/${opencodeVersion}/opencode-linux-x64-baseline.tar.gz";
      hash = "sha256-DmgpRv6lCSmfFRXftiYapc+NHS5czcgzRwUjrLciIQY=";
    };

    sourceRoot = ".";
    nativeBuildInputs = [
      pkgs.autoPatchelfHook
      pkgs.makeWrapper
    ];
    dontConfigure = true;
    dontBuild = true;
    dontStrip = true; # Bun-compiled binary, as in nixpkgs' own opencode

    installPhase = ''
      runHook preInstall
      install -Dm755 opencode $out/bin/opencode
      wrapProgram $out/bin/opencode \
        --prefix PATH : ${lib.makeBinPath [ pkgs.ripgrep ]} \
        --set OPENCODE_DISABLE_AUTOUPDATE true
      runHook postInstall
    '';

    meta = {
      description = "OpenCode v2 (prebuilt binary, wrapped)";
      homepage = "https://github.com/anomalyco/opencode";
      license = lib.licenses.mit;
      sourceProvenance = with lib.sourceTypes; [ binaryNativeCode ];
      mainProgram = "opencode";
      platforms = [ "x86_64-linux" ];
    };
  };
in
{
  # The entrypoint supports LSP, which is the contract rigup declares for this
  # option: riglets that can supply LSP configuration check it before doing so.
  # Nothing is configured by default, so no `lsp` block is emitted.
  config.lspServersEnabled = lib.mkDefault true;

  config.entrypoint =
    rig:
    let
      manifestPath = rig.manifest.override { shownDocRoot = "$RIG_DOCS"; };

      # git-setup writes the agent's identity into the rig's HOME, which is only
      # active under `rigup shell`. Export it instead, so a commit is attributed
      # to the agent without replacing the user's own global git config.
      identity =
        config.agent.identity or {
          name = "AI-Agent";
          email = "foo@bar.qux";
        };

      opencodeConfig = riglib.toJSON (
        {
          "$schema" = "https://opencode.ai/config.json";
          instructions = [ manifestPath ];

          permission = {
            external_directory = {
              "${builtins.unsafeDiscardStringContext rig.docRoot}/**" = "allow";
              "${builtins.unsafeDiscardStringContext rig.toolRoot}/**" = "allow";
              "${builtins.unsafeDiscardStringContext rig.configRoot}/**" = "allow";
            };
            bash =
              lib.listToAttrs (
                map (cmd: {
                  name = "${cmd} *";
                  value = "allow";
                }) rig.allExeNames
              )
              // lib.listToAttrs (
                lib.flatten (
                  lib.mapAttrsToList (
                    tool: patterns:
                    map (pattern: {
                      name = "${tool} ${pattern} *";
                      value = "deny";
                    }) patterns
                  ) rig.denyRules
                )
              );
          };

          mcp = lib.mapAttrs (
            _name: def:
            if def ? command then
              {
                enabled = true;
                type = "local";
                command = [ (lib.getExe def.command) ];
              }
            else
              {
                enabled = true;
                type = "remote";
                inherit (def) url;
              }
              // lib.optionalAttrs (def.headers != { }) { inherit (def) headers; }
          ) rig.mcpServers;

          command = lib.mapAttrs (
            _name: cmd:
            {
              template = cmd.template;
              description = cmd.description;
            }
            // lib.optionalAttrs cmd.useSubAgent { subtask = true; }
          ) (lib.concatMapAttrs (k: v: { "rig:${k}" = v; }) rig.promptCommands);
        }
        // lib.optionalAttrs ((config.lspServers or { }) != { }) {
          # Contributed by rigup's lsp-servers riglet, if it is in the rig.
          lsp = lib.mapAttrs (
            _name: s:
            lib.filterAttrs (_: x: x != null) s
            // lib.optionalAttrs (s.command != null) {
              command = [ (lib.getExe s.command) ];
            }
          ) config.lspServers;
        }
      );
    in
    pkgs.writeShellScriptBin "opencode" ''
      set -euo pipefail
      export PATH="${rig.toolRoot}/bin:$PATH"
      export RIG_DOCS="${rig.docRoot}"
      export RIG_MANIFEST="${manifestPath}"
      export OPENCODE_CONFIG="${opencodeConfig}"
      export GIT_AUTHOR_NAME=${lib.escapeShellArg identity.name}
      export GIT_AUTHOR_EMAIL=${lib.escapeShellArg identity.email}
      export GIT_COMMITTER_NAME=${lib.escapeShellArg identity.name}
      export GIT_COMMITTER_EMAIL=${lib.escapeShellArg identity.email}
      exec ${lib.getExe opencode} "$@"
    '';

  config.riglets.opencode = {
    meta = {
      description = "Launch OpenCode with this rig as its context";
      intent = "base";
      disclosure = "none";
      status = "stable";
      version = "0.1.0";
    };
  };
}
