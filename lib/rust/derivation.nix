# Rust-specific Flazel derivation builder
#
# Wraps the core mkFlazelDerivation with Rust toolchain configuration.
#
# Usage:
#   cfg = flazel.lib.rust.mkConfig { inherit pkgs; };
#   build = flazel.lib.rust.mkDerivation {
#     inherit pkgs cfg caches;
#     name = "my-project";
#     src = ./.;
#     bazelCommand = "build --config=nix //...";
#     installPhase = "cp -rL bazel-bin/* $out/";
#   };
#
{
  pkgs,
  name,
  cfg,
  caches,
  src,
  bazelCommand,
  installPhase,
  bazel ? import ../core/default-bazel.nix pkgs,
  # See lib/core/derivation.nix.
  lockFile ? null,
  # Bazel module name -> source path; see lib/core/derivation.nix.
  moduleOverrides ? { },
  # See lib/core/derivation.nix.
  perl ? null,
  bazelrcFragments ? [ ],
  # See lib/core/derivation.nix.
  diskCache ? null,
  cargoBazel ? null,
  # CC toolchains for linking (rust binaries need a linker; on NixOS it must
  # come from Nix). Keyed by name, same shape as cc.mkDevShell's toolchains.
  ccToolchains ? { },
  # null lets flazel decide; see lib/cc/bazelrc.nix.
  defaultCcToolchain ? null,
  hostCcToolchain ? null,
  extraNativeBuildInputs ? [ ],
  extraBuildInputs ? [ ],
}:
let
  coreDeriv = import ../core/derivation.nix;

  ccSelection = import ../cc/bazelrc.nix {
    inherit pkgs;
    toolchains = ccToolchains;
    defaultToolchain = defaultCcToolchain;
    hostToolchain = hostCcToolchain;
  };

  rustDepsSetup = pkgs.lib.optionalString (cargoBazel != null) ''
    export CARGO_BAZEL_GENERATOR_URL="file://${cargoBazel}/bin/cargo-bazel"
  '';

  # The rust toolchain, and each CC toolchain (the linker) beside it.
  depsEntries =
    ccSelection.depsEntries
    // {
      "toolchains/${cfg.toolchainName}/rust" = "${cfg.bazelNixDeps}/toolchains/${cfg.toolchainName}/rust";
      libs = pkgs.emptyDirectory;
    }
    // pkgs.lib.concatMapAttrs (name: ccCfg: {
      "toolchains/${name}/cc" = "${ccCfg.bazelNixDeps}/toolchains/${name}/cc";
      "toolchains/${name}/deps" = "${ccCfg.bazelNixDeps}/toolchains/${name}/deps";
    }) ccToolchains;
in
coreDeriv.mkFlazelDerivation {
  inherit
    pkgs
    name
    src
    caches
    bazel
    lockFile
    moduleOverrides
    bazelCommand
    installPhase
    perl
    bazelrcFragments
    diskCache
    depsEntries
    ;

  toolchainLines =
    ccSelection.lines
    + pkgs.lib.concatMapStrings (
      target:
      "build --extra_toolchains=@local_config_rust_${cfg.toolchainName}//:rust_toolchain_${
        builtins.replaceStrings [ "-" ] [ "_" ] target
      }\n"
    ) cfg.targets
    # crates_vendor honors this action env over its in-bazel-built generator,
    # so the (patched) Nix cargo-bazel serves the vendor path too; the URL
    # export in rustDepsSetup covers the from_cargo extension path.
    + pkgs.lib.optionalString (
      cargoBazel != null
    ) "build --action_env=CARGO_BAZEL_GENERATOR_PATH=${cargoBazel}/bin/cargo-bazel\n";
  extraDepsSetup = rustDepsSetup;

  nativeBuildInputs = [
    cfg.rustToolchain
  ]
  ++ extraNativeBuildInputs;

  buildInputs = extraBuildInputs;
}
