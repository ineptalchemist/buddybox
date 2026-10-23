{
  description = "buddybox -- a bubblewrap sandbox that scopes an OpenCode agent to one repository";

  inputs = {
    nixpkgs.url = "github:nixos/nixpkgs/nixos-26.05";

    # The riglet in `riglets/` is packaged by rigup, so buddy rigs can extend it
    # as an input (`buddybox = [ "sandbox" ]`).
    rigup.url = "github:YPares/rigup.nix";
  };

  outputs =
    inputs:
    let
      system = "x86_64-linux";
      pkgs = inputs.nixpkgs.legacyPackages.${system};
      inherit (pkgs) lib;

      # rigup contributes `riglets` and `rigs.<system>.<name>`; the lib outputs
      # are merged on top.
      rig = inputs.rigup {
        inherit inputs;
        projectUri = "ineptalchemist/buddybox";
      };

      # A stand-in agent, for the check. It is never launched -- the check only
      # reads the `--print` argv -- so it needs nothing but the entrypoint's
      # name, but it does have to sit where a real agent's bin/ would.
      stubAgent = pkgs.writeShellScriptBin "opencode" "exit 0";

      launcher = inputs.self.lib.mkSandbox {
        inherit pkgs;
        agent = stubAgent;
      };
    in
    inputs.nixpkgs.lib.recursiveUpdate rig {
      # The host-agnostic pieces, for other flakes to consume:
      #   inputs.buddybox.lib.mkSandbox { pkgs = ...; agent = ...; }
      lib = {
        mkSandbox = import ./lib/mkSandbox.nix { inherit lib; };
        mkSandboxCheck = import ./lib/mkSandboxCheck.nix { inherit lib; };
      };

      # The sandbox is exercised, not the agent: an embedder supplies a real
      # agent; this only pins the argv the launcher hands it.
      checks.${system}.default = inputs.self.lib.mkSandboxCheck {
        inherit pkgs;
        launcher = launcher;
        agentPath = stubAgent;
      };

      formatter.${system} = pkgs.nixfmt-tree;
    };
}
