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
      # The compiler compiled by its bundled self (stage one of
      # self-host/rebuild.sh). The bundled compiler runs in the portable
      # evaluator; the native one answers the same requests far sooner.
      nativeCompilerFor = pkgs:
        pkgs.stdenv.mkDerivation {
          pname = "telomare-compiler";
          version = "0.1.0.0";
          src = nixpkgs.lib.fileset.toSource {
            root = ./self-host;
            fileset = nixpkgs.lib.fileset.fileFilter (f: f.hasExt "tel") ./self-host;
          };
          dontConfigure = true;
          buildPhase = ''
            ${pkgs.haskell.lib.dontCheck (telomareFor pkgs)}/bin/telomare \
              compile BuildMain.tel -o compiler +RTS -A64m -M12G -K1G
          '';
          installPhase = ''
            mkdir -p $out/libexec/telomare
            cp compiler $out/libexec/telomare/compiler
          '';
        };
      # A `telomare` that hands the native compiler the commands that take
      # `--compiler`. A command that names a compiler, its capacity or a
      # store goes to the CLI as written, and so do the other commands.
      nativeFor = pkgs:
        let cli = "${pkgs.haskell.lib.dontCheck (telomareFor pkgs)}/bin/telomare";
        in pkgs.writeShellScriptBin "telomare" ''
          case "''${1:-}" in
            check|build|compile|stream)
              for a in "$@"; do
                case "$a" in --compiler|--compiler-cells|--store) exec ${cli} "$@" ;; esac
              done
              command=$1; shift
              exec ${cli} "$command" --compiler ${nativeCompilerFor pkgs}/libexec/telomare/compiler "$@" ;;
            *) exec ${cli} "$@" ;;
          esac
        '';
    in
    {
      packages = forAllSystems (pkgs: rec {
        telomare = telomareFor pkgs;
        default = telomare;
      } // nixpkgs.lib.optionalAttrs (pkgs.stdenv.hostPlatform.system == "x86_64-linux") {
        telomare-native = nativeFor pkgs;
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
