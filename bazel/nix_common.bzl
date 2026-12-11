"""Common utilities for Nix-Bazel integration.

Shared helpers for the repository rules that read the deps tree, the store
path a flazel dev shell or build names in DEPS_DIR_ENV.
"""

# Single source of truth for these names. The Nix half
# (lib/core/constants.nix) reads them out of this file, so keep each on its own
# line in the form `NAME = "value"`.

# The --repo_env variable naming the deps tree. Only repository rules may read
# it: a module extension that does records the machine path in the lockfile.
DEPS_DIR_ENV = "FLAZEL_DEPS_DIR"

# The link at the workspace root to the generated bazelrc.
RC_LINK = ".bazelrc.flazel"

# The in-workspace directory of older flazel versions, which the setup clears.
OLD_DEPS_DIR = ".nix-bazel-deps"

# Name of the BUILD file of each repo the Nix side generates in the deps tree,
# which the repository rules install as BUILD.bazel.
GENERATED_BUILD = "repo.BUILD"

def path_exists(ctx, path):
    """Check if a file/path exists (works with both repository_ctx and module_ctx).

    Bazel-native (ctx.path(...).exists) rather than shelling out to `test`: a
    subprocess inherits the ambient execution environment (PATH, signal
    dispositions, the systemd-service sandbox), which under a forgejo DynamicUser
    CI runner made this check spuriously report a present toolchain as absent and
    stub it. The native query runs no subprocess, so it has no such dependence.
    """
    return ctx.path(path).exists

def dir_exists(ctx, path):
    """Check if a directory exists (works with both repository_ctx and module_ctx).

    Native ctx.path(...).is_dir for the same reason as path_exists above.
    """
    return ctx.path(path).is_dir

def host_constraints(ctx):
    """Best-effort @platforms cpu/os constraints for the host running the build.

    Derived from repository_ctx.os so exec_compatible_with is not pinned to
    x86_64-linux. Unknown arches fall back to x86_64 (the common case).

    Args:
      ctx: repository_ctx (uses ctx.os).

    Returns:
      A (cpu_constraint, os_constraint) tuple of @platforms// labels.
    """
    if ctx.os.arch in ["aarch64", "arm64"]:
        cpu = "@platforms//cpu:aarch64"
    else:
        cpu = "@platforms//cpu:x86_64"
    if "mac" in ctx.os.name or "darwin" in ctx.os.name:
        os = "@platforms//os:macos"
    else:
        os = "@platforms//os:linux"
    return cpu, os

def symlink_if_exists(ctx, src, name):
    """Symlink src to name inside the repository if src exists.

    Args:
      ctx: repository_ctx or module_ctx.
      src: absolute source path to symlink.
      name: link name to create in the repository root.

    Returns:
      True if the symlink was created, False if src was absent.
    """
    if path_exists(ctx, src):
        ctx.symlink(src, name)
        return True
    return False

def deps_dir(repository_ctx):
    """The deps tree DEPS_DIR_ENV names; fails when it is unset or gone.

    Args:
      repository_ctx: the repository rule's context.

    Returns:
      Absolute path string.
    """
    path = repository_ctx.getenv(DEPS_DIR_ENV)
    if not path:
        fail("{env} is not set. Run Bazel in a flazel dev shell (nix develop) or mkDerivation, in a workspace whose .bazelrc has `try-import %workspace%/{link}`.".format(
            env = DEPS_DIR_ENV,
            link = RC_LINK,
        ))
    if not dir_exists(repository_ctx, path):
        fail("{env} names {path}, which does not exist (garbage-collected?). Re-enter the dev shell.".format(
            env = DEPS_DIR_ENV,
            path = path,
        ))
    return path

def resolve_path(repository_ctx, relative_path):
    """Resolve a path relative to the deps tree.

    Args:
      repository_ctx: the repository rule's context.
      relative_path: path relative to the deps tree.

    Returns:
      Absolute path string.
    """
    return deps_dir(repository_ctx) + "/" + relative_path

def repo_source(repository_ctx):
    """Common preamble for the Nix toolchain/deps repository rules.

    Resolves the repo's Nix source dir (from its `path` attr) and reports whether
    it is present, using its GENERATED_BUILD as the presence marker. When absent the
    repo rule writes a stub instead of symlinking (see nix_cc.bzl / nix_rust.bzl),
    which is what keeps the generated repo specs portable across environments.

    Returns:
      A (path, present) tuple: the absolute source dir and whether it exists.
    """
    path = resolve_path(repository_ctx, repository_ctx.attr.path)
    return path, path_exists(repository_ctx, path + "/" + GENERATED_BUILD)
