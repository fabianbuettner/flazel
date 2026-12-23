# BCR (Bazel Central Registry) caching
#
# Provides functions to:
# - Cache the registry files MODULE.bazel.lock records, by the lock's hashes
# - Seed the offline repo cache with the archives a build downloads
#   (archives), keyed by sha256
#
# Usage:
#   caches = flazel.lib.mkBcrCaches {
#     inherit pkgs;
#     lockFile = flazel.lib.parseLockFile ./MODULE.bazel.lock;
#     # The manifest flazel-lock-archives writes (module archives, patches and
#     # overlay files, extension and use_repo_rule repos; see
#     # archive_manifest.py), plus by hand only what no Bazel resolution names.
#     archives = flazel.lib.parseArchiveManifest ./flazel-archives.json;
#   };
#   # caches.bazelRepoCache - content-addressable cache of the registry files
#   #   and archives
#
{
  # Parse a MODULE.bazel.lock file safely
  parseLockFile =
    path:
    let
      content = if builtins.pathExists path then builtins.readFile path else "";
      # Check if content starts with '{' (valid JSON object)
      isValidJson = builtins.stringLength content > 0 && builtins.substring 0 1 content == "{";
    in
    if isValidJson then builtins.fromJSON content else { registryFileHashes = { }; };

  # Parse a flazel-archives.json manifest (written by flazel-lock-archives in
  # the dev shell) into the archives list. A missing file is an
  # evaluation error: an untracked manifest must not empty the cache.
  parseArchiveManifest =
    path:
    let
      entries = builtins.fromJSON (builtins.readFile path);
      fields = [
        "urls"
        "sha256"
        "canonical_id"
      ];
      gitFields = [
        "git"
        "commit"
        "object"
      ];
      # A flake's files are read from its store copy; name them from its root.
      inStore = builtins.match "${builtins.storeDir}/[^/]+/(.*)" (toString path);
      shown = if inStore == null then toString path else builtins.head inStore;
    in
    if builtins.all (e: builtins.all (f: e ? ${f}) (if e ? git then gitFields else fields)) entries then
      entries
    else
      throw "${shown}: an entry lacks urls, sha256 or canonical_id, or git, commit or object. Replace it with [] and regenerate it with flazel-lock-archives; in a project with Bazel variants, replace every locks/*.archives.json too, since update-locks enters each variant's dev shell, which reads its own.";

  # Generate BCR caches from lock file
  mkBcrCaches =
    {
      pkgs,
      lockFile,
      archives,
    }:
    let
      # The lock names every module the version resolution visited, also
      # those no build fetches, whose archive URLs may be long dead; so the
      # archives come from an observed build instead (the manifest), and the
      # lock contributes only the registry files resolution reads.

      # The urls are mirrors of one another, tried in order.
      fetchArchive =
        a:
        pkgs.fetchurl {
          inherit (a) urls sha256;
        };

      # Bazel keys its content-addressable cache by the hex sha256 of the
      # file's bytes and an id marker by the hex sha256 of the download's
      # canonical id: the one its spec sets, else its urls joined by spaces.
      # Both are known at eval time, so convert them here instead of
      # re-reading every archive at build time.
      toHex =
        h:
        if builtins.substring 0 7 h == "sha256-" then
          builtins.convertHash {
            hash = h;
            toHashFormat = "base16";
          }
        else
          h;
      idHash = id: builtins.hashString "sha256" id;
      canonicalId =
        a: if a.canonical_id != "" then a.canonical_id else builtins.concatStringsSep " " a.urls;

      registryFiles = builtins.filter (url: builtins.match "https://bcr.bazel.build/.*" url != null) (
        builtins.attrNames (lockFile.registryFileHashes or { })
      );

      gitPins = builtins.filter (a: a ? git) archives;

      # A repository with the pinned commits of one remote, made from their
      # sources and commit objects. Git names a commit by its content, so the
      # names coming out right verifies both.
      mirrorOf =
        remote: pins:
        pkgs.runCommand "flazel-git-mirror" { nativeBuildInputs = [ pkgs.gitMinimal ]; } ''
          export GIT_DIR=$out
          git init --quiet --bare $out
          # The files as they are, whatever a .gitattributes of theirs asks.
          mkdir -p $out/info
          echo '* -text -filter -ident -working-tree-encoding' > $out/info/attributes
          ${pkgs.lib.concatMapStrings (p: ''
            export GIT_INDEX_FILE=$TMPDIR/index-${p.commit}
            git --work-tree=${
              builtins.fetchGit {
                url = remote;
                rev = p.commit;
                shallow = true;
                exportIgnore = false;
              }
            } add --all --force .
            tree=$(git write-tree)
            object=${pkgs.writeText "commit-${p.commit}" p.object}
            made=$(git hash-object -t commit -w $object)
            if [ "$made" != ${p.commit} ] || [ "$(head -n 1 $object)" != "tree $tree" ]; then
              echo "flazel: the sources of ${p.commit} do not make that commit" >&2
              exit 1
            fi
            echo ${p.commit} >> $out/shallow
            git update-ref refs/heads/flazel-${p.commit} ${p.commit}
          '') pins}
        '';

      # Sends git to the mirrors in place of the remotes; null without any.
      gitConfig =
        if gitPins == [ ] then
          null
        else
          pkgs.writeText "flazel-gitconfig" (
            pkgs.lib.concatStrings (
              pkgs.lib.mapAttrsToList (remote: pins: ''
                [url "file://${mirrorOf remote pins}"]
                  insteadOf = ${builtins.toJSON remote}
              '') (builtins.groupBy (p: p.git) gitPins)
            )
          );

      # Registry files are verified against the lockfile's hashes and looked up
      # in this cache by them, so Bazel resolves modules without reading the
      # registry at all.
      bazelRepoCache = pkgs.runCommand "bazel-repo-cache" { } ''
        mkdir -p $out/content_addressable/sha256

        add_to_cache() {
          local file=$1 hash=$2 id_hash=$3
          mkdir -p $out/content_addressable/sha256/$hash
          ln -sf "$file" $out/content_addressable/sha256/$hash/file
          touch $out/content_addressable/sha256/$hash/id-$id_hash
        }

        # BCR registry files: bazel_registry.json, MODULE.bazel, source.json.
        ${builtins.concatStringsSep "\n" (
          map (
            url:
            let
              hash = lockFile.registryFileHashes.${url};
            in
            ''add_to_cache "${
              builtins.fetchurl {
                inherit url;
                sha256 = hash;
              }
            }" "${hash}" "${idHash url}"''
          ) registryFiles
        )}

        ${builtins.concatStringsSep "\n" (
          map (a: ''add_to_cache "${fetchArchive a}" "${toHex a.sha256}" "${idHash (canonicalId a)}"'') (
            builtins.filter (a: a ? urls) archives
          )
        )}
      '';

    in
    {
      inherit bazelRepoCache gitConfig;
    };
}
