# CC-specific Flazel development shell
#
# Wraps the core mkFlazelDevShell with C/C++ toolchain packages.
# Supports multiple toolchains for cross-compilation.
#
# Usage:
#   hostCfg = flazel.lib.cc.mkConfig { toolchainName = "host"; ... };
#   mips64Cfg = flazel.lib.cc.mkConfig { toolchainName = "mips64"; ... };
#   shell = flazel.lib.cc.mkDevShell {
#     inherit pkgs caches;
#     toolchains = {
#       host = hostCfg;
#       mips64 = mips64Cfg;
#     };
#   };
#
{
  pkgs,
  # Attrset of { name = cfg; } for each toolchain
  toolchains,
  # null lets flazel decide; see lib/cc/bazelrc.nix.
  defaultToolchain ? null,
  hostToolchain ? null,
  caches,
  # Bazel package to use; ../core/default-bazel.nix names the default.
  bazel ? import ../core/default-bazel.nix pkgs,
  # Bazel module name -> source path; see lib/core/derivation.nix.
  moduleOverrides ? { },
  # See lib/core/dev-shell.nix.
  lockfileMode ? null,
  startupOptions ? [ ],
  # See lib/core/derivation.nix.
  perl ? null,
  bazelrcFragments ? [ ],
  extraPackages ? [ ],
  shellHook ? "",
}:
let
  coreDevShell = import ../core/dev-shell.nix;

  ccSelection = import ./bazelrc.nix {
    inherit
      pkgs
      toolchains
      defaultToolchain
      hostToolchain
      ;
  };

  # PATH's gcc and binutils run here, so they are the host toolchain's.
  pathName = if ccSelection.host != null then ccSelection.host else ccSelection.default;
  pathPackages = pkgs.lib.optionals (pathName != null) [
    toolchains.${pathName}.gcc
    toolchains.${pathName}.binutils
  ];

  # One tree per destination, merged in a derivation because the contents are a
  # pure function of the toolchain set.
  #
  # `ln -sfn` is right inside a derivation, where nothing can observe the output until
  # it is complete, and is what makes a later toolchain win a name several provide.
  # Attribute order decides that.
  mergedToolchains = pkgs.runCommand "flazel-cc-toolchains" { } ''
    mkdir -p $out
    ${pkgs.lib.concatStringsSep "\n" (
      pkgs.lib.mapAttrsToList (
        name: cfg: "ln -sfn ${cfg.bazelNixDeps}/toolchains/${name} $out/${name}"
      ) toolchains
    )}
  '';

  # Every entry is suffixed with its toolchain (boost_default), so none collide.
  mergedLibs = pkgs.runCommand "flazel-cc-libs" { } ''
    mkdir -p $out
    ${pkgs.lib.concatStringsSep "\n" (
      pkgs.lib.mapAttrsToList (name: cfg: ''
        for lib in ${cfg.bazelNixDeps}/libs/*; do
          ln -sfn "$lib" "$out/$(basename "$lib")"
        done
      '') toolchains
    )}
  '';

  # Generate toolchain info for shell hook
  toolchainInfo = pkgs.lib.concatStringsSep ", " (
    pkgs.lib.mapAttrsToList (
      name: cfg: "${name} (${if cfg.static then "static" else "dynamic"})"
    ) toolchains
  );
in
coreDevShell {
  inherit
    pkgs
    caches
    bazel
    moduleOverrides
    lockfileMode
    startupOptions
    perl
    bazelrcFragments
    ;

  toolchainLines = ccSelection.lines;
  depsEntries = ccSelection.depsEntries // {
    toolchains = mergedToolchains;
    libs = mergedLibs;
  };

  packages = pathPackages ++ extraPackages;

  shellHook = ''
    echo "(CC toolchains: ${toolchainInfo}; default: ${toString ccSelection.default}, exec tools: ${
      if ccSelection.host != null then ccSelection.host else "none"
    })"
    echo "  Use --platforms=@local_config_cc_<name>//:platform to select another"
    ${shellHook}
  '';
}
