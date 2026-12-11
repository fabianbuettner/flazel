"""The data files a nix_cc.package exports as :data."""

load(":missing.bzl", "missing_library")

def package_data(name, package, patterns):
    """A filegroup of the files `patterns` match, or a target failing analysis when none do.

    Args:
      name: the target's name.
      package: the nix_cc.package name, for the failure message.
      patterns: glob patterns relative to the repository root.
    """
    files = native.glob(patterns, allow_empty = True) if patterns else []
    if files:
        native.filegroup(name = name, srcs = files)
    elif patterns:
        missing_library(
            name = name,
            message = "The data patterns {} of nix_cc.package(name = \"{}\") match no file.".format(patterns, package),
        )
    else:
        missing_library(
            name = name,
            message = "nix_cc.package(name = \"{}\") declares no data.".format(package),
        )
