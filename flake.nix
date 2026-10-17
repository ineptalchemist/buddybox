{
  description = "ricebuddy — a bubblewrap + Nix sandbox for running an OpenCode agent scoped to one NixOS configuration repository";

  inputs.nixpkgs.url = "github:nixos/nixpkgs/nixos-26.05";

  outputs =
    { self, nixpkgs }:
    let
      system = "x86_64-linux";
      pkgs = nixpkgs.legacyPackages.${system};
      inherit (pkgs) lib;

      # OpenCode v2, pinned prebuilt. Same approach and same pin as sunflake's
      # riglets/opencode.nix: v2 is in neither nixpkgs (v1) nor the GitHub
      # releases (v1) — it ships from the vendor CDN. The binary is Bun-compiled
      # and its interpreter is /lib64/ld-linux-x86-64.so.2, which NixOS does not
      # have, hence autoPatchelfHook. Bumping is the two lines below.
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

      # Everything the agent runs, in one read-only closure that start-agent.sh
      # binds into the sandbox. Replaces upstream's `nix develop` dev shell: no
      # per-launch dev-shell build, and no ptmx/script(1) dance, because nothing
      # allocates a pty inside the namespace.
      #
      # `nix` is here so the agent can validate the tree it is editing. Builds go
      # through the host Nix daemon (the sandbox user is not a trusted Nix user),
      # which is what makes /nix/store safe to bind read-only — see start-agent.sh.
      agentEnv = pkgs.buildEnv {
        name = "ricebuddy-env";
        paths = with pkgs; [
          opencode
          uv # `uvx mcp-nixos`
          git
          nix
          nixos-rebuild-ng
          ripgrep
          fd
          jq
          curl
          cacert
          coreutils
          ncurses # clear / reset
          bashInteractive
        ];
        pathsToLink = [ "/bin" ];
      };
    in
    {
      packages.${system} = {
        inherit agentEnv;
        default = agentEnv;
      };

      formatter.${system} = pkgs.nixfmt-tree;
    };
}
