{
  description = "Telomare: a total language with native execution and resource forecasts";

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
          ./telomare.cabal
          ./src
          ./app
          ./self-host
          ./test
          ./lib
          ./runtime
          ./examples
        ];
      };
      telomareFor = pkgs: pkgs.haskellPackages.callCabal2nix "telomare" src { };
    in
    {
      packages = forAllSystems (pkgs: rec {
        telomare = telomareFor pkgs;
        default = telomare;
      });

      checks = forAllSystems (pkgs: {
        telomare = telomareFor pkgs;
      });

      apps = forAllSystems (pkgs: {
        default = {
          type = "app";
          program = "${telomareFor pkgs}/bin/telomare";
        };
      });

      devShells = forAllSystems (pkgs: {
        default = pkgs.haskellPackages.shellFor {
          packages = _: [ (telomareFor pkgs) ];
          nativeBuildInputs = [ pkgs.cabal-install pkgs.haskellPackages.haskell-language-server ];
        };
      });
    };
}
