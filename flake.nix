{
  inputs = {
    nixpkgs.url = "github:nixos/nixpkgs/nixos-unstable";
    flake-parts.follows = "baskingspot/flake-parts";
    baskingspot = {
      url = "github:baskingspot/nix";
      inputs.nixpkgs.follows = "nixpkgs";
    };
  };

  outputs =
    inputs@{ flake-parts, ... }:
    flake-parts.lib.mkFlake { inherit inputs; } {
      # `imports` and `inputsFrom` below mirror each other: the only
      # toolchain is the current stable, Zig 0.17.
      imports = with inputs.baskingspot.flakeModules; [
        base
        shed
        docs
        zig."0.17"
      ];

      perSystem =
        { pkgs, config, ... }:
        let
          project = [
            pkgs.goperf
          ];
        in
        {
          devShells.default = pkgs.mkShell {
            inputsFrom = [
              config.devShells.base
              config.devShells.shed
              config.devShells.docs
              config.devShells."zig-0-17"
            ];
            packages = project;
          };
        };
    };
}
