# A Bazel disk cache holding compiled external dependencies.
#
# Bazel's own cache does not reach into the Nix sandbox, so a build there compiles
# every dependency again whenever its source changes. This derivation changes only
# with its own src; pass it to the language's mkDerivation as diskCache.
#
# Usage, with the arguments of the mkDerivation it is for:
#   deps = flazel.lib.cc.mkDiskCache {
#     inherit pkgs cfg caches;
#     name = "my-project-deps";
#     # The files the dependencies' definitions need, and none of your own code.
#     src = lib.fileset.toSource { ... };
#     targets = "@zlib @openssl//:ssl";
#   };
#
mkDerivation:
{
  # Bazel target patterns, as shell words: a $(bazel query ...) works.
  targets,
  # The flags of the builds that use the cache, e.g. "-c opt": an action built
  # with other flags is another action.
  bazelFlags ? "",
  ...
}@args:
(mkDerivation (
  removeAttrs args [
    "targets"
    "bazelFlags"
  ]
  // {
    bazelCommand = "build ${bazelFlags} --disk_cache=$out ${targets}";
    # Absent if the targets built nothing.
    installPhase = "test -d $out/ac";
  }
)).overrideAttrs
  {
    # The files are named by the hash of their content.
    dontFixup = true;
  }
