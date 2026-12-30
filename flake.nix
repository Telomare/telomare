{
  description = "Telomare: a total language with native execution and resource forecasts";

  inputs.nixpkgs.url = "github:NixOS/nixpkgs/nixos-unstable";

  nixConfig = {
    extra-substituters = [ "https://telomare.cachix.org" ];
    extra-trusted-public-keys = [
      "telomare.cachix.org-1:H0qRjVstxtb9oyEPvDDpmPSLyJ9oViAsTgwR02ra6Dk="
    ];
  };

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
      telomareRaw = pkgs: pkgs.haskellPackages.callCabal2nix "telomare" src { };
      telomareSdist = pkgs: pkgs.haskell.lib.compose.buildFromSdist (telomareRaw pkgs);
      telomareFor = pkgs:
        pkgs.haskell.lib.compose.overrideCabal (_: {
          doCheck = false;
          doHaddock = false;
          enableLibraryProfiling = false;
        }) (telomareSdist pkgs);
      # Run the fast regression suites (matching self-host/verify.sh quick) in
      # the Nix sandbox without invoking the interpreted full compiler suites.
      telomareQuickTestsFor = pkgs:
        pkgs.haskell.lib.compose.overrideCabal (_: {
          doCheck = true;
          doHaddock = false;
          enableLibraryProfiling = false;
          checkPhase = ''
            runHook preCheck
            export PATH="$PWD/dist/build/telomare:$PATH"
            pids=""
            for cmd in \
              "./Setup test --show-details=direct telomare-test" \
              "./Setup test --show-details=direct linear-test" \
              "./Setup test --show-details=direct obligation-test" \
              "./Setup test --show-details=direct --test-option=--queries build-test" \
              "./Setup test --show-details=direct --test-option=--content-store cli-test"
            do
              eval "$cmd" &
              pids="$pids $!"
            done
            failed=0
            for pid in $pids; do
              if ! wait "$pid"; then
                failed=1
              fi
            done
            if [ "$failed" -ne 0 ]; then
              exit 1
            fi
            runHook postCheck
          '';
        }) (telomareSdist pkgs);
      pushCachixFor = pkgs:
        let
          system = pkgs.stdenv.hostPlatform.system;
        in
        pkgs.writeShellApplication {
          name = "telomare-push-cachix";
          runtimeInputs = [ pkgs.jq ];
          text = ''
            for tool in cachix nix; do
              if ! command -v "$tool" >/dev/null; then
                echo "$tool not found on PATH: install it (https://docs.cachix.org) and log in first" >&2
                exit 1
              fi
            done
            cache_name=telomare
            tmp_dir="$(mktemp -d)"
            trap 'rm -rf "$tmp_dir"' EXIT

            direct_paths="$tmp_dir/direct-paths"
            closure_paths="$tmp_dir/closure-paths"
            key_paths="$tmp_dir/key-paths"
            : > "$direct_paths"
            : > "$key_paths"

            roots="$tmp_dir/roots"
            mkdir "$roots"

            build_target() {
              local target="$1"
              local output_path
              printf 'Building %s\n' "$target"
              output_path="$(nix build --out-link "$(mktemp -u "$roots/XXXXXXXX")" \
                --print-out-paths "$target")"
              printf '%s\n' "$output_path" >> "$direct_paths"
              printf '%s\n' "$output_path" >> "$key_paths"
            }

            build_target ".#packages.${system}.default"

            for check_name in telomare quick-tests push-cachix; do
              build_target ".#checks.${system}.$check_name"
            done

            shell_target=".#devShells.${system}.default"
            build_target "$shell_target"
            printf 'Building nix develop environment closure for default\n'
            dev_env_profile="$tmp_dir/dev-env-profile-default"
            nix print-dev-env --profile "$dev_env_profile" "$shell_target" >/dev/null
            dev_env_path="$(nix path-info "$dev_env_profile")"
            printf '%s\n' "$dev_env_path" >> "$direct_paths"
            printf '%s\n' "$dev_env_path" >> "$key_paths"

            printf 'Archiving flake source and inputs\n'
            source_count=0
            while IFS= read -r source_path; do
              source_count=$((source_count + 1))
              nix-store --realise --add-root "$roots/source-$source_count" \
                "$source_path" >/dev/null
              printf '%s\n' "$source_path" >> "$direct_paths"
            done < <(nix flake archive --json | jq -r '.. | objects | .path? // empty')

            sort -u "$direct_paths" \
              | xargs nix path-info --recursive \
              | sort -u \
              > "$closure_paths"

            path_count="$(wc -l < "$closure_paths")"
            printf 'Pushing %s store paths to Cachix cache %s\n' "$path_count" "$cache_name"
            cachix push "$cache_name" < "$closure_paths"

            printf 'Verifying key paths in Cachix cache %s\n' "$cache_name"
            while IFS= read -r key_path; do
              printf 'Verifying %s\n' "$key_path"
              nix path-info --store "https://$cache_name.cachix.org" \
                --narinfo-cache-negative-ttl 0 "$key_path" >/dev/null
            done < "$key_paths"

            printf 'Cachix push completed for cache %s\n' "$cache_name"
          '';
        };
    in
    {
      packages = forAllSystems (pkgs: rec {
        telomare = telomareFor pkgs;
        default = telomare;
      });

      checks = forAllSystems (pkgs: {
        telomare = telomareFor pkgs;
        quick-tests = telomareQuickTestsFor pkgs;
        push-cachix = pushCachixFor pkgs;
      });

      apps = forAllSystems (pkgs: {
        default = {
          type = "app";
          program = "${telomareFor pkgs}/bin/telomare";
        };
        push-cachix = {
          type = "app";
          program = "${pushCachixFor pkgs}/bin/telomare-push-cachix";
        };
      });

      devShells = forAllSystems (pkgs: {
        default = pkgs.haskellPackages.shellFor {
          packages = _: [ (telomareRaw pkgs) ];
          withHoogle = false;
          nativeBuildInputs = [
            pkgs.cabal-install
            pkgs.haskellPackages.haskell-language-server
            pkgs.jq
          ];
        };
      });
    };
}
