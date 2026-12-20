# Generate Bazel repository for a nixpkgs library
#
# Creates a Bazel-compatible repository with:
# - MODULE.bazel declaring the module
# - its BUILD file (constants.nix generatedBuild) with cc_library/cc_import rules
# - include/ directory with headers
# - lib/, the package's library directory
# - static/lib<name>.a, its static form: a GNU ld GROUP script naming the archives of
#   the package and its propagated closure, absent when that closure has none
#
# Usage:
#   repo = flazel.lib.mkNixpkgsRepo {
#     inherit pkgs;
#     name = "openssl";
#     pkg = pkgs.openssl;
#     static = true;
#   };
#
{
  pkgs,
  name,
  pkg,
  static ? false,
  getTransitiveDeps ? (import ../core/utils.nix pkgs),
  # { cc; readelf; }: lib/ holds stubs of the package's shared libraries, built by cc, and
  # executables carry no runpath to them (toolchain.nix, zigLinkStub). null: lib/ is the
  # package's own.
  linkStub ? null,
}:
let
  inherit (import ../core/constants.nix) generatedBuild;
  # Where a package keeps its libraries: the `lib` output when it splits one out
  # (e.g. brotli), otherwise `out`.
  archiveOutput = p: p.lib or p.out or p;
  # Where its archives may be: also a `static` output (zlib's libz.a). Resolving `out`
  # alone dropped split-output archives from the static closure.
  archiveDirs =
    p:
    map (o: "${p.${o}}/lib") (
      builtins.filter (o: builtins.elem o (p.outputs or [ "out" ])) [
        "static"
        "lib"
        "out"
      ]
    );

  devPkg = pkg.dev or pkg;
  libPkg = archiveOutput pkg;

  # Installed headers are often not self-contained (harfbuzz's "Include <hb.h>
  # instead"), and not this build's to check.
  packageDecl = ''package(default_visibility = ["//visibility:public"], features = ["-parse_headers"])'';

  # Header glob shared by every generated cc_library (dynamic, header-only, static):
  # include/ and any other include directory the consumer's pkg-config modules name
  # (glib's lib/glib-2.0/include). No extension filter: headers include .inc, .def and
  # extensionless files.
  hdrsGlob = ''glob(["include/**"] + [d + "/**" for d in INCLUDES], allow_empty = True)'';

  # Every generated BUILD's :data (nix_cc.package data).
  dataLoad = ''load("@flazel//bazel/cc:package_data.bzl", "package_data")'';
  dataTarget = ''package_data(name = "data", package = "${name}", patterns = DATA)'';

  # Whether a dependency has a lib/ is left to build time: builtins.pathExists on a
  # store path realises it (import from derivation).
  isLibrary = dep: (dep.pname or dep.name or "") != "" && (dep.pname or dep.name or "") != "bash";

  closureArchiveDirs = pkgs.lib.unique (
    archiveDirs pkg
    ++ builtins.concatMap archiveDirs (builtins.filter isLibrary (getTransitiveDeps pkg))
  );

  # Every output a pkg-config file of this package can describe, own -I directories included.
  ownOutputs = pkgs.lib.unique [
    devPkg
    libPkg
    (pkg.out or pkg)
  ];

  # Describe each pkg-config module the package ships in pkgconfig.json: the -I directories
  # its own Cflags name, as `includes` relative to this repo when they lie under the
  # package's include/ or lib/ (the lib symlink), as `foreign` when they lie in another
  # store path, and as `unplaced` when they lie in the package but under neither. The
  # repository rule picks the modules a consumer names; Nix cannot know them. Requires
  # lines are dropped before pkgconf reads a file: they name other packages, whose .pc
  # files are not here and whose directories come from those packages' own repos.
  describePkgconfig = ''
    pcdir=$TMPDIR/pkgconfig
    mkdir -p "$pcdir"
    for d in ${
      pkgs.lib.concatMapStringsSep " " (o: "${o}/lib/pkgconfig ${o}/share/pkgconfig") ownOutputs
    }; do
      [ -d "$d" ] || continue
      for pc in "$d"/*.pc; do
        [ -e "$pc" ] || continue
        module=$(basename "$pc" .pc)
        [ -e "$pcdir/$module.pc" ] && continue
        grep -vE '^Requires(\.private)?[[:space:]]*:' "$pc" > "$pcdir/$module.pc" || true
        echo "$d" > "$pcdir/$module.pcfiledir"
      done
    done

    json_list() {
      local sep="" item
      printf '['
      for item in "$@"; do
        printf '%s"%s"' "$sep" "$item"
        sep=", "
      done
      printf ']'
    }

    {
      printf '{'
      msep=""
      for pc in "$pcdir"/*.pc; do
        [ -e "$pc" ] || continue
        module=$(basename "$pc" .pc)
        # A file pkgconf cannot read is recorded, not fatal: only a consumer naming the
        # module has a reason to fail.
        # pkgconf would read pcfiledir as the copy's directory; it is the original's.
        if ! flags=$(PKG_CONFIG_PATH="$pcdir" PKG_CONFIG_SYSTEM_INCLUDE_PATH="" \
          pkgconf --env-only --keep-system-cflags --define-variable=pcfiledir="$(cat "$pcdir/$module.pcfiledir")" \
          --cflags-only-I "$module" 2>/dev/null); then
          printf '%s"%s": {"unreadable": true}' "$msep" "$module"
          msep=", "
          continue
        fi
        includes=() foreign=() unplaced=()
        for flag in $flags; do
          dir=$(realpath -m -s "''${flag#-I}")
          case "$dir" in
            ${devPkg}/include | ${devPkg}/include/*)
              rel="include''${dir#${devPkg}/include}" ;;
            ${libPkg}/lib | ${libPkg}/lib/*)
              rel="lib''${dir#${libPkg}/lib}" ;;
            ${pkgs.lib.concatMapStringsSep " | " (o: "${o} | ${o}/*") ownOutputs})
              unplaced+=("$dir"); continue ;;
            *)
              foreign+=("$dir"); continue ;;
          esac
          case " ''${includes[*]} " in
            *" $rel "*) ;;
            *) includes+=("$rel") ;;
          esac
        done
        printf '%s"%s": {"includes": %s, "foreign": %s, "unplaced": %s}' "$msep" "$module" \
          "$(json_list "''${includes[@]}")" "$(json_list "''${foreign[@]}")" "$(json_list "''${unplaced[@]}")"
        msep=", "
      done
      printf '}\n'
    } > $out/pkgconfig.json
  '';

  # Bazel stages a `srcs` .so into _solib_x86_64/ and links dependents with a relative
  # $ORIGIN runpath, which resolves only at the depth it assumes. Store paths are
  # immutable, so naming the directory outright always resolves; DT_RUNPATH is ordered,
  # so the relative entry still wins when present.
  rpathAttr = "\n    linkopts = [\"-Wl,-rpath,${libPkg}/lib\"],";

  # BUILD file content for dynamic linking. linkopts: "rpath", or "none" where lib/ holds
  # no shared object to point an rpath at. form: what fully_static_binary links in place
  # of every linker input of the package, through nix_library: the static form
  # ("archive"), a failure naming the package ("error"), or nothing ("none").
  dynamicBuildContent = linkopts: form: ''
    load("@rules_cc//cc:cc_library.bzl", "cc_library")
    ${dataLoad}
    load("@flazel//bazel/cc:static_form.bzl", "nix_library")
    load(":package_attrs.bzl", "DATA", "INCLUDES", "SHARED_LIB_PATTERNS")

    ${packageDecl}

    ${dataTarget}

    cc_library(
        name = "${name}_dynamic",
        hdrs = ${hdrsGlob},
        # Which shared libraries to link. Written by the nix_cc repository rule, which
        # defaults to every TOP-LEVEL one: files under lib/<pkg>/ are runtime plugins /
        # LD_PRELOAD shims (cairo-trace, gstreamer plugins, pango modules, etc.) and must
        # not be added to DT_NEEDED. A consumer that names its libs gets only those, so a
        # package's unused siblings stop contributing DT_NEEDED entries and global symbols.
        srcs = glob(SHARED_LIB_PATTERNS, allow_empty = True),
        includes = INCLUDES,${pkgs.lib.optionalString (linkopts == "rpath") rpathAttr}
    )
    nix_library(
        name = "${name}",
        dynamic = ":${name}_dynamic",${
          {
            none = "";
            archive = "\n    static = \"${staticForm}\",";
            error = "\n    static_error = ${builtins.toJSON noArchiveMessage},";
          }
          .${form}
        }
    )
  '';

  dynamicCase = linkopts: form: ''
    ${linkopts}-${form})
      cat > $out/${generatedBuild} <<'DYNEOF'
    ${dynamicBuildContent linkopts form}
    DYNEOF
      ;;
  '';

  # Path (relative to $out) of the static form.
  staticForm = "static/lib${name}.a";

  # The static form is a GROUP script rather than a merged archive: the linker resolves
  # references between the archives a GROUP names regardless of their order, as it does
  # between one archive's members, and nothing is copied. Also notes in `shared` whether
  # the closure ships shared objects.
  writeStaticForm = ''
    archives=() shared=
    for d in ${pkgs.lib.escapeShellArgs closureArchiveDirs}; do
      [ -d "$d" ] || continue
      for f in "$d"/*.a; do [ -e "$f" ] && archives+=("$f"); done
      for f in "$d"/*.so "$d"/*.so.* "$d"/*.dylib; do [ -e "$f" ] && shared=1; done
    done
    if [ ''${#archives[@]} -gt 0 ]; then
      mkdir -p $out/static
      { echo "GROUP ("; printf '%s\n' "''${archives[@]}"; echo ")"; } > $out/${staticForm}
    fi
  '';

  # Stubs of lib/'s shared libraries (README, Zig). A symbol only under a non-default version
  # is left out, since a new link cannot bind one.
  linkStubs = pkgs.runCommand "flazel-link-stubs-${name}" { } ''
    mkdir -p $out
    declare -A stubbed
    for f in "${libPkg}"/lib/*.so "${libPkg}"/lib/*.so.*; do
      [ -e "$f" ] || continue
      real=$(readlink -f "$f")
      realname=$(basename "$real")
      if [ -z "''${stubbed[$realname]:-}" ]; then
        soname=$(${linkStub.readelf} -dW "$real" | sed -n 's/.*(SONAME).*\[\(.*\)\]/\1/p')
        # A link records the soname, or without one the path it was given.
        soname=''${soname:-$realname}
        ${linkStub.readelf} --dyn-syms -W "$real" | awk -v lib="$real" -v map=stub.map '
          $1 ~ /^[0-9]+:$/ && $7 != "UND" && NF >= 8 {
            sym = $8; version = ""
            if (index(sym, "@@")) { version = substr(sym, index(sym, "@@") + 2); sym = substr(sym, 1, index(sym, "@@") - 1) }
            else if (index(sym, "@")) next
            if ($7 == "ABS" && sym == version) next
            if ($4 == "TLS") { print "flazel: " lib " exports " sym ", a thread-local symbol a link stub cannot reproduce" > "/dev/stderr"; exit 1 }
            weak = ($5 == "WEAK") ? " __attribute__((weak))" : ""
            if ($4 == "FUNC" || $4 == "IFUNC") {
              n++; printf "void s%d(void) __asm__(\"%s\")%s;\nvoid s%d(void) { __builtin_trap(); }\n", n, sym, weak, n
            } else if ($4 == "OBJECT") {
              n++; size = ($3 ~ /^0x/) ? strtonum($3) : $3 + 0; if (size < 1) size = 1
              printf "char s%d[%d] __asm__(\"%s\")%s;\nchar s%d[%d];\n", n, size, sym, weak, n, size
            } else next
            if (version != "") {
              if (!(version in members)) order[++versions] = version
              members[version] = members[version] " " sym ";"
            }
          }
          END {
            for (i = 1; i <= versions; i++) printf "%s {\n  global:%s\n};\n", order[i], members[order[i]] > map
          }' > stub.c
        version_script=()
        [ -s stub.map ] && version_script=(-Wl,--version-script=stub.map)
        ${linkStub.cc} -shared -fPIC -nostdlib -Wl,-soname,"$soname" "''${version_script[@]}" -o "$out/$realname" stub.c
        rm -f stub.map
        stubbed[$realname]=1
      fi
      [ "$(basename "$f")" = "$realname" ] || ln -s "$realname" "$out/$(basename "$f")"
    done
  '';

  # The package's library directory as lib/, every toolchain; under linkStub, its stubs.
  linkLibDir =
    if linkStub != null then
      "ln -s ${linkStubs} $out/lib"
    else
      ''
        if [ -d "${libPkg}/lib" ]; then
          ln -s "${libPkg}/lib" $out/lib
        else
          mkdir -p $out/lib
        fi
      '';

  # Build-time on purpose: builtins.pathExists on a store path realises it (import from
  # derivation).
  generateDynamicBuild = ''
    linkopts=none
    ${
      pkgs.lib.optionalString (linkStub == null) ''
        for f in "${libPkg}"/lib/*.so "${libPkg}"/lib/*.so.* "${libPkg}"/lib/*.dylib; do
          [ -e "$f" ] && linkopts=rpath
        done
      ''
    }form=none
    if [ -e "$out/${staticForm}" ]; then form=archive; elif [ -n "$shared" ]; then form=error; fi
    case "$linkopts-$form" in
    ${pkgs.lib.concatStrings (
      pkgs.lib.mapCartesianProduct ({ linkopts, form }: dynamicCase linkopts form) {
        linkopts = [
          "none"
          "rpath"
        ];
        form = [
          "none"
          "archive"
          "error"
        ];
      }
    )}
    esac
  '';

  # A static repo's BUILD: the static form as one cc_import; a closure with shared
  # objects but no archive fails analysis naming the package, rather than linking a
  # headers-only stand-in that leaves the symbols undefined; neither is header-only.
  generateStaticBuild = ''
    if [ -e "$out/${staticForm}" ]; then
      cat > $out/${generatedBuild} <<'STATICEOF'
    load("@rules_cc//cc:cc_library.bzl", "cc_library")
    load("@rules_cc//cc:cc_import.bzl", "cc_import")
    ${dataLoad}
    load(":package_attrs.bzl", "DATA", "INCLUDES")

    ${packageDecl}

    ${dataTarget}

    cc_import(
        name = "${name}_archive",
        static_library = "${staticForm}",
    )

    cc_library(
        name = "${name}",
        hdrs = ${hdrsGlob},
        includes = INCLUDES,
        deps = [":${name}_archive"],
    )
    STATICEOF
    elif [ -n "$shared" ]; then
      cat > $out/${generatedBuild} <<'NOARCHIVE'
    load("@flazel//bazel/cc:missing.bzl", "missing_library")
    ${dataLoad}
    load(":package_attrs.bzl", "DATA")

    ${packageDecl}

    ${dataTarget}

    missing_library(
        name = "${name}",
        message = ${builtins.toJSON noArchiveMessage},
    )
    NOARCHIVE
    else
      cat > $out/${generatedBuild} <<'HEADERONLY'
    load("@rules_cc//cc:cc_library.bzl", "cc_library")
    ${dataLoad}
    load(":package_attrs.bzl", "DATA", "INCLUDES")

    ${packageDecl}

    ${dataTarget}

    cc_library(
        name = "${name}",
        hdrs = ${hdrsGlob},
        includes = INCLUDES,
    )
    HEADERONLY
    fi
  '';

  noArchiveMessage = "${name} (${pkg.name or name}) ships shared objects but no static archive, in its own outputs or its propagated closure, so it has no static form.";
in
pkgs.runCommand "nixpkgs-${name}"
  {
    nativeBuildInputs = [ pkgs.buildPackages.pkgconf-unwrapped ];
  }
  ''
    mkdir -p $out

    cat > $out/MODULE.bazel <<EOF
    module(name = "${name}")
    EOF

    mkdir -p $out/include
    if [ -d "${devPkg}/include" ]; then
      cp -rL "${devPkg}/include"/* $out/include/ 2>/dev/null || true
      # Flatten versioned subdirectories (e.g., openjpeg-2.5/)
      # Only flatten dirs that match a version pattern (contain hyphen + digit)
      for subdir in $out/include/*/; do
        if [ -d "$subdir" ]; then
          dirname=$(basename "$subdir")
          # Only flatten if dirname contains version pattern like -2.5 or -1.0
          if echo "$dirname" | grep -qE '.*-[0-9]+\.'; then
            cp -rL "$subdir"* $out/include/ 2>/dev/null || true
          fi
        fi
      done
    fi

    ${linkLibDir}
    ${writeStaticForm}
    ${if static then generateStaticBuild else generateDynamicBuild}

    ${describePkgconfig}
  ''
