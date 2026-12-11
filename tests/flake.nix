{
  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/nixos-unstable";
    flake-utils.url = "github:numtide/flake-utils";
    nix-ast.url = "github:z1-0/nix-ast";
  };

  outputs =
    { nixpkgs, flake-utils, nix-ast, ... }:
    flake-utils.lib.eachDefaultSystem (
      system:
      let
        pkgs = nixpkgs.legacyPackages.${system};
        lib = import ../default.nix { inherit nix-ast; };
        failures =
          import ./unit.nix { inherit lib pkgs; }
          ++ import ./integration.nix { inherit lib pkgs; }
          ++ import ./differential.nix { inherit lib pkgs; };
      in
      {
        checks.tests = pkgs.runCommand "nix-meta-tests" {
          requiredTestResults = pkgs.lib.debug.throwTestFailures { inherit failures; };
        } "echo all tests passed > $out";
      }
    );
}
