# CC-specific Flazel derivation builder
#
# Wraps the core mkFlazelDerivation with C/C++ toolchain configuration.
#
# Usage:
#   cfg = flazel.lib.cc.mkConfig { toolchainName = "default"; ... };
#   build = flazel.lib.cc.mkDerivation {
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
  # Bazel package to use; ../core/default-bazel.nix names the default.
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
  extraNativeBuildInputs ? [ ],
  extraBuildInputs ? [ ],
}:
let
  coreDeriv = import ../core/derivation.nix;

  # A build's one toolchain is the default target, and the host if native.
  ccSelection = import ./bazelrc.nix {
    inherit pkgs;
    toolchains.${cfg.toolchainName} = cfg;
    defaultToolchain = null;
    hostToolchain = null;
  };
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
    ;

  toolchainLines = ccSelection.lines;
  depsEntries = ccSelection.depsEntries // {
    "toolchains/${cfg.toolchainName}" = "${cfg.bazelNixDeps}/toolchains/${cfg.toolchainName}";
    libs = "${cfg.bazelNixDeps}/libs";
  };

  nativeBuildInputs = [
    cfg.gcc
    cfg.binutils
  ]
  ++ pkgs.lib.optional (!cfg.static) pkgs.autoPatchelfHook
  ++ extraNativeBuildInputs;

  buildInputs = [
    cfg.libc
    cfg.libcDev
    cfg.gcc.cc
  ]
  ++ (if cfg.static then [ ] else builtins.attrValues cfg.nixpkgsLibs)
  ++ extraBuildInputs;

  # The output holding the libraries, as nixpkgs-repo.nix links them: `lib`
  # when split out, else `out` (for clang that would be the compiler).
  runtimeDependencies =
    if cfg.static then
      [ ]
    else
      map (pkg: pkg.lib or pkg.out or pkg) (builtins.attrValues cfg.nixpkgsLibs);
}
