# flazel-lock-archives, the dev shell's manifest generator; see archive_manifest.py.
{ pkgs }:
pkgs.writers.writePython3Bin "flazel-lock-archives" {
  # After the user's own git, which has their credentials.
  makeWrapperArgs = [
    "--suffix"
    "PATH"
    ":"
    "${pkgs.gitMinimal}/bin"
  ];
} (builtins.readFile ./archive_manifest.py)
