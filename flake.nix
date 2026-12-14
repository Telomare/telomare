{
  description = "newlang: a total language with a point-free core and cost programs";

  inputs.nixpkgs.url = "github:NixOS/nixpkgs/nixos-unstable";

  outputs = { self, nixpkgs }:
    let
      systems = [ "x86_64-linux" "aarch64-linux" "x86_64-darwin" "aarch64-darwin" ];
      forAllSystems = f:
        nixpkgs.lib.genAttrs systems (system: f nixpkgs.legacyPackages.${system});
      # Only the files the build needs, so that editing docs or examples
      # that the tests do not read does not rebuild the compiler.
      src = nixpkgs.lib.fileset.toSource {
        root = ./.;
        fileset = nixpkgs.lib.fileset.unions [
          ./newlang.cabal
          ./src
          ./arena
          ./app
          ./test
          ./lib
          ./examples
        ];
      };
      newlangFor = pkgs: pkgs.haskellPackages.callCabal2nix "newlang" src { };
    in
    {
      packages = forAllSystems (pkgs: rec {
        newlang = newlangFor pkgs;
        default = newlang;
      });

      # `nix flake check` builds the compiler and runs its test suite.
      checks = forAllSystems (pkgs: { newlang = newlangFor pkgs; });

      apps = forAllSystems (pkgs: {
        default = {
          type = "app";
          program = "${newlangFor pkgs}/bin/newlang";
        };
      });

      devShells = forAllSystems (pkgs: {
        default = pkgs.haskellPackages.shellFor {
          packages = _: [ (newlangFor pkgs) ];
          nativeBuildInputs = [ pkgs.cabal-install pkgs.haskellPackages.haskell-language-server ];
        };
      });
    };
}
