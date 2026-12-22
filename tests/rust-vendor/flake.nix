{
  description = "flazel vendored crate_universe offline test";

  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/nixos-unstable";
    flake-utils.url = "github:numtide/flake-utils";
    flazel = {
      url = "path:../..";
      inputs.nixpkgs.follows = "nixpkgs";
    };
    rust-overlay = {
      url = "github:oxalica/rust-overlay";
      inputs.nixpkgs.follows = "nixpkgs";
    };
  };

  outputs =
    {
      self,
      nixpkgs,
      flake-utils,
      flazel,
      rust-overlay,
    }:
    flake-utils.lib.eachDefaultSystem (
      system:
      let
        pkgs = import nixpkgs {
          inherit system;
          overlays = [ rust-overlay.overlays.default ];
        };

        ccCfg = flazel.lib.cc.mkConfig { inherit pkgs; };
        rustCfg = flazel.lib.rust.mkConfig {
          inherit pkgs;
          rustVersion = "1.85.0";
        };
        # The default Bazel and every other supported version, each with its own
        # lockfile and archive manifest (nix run .#update-locks regenerates
        # locks/; the default ones come from flazel-lock-archives).
        variants = flazel.lib.bazelVariants {
          inherit pkgs;
          root = ./.;
        };
        inputsFor =
          variant:
          let
            lockFile = flazel.lib.parseLockFile variant.lockFile;
          in
          {
            caches = flazel.lib.mkBcrCaches {
              inherit pkgs lockFile;
              archives = flazel.lib.parseArchiveManifest variant.archives;
            };
            # The variant's lockfile is written by a dev shell that already
            # needs cargo-bazel; until then the default one, which declares
            # the same rules_rust, determines its version.
            cargoBazel = flazel.lib.rust.mkCargoBazel {
              inherit pkgs;
              lockFile = flazel.lib.parseLockFile (
                if builtins.pathExists variant.lockFile then variant.lockFile else variants.default.lockFile
              );
            };
          };

        mkCommon = variant: {
          inherit pkgs;
          inherit (variant) bazel;
          inherit (inputsFor variant) caches;
          lockFile = variant.lockOverride;
          cfg = rustCfg;
          ccToolchains.default = ccCfg;
        };

        # Without src/, so a change there leaves it as it is.
        mkCrates =
          variant:
          flazel.lib.rust.mkDiskCache (
            mkCommon variant
            // {
              name = "flazel-rust-vendor-crates${variant.suffix}";
              src = pkgs.lib.fileset.toSource {
                root = ./.;
                fileset = pkgs.lib.fileset.unions [
                  ./.bazelrc
                  ./3rdparty
                  ./BUILD.bazel
                  ./MODULE.bazel
                  ./MODULE.bazel.lock
                ];
              };
              targets = "$(bazel query 'kind(alias, //3rdparty/crates:all)')";
            }
          );

        # Hermetic OFFLINE build of a binary using a vendored crate. Added once
        # 3rdparty/crates is generated (nix develop -c bazel run //:crate_vendor).
        mkCheck =
          variant:
          flazel.lib.rust.mkDerivation (
            mkCommon variant
            // {
              name = "flazel-rust-vendor${variant.suffix}";
              src = ./.;
              diskCache = mkCrates variant;
              extraNativeBuildInputs = [ pkgs.jq ];
              bazelCommand = "build --execution_log_json_file=$TMPDIR/actions.json //:vendor_hello";
              installPhase = ''
                bash ${flazel}/tests/assert-cached.sh "$TMPDIR/actions.json" 3rdparty/crates
                got=$(./bazel-bin/vendor_hello)
                echo "binary: $got"
                [ "$got" = "itoa: 42" ] || {
                  echo "FAIL: $got" >&2
                  exit 1
                }
                mkdir -p "$out"
                echo ok > "$out/result"
              '';
            }
          );

        # Used to (re)vendor and to generate locks: nix develop, then
        # `bazel run //:crate_vendor`.
        mkShell =
          variant:
          flazel.lib.rust.mkDevShell {
            inherit pkgs;
            inherit (variant) bazel lockfileMode;
            inherit (inputsFor variant) caches cargoBazel;
            toolchains.default = rustCfg;
            ccToolchains.default = ccCfg;
          };
      in
      {
        checks = pkgs.lib.mapAttrs' (
          _: variant: pkgs.lib.nameValuePair "vendor${variant.suffix}" (mkCheck variant)
        ) variants;

        devShells = builtins.mapAttrs (_: mkShell) variants;

        # nix run .#update-locks regenerates locks/ (run in this directory).
        apps.update-locks = flazel.lib.mkUpdateLocksApp {
          inherit pkgs;
          shells = builtins.attrNames (removeAttrs variants [ "default" ]);
          probes = [ [ "//..." ] ];
        };
      }
    );
}
