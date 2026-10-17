{
  description = "ricebuddy -- a bubblewrap sandbox that scopes an OpenCode agent to one repository";

  inputs.nixpkgs.url = "github:nixos/nixpkgs/nixos-26.05";

  outputs =
    { self, nixpkgs }:
    let
      system = "x86_64-linux";
      pkgs = nixpkgs.legacyPackages.${system};
      inherit (pkgs) lib;

      # A stand-in agent, for the check. It is never launched -- the check only
      # reads the `--print` argv -- so it needs nothing but the entrypoint's
      # name, but it does have to sit where a real agent's bin/ would.
      stubAgent = pkgs.writeShellScriptBin "opencode" "exit 0";

      launcher = self.lib.mkRicebuddy {
        inherit pkgs;
        agent = stubAgent;
      };
    in
    {
      # The host-agnostic pieces, for other flakes to consume:
      #   inputs.ricebuddy.lib.mkRicebuddy { pkgs = ...; agent = ...; }
      lib = {
        mkRicebuddy = import ./lib/mkRicebuddy.nix { inherit lib; };
        mkRicebuddyCheck = import ./lib/mkRicebuddyCheck.nix { inherit lib; };
      };

      # The sandbox is exercised, not the agent: an embedder supplies a real
      # agent; this only pins the argv the launcher hands it.
      checks.${system}.default = self.lib.mkRicebuddyCheck {
        inherit pkgs;
        launcher = launcher;
        agentPath = stubAgent;
      };

      formatter.${system} = pkgs.nixfmt-tree;
    };
}
