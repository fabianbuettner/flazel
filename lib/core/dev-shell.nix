# Generic Flazel development shell (language-agnostic)
#
# Provides a minimal Bazel development shell without any language-specific
# assumptions. Language-specific modules (cc, rust, etc.) can wrap this
# and add their own packages and configuration.
#
# Usage:
#   shell = flazel.lib.mkFlazelDevShell {
#     inherit pkgs;
#     caches = flazel.lib.mkBcrCaches { ... };
#   };
#
{
  pkgs,
  caches,
  # Bazel package to use; default-bazel.nix names the default.
  bazel ? import ./default-bazel.nix pkgs,
  # Bazel module name -> source path; see lib/core/derivation.nix.
  moduleOverrides ? { },
  # --lockfile_mode for every command; bazelVariants sets "off" for a version
  # whose lockfile lives under locks/, so the shell cannot rewrite the default.
  lockfileMode ? null,
  # Language-specific toolchain registration lines for the generated bazelrc
  toolchainLines ? "",
  # Language-specific deps tree entries; see lib/core/derivation.nix.
  depsEntries ? { },
  # Optional: extra setup script (language-specific)
  extraDepsSetup ? "",
  # See lib/core/derivation.nix.
  perl ? null,
  bazelrcFragments ? [ ],
  # Startup options for the workspace; a user's shell keeps Bazel's own.
  startupOptions ? [ ],
  packages ? [ ],
  shellHook ? "",
}:
let
  inherit (import ./derivation.nix)
    mkDepsTree
    mkSetupHelpers
    mkFlazelDepsSetupBody
    workspaceMarkers
    ;
  inherit (import ./constants.nix) rcLink;
  depsTree = mkDepsTree { inherit pkgs depsEntries perl; };
in
assert import ./bazel-floor.nix pkgs bazel;
pkgs.mkShell {
  packages = [
    bazel
    # flazel-lock-archives; see lib/core/archive-manifest.nix.
    (import ./archive-manifest.nix { inherit pkgs; })
  ]
  ++ packages;

  passthru = { inherit depsTree; };

  shellHook = ''
    echo "=== Flazel Development Environment ==="
    ${mkSetupHelpers pkgs}
    # The setup writes the link at its cwd and keys its state by it, so it runs
    # from the workspace root (the nearest ancestor with one of
    # workspaceMarkers), and so does the consumer shellHook. The caller's
    # directory is restored after both. Outside any workspace the setup is
    # skipped and the consumer shellHook runs where the shell was entered.
    _flazel_prev="$PWD"
    _flazel_root="$PWD"
    while [ "$_flazel_root" != / ] \
      ${pkgs.lib.concatMapStrings (m: ''&& [ ! -e "$_flazel_root/${m}" ] '') workspaceMarkers}; do
      _flazel_root="$(dirname "$_flazel_root")"
    done
    case "$_flazel_root" in
      /)
        echo "flazel: no Bazel workspace at or above $PWD (none of" \
          "${pkgs.lib.concatStringsSep ", " workspaceMarkers}); skipping its setup." >&2
        ;;
      *)
        cd "$_flazel_root"
        ${mkFlazelDepsSetupBody {
          inherit
            pkgs
            caches
            moduleOverrides
            lockfileMode
            toolchainLines
            startupOptions
            depsTree
            bazelrcFragments
            ;
          extraSetup = extraDepsSetup;
        }}
        echo "Deps tree: ${depsTree}"
        echo "Bazel rc: $(readlink ${rcLink})"
        echo ""
        echo "Ready! Run: bazel build //..."
        ;;
    esac
    ${shellHook}
    cd "$_flazel_prev"
  '';
}
