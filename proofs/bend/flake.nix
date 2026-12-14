{
  description = "Independent checks for the newlang Bend model";
  inputs.bend.url = "github:bendlang/bend/0ba4e5ec0d3c9e93d653883b9184488468040001";
  outputs = { self, bend }:
    let
      system = "x86_64-linux";
      pkgs = bend.inputs.nixpkgs.legacyPackages.${system};
      checker = bend.packages.${system}.default;
      kernel = pkgs.runCommand "newlang-bendtt" {
        nativeBuildInputs = [ pkgs.lean4 ];
      } ''
        cp ${checker}/libexec/bend/bend2/bendtt.lean .
        lean -c bendtt.c bendtt.lean
        mkdir -p $out/bin
        leanc -O2 -o $out/bin/bendtt bendtt.c
      '';
    in {
      packages.${system} = { inherit checker kernel; };
      checks.${system}.proofs = pkgs.runCommand "newlang-proofs" {
        nativeBuildInputs = [ checker ];
        BENDTT = "${kernel}/bin/bendtt";
      } ''
        export HOME=$TMPDIR/home
        mkdir -p "$HOME"
        cp ${./Spec.bend} Spec.bend
        cp ${./LAWS.bend} LAWS.bend
        cp ${./PROOF.bend} PROOF.bend
        cp ${./Machine.bend} Machine.bend
        cp ${./Budget.bend} Budget.bend
        bash ${./check.sh}
        touch "$out"
      '';
    };
}
