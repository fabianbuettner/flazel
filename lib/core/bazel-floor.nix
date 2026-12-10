# true for a Bazel flazel supports, else an error naming its floor. A Bazel
# without a version (a stand-in script) is not judged.
pkgs: bazel:
!(bazel ? version)
|| pkgs.lib.versionAtLeast bazel.version "8.6"
|| throw "flazel: Bazel ${bazel.version} is older than 8.6, the oldest flazel supports."
