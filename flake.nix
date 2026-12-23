{
  description = "Telomare: a total language with a point-free core and cost programs";

  inputs.nixpkgs.url = "github:NixOS/nixpkgs/nixos-unstable";

  inputs.bend.url = "github:bendlang/bend/0ba4e5ec0d3c9e93d653883b9184488468040001";

  outputs = { self, nixpkgs, bend }:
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
          # The CLI test compares the compiler's output with this proof artifact.
          ./proofs/bend/artifact/Counter.bend
        ];
      };
      telomareFor = pkgs: pkgs.haskellPackages.callCabal2nix "telomare" src { };
      # Keep Bend's own locked nixpkgs for the Lean kernel toolchain.
      proofSystem = "x86_64-linux";
      proofPkgs = bend.inputs.nixpkgs.legacyPackages.${proofSystem};
      checker = bend.packages.${proofSystem}.default;
      kernel = proofPkgs.runCommand "telomare-bendtt" {
        nativeBuildInputs = [ proofPkgs.lean4 ];
      } ''
        cp ${checker}/libexec/bend/bend2/bendtt.lean .
        lean -c bendtt.c bendtt.lean
        mkdir -p $out/bin
        leanc -O2 -o $out/bin/bendtt bendtt.c
      '';
      proofTools = proofPkgs.writeShellScriptBin "bend" ''
        export BENDTT="${kernel}/bin/bendtt"
        exec "${checker}/bin/bend" "$@"
      '';
      proofSources = nixpkgs.lib.fileset.toSource {
        root = ./proofs/bend;
        fileset = nixpkgs.lib.fileset.fileFilter (f: f.hasExt "bend" || f.name == "check.sh") ./proofs/bend;
      };
      proofs = proofPkgs.runCommand "telomare-proofs" {
        nativeBuildInputs = [ proofTools ];
      } ''
        cp -r ${proofSources} model
        bash model/check.sh
        touch "$out"
      '';
      onProofSystem = pkgs: nixpkgs.lib.optionalAttrs (pkgs.stdenv.hostPlatform.system == proofSystem);
    in
    {
      packages = forAllSystems (pkgs: rec {
        telomare = telomareFor pkgs;
        default = telomare;
      } // onProofSystem pkgs {
        proof-tools = proofTools;
      });

      checks = forAllSystems (pkgs: {
        telomare = telomareFor pkgs;
      } // onProofSystem pkgs { inherit proofs; });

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
