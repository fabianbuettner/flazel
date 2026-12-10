# true for a Bazel flazel supports, else an error naming its floor and why. A
# Bazel without a version (a stand-in script) is not judged.
pkgs: bazel:
let
  floor = "8.6";
in
!(bazel ? version)
|| pkgs.lib.versionAtLeast bazel.version floor
|| throw "flazel: Bazel ${bazel.version} is older than ${floor}, the oldest flazel supports: flazel-lock-archives runs `bazel mod show_repo --all_repos`, which ${floor} brought."
