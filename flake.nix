{
  description = "brennbach services host (macOS / nix-darwin)";

  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/nixpkgs-unstable";
    nix-darwin = {
      url = "github:nix-darwin/nix-darwin/master";
      inputs.nixpkgs.follows = "nixpkgs";
    };
  };

  outputs = { self, nixpkgs, nix-darwin }: {

    # Rename "macmini" to the machine's hostname, or pass --flake .#macmini explicitly.
    darwinConfigurations."Mac-mini-von-Administrator" = nix-darwin.lib.darwinSystem {
      modules = [ ./services.nix ];
    };
  };
}
