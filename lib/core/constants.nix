# Filesystem-layout constants for the Nix side of flazel.
#
# Each constant is a literal in bazel/*.bzl, where Bazel needs it at load time;
# Nix extracts it from there, so there is one definition per name.
let
  # Fails if the constant is missing or not on one line.
  extract =
    file: name:
    let
      m = builtins.match ".*\n${name} = \"([^\"]*)\".*" (builtins.readFile (../../bazel + "/${file}"));
    in
    if m == null then
      throw "constants.nix: could not extract ${name} from bazel/${file}"
    else
      builtins.head m;
in
{
  # The --repo_env variable naming the deps tree, the store path holding the
  # toolchains, libs and perl a shell or build provides.
  depsDirEnv = extract "nix_common.bzl" "DEPS_DIR_ENV";

  # The link at the workspace root to the generated bazelrc.
  rcLink = extract "nix_common.bzl" "RC_LINK";

  # The in-workspace directory of older flazel versions.
  oldDepsDir = extract "nix_common.bzl" "OLD_DEPS_DIR";

  # Name of the BUILD file of each repo generated in the deps tree.
  generatedBuild = extract "nix_common.bzl" "GENERATED_BUILD";

  # File in the deps tree recording the CC toolchain decisions (lib/cc/bazelrc.nix).
  ccToolchainsFile = extract "nix_cc.bzl" "CC_TOOLCHAINS_FILE";

  # The Nix perl's link in the deps tree, and the repo of its toolchains.
  perlDir = extract "nix_perl.bzl" "PERL_DIR";
  perlRepo = extract "nix_perl.bzl" "PERL_REPO";
}
