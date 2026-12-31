{
  description = "Telomare: a total language with native execution and resource forecasts";

  inputs.nixpkgs.url = "github:NixOS/nixpkgs/nixos-unstable";

  outputs = { self, nixpkgs }:
    let
      # Native execution needs x86-64 Linux. The others interpret.
      systems = [ "x86_64-linux" "aarch64-linux" "aarch64-darwin" ];
      forAllSystems = f:
        nixpkgs.lib.genAttrs systems (system: f nixpkgs.legacyPackages.${system});
      # Only the files the build needs, so that editing docs or examples
      # that the tests do not read does not rebuild the compiler.
      src = nixpkgs.lib.fileset.toSource {
        root = ./.;
        fileset = nixpkgs.lib.fileset.unions [
          ./telomare.cabal
          ./app
          ./self-host
          ./test
          ./lib
          ./runtime
          ./examples
        ];
      };
      library = pkgs: pkgs.haskellPackages.callCabal2nix "telomare" src { };
      # The suites need the scripts in self-host, which run them in turn
      # with a native build of the compiler. See self-host/README.md.
      telomareFor = pkgs:
        let
          cli = pkgs.haskell.lib.compose.dontCheck (library pkgs);
        in
        if pkgs.stdenv.hostPlatform.system != "x86_64-linux" then cli
        else pkgs.haskell.lib.compose.overrideCabal (old: {
          # The CLI looks for libexec/telomare/compiler-KEY next to bin.
          postInstall = (old.postInstall or "") + ''
            XDG_CACHE_HOME=$out/libexec $out/bin/telomare bootstrap
          '';
        }) cli;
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
          packages = _: [ (library pkgs) ];
          nativeBuildInputs = [ pkgs.cabal-install pkgs.haskellPackages.haskell-language-server ];
        };
      });
    };
}
