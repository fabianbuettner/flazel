{
  description = "flazel CC vertical integration test";

  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/nixos-unstable";
    flake-utils.url = "github:numtide/flake-utils";
    flazel = {
      url = "path:../..";
      inputs.nixpkgs.follows = "nixpkgs";
    };
  };

  outputs =
    {
      self,
      nixpkgs,
      flake-utils,
      flazel,
    }:
    flake-utils.lib.eachDefaultSystem (
      system:
      let
        pkgs = import nixpkgs { inherit system; };

        # The default Bazel and every other supported version, each with its own
        # lockfile (nix run .#update-locks regenerates locks/).
        variants = flazel.lib.bazelVariants {
          inherit pkgs;
          root = ./.;
        };
        otherVariants = removeAttrs variants [ "default" ];
        cachesFor =
          variant:
          flazel.lib.mkBcrCaches {
            inherit pkgs;
            lockFile = flazel.lib.parseLockFile variant.lockFile;
            archives = flazel.lib.parseArchiveManifest variant.archives;
          };
        caches = cachesFor variants.default;

        # Each check builds the same project hermetically with a different CC
        # toolchain symlinked in as "default", then runs the freshly built
        # binary and test so the assertion is behavioral, not just "it linked".
        mkCcCheck =
          {
            name,
            cfg,
            pkg ? "hello",
            bin ? "hello",
            expect ? "flazel cc ok",
            runTest ? true,
            # Shared libraries the binary loads at run time, relative to its
            # package's output directory.
            sharedLibs ? [ ],
            # Extra bazel flags, e.g. the platform of a cross toolchain.
            bazelFlags ? "",
            # File name extension of executables (".exe" on Windows).
            exe ? "",
            # Command that runs a built executable (e.g. wine for Windows).
            runner ? "",
            variant ? variants.default,
          }:
          let
            # Native tests run under `bazel test`, which also exercises Bazel's
            # test runner; a cross-compiled test runs through `runner` instead.
            bazelTest = runTest && runner == "";
          in
          flazel.lib.cc.mkDerivation {
            inherit
              pkgs
              name
              cfg
              ;
            caches = cachesFor variant;
            inherit (variant) bazel;
            lockFile = variant.lockOverride;
            src = ./.;
            bazelCommand =
              (if bazelTest then "test" else "build")
              + " ${bazelFlags} //${pkg}:${bin}"
              + (if runTest then " //${pkg}:${bin}_test" else "");
            installPhase = ''
              mkdir -p $out/bin
              cp -L bazel-bin/${pkg}/${bin}${exe} $out/bin/${bin}${exe}
              ${pkgs.lib.concatMapStrings (lib: ''
                mkdir -p $out/lib
                cp -L bazel-bin/${pkg}/${lib} $out/lib/
              '') sharedLibs}

              greeting=$(${runner} ./bazel-bin/${pkg}/${bin}${exe} | tr -d '\r')
              echo "binary output: $greeting"
              [ "$greeting" = "${expect}" ] || {
                echo "FAIL: unexpected binary output (got: $greeting)" >&2
                exit 1
              }
              ${pkgs.lib.optionalString (runTest && !bazelTest) ''
                ${runner} ./bazel-bin/${pkg}/${bin}_test${exe} || {
                  echo "FAIL: cc_test returned non-zero" >&2
                  exit 1
                }
              ''}
              echo "ok" > $out/result
            '';
          };

        # Windows (mingw-w64) from a nixpkgs cross package set.
        mkMingwArgs = cross: {
          inherit pkgs;
          gcc = cross.buildPackages.gcc;
          target = {
            triple = cross.stdenv.hostPlatform.config;
            libc = cross.windows.mingw_w64;
            libcName = "mingw";
            threads = cross.windows.mcfgthreads;
          };
        };
        mkMingwCfg = cross: flazel.lib.cc.mkConfig (mkMingwArgs cross);
        mingw32Cfg = mkMingwCfg pkgs.pkgsCross.mingw32;
        mingw64Cfg = mkMingwCfg pkgs.pkgsCross.mingwW64;
        # Runs a Windows executable under Wine: headless, throwaway prefix.
        wineRunner = pkgs.writeShellScript "wine-run" ''
          export WINEPREFIX="$TMPDIR/wine" WINEDEBUG=-all WINEDLLOVERRIDES="mscoree,mshtml="
          export HOME="$TMPDIR" XDG_RUNTIME_DIR="$TMPDIR/runtime"
          mkdir -p "$XDG_RUNTIME_DIR"
          unset DISPLAY WAYLAND_DISPLAY
          exec ${pkgs.wineWow64Packages.stable}/bin/wine "$@" 2>/dev/null
        '';

        # A header-only package whose public header includes a .inc fragment and
        # an extensionless header, as LLVM and the C++ standard library do, and
        # warns unless included as a system header.
        headersProbe = pkgs.runCommand "flazel-headers-probe" { } ''
          mkdir -p $out/include/probe
          cat > $out/include/probe/probe.h <<'EOF'
          #pragma once
          #include "probe/message.inc"
          #include "probe/Suffix"
          #define PROBE_MESSAGE PROBE_PREFIX " " PROBE_SUFFIX
          inline int probe_unused(int unused) { return 0; }
          EOF
          echo '#define PROBE_PREFIX "flazel headers"' > $out/include/probe/message.inc
          echo '#define PROBE_SUFFIX "ok"' > $out/include/probe/Suffix
        '';

        # A package split like glib: headers and .pc files in dev, a configuration header
        # under out's lib/ that a module's Cflags name. Its modules name, in turn, their own
        # directories; their own and another store path's (zlib's); only another's; one
        # inside the package under neither include/ nor lib/; their own through pcfiledir;
        # and one pkgconf cannot read.
        pkgconfigProbe =
          pkgs.runCommand "flazel-pkgconfig-probe"
            {
              outputs = [
                "out"
                "dev"
              ];
            }
            ''
              mkdir -p $dev/include/pcprobe $dev/share/pcprobe $dev/lib/pkgconfig $out/lib/pcprobe/include
              echo '#define PCPROBE_BARE "flazel pkgconfig"' > $dev/include/pcprobe/bare.h
              echo '#define PCPROBE_CONFIG "ok"' > $out/lib/pcprobe/include/pcprobe_config.h
              module() {
                {
                  echo "prefix=$out"
                  echo "includedir=$dev/include"
                  echo "libdir=$out/lib"
                  echo "datadir=$dev/share"
                  echo "Name: $1"
                  echo "Description: flazel pkg-config probe"
                  echo "Version: 1"
                  # Another package's module, which is not here to read.
                  echo "Requires: zlib"
                  echo "Cflags: $2"
                } > $dev/lib/pkgconfig/$1.pc
              }
              module pcprobe '-I''${includedir}/pcprobe -I''${libdir}/pcprobe/include'
              module pcprobe-foreign '-I''${includedir}/pcprobe -I${pkgs.zlib.dev}/include'
              module pcprobe-only-foreign '-I${pkgs.zlib.dev}/include'
              module pcprobe-unplaced '-I''${datadir}/pcprobe'
              # Located relative to its own file, as plutovg's is.
              {
                echo 'prefix=''${pcfiledir}/../..'
                echo 'includedir=''${prefix}/include'
                echo 'Name: pcprobe-relative'
                echo 'Description: flazel pkg-config probe'
                echo 'Version: 1'
                echo 'Cflags: -I''${includedir}/pcprobe'
              } > $dev/lib/pkgconfig/pcprobe-relative.pc
              # A dependency field pkgconf resolves and the description does not strip.
              {
                echo 'Name: pcprobe-unreadable'
                echo 'Description: flazel pkg-config probe'
                echo 'Version: 1'
                echo 'Requires.internal: flazel-no-such-module'
                echo "Cflags: -I$dev/include/pcprobe"
              } > $dev/lib/pkgconfig/pcprobe-unreadable.pc
            '';

        # Data under lib/clang/<major>/include, nested included, beside decoys the data
        # pattern must not select.
        dataProbe = pkgs.runCommand "flazel-data-probe" { } ''
          mkdir -p $out/lib/clang/23/include/sub $out/lib/clang/23/other
          printf 'flazel data ok' > $out/lib/clang/23/include/a.h
          echo x > $out/lib/clang/23/include/sub/b.inc
          echo x > $out/lib/clang/23/include/c
          echo x > $out/lib/clang/23/other/no.h
          echo x > $out/lib/other
        '';

        # A shared object and no archive.
        sharedOnlyProbe = pkgs.runCommandCC "flazel-shared-only-probe" { } ''
          mkdir -p $out/lib
          echo 'int shonly(void) { return 0; }' > shonly.c
          $CC -shared -fPIC -o $out/lib/libshonly.so shonly.c
        '';

        # Each library's archive and shared object; ordera needs orderb and does not say so.
        orderProbe =
          name: source:
          pkgs.runCommandCC "flazel-${name}-probe" { } ''
            mkdir -p $out/lib
            echo ${pkgs.lib.escapeShellArg source} > ${name}.c
            $CC -c -fPIC -o ${name}.o ${name}.c
            ar rcs $out/lib/lib${name}.a ${name}.o
            $CC -shared -o $out/lib/lib${name}.so ${name}.o
          '';

        probeLibs = {
          dataprobe = dataProbe;
          dataprobe_no_match = dataProbe;
          shonly = sharedOnlyProbe;
          ordera = orderProbe "ordera" "int order_b(void); int order_a(void) { return order_b() + 1; }";
          orderb = orderProbe "orderb" "int order_b(void) { return 2; }";
          hookn = orderProbe "hookn" "int hook(void); int hook_n(void) { return hook(); }";
          cmakeonly = pkgs.runCommand "flazel-cmakeonly-probe" { } ''
            mkdir -p $out/include $out/lib/cmake
            echo '#define CMAKEONLY_LINE "cmake-only ok"' > $out/include/cmakeonly.h
            echo '# no library' > $out/lib/cmake/x.cmake
          '';
        };

        gccArgs = {
          inherit pkgs;
          nixpkgsLibs = probeLibs // {
            headers_probe = headersProbe;
            zlib = pkgs.zlib;
            # One package, declared five ways in MODULE.bazel.
            pcprobe = pkgconfigProbe;
            pcprobe_plain = pkgconfigProbe;
            pcprobe_foreign = pkgconfigProbe;
            pcprobe_missing = pkgconfigProbe;
            pcprobe_only_foreign = pkgconfigProbe;
            pcprobe_unplaced = pkgconfigProbe;
            pcprobe_unreadable = pkgconfigProbe;
          };
        };
        gccCfg = flazel.lib.cc.mkConfig gccArgs;

        # What the generated repo records for each module, in the dynamic and the static
        # layout, and where the static one puts the lib/ directory.
        pkgconfigDescription =
          let
            repo =
              static:
              flazel.lib.cc.mkNixpkgsRepo {
                inherit pkgs static;
                name = "pcprobe";
                pkg = pkgconfigProbe;
              };
            dynamicRepo = repo false;
            staticRepo = repo true;
            expected = builtins.toJSON {
              pcprobe = {
                includes = [
                  "include/pcprobe"
                  "lib/pcprobe/include"
                ];
                foreign = [ ];
                unplaced = [ ];
              };
              pcprobe-foreign = {
                includes = [ "include/pcprobe" ];
                foreign = [ "${pkgs.zlib.dev}/include" ];
                unplaced = [ ];
              };
              pcprobe-only-foreign = {
                includes = [ ];
                foreign = [ "${pkgs.zlib.dev}/include" ];
                unplaced = [ ];
              };
              pcprobe-unplaced = {
                includes = [ ];
                foreign = [ ];
                unplaced = [ "${pkgconfigProbe.dev}/share/pcprobe" ];
              };
              pcprobe-relative = {
                includes = [ "include/pcprobe" ];
                foreign = [ ];
                unplaced = [ ];
              };
              pcprobe-unreadable = {
                unreadable = true;
              };
            };
          in
          pkgs.runCommand "flazel-cc-pkgconfig-description" { nativeBuildInputs = [ pkgs.jq ]; } ''
            failed=0
            fail() { echo "FAIL: $*" >&2; failed=1; }
            echo '${expected}' | jq -S . > expected.json
            for r in ${dynamicRepo} ${staticRepo}; do
              jq -S . $r/pkgconfig.json > got.json
              diff -u expected.json got.json || fail "$r/pkgconfig.json"
              [ -e $r/lib/pcprobe/include/pcprobe_config.h ] || fail "$r has no lib/pcprobe/include"
            done
            [ "$failed" = 0 ] && echo ok > $out
          '';

        # @dataprobe//:data is exactly the files its pattern selects, on a dynamic and the
        # musl static toolchain, and #embed finds one by its exec path; a pattern matching
        # nothing, or none at all, fails analysis naming the package. On the static
        # toolchain, a package with shared objects and no archive fails analysis too.
        mkDataCheck =
          { name, cfg }:
          mkShellCheck {
            inherit name;
            variant = variants.default;
            shell.toolchains.default = cfg;
            script = ''
              p=(--platforms=@local_config_cc_default//:platform)
              bazel build "''${p[@]}" //data:data_list //data:data_embed || fail "could not build //data"
              printf '%s\n' clang/23/include/a.h clang/23/include/c clang/23/include/sub/b.inc > $TMPDIR/want
              echo "data: $(paste -sd' ' bazel-bin/data/data_list.txt)"
              diff -u $TMPDIR/want bazel-bin/data/data_list.txt || fail "@dataprobe//:data is not the files its pattern selects"
              got=$(./bazel-bin/data/data_embed)
              echo "data_embed: $got"
              [ "$got" = "flazel data ok" ] || fail "data_embed printed $got"
              # $1 fails analysis with the message $2.
              refused() {
                if bazel build "''${p[@]}" --nobuild "$1" 2>$TMPDIR/refused.err; then
                  fail "$1 was analysed"
                elif grep -qF -- "$2" $TMPDIR/refused.err; then
                  echo "$1 refused: $2"
                else
                  cat $TMPDIR/refused.err >&2
                  fail "$1 failed for another reason"
                fi
              }
              refused //data:no_match 'The data patterns ["share/nothing/**"] of nix_cc.package(name = "dataprobe_no_match") match no file.'
              refused //data:no_data 'nix_cc.package(name = "zlib") declares no data.'
              ${pkgs.lib.optionalString cfg.static ''
                refused @shonly//:shonly 'shonly (${sharedOnlyProbe.name}) ships shared objects but no static archive'
              ''}
            '';
          };
        dataChecks = {
          data-gcc = mkDataCheck {
            name = "data-gcc";
            cfg = gccCfg;
          };
          data-musl = mkDataCheck {
            name = "data-musl";
            cfg = flazel.lib.cc.mkConfig (
              staticArgs
              // {
                nixpkgsLibs = probeLibs // {
                  zlib = pkgs.pkgsStatic.zlib;
                };
              }
            );
          };
        };

        # Shell functions for the fully static checks.
        staticLinkHelpers = ''
          p=(--platforms=@local_config_cc_default//:platform)
          # $1 has no INTERP, NEEDED or runpath, and file(1) calls it $2.
          expect_static() {
            local bin=$1 kind=$2 dyn what
            what=$(${pkgs.file}/bin/file -L -b "$bin")
            dyn=$(readelf -dW "$bin" 2>&1 || true)
            echo "$bin: $what; $(grep -cE 'NEEDED|RUNPATH|RPATH' <<<"$dyn" || true) dynamic entries"
            if readelf -lW "$bin" | grep -q INTERP; then fail "$bin has an INTERP header"; fi
            if grep -qE 'NEEDED|RUNPATH|RPATH' <<<"$dyn"; then fail "$bin has a dynamic dependency"; fi
            case $what in *"$kind"*) ;; *) fail "$bin is not $kind" ;; esac
          }
          # $1 has an INTERP header and NEEDED entries matching each regex after it.
          expect_dynamic() {
            local bin=$1 dyn needed
            shift
            dyn=$(readelf -dW "$bin" 2>&1 || true)
            echo "$bin: NEEDED $(grep -o 'NEEDED.*' <<<"$dyn" | grep -o '\[.*\]' | tr '\n' ' ')"
            readelf -lW "$bin" | grep -q INTERP || fail "$bin has no INTERP header"
            for needed in "$@"; do
              grep -qE "NEEDED.*\[$needed\]" <<<"$dyn" || fail "$bin does not need $needed"
            done
          }
          # $1, run with an empty environment, prints $2.
          prints() {
            local got
            got=$(env -i "$1") || fail "$1 exited $?"
            echo "$1 printed: $got"
            [ "$got" = "$2" ] || fail "$1 printed $got, want $2"
          }
          # Building $1 under the flags after $2 fails, its errors matching the regex $2.
          refused() {
            local target=$1 want=$2
            shift 2
            if bazel build "''${p[@]}" "$@" "$target" 2>$TMPDIR/refused.err; then
              fail "$target $* built"
            elif grep -m1 -E -- "$want" $TMPDIR/refused.err; then
              echo "$target $* refused"
            else
              cat $TMPDIR/refused.err >&2
              fail "$target $* failed for another reason"
            fi
          }
        '';

        # The fully_static_link feature on a source-only closure, beside the same source
        # linked and tested dynamically in the same invocation, and on a C++ archive
        # that only linkopts name.
        mkFullyStaticCheck =
          {
            name,
            args,
            model,
          }:
          mkShellCheck {
            inherit name;
            variant = variants.default;
            shell.toolchains.default = flazel.lib.cc.mkConfig (args // { relocationModel = model; });
            script = ''
              ${staticLinkHelpers}
              bazel test "''${p[@]}" //static_link:fully_static //static_link:dynamic //static_link:dynamic_test \
                //static_link:fully_static_linkopt_archive || fail "could not build and test //static_link"
              expect_static bazel-bin/static_link/fully_static ${
                if model == "pie" then "static-pie linked" else "statically linked"
              }
              prints bazel-bin/static_link/fully_static "flazel static ok"
              # The link names its static flag once and none of what makes a static-pie
              # dynamic or crash: gcc reads -static-pie -pie as a dynamic PIE.
              link=$(bazel aquery "''${p[@]}" 'mnemonic("CppLink", //static_link:fully_static)' --output=jsonproto \
                | jq -r '(.actions // [])[].arguments | join(" ")' | sed 's/$/ /')
              for flag in -pie -no-pie -rpath --dynamic-linker -static -static-pie; do
                echo "$flag: $(grep -oE -- "[ ,]$flag[ ,=]" <<<"$link" | grep -c . || true)"
              done
              [ "$(grep -oE -- ' ${
                if model == "pie" then "-static-pie" else "-static"
              } ' <<<"$link" | grep -c .)" = 1 ] \
                || fail "the link does not name ${if model == "pie" then "-static-pie" else "-static"} once"
              if grep -qE -- ' -pie |[ ,]-rpath[ ,=]|--dynamic-linker' <<<"$link"; then
                fail "the link passes -pie, an rpath or a dynamic linker"
              fi${
                pkgs.lib.optionalString (model == "pde") ''

                  grep -q -- ' -no-pie ' <<<"$link" || fail "the link drops pde's -no-pie"''
              }
              expect_dynamic bazel-bin/static_link/dynamic 'libc\.so\.6'
              prints bazel-bin/static_link/dynamic "flazel static ok"
              expect_static bazel-bin/static_link/fully_static_linkopt_archive ${
                if model == "pie" then "static-pie linked" else "statically linked"
              }
              prints bazel-bin/static_link/fully_static_linkopt_archive "linkopt archive 3"
            '';
          };
        fullyStaticChecks = builtins.listToAttrs (
          pkgs.lib.mapCartesianProduct
            (
              { compiler, model }:
              pkgs.lib.nameValuePair "fully-static-${compiler}-${model}" (mkFullyStaticCheck {
                name = "fully-static-${compiler}-${model}";
                args = if compiler == "gcc" then gccArgs else clangArgs;
                inherit model;
              })
            )
            {
              compiler = [
                "gcc"
                "clang"
              ];
              model = [
                "pic"
                "pde"
                "pie"
              ];
            }
        );

        # fully_static_binary over a closure holding nixpkgs libraries: static, from the
        # objects a dynamic test in the same invocation links, compiled once in one
        # configuration; its nixpkgs libraries in an order no Bazel edge gives; single
        # default output, run by bazel run and by an exec-configured consumer.
        mkFullyStaticLibraryCheck =
          {
            name,
            args,
            model,
            variant,
          }:
          mkShellCheck {
            inherit name variant;
            shell.toolchains.default = flazel.lib.cc.mkConfig (args // { relocationModel = model; });
            script = ''
              ${staticLinkHelpers}
              targets=(//static_link:fully_static_z //static_link:z_test //static_link:uses_tool //static_link:order //static_link:hook //static_link:cmakeonly_static //static_link:cmakeonly_dynamic //static_link:tool_run${
                pkgs.lib.optionalString (model == "pic") " //static_link:zuse_shared"
              })
              bazel test "''${p[@]}" "''${targets[@]}" 2>&1 | tee $TMPDIR/test.out \
                || fail "could not build and test ''${targets[*]}"
              grep -qE '//static_link:uses_tool +PASSED' $TMPDIR/test.out || fail "uses_tool did not pass"
              z="z ${pkgs.zlib.version}"
              kind="${if model == "pie" then "static-pie linked" else "statically linked"}"
              expect_static bazel-bin/static_link/fully_static_z "$kind"
              prints bazel-bin/static_link/fully_static_z "$z"
              expect_static bazel-bin/static_link/order "$kind"
              prints bazel-bin/static_link/order "order 3"
              expect_static bazel-bin/static_link/hook "$kind"
              prints bazel-bin/static_link/hook "hook 42"
              expect_static bazel-bin/static_link/cmakeonly_static "$kind"
              prints bazel-bin/static_link/cmakeonly_static "cmake-only ok"
              if readelf -dW bazel-bin/static_link/cmakeonly_dynamic | grep -E 'RUNPATH|RPATH' | grep -qF "${probeLibs.cmakeonly}"; then
                fail "cmakeonly_dynamic has a runpath to a lib/ without a library"
              fi
              bazel cquery "''${p[@]}" @cmakeonly --output=starlark --starlark:expr='providers(target)' >$TMPDIR/providers 2>$TMPDIR/cquery.err \
                || { cat $TMPDIR/cquery.err >&2; fail "cquery of @cmakeonly failed"; }
              grep -q FlazelStaticFormInfo $TMPDIR/providers || fail "@cmakeonly carries no static form, so fully_static_binary keeps it"
              expect_dynamic bazel-bin/static_link/z_test 'libz\.so\.1'
              readelf -dW bazel-bin/static_link/z_test | grep -E 'RUNPATH|RPATH' | grep -qF "${pkgs.zlib}/lib" \
                || fail "z_test has no runpath to ${pkgs.zlib}/lib"
              ${pkgs.lib.optionalString (model == "pic") ''
                readelf -dW bazel-bin/static_link/libzuse_shared.so | grep -qE 'NEEDED.*\[libz\.so\.1\]' \
                  || fail "libzuse_shared.so does not need libz.so.1"
              ''}
              # Both closures compile into one target output directory; the test trimming
              # configuration shares it. tool_run's exec copy is the exec configuration's.
              bazel aquery "''${p[@]}" \
                'mnemonic("CppCompile", deps(//static_link:fully_static_z) + deps(//static_link:z_test))' --output=jsonproto \
                | jq -r '([(.actions // [])[].configurationId] | unique) as $ids | (.configuration // [])[] | select(.id as $i | $ids | index($i)) | "\(.mnemonic) \(.checksum)"' \
                > $TMPDIR/configs
              cat $TMPDIR/configs
              configs=$(cut -d' ' -f1 $TMPDIR/configs | grep -v -- '-exec' | sort -u)
              echo "compile output directories: $configs"
              [ "$(grep -c . <<<"$configs")" = 1 ] || fail "the closures compile into $(grep -c . <<<"$configs") output directories"
              if grep -q -- '-ST-' <<<"$configs"; then fail "a closure compiles in a transitioned configuration"; fi
              # One default output, which bazel run and a cfg = "exec" consumer take.
              files=$(bazel cquery "''${p[@]}" --output=files 'config(//static_link:fully_static_z, target)' 2>$TMPDIR/cquery.err) \
                || { cat $TMPDIR/cquery.err >&2; fail "cquery failed"; }
              echo "default outputs: $files"
              [ "$(grep -c . <<<"$files")" = 1 ] || fail "fully_static_z has $(grep -c . <<<"$files") default outputs"
              ran=$(bazel run "''${p[@]}" //static_link:fully_static_z 2>$TMPDIR/run.err) \
                || { cat $TMPDIR/run.err >&2; fail "bazel run failed"; }
              [ "$ran" = "$z" ] || fail "bazel run printed $ran"
              [ "$(cat bazel-bin/static_link/tool_run.txt)" = "$z" ] || fail "the exec tool printed $(cat bazel-bin/static_link/tool_run.txt)"
              expect_static bazel-bin/static_link/tool_run.tool "$kind"
              refused //static_link:plain_fs_z 'attempted static link of dynamic object'
              refused //static_link:shonly_static 'shonly \(flazel-shared-only-probe\) ships shared objects but no static archive' --nobuild
              ${pkgs.lib.optionalString (model == "pic" && variant.suffix == "") ''
                # A path-mapped link would rewrite every path but those inside the GROUP script.
                mapped=(--features=cpp_link_path_mapping --experimental_output_paths=strip)
                bazel build "''${p[@]}" "''${mapped[@]}" //static_link:fully_static_z //static_link:hook \
                  || fail "could not link under path mapping"
                expect_static bazel-bin/static_link/fully_static_z "$kind"
                prints bazel-bin/static_link/fully_static_z "$z"
                expect_static bazel-bin/static_link/hook "$kind"
                prints bazel-bin/static_link/hook "hook 42"
              ''}'';
          };
        fullyStaticLibraryChecks = {
          fully-static-library-gcc = mkFullyStaticLibraryCheck {
            name = "fully-static-library-gcc";
            args = gccArgs;
            model = "pic";
            variant = variants.default;
          };
          fully-static-library-clang-pie = mkFullyStaticLibraryCheck {
            name = "fully-static-library-clang-pie";
            args = clangArgs // {
              nixpkgsLibs = probeLibs // {
                zlib = pkgs.zlib;
              };
            };
            model = "pie";
            variant = variants.default;
          };
        }
        // pkgs.lib.mapAttrs' (
          _: variant:
          pkgs.lib.nameValuePair "fully-static-library-gcc${variant.suffix}" (mkFullyStaticLibraryCheck {
            name = "fully-static-library-gcc";
            args = gccArgs;
            model = "pic";
            inherit variant;
          })
        ) otherVariants;

        # asan and tsan: the attribute form fails analysis; fully_static_binary links
        # dynamic and instrumented in the target configuration, where a test taking it as
        # data runs, and static in the exec configuration. ubsan links static.
        fullyStaticSanitizers = mkShellCheck {
          name = "fully-static-sanitizers";
          variant = variants.default;
          shell.toolchains.default = gccCfg;
          script = ''
            ${staticLinkHelpers}
            for san in asan tsan; do
              refused //static_link:fully_static "Symbol dynamic_sanitizer_runtime is provided by all of the following features: ($san fully_static_link|fully_static_link $san)" --features=$san
              bazel test "''${p[@]}" --features=$san //static_link:uses_tool //static_link:tool_run 2>&1 \
                | tee $TMPDIR/test.out || fail "$san: could not build and test"
              grep -qE '//static_link:uses_tool +PASSED' $TMPDIR/test.out || fail "$san: uses_tool did not pass"
              expect_dynamic bazel-bin/static_link/fully_static_z "lib$san\.so\.[0-9]+" 'libz\.so\.1'
              expect_static bazel-bin/static_link/tool_run.tool statically
              readelf -sW bazel-bin/static_link/fully_static_z | grep -q "__''${san}_init" \
                || fail "$san: the target copy names no __''${san}_init, so its absence below says nothing"
              if readelf -sW bazel-bin/static_link/tool_run.tool | grep -q "__''${san}_init"; then
                fail "$san: the exec tool is instrumented"
              fi
            done
            bazel build "''${p[@]}" --features=ubsan //static_link:fully_static_z || fail "ubsan: could not build"
            expect_static bazel-bin/static_link/fully_static_z statically
            prints bazel-bin/static_link/fully_static_z "z ${pkgs.zlib.version}"
          '';
        };

        # A target's linkopts follow every toolchain link flag, so one can override it: under
        # tsan, clang's link of a program replacing operator new drops the runtime's C++
        # part, which would define it again.
        linkoptOrder = mkShellCheck {
          name = "linkopt-order";
          variant = variants.default;
          shell.toolchains.default = clangCfg;
          script = ''
            p=(--platforms=@local_config_cc_default//:platform --features=tsan)
            link=$(bazel aquery "''${p[@]}" 'mnemonic("CppLink", //sanitizers:replaces_new)' --output=jsonproto \
              | jq -r '(.actions // [])[].arguments[]')
            # The last line number of the argument $1 in the link, empty if absent.
            at() { grep -n -x -- "$1" <<<"$link" | tail -n1 | cut -d: -f1; }
            sanitizer=$(at -fsanitize=thread) runtime=$(at -fsanitize-link-c++-runtime) opt=$(at -fno-sanitize-link-c++-runtime)
            echo "link of //sanitizers:replaces_new: -fsanitize=thread at ''${sanitizer:-none}, -fsanitize-link-c++-runtime at ''${runtime:-none}, the linkopt at ''${opt:-none}"
            if [ -z "$sanitizer" ] || [ -z "$runtime" ] || [ -z "$opt" ]; then
              fail "the link lacks one of them"
            elif [ "$opt" -lt "$runtime" ]; then
              fail "the target's linkopt precedes the toolchain's -fsanitize-link-c++-runtime"
            fi
            bin=bazel-bin/sanitizers/replaces_new
            # Optimized too, where an elided allocation would bypass the replacement.
            for mode in fastbuild opt; do
              bazel build "''${p[@]}" -c $mode //sanitizers:replaces_new || fail "could not link //sanitizers:replaces_new under tsan, -c $mode"
              if [ -x $bin ]; then
                readelf -sW $bin | grep -q __tsan_init || fail "$bin (-c $mode) is not instrumented"
                printed=$(./$bin) || fail "$bin (-c $mode) exited $?"
                echo "$bin (-c $mode) printed '$printed'"
                [ "$printed" = "flazel replaces_new ok" ] || fail "$bin (-c $mode) printed '$printed'"
              else
                fail "$bin (-c $mode) was not built"
              fi
            done
          '';
        };

        # --features reaches a configuration a transition makes, so a transition to mingw64,
        # whose toolchain has no sanitizer, builds under one only if it drops them; the
        # default platform stays instrumented in the same invocation.
        transitionSanitizers = mkShellCheck {
          name = "transition-sanitizers";
          variant = variants.default;
          shell.toolchains = {
            default = gccCfg;
            mingw64 = flazel.lib.cc.mkConfig (
              mkMingwArgs pkgs.pkgsCross.mingwW64 // { toolchainName = "mingw64"; }
            );
          };
          script = ''
            declare -A flag=([asan]=-fsanitize=address [ubsan]=-fsanitize=undefined [float_cast_overflow]=-fsanitize=float-cast-overflow)
            bazel build //transition:binary_keeps //transition:toolchain_keeps \
              || fail "the transitions do not build without a sanitizer"
            for f in asan ubsan float_cast_overflow; do
              bazel build --features=$f //transition:binary_drops //transition:toolchain_drops //hello:hello \
                || { fail "--features=$f: the dropping transitions do not build"; continue; }
              exe=$(bazel cquery --features=$f --output=files //transition:binary_drops 2>/dev/null)
              magic=$(head -c2 "$exe")
              compiles=$(bazel aquery --features=$f 'mnemonic("CppCompile", //hello:hello)' --output=jsonproto \
                | jq -r '(.actions // [])[].arguments | join(" ")')
              echo "--features=$f: $exe starts $magic; //hello:hello compiles with ''${flag[$f]}: $(grep -c -- "''${flag[$f]}" <<<"$compiles")"
              [ "$magic" = MZ ] || fail "--features=$f: $exe is not a Windows executable"
              grep -q -- "''${flag[$f]}" <<<"$compiles" || fail "--features=$f: //hello:hello is not instrumented"
              for t in //transition:binary_keeps //transition:toolchain_keeps; do
                if bazel build --nobuild --features=$f $t 2>$TMPDIR/keeps.err; then
                  fail "--features=$f: $t was analysed"
                elif grep -m1 -E -- "Symbol ''${f}_unsupported is provided by all of the following features: (''${f}_runtime_unavailable $f|$f ''${f}_runtime_unavailable)" $TMPDIR/keeps.err; then
                  echo "--features=$f: $t refused"
                else
                  cat $TMPDIR/keeps.err >&2
                  fail "--features=$f: $t failed for another reason"
                fi
              done
            done
          '';
        };

        # target.linkFlags and target.linkLibs are separate choices: a C++ archive in linkopts
        # links when the runtime libraries come through target.linkLibs, after it, and not
        # when they sit in target.linkFlags, before it. target.linkLibs names @DEPS@ too.
        linkLibsOverride =
          let
            flags = ''"-L@DEPS@/gcc-lib/lib/gcc/${staticCfg.target.triple}/${staticCfg.gcc.version}", "-L@DEPS@/gcc-lib/lib", "-L@DEPS@/libc/lib", "-B@DEPS@/binutils/bin", "-no-canonical-prefixes",'';
            libs = ''"-lstdc++exp", "-lstdc++",'';
          in
          mkShellCheck {
            name = "link-libs-override";
            variant = variants.default;
            shell.toolchains = {
              default = flazel.lib.cc.mkConfig (
                staticArgs
                // {
                  target = {
                    linkFlags = flags;
                    linkLibs = ''"@DEPS@/gcc-lib-shared/lib/libstdc++.a",'';
                  };
                }
              );
              musl = flazel.lib.cc.mkConfig (
                staticArgs
                // {
                  toolchainName = "musl";
                  target.linkFlags = flags + libs;
                }
              );
            };
            script = ''
              ${staticLinkHelpers}
              target=//static_link:fully_static_linkopt_archive
              link=$(bazel aquery "''${p[@]}" "mnemonic(\"CppLink\", $target)" --output=jsonproto \
                | jq -r '(.actions // [])[].arguments[]')
              archive=$(grep -m1 -- 'libstdc++\.a$' <<<"$link" || true)
              echo "the link names ''${archive:-no libstdc++.a}"
              [ -n "$archive" ] || fail "the link names no libstdc++.a"
              if grep -q -- '@DEPS@' <<<"$link"; then fail "the link names @DEPS@ unsubstituted"; fi
              bazel build "''${p[@]}" $target || fail "$target did not link with target.linkLibs"
              expect_static bazel-bin/static_link/fully_static_linkopt_archive "statically linked"
              prints bazel-bin/static_link/fully_static_linkopt_archive "linkopt archive 3"
              refused $target "undefined reference to .operator new" --platforms=@local_config_cc_musl//:platform
            '';
          };

        # Mach-O cannot be analysed here; its generated toolchain declares no static libc
        # and the macho object format the feature's refusal keys on.
        fullyStaticMacho =
          let
            repo =
              (flazel.lib.cc.mkConfig {
                inherit pkgs;
                target.triple = "aarch64-apple-darwin";
              }).bazelNixDeps;
          in
          pkgs.runCommand "flazel-cc-fully-static-macho" { } ''
            build=${repo}/toolchains/default/cc/repo.BUILD
            grep -E 'object_format|libc_static|link_flags_replaced' $build
            grep -qx '    object_format = "macho",' $build || { echo "FAIL: object_format" >&2; exit 1; }
            grep -qx '    libc_static = "",' $build || { echo "FAIL: libc_static" >&2; exit 1; }
            echo ok > $out
          '';

        clangArgs = {
          inherit pkgs;
          compiler = "clang";
        };
        clangCfg = flazel.lib.cc.mkConfig clangArgs;

        zigAt =
          libcVersion:
          flazel.lib.cc.mkConfig {
            inherit pkgs;
            compiler = "zig";
            zig = pkgs.zig;
            llvmBintools = pkgs.llvmPackages_21.bintools-unwrapped;
            relocationModel = "pie";
            target = {
              triple = "x86_64-unknown-linux-gnu";
              inherit libcVersion;
            };
            nixpkgsLibs.zlib = pkgs.zlib;
          };

        # zig at a glibc floor: a C++23 binary linking a nixpkgs library has the FHS
        # interpreter, no runpath, libc++ linked in, imports nothing newer than the floor,
        # and runs on this glibc with the library beside it. zigGlibc238Check binds what this
        # floor cannot, so a floor that never reached the target fails one of them.
        zigCheck = mkShellCheck {
          name = "zig";
          variant = variants.default;
          shell.toolchains.default = zigAt "2.28";
          script = ''
            # build <stem> <bazel args>: a link that missed the seed says so.
            build() {
              local stem=$1
              shift
              bazel build "$@" 2>$TMPDIR/$stem.err || { cat $TMPDIR/$stem.err >&2; fail "could not build $*"; return 1; }
              if grep -q 'zigRuntimeSeed lacks' $TMPDIR/$stem.err; then fail "$stem: $(grep -m1 'zigRuntimeSeed lacks' $TMPDIR/$stem.err)"; fi
            }
            build target //zig:target
            target=$(cat bazel-bin/zig/target.txt)
            echo "target: $target"
            [[ $target == *-gnu.2.28 ]] || fail "the floor toolchain's target $target does not end in .2.28"
            # Default flags: fastbuild would strip, which the toolchain never does.
            build fastbuild //zig:floor
            bin=bazel-bin/zig/floor
            nm $bin | grep -q ' T main$' || fail "a fastbuild link stripped the symbol table of $bin"
            ubsan=$(nm $bin | grep -c __ubsan_handle_ || true)
            echo "fastbuild __ubsan_handle_ references: $ubsan"
            [ "$ubsan" = 0 ] || fail "a fastbuild binary is instrumented with UBSan"
            if nm -D $bin | grep -q 'hypot@GLIBC_2.35'; then fail "the 2.28 floor binds hypot@GLIBC_2.35"; fi
            interp=$(readelf -lW $bin | sed -n 's/.*\[Requesting program interpreter: \(.*\)\]/\1/p')
            echo "interpreter: $interp"
            [ "$interp" = /lib64/ld-linux-x86-64.so.2 ] || fail "the interpreter is $interp"
            dyn=$(readelf -dW $bin)
            if grep -qE 'RUNPATH|RPATH' <<<"$dyn"; then fail "$bin has a runpath"; fi
            needed=$(grep -o 'NEEDED.*' <<<"$dyn" | grep -o '\[.*\]' | tr -d '[]' | sort | tr '\n' ' ')
            echo "NEEDED: $needed"
            for lib in $needed; do
              case $lib in
                libc.so.6 | libm.so.6 | libpthread.so.0 | libdl.so.2 | librt.so.1 | ld-linux-x86-64.so.2 | libz.so.1) ;;
                *) fail "$bin needs $lib" ;;
              esac
            done
            [[ " $needed " == *" libz.so.1 "* ]] || fail "$bin does not need libz.so.1"
            versions=$(readelf -VW $bin | grep -oE '(GLIBC|GLIBCXX|CXXABI)_[0-9.]+' | sort -uV | tr '\n' ' ')
            echo "versions: $versions"
            if grep -qE 'GLIBCXX|CXXABI' <<<"$versions"; then fail "$bin imports libstdc++"; fi
            newest=$(grep -oE 'GLIBC_[0-9.]+' <<<"$versions" | sed 's/GLIBC_//' | sort -V | tail -1)
            [ -n "$newest" ] || fail "$bin imports no versioned glibc symbol, so the check read nothing"
            [ "$(printf '%s\n' "$newest" 2.28 | sort -V | tail -1)" = 2.28 ] || fail "$bin binds GLIBC_$newest, past the floor"
            got=$(${pkgs.glibc}/lib/ld-linux-x86-64.so.2 --library-path ${pkgs.zlib}/lib $bin)
            echo "floor printed: $got"
            [ "$got" = "flazel zig ${pkgs.zlib.version} 5" ] || fail "floor printed $got"
            # What a distributor owes for the runtimes every executable links in.
            bazel build @local_config_cc_default_deps//:runtime_licenses || fail "no runtime_licenses"
            for runtime in libcxx libcxxabi libunwind zig; do
              grep -q . "$(bazel info output_base)/external/flazel++nix_cc+local_config_cc_default_deps/licenses/$runtime.txt" ||
                fail "no licence for $runtime"
            done
            echo "runtime licences: present"
            # The miss report reaches through Bazel: an -Os link builds what the seed lacks.
            bazel build --linkopt=-Os //zig:floor 2>$TMPDIR/os.err || { cat $TMPDIR/os.err >&2; fail "could not link with -Os"; }
            grep -q 'zigRuntimeSeed lacks' $TMPDIR/os.err || { tail -40 $TMPDIR/os.err >&2; fail "an -Os link reported no seed miss, so the miss checks read nothing"; }
            # An oversized link output keeps its tail, where lld's lines are.
            if bazel build --linkopt=-Os //zig:undefined 2>$TMPDIR/undefined.err; then fail "a link with an undefined symbol succeeded"; fi
            for line in 'zigRuntimeSeed lacks' 'flazel: zig printed' 'ld.lld: error: undefined symbol: flazel_undefined'; do
              grep -q "$line" $TMPDIR/undefined.err || { tail -40 $TMPDIR/undefined.err >&2; fail "a failing -Os link did not show '$line'"; }
            done
            # A ubsan link misses the seed by design (README), and its output passes through whole.
            bazel build --features=ubsan --linkopt=-Wl,-e,flazel_nosuch //zig:floor 2>$TMPDIR/ubsan.err ||
              { cat $TMPDIR/ubsan.err >&2; fail "could not build with ubsan"; }
            for line in 'zigRuntimeSeed lacks' 'ld.lld: warning: cannot find entry symbol flazel_nosuch'; do
              grep -q "$line" $TMPDIR/ubsan.err || { tail -40 $TMPDIR/ubsan.err >&2; fail "a ubsan link did not show '$line'"; }
            done
            if grep -q 'flazel: zig printed' $TMPDIR/ubsan.err; then fail "a ubsan link's output was cut to its tail"; fi
            ubsan=$(nm bazel-bin/zig/floor | grep -c __ubsan_handle_ || true)
            echo "ubsan feature __ubsan_handle_ references: $ubsan"
            [ "$ubsan" -gt 0 ] || fail "the ubsan feature instruments nothing"
            build dbg -c dbg //zig:floor
            bin=bazel-bin/zig/floor
            # Under split DWARF the binary holds main.cc's skeleton unit, naming its .dwo.
            units=$(readelf --debug-dump=info $bin 2>/dev/null | grep -cE 'DW_AT_[A-Za-z_]*name.*main\.(cc|dwo)' || true)
            echo "dbg units naming main.cc: $units"
            if [ "$units" = 0 ]; then
              readelf --debug-dump=info $bin 2>/dev/null | grep -E 'dwo|main' | head -20 >&2 || true
              fail "the dbg binary's debug info has no unit for main.cc"
            fi
            # A -g after the toolchain's -g0, as gcc and clang read it.
            build opt-g -c opt --copt=-g //zig:floor
            units=$(readelf --debug-dump=info bazel-bin/zig/floor 2>/dev/null | grep -cE 'DW_AT_[A-Za-z_]*name.*main\.(cc|dwo)' || true)
            echo "opt --copt=-g units naming main.cc: $units"
            [ "$units" -gt 0 ] || fail "-c opt --copt=-g leaves main.cc without debug info"
          '';
        };

        # A later floor: hypot has a GLIBC_2.35 version there, which zig's default glibc and
        # the 2.28 floor do not bind.
        zigGlibc238Check = mkShellCheck {
          name = "zig-glibc-2.38";
          variant = variants.default;
          shell.toolchains.default = zigAt "2.38";
          script = ''
            bazel build //zig:floor //zig:target 2>$TMPDIR/build.err || { cat $TMPDIR/build.err >&2; fail "could not build //zig:floor"; }
            target=$(cat bazel-bin/zig/target.txt)
            echo "target: $target"
            [[ $target == *-gnu.2.38 ]] || fail "the toolchain's target $target does not end in .2.38"
            hypot=$(nm -D bazel-bin/zig/floor | grep -o 'hypot@GLIBC_[0-9.]*' || true)
            echo "2.38 floor: $hypot"
            [ "$hypot" = hypot@GLIBC_2.35 ] || fail "the 2.38 floor binds ''${hypot:-no hypot}, not hypot@GLIBC_2.35"
          '';
        };

        # A linker that, unlike bfd, accepts --start-lib.
        moldCfg = flazel.lib.cc.mkConfig {
          inherit pkgs;
          linker = "mold";
        };

        # Fully static (musl) toolchain: the other axis of static-vs-dynamic.
        # Produces a binary with no dynamic dependencies at all.
        staticArgs = {
          inherit pkgs;
          static = true;
        };
        staticCfg = flazel.lib.cc.mkConfig staticArgs;

        # Freestanding (no libc) toolchain: -ffreestanding compile side +
        # -nostdlib link side. Kept on the x86_64-linux triple so the resulting
        # bare binary still runs in the build sandbox via raw syscalls.
        freestandingArgs = {
          inherit pkgs;
          target = {
            triple = "x86_64-unknown-linux-gnu";
            libc = null;
            libcName = "none";
            freestanding = true;
          };
        };
        freestandingCfg = flazel.lib.cc.mkConfig freestandingArgs;

        # Three toolchains for one triple, each with its own zlib; clang's
        # differs from gcc's only in the store path the probe's RUNPATH names.
        clangZlib = pkgs.zlib.overrideAttrs { FLAZEL_VARIANT = "clang"; };
        selectionToolchains = {
          default = gccCfg;
          clang = flazel.lib.cc.mkConfig {
            inherit pkgs;
            toolchainName = "clang";
            compiler = "clang";
            clang = pkgs.clang;
            nixpkgsLibs.zlib = clangZlib;
          };
          musl = flazel.lib.cc.mkConfig {
            inherit pkgs;
            toolchainName = "musl";
            static = true;
            nixpkgsLibs.zlib = pkgs.pkgsStatic.zlib;
          };
        };
        major = version: builtins.head (pkgs.lib.splitString "." version);
        # Expected probe output per toolchain; zlib is a store path or "static".
        probeIdentity = {
          default = "gcc ${major gccCfg.gcc.version} glibc";
          clang = "clang ${major pkgs.clang.cc.version} glibc";
          musl = "gcc ${major selectionToolchains.musl.gcc.version} no-glibc";
        };
        probeZlib = {
          default = "${pkgs.zlib}/lib";
          clang = "${clangZlib}/lib";
          musl = "static";
        };

        # Runs a dev shell's hook in the sandbox, then `script`.
        mkShellCheck =
          {
            name,
            variant,
            shell,
            script,
          }:
          pkgs.stdenv.mkDerivation {
            name = "flazel-cc-${name}${variant.suffix}";
            src = ./.;
            nativeBuildInputs = [
              (flazel.lib.bazelWithUsrBinEnv {
                inherit pkgs;
                inherit (variant) bazel;
              })
              pkgs.jq
            ];
            buildPhase = ''
              export HOME=$TMPDIR
              ${pkgs.lib.optionalString (variant.lockOverride != null) ''
                cp ${variant.lockOverride} MODULE.bazel.lock
                chmod u+w MODULE.bazel.lock
              ''}
              ${(flazel.lib.cc.mkDevShell (
                {
                  inherit pkgs;
                  inherit (variant) bazel lockfileMode;
                  caches = cachesFor variant;
                  startupOptions = [ "--output_user_root=$TMPDIR/bazel" ];
                }
                // shell
              )).shellHook
              }
              failed=0
              fail() {
                echo "FAIL: $*" >&2
                failed=1
              }
              # The deps tree the generated bazelrc names.
              deps_tree() {
                sed -n 's/^common --repo_env=FLAZEL_DEPS_DIR=//p' "$(readlink .bazelrc.flazel)"
              }
              # Compile tools of the CppCompile actions aquery lists; $1: exec or target.
              compilers() {
                local want=$1
                shift
                bazel aquery "$@" --output=text \
                  | awk -v RS= -v want="$want" '(want == "exec") == /Configuration: [^\n]*-exec/' \
                  | { grep -o 'local_config_cc_[a-z0-9_]*/bin/gcc_checked' || true; } | sort -u | tr '\n' ' '
              }
              # Repeats the link of $3, under the bazel flags after it, into $1
              # without the flag $2 (none if empty); its errors go to link.err.
              # ld stamps PE files with SOURCE_DATE_EPOCH, else the time.
              relink() {
                local out=$1 drop=$2 target=$3 args=() arg prev= dropped= execroot
                shift 3
                execroot=$(bazel info "$@" execution_root)
                while IFS= read -r arg; do
                  if [ -n "$drop" ] && [ "$arg" = "$drop" ]; then
                    dropped=1
                  elif [ "$prev" = -o ]; then
                    args+=("$out")
                  else
                    args+=("$arg")
                  fi
                  prev=$arg
                done < <(bazel aquery "$@" "mnemonic(\"CppLink\", $target)" --output=jsonproto \
                  | jq -r '(.actions // [])[].arguments[]')
                [ -z "$drop" ] || [ -n "$dropped" ] || { fail "the link of $target passes no $drop"; return 1; }
                (cd "$execroot" && SOURCE_DATE_EPOCH=0 "''${args[@]}") 2>$TMPDIR/link.err
              }
              ${script}
              [ "$failed" = 0 ]
            '';
            installPhase = "echo ok > $out";
          };

        # Per platform: which toolchain compiles the probe and its exec copy,
        # what the probe prints, and which zlib it links.
        mkSelectionCheck =
          {
            name,
            variant,
            shell,
            # Toolchain the exec platform resolves to.
            execToolchain,
            # [ platform toolchain ], "" for no --platforms.
            cases,
          }:
          mkShellCheck {
            inherit name variant shell;
            script = ''
              expect() {
                local platform=$1 tc=$2 want=$3 zlib=$4 flags=() used exec inputs got tool dyn linked
                [ -n "$platform" ] && flags=("--platforms=$platform")
                used=$(compilers target "''${flags[@]}" 'mnemonic("CppCompile", //:probe)')
                exec=$(compilers exec "''${flags[@]}" 'mnemonic("CppCompile", //:probe_exec + deps(//:probe_exec))')
                # Target configuration only; the exec copy has the host's zlib.
                inputs=$(bazel cquery "''${flags[@]}" --notool_deps 'deps(config(//:probe, target))' \
                  | { grep -o 'zlib_[a-z0-9]*//' || true; } | sort -u | tr '\n' ' ')
                bazel build "''${flags[@]}" //:probe //:probe_exec
                got=$(./bazel-bin/probe)
                tool=$(cat bazel-bin/probe_exec.txt)
                dyn=$(readelf -dW bazel-bin/probe 2>&1 || true)
                if grep -q NEEDED <<<"$dyn"; then
                  grep -q 'NEEDED.*\[libz\.so' <<<"$dyn" || fail "no libz NEEDED"
                  linked=$(grep -o "RUNPATH.*" <<<"$dyn" | tr ':[]' '\n\n\n' | grep '/nix/store/.*/lib$' | grep -m1 zlib || true)
                elif ! readelf -lW bazel-bin/probe | grep -q INTERP; then
                  linked=static
                else
                  linked=none
                fi
                echo "platform ''${platform:-<none>}: compiler $used-> $got, links $inputs-> zlib $linked; exec tool compiler $exec-> $tool"
                [ "$used" = "local_config_cc_$tc/bin/gcc_checked " ] || fail "compiled by $used, want local_config_cc_$tc"
                [ "$exec" = "local_config_cc_${execToolchain}/bin/gcc_checked " ] \
                  || fail "exec tool compiled by $exec, want local_config_cc_${execToolchain}"
                [ "$got" = "$want" ] || fail "probe says $got, want $want"
                [ "$tool" = "${probeIdentity.${execToolchain}}" ] \
                  || fail "exec tool says $tool, want ${probeIdentity.${execToolchain}}"
                [ "$inputs" = "zlib_$tc// " ] || fail "depends on $inputs, want zlib_$tc only"
                [ "$linked" = "$zlib" ] || fail "zlib $linked, want $zlib"
                if [ "$zlib" = static ]; then
                  # The static form linked is a GROUP naming pkgsStatic's libz.a alone.
                  local form named
                  form=$(echo "$(bazel info output_base)/external/"*"zlib_$tc/static/libzlib.a")
                  named=$(grep -v -x -e 'GROUP (' -e ')' "$form" || true)
                  head -1 "$form" | grep -qx 'GROUP (' || fail "$form is not a GROUP script"
                  [ "$named" = "${pkgs.pkgsStatic.zlib}/lib/libz.a" ] || fail "$form names $named"
                fi
              }

              ${pkgs.lib.concatMapStrings (
                case:
                let
                  tc = builtins.elemAt case 1;
                in
                ''
                  expect "${builtins.elemAt case 0}" ${tc} "${probeIdentity.${tc}}" "${probeZlib.${tc}}"
                ''
              ) cases}
            '';
          };

        # The host platform and each toolchain's own platform.
        selectionCases =
          host: tcs:
          [
            [
              "@bazel_tools//tools:host_platform"
              host
            ]
          ]
          ++ map (tc: [
            "@local_config_cc_${tc}//:platform"
            tc
          ]) tcs;
        allSelection = [
          "default"
          "clang"
          "musl"
        ];

        # Each toolchain by its platform; the one named "default" by none.
        mkSelection =
          variant:
          mkSelectionCheck {
            name = "selection";
            inherit variant;
            shell.toolchains = selectionToolchains;
            execToolchain = "default";
            cases = selectionCases "default" allSelection ++ [
              [
                "//:inherits_clang"
                "clang"
              ]
            ];
          };

        # An explicit default wins over the name and, being native, is the host.
        explicitDefault = mkSelectionCheck {
          name = "explicit-default";
          variant = variants.default;
          shell = {
            toolchains = selectionToolchains;
            defaultToolchain = "musl";
          };
          execToolchain = "musl";
          cases = selectionCases "musl" allSelection;
        };

        # A subset without the toolchain named "default"; with subset-derivation
        # the only check of a host that is not "default".
        subsetShell = mkSelectionCheck {
          name = "subset-shell";
          variant = variants.default;
          shell.toolchains = { inherit (selectionToolchains) clang; };
          execToolchain = "clang";
          cases = selectionCases "clang" [ "clang" ];
        };

        # A cross default: the native toolchain builds exec tools, never PATH's.
        crossDefault = mkShellCheck {
          name = "cross-default";
          variant = variants.default;
          shell.toolchains = {
            default = mingw64Cfg;
            inherit (selectionToolchains) clang;
          };
          script = ''
            target=$(compilers target 'mnemonic("CppCompile", //hello:hello)')
            exec=$(compilers exec 'mnemonic("CppCompile", //:probe_exec + deps(//:probe_exec))')
            bazel build //hello:hello //:probe_exec
            tool=$(cat bazel-bin/probe_exec.txt)
            magic=$(head -c2 bazel-bin/hello/hello.exe)
            echo "target compiler $target-> $magic executable; exec tool compiler $exec-> $tool"
            [ "$target" = "local_config_cc_default/bin/gcc_checked " ] || fail "target compiled by $target"
            [ "$magic" = MZ ] || fail "hello.exe is not a Windows executable"
            [ "$exec" = "local_config_cc_clang/bin/gcc_checked " ] || fail "exec tool compiled by $exec"
            [ "$tool" = "${probeIdentity.clang}" ] || fail "exec tool says $tool"
          '';
        };

        # An ELF executable and shared library bind eagerly with full RELRO, and
        # lazily with --features=-bind_now; the bind_now feature is the only source.
        # linkers: toolchain name -> the linker that must have written the output.
        mkBindNowCheck =
          {
            name,
            toolchains,
            linkers,
          }:
          mkShellCheck {
            inherit name;
            variant = variants.default;
            shell.toolchains = toolchains;
            script = ''
              binding() {
                local dyn flags=0
                dyn=$(readelf -dW "$1")
                grep -q NEEDED <<<"$dyn" || { echo static; return; }
                grep -qE '\(FLAGS\).*BIND_NOW' <<<"$dyn" && flags=$((flags + 1))
                grep -qE '\(FLAGS_1\).*Flags:.* NOW( |$)' <<<"$dyn" && flags=$((flags + 1))
                case $flags in 2) echo now ;; 0) echo lazy ;; *) echo mixed ;; esac
              }
              # bfd writes no .comment entry of its own.
              linker() {
                local comment
                comment=$(readelf -p .comment "$1" 2>/dev/null || true)
                if grep -q 'mold ' <<<"$comment"; then echo mold
                elif grep -q 'Linker: LLD' <<<"$comment"; then echo lld
                elif readelf -SW "$1" | grep -q gold-version; then echo gold
                else echo bfd; fi
              }
              expect() {
                local tc=$1 ld=$2 want=$3 got relro by f
                shift 3
                bazel build --platforms=@local_config_cc_$tc//:platform "$@" //hello:hello //shared:shared \
                  || { fail "$tc $*: build failed"; return; }
                for f in bazel-bin/hello/hello bazel-bin/shared/printer/libprinter.so; do
                  got=$(binding $f)
                  by=$(linker $f)
                  relro=$(readelf -lW $f | grep -c GNU_RELRO || true)
                  echo "$tc ''${*:-<defaults>}: $f linked by $by binds $got, $relro GNU_RELRO"
                  [ "$by" = "$ld" ] || fail "$tc $*: $f linked by $by, want $ld"
                  [ "$got" = "$want" ] || fail "$tc $*: $f binds $got, want $want"
                  [ "$relro" = 1 ] || fail "$tc $*: $f has $relro GNU_RELRO segments"
                done
                [ "$(./bazel-bin/hello/hello)" = "flazel cc ok" ] || fail "$tc $*: hello did not run"
              }
              ${pkgs.lib.concatMapStrings (tc: ''
                expect ${tc} ${linkers.${tc}} now
                expect ${tc} ${linkers.${tc}} lazy --features=-bind_now
              '') (builtins.attrNames toolchains)}
            '';
          };
        # mold separately, under the one name it can have.
        bindNow = mkBindNowCheck {
          name = "bind-now";
          toolchains = { inherit (selectionToolchains) default clang; };
          linkers = {
            default = "bfd";
            clang = "lld";
          };
        };
        bindNowMold = mkBindNowCheck {
          name = "bind-now-mold";
          toolchains.default = moldCfg;
          linkers.default = "mold";
        };

        # A bare-metal ld has no dynamic linking and warns at -z now, so a
        # bare-metal link passes no -z now and links clean under --fatal-warnings.
        riscvEmbedded = pkgs.pkgsCross.riscv64-embedded;
        bindNowBareMetal = mkShellCheck {
          name = "bind-now-baremetal";
          variant = variants.default;
          shell.toolchains.default = flazel.lib.cc.mkConfig {
            inherit pkgs;
            gcc = riscvEmbedded.buildPackages.gcc;
            target = {
              triple = riscvEmbedded.stdenv.hostPlatform.config;
              libc = null;
              libcName = "none";
              freestanding = true;
              binutils = riscvEmbedded.buildPackages.binutils;
            };
          };
          script = ''
            platform=--platforms=@local_config_cc_default//:platform
            link=$(bazel aquery $platform 'mnemonic("CppLink", //:baremetal)' --output=jsonproto \
              | jq -r '(.actions // [])[].arguments | join(" ")')
            echo "link: $link"
            grep -q -- ' -nostdlib' <<<"$link" || fail "no bare-metal link action"
            if grep -q -- '-z,now' <<<"$link"; then fail "the bare-metal link passes -z now"; fi
            bazel build $platform --linkopt=-Wl,--fatal-warnings //:baremetal \
              || fail "the bare-metal link warned or failed"
            machine=$(readelf -hW bazel-bin/baremetal | grep -o 'Machine:.*' || true)
            echo "baremetal: $machine"
            grep -q 'RISC-V' <<<"$machine" || fail "not a RISC-V executable"
          '';
        };

        # No native toolchain: no exec tools, reported in toolchain resolution
        # (the wording differs between Bazel versions).
        mkCrossOnly =
          variant:
          mkShellCheck {
            name = "cross-only";
            inherit variant;
            shell.toolchains.default = mingw64Cfg;
            script = ''
              # --keep_going because analysis can fail twice here: no exec
              # toolchain, and a select() that cannot resolve without one.
              # Bazel aborts at whichever surfaces first, so without it this
              # grep races and the check flakes.
              if bazel build --keep_going //:probe_exec 2>$TMPDIR/err; then
                fail "built an exec tool without a toolchain for the build machine"
              fi
              grep -m1 -E 'Unable to find a CC toolchain|No matching toolchains found' $TMPDIR/err || true
              grep -qE 'Unable to find a CC toolchain using toolchain resolution|No matching toolchains found for types' $TMPDIR/err \
                || { tail $TMPDIR/err; fail "no toolchain-resolution error"; }
              if grep -q 'cc_configure_extension' $TMPDIR/err; then
                fail "rules_cc's autodetected toolchain took part"
              fi
            '';
          };

        # A missing library fails naming toolchain and library, never borrowing
        # another's; an unconfigured query must still succeed.
        missingLibrary = mkShellCheck {
          name = "missing-library";
          variant = variants.default;
          shell.toolchains = selectionToolchains // {
            clang = flazel.lib.cc.mkConfig {
              inherit pkgs;
              toolchainName = "clang";
              compiler = "clang";
              clang = pkgs.clang;
            };
          };
          script = ''
            msg="CC toolchain 'clang' does not provide zlib; add it to that toolchain's nixpkgsLibs."
            if bazel query 'deps(//:probe)' >/dev/null 2>$TMPDIR/query.err; then
              echo "query deps(//:probe): ok"
            else
              grep -m1 'ERROR\|Error' $TMPDIR/query.err || true
              fail "unconfigured query failed"
            fi
            for cmd in "cquery deps(//:probe)" "build //:probe"; do
              if bazel $cmd --platforms=@local_config_cc_clang//:platform 2>$TMPDIR/err; then
                fail "$cmd: used a zlib that toolchain clang does not provide"
              fi
              echo "$cmd: $(grep -m1 -oF "$msg" $TMPDIR/err || true)"
              grep -qF "$msg" $TMPDIR/err || fail "$cmd: the error does not name the toolchain and the library"
            done
          '';
        };

        # Switching to another deps tree within one server, one whose recorded
        # host toolchain is flipped, re-runs the repo rules.
        mkMarkerFlip =
          variant:
          mkShellCheck {
            name = "marker-flip";
            inherit variant;
            shell.toolchains = selectionToolchains;
            script = ''
              kind() { bazel query --output=label_kind "@local_config_cc_$1//constraint:cc_toolchain" | cut -d' ' -f1; }
              pid=$(bazel info server_pid)
              before="$(kind default) $(kind clang)"
              tree=$(deps_tree)
              [ -d "$tree" ] || fail "the rc names no deps tree: $tree"
              cp -r "$tree" $TMPDIR/flipped-tree
              chmod u+w $TMPDIR/flipped-tree
              rm $TMPDIR/flipped-tree/cc_toolchains.json
              jq '.host = "clang"' "$tree/cc_toolchains.json" > $TMPDIR/flipped-tree/cc_toolchains.json
              rc=$(readlink .bazelrc.flazel)
              sed "s|^common --repo_env=FLAZEL_DEPS_DIR=.*|common --repo_env=FLAZEL_DEPS_DIR=$TMPDIR/flipped-tree|" "$rc" > "$rc.new"
              mv "$rc.new" "$rc"
              after="$(kind default) $(kind clang)"
              echo "default, clang: $before -> $after"
              [ "$(bazel info server_pid)" = "$pid" ] || fail "the server restarted"
              [ "$before" = "alias constraint_value" ] || fail "before the flip: $before"
              [ "$after" = "constraint_value alias" ] || fail "after the flip: $after"
            '';
          };

        # In the dev shell, a workspace whose .bazelrc lacks the import gets no
        # deps tree from the environment: the repository rule names the cause.
        noImport = mkShellCheck {
          name = "no-import";
          variant = variants.default;
          shell.toolchains.default = gccCfg;
          script = ''
            [ -d "$(deps_tree)" ] || fail "the rc names no deps tree"
            # The sandbox holds no ../.. for the local_path_override.
            static=$(sed -n 's/^import //p' "$(readlink .bazelrc.flazel)" | head -1)
            flazel=$(sed -n 's/^common --override_module=flazel=//p' "$static")
            [ -d "$flazel" ] || fail "the rc names no flazel source"
            sed -i '/^try-import %workspace%\/\.bazelrc\.flazel$/d' .bazelrc
            if grep -q bazelrc.flazel .bazelrc; then fail "the import is still in .bazelrc"; fi
            if bazel query --repository_cache="$HOME/.cache/flazel/repo-cache" --override_module=flazel="$flazel" \
              @local_config_cc_default//:all >/dev/null 2>$TMPDIR/err; then
              fail "the repository rule ran without the import"
            fi
            grep -m1 -F "FLAZEL_DEPS_DIR is not set" $TMPDIR/err \
              || { tail $TMPDIR/err; fail "no 'FLAZEL_DEPS_DIR is not set' error"; }
          '';
        };

        # PATH's tools come from the host, not the first toolchain by name.
        pathTools =
          let
            cross = pkgs.pkgsCross.mingwW64;
            windows = flazel.lib.cc.mkConfig {
              inherit pkgs;
              toolchainName = "a_windows";
              gcc = cross.buildPackages.gcc;
              target = {
                triple = cross.stdenv.hostPlatform.config;
                libc = cross.windows.mingw_w64;
                libcName = "mingw";
                threads = cross.windows.mcfgthreads;
              };
            };
            # As mkShell lists a package once it has spliced it.
            spliced = pkg: toString (builtins.head (pkgs.mkShell { packages = [ pkg ]; }).nativeBuildInputs);
            onPath =
              toolchains: cfg:
              let
                inputs =
                  map toString
                    (flazel.lib.cc.mkDevShell { inherit pkgs caches toolchains; }).nativeBuildInputs;
              in
              builtins.elem (spliced cfg.gcc) inputs && builtins.elem (spliced cfg.binutils) inputs;
            # The default can build for the build machine: it is the host.
            nativeDefault = onPath {
              a_windows = windows;
              default = gccCfg;
            } gccCfg;
            # A cross default: the only native toolchain is the host.
            crossDefault = onPath {
              default = mingw64Cfg;
              musl = selectionToolchains.musl;
            } selectionToolchains.musl;
          in
          pkgs.runCommand "flazel-cc-path-tools" { } (
            if nativeDefault && crossDefault then
              "touch $out"
            else
              ''
                echo "FAIL: host toolchain's gcc and binutils on PATH: native default ${pkgs.lib.boolToString nativeDefault}, cross default ${pkgs.lib.boolToString crossDefault}" >&2
                exit 1
              ''
          );

        # A shell without CC toolchains says so when a library is asked for.
        noToolchain = mkShellCheck {
          name = "no-toolchain";
          variant = variants.default;
          shell.toolchains = { };
          script = ''
            if bazel query @zlib//:zlib 2>$TMPDIR/err; then
              fail "resolved a library without a CC toolchain"
            fi
            grep -m1 'Error in fail' $TMPDIR/err || true
            grep -q 'This dev shell or build provides no CC toolchain' $TMPDIR/err \
              || fail "the error does not say the shell provides no CC toolchain"
          '';
        };

        # Several toolchains, no choice: an evaluation error, not an order pick.
        ambiguousShell =
          extra:
          flazel.lib.cc.mkDevShell (
            {
              inherit pkgs caches;
              toolchains = { inherit (selectionToolchains) clang musl; };
            }
            // extra
          );
        ambiguousDefault =
          let
            refused = !(builtins.tryEval (ambiguousShell { }).drvPath).success;
            chosen = (builtins.tryEval (ambiguousShell { defaultToolchain = "clang"; }).drvPath).success;
          in
          pkgs.runCommand "flazel-cc-ambiguous-default" { } (
            if refused && chosen then
              "touch $out"
            else
              ''
                echo "FAIL: ambiguous refused=${pkgs.lib.boolToString refused}, explicit accepted=${pkgs.lib.boolToString chosen}" >&2
                exit 1
              ''
          );

        # A GCC older than 13, whose libstdc++ has no libstdc++exp: an evaluation error.
        gccFloor =
          let
            accepts =
              gcc: (builtins.tryEval (flazel.lib.cc.mkConfig { inherit pkgs gcc; }).bazelNixDeps.drvPath).success;
            refused = !accepts (pkgs.gcc13 // { version = "12.5.0"; });
            accepted = accepts pkgs.gcc13;
          in
          pkgs.runCommand "flazel-cc-gcc-floor" { } (
            if refused && accepted then
              "touch $out"
            else
              ''
                echo "FAIL: GCC 12 refused=${pkgs.lib.boolToString refused}, GCC 13 accepted=${pkgs.lib.boolToString accepted}" >&2
                exit 1
              ''
          );

        # Each package's include path as the repository rule wrote it, and the two modules
        # it must refuse, each naming the module.
        pkgconfigRule = mkShellCheck {
          name = "pkgconfig-rule";
          variant = variants.default;
          shell.toolchains.default = gccCfg;
          script = ''
            bazel build //:pkgconfig_derived //:pkgconfig_plain //:pkgconfig_foreign || fail "a package with usable modules did not build"
            ext=$(bazel info output_base)/external
            includes() {
              local attrs
              attrs=$(find "$ext" -maxdepth 2 -path "*+$1_default/package_attrs.bzl" | head -1)
              [ -n "$attrs" ] || { echo "?"; return; }
              sed -n 's/^INCLUDES = //p' "$attrs"
            }
            expect() {
              local got
              got=$(includes "$1")
              echo "$1: $got"
              [ "$got" = "$2" ] || fail "$1: INCLUDES is $got, not $2"
            }
            expect pcprobe '["include", "include/pcprobe", "lib/pcprobe/include"]'
            expect pcprobe_plain '["include"]'
            expect pcprobe_foreign '["include", "include/pcprobe"]'
            refused() {
              if bazel build "$1" 2>$TMPDIR/err; then
                fail "$1 built"
              fi
              echo "$1: $(grep -m1 -oF "$2" $TMPDIR/err || true)"
              grep -qF "$2" $TMPDIR/err || fail "$1: the error does not say: $2"
            }
            refused //:pkgconfig_missing "pcprobe_missing ships no pkg-config module 'nosuch'"
            refused //:pkgconfig_only_foreign "pcprobe_only_foreign's pkg-config module 'pcprobe-only-foreign' names only -I directories outside the package"
            refused //:pkgconfig_unplaced "pcprobe_unplaced's pkg-config module 'pcprobe-unplaced' names -I directories inside the package but under neither include/ nor lib/"
            refused //:pkgconfig_unreadable "pkgconf cannot read pcprobe_unreadable's pkg-config module 'pcprobe-unreadable'"
          '';
        };

        # A host toolchain MODULE.bazel does not declare fails, naming it.
        undeclaredDefault = mkShellCheck {
          name = "undeclared-default";
          variant = variants.default;
          shell.toolchains.other = flazel.lib.cc.mkConfig {
            inherit pkgs;
            toolchainName = "other";
          };
          script = ''
            if bazel build //:probe 2>$TMPDIR/build.err; then
              fail "built without a declared host toolchain"
            fi
            grep -m1 ERROR $TMPDIR/build.err || true
            grep -q "local_config_cc_other" $TMPDIR/build.err || fail "the build error does not name the toolchain"
            if bazel query @zlib//:zlib 2>$TMPDIR/fetch.err; then
              fail "fetched a library without a declared host toolchain"
            fi
            grep -m1 ERROR $TMPDIR/fetch.err || true
            grep -qF 'nix_cc.toolchain(name = "other")' $TMPDIR/fetch.err \
              || fail "the fetch error does not name the undeclared host toolchain"
          '';
        };

        # The posix checks' control: with __STRICT_ANSI__, libc hides the
        # declarations they use.
        posixStrict = mkShellCheck {
          name = "posix-strict";
          variant = variants.default;
          shell.toolchains = selectionToolchains;
          script = ''
            for tc in ${pkgs.lib.concatStringsSep " " allSelection}; do
              if bazel build "--platforms=@local_config_cc_$tc//:platform" --conlyopt=-D__STRICT_ANSI__ //posix:posix 2>$TMPDIR/build.err; then
                fail "$tc: built //posix:posix with __STRICT_ANSI__"
              fi
              grep -m2 'error:' $TMPDIR/build.err || true
              # musl's GCC quotes names with typographic quotes.
              for f in setenv gmtime_r; do
                grep -q "\(implicit declaration of\|undeclared\) function [^ ]*$f[^a-z_ ]" $TMPDIR/build.err \
                  || fail "$tc: -D__STRICT_ANSI__ did not hide $f"
              done
            done
          '';
        };

        # C sources that set their own feature-test macros build as written: a
        # POSIX.1-2001 request leaves strlcpy to the program, and a bare
        # _DEFAULT_SOURCE is no redefinition. The control: -D_DEFAULT_SOURCE breaks both.
        featureMacros = mkShellCheck {
          name = "feature-macros";
          variant = variants.default;
          shell.toolchains = selectionToolchains;
          script = ''
            # $1 fails to build target $2 under -D_DEFAULT_SOURCE with an error matching $3.
            breaks() {
              if bazel build "--platforms=@local_config_cc_$1//:platform" --conlyopt=-D_DEFAULT_SOURCE "$2" 2>$TMPDIR/build.err; then
                fail "$1: built $2 with -D_DEFAULT_SOURCE"
              fi
              grep -m2 'error:' $TMPDIR/build.err || true
              grep -q "$3" $TMPDIR/build.err || fail "$1: -D_DEFAULT_SOURCE did not break $2 with $3"
            }
            for tc in ${pkgs.lib.concatStringsSep " " allSelection}; do
              bazel build "--platforms=@local_config_cc_$tc//:platform" //strict_ansi:posix_c_source //strict_ansi:default_source \
                || fail "$tc: could not build //strict_ansi:posix_c_source //strict_ansi:default_source"
              breaks $tc //strict_ansi:posix_c_source "static declaration of [^ ]*strlcpy[^ ]* follows non-static declaration"
              breaks $tc //strict_ansi:default_source "[^ ]*_DEFAULT_SOURCE[^ ]* \(macro \)\?redefined"
            done
          '';
        };

        # GCC keeps ISO C's floating-point semantics: no a*b+c contracted into
        # an FMA. The control: GNU C fuses it.
        fpContract = mkShellCheck {
          name = "fp-contract";
          variant = variants.default;
          shell.toolchains.default = gccCfg;
          script = ''
            # $1 (none or some) FMA instructions in what bazel builds with the
            # rest of the arguments.
            fuses() {
              local want=$1 n
              shift
              if ! bazel build "$@"; then
                fail "could not build $*"
                return
              fi
              n=$(bazel cquery "$@" --output=files 2>/dev/null \
                | xargs ${pkgs.binutils-unwrapped}/bin/objdump -d | grep -c vfmadd || true)
              echo "$n vfmadd: $*"
              if [ "$want" = none ] && [ "$n" != 0 ]; then fail "fused: $*"; fi
              if [ "$want" = some ] && [ "$n" = 0 ]; then fail "did not fuse: $*"; fi
            }
            fuses none //fp_contract:c
            fuses some --conlyopt=-std=gnu17 //fp_contract:c
          '';
        };

        # C compiles and C header parses, external repositories included, get
        # the C standard, -U__STRICT_ANSI__ and -fasm; C++ ones do not. With them
        # //strict_ansi:gnu_keywords builds, and -fno-asm, its control, breaks it.
        # The other control: with __STRICT_ANSI__, mingw-w64 hides M_PI from
        # //strict_ansi:m_pi.
        # platforms: toolchain names, compiled for by their platforms.
        # windows: whether every toolchain targets Windows.
        mkStrictAnsiCheck =
          {
            name,
            toolchains,
            platforms,
            windows,
          }:
          mkShellCheck {
            inherit name;
            variant = variants.default;
            shell.toolchains = toolchains;
            script = ''
              parse=(--features=parse_headers --process_headers_in_dependencies)
              # $1: with or without -std=c17 -U__STRICT_ANSI__ -fasm, on every
              # action of aquery expression $3 for toolchain $2.
              expect() {
                local want=$1 argv
                argv=$(bazel aquery "--platforms=@local_config_cc_$2//:platform" "''${parse[@]}" "$3" --output=jsonproto \
                  | jq -r '(.actions // [])[].arguments | join(" ")')
                [ -n "$argv" ] || { fail "$2: no action of $3"; return; }
                echo "$2 $3: $(grep -c -- ' -U__STRICT_ANSI__ -fasm ' <<<"$argv" || true) of $(wc -l <<<"$argv") compiles pass -U__STRICT_ANSI__ -fasm"
                if [ "$want" = with ]; then
                  if grep -v -q -- ' -std=c17 -U__STRICT_ANSI__ -fasm ' <<<"$argv"; then fail "$2: a compile of $3 lacks -std=c17 -U__STRICT_ANSI__ -fasm"; fi
                elif grep -q -e '__STRICT_ANSI__' -e ' -fasm ' <<<"$argv"; then
                  fail "$2: a compile of $3 passes __STRICT_ANSI__ or -fasm"
                fi
              }
              compiles() { echo "mnemonic(\"CppCompile\", $1)"; }
              # The external library's C compile and its header's parse as C++.
              posix_c="inputs('.*/posix\\.c', $(compiles @flazel-cc-test-dep//:posix))"
              posix_h="outputs('.*/posix\\.h\\.processed', $(compiles @flazel-cc-test-dep//:posix))"
              for tc in ${pkgs.lib.concatStringsSep " " platforms}; do
                expect with $tc "$(compiles //strict_ansi:m_pi)"
                expect with $tc "$posix_c"
                expect with $tc "$(compiles //clang_check:c_header)"
                expect without $tc "$(compiles //clang_check:base)"
                expect without $tc "$posix_h"
                expect without $tc "$(compiles //clang_check:self_contained)"
                bazel build "--platforms=@local_config_cc_$tc//:platform" //strict_ansi:gnu_keywords \
                  || fail "$tc: could not build //strict_ansi:gnu_keywords"
                if bazel build "--platforms=@local_config_cc_$tc//:platform" --conlyopt=-fno-asm //strict_ansi:gnu_keywords 2>$TMPDIR/build.err; then
                  fail "$tc: built //strict_ansi:gnu_keywords with -fno-asm"
                fi
                grep -m2 'error:' $TMPDIR/build.err || true
                grep -q "function [^ ]*typeof[^a-z_ ]" $TMPDIR/build.err || fail "$tc: -fno-asm did not turn typeof off"
                grep -q "[^a-z_]asm[^a-z_ ]* undeclared\|undeclared identifier [^ ]*asm[^a-z_ ]" $TMPDIR/build.err \
                  || fail "$tc: -fno-asm did not turn asm off"
              done
              ${pkgs.lib.optionalString windows ''
                if bazel build --platforms=@local_config_cc_default//:platform --conlyopt=-D__STRICT_ANSI__ //strict_ansi:m_pi 2>$TMPDIR/build.err; then
                  fail "built //strict_ansi:m_pi with __STRICT_ANSI__"
                fi
                grep -m2 'error:' $TMPDIR/build.err || true
                grep -q "'M_PI' undeclared" $TMPDIR/build.err || fail "-D__STRICT_ANSI__ did not hide M_PI"
              ''}
            '';
          };
        strictAnsi = mkStrictAnsiCheck {
          name = "strict-ansi";
          toolchains = selectionToolchains;
          platforms = allSelection;
          windows = false;
        };
        strictAnsiMingw64 = mkStrictAnsiCheck {
          name = "strict-ansi-mingw64";
          toolchains.default = mingw64Cfg;
          platforms = [ "default" ];
          windows = true;
        };
        strictAnsiMingw32 = mkStrictAnsiCheck {
          name = "strict-ansi-mingw32";
          toolchains.default = mingw32Cfg;
          platforms = [ "default" ];
          windows = true;
        };

        # x87 rounds t = a*b to double under ISO C's standard excess precision,
        # and keeps it in an 80-bit register under GNU C, the control.
        excessPrecisionMingw32 = mkShellCheck {
          name = "excess-precision-mingw32";
          variant = variants.default;
          shell.toolchains.default = mingw32Cfg;
          script = ''
            # $1: what the program prints when built with the rest of the arguments.
            prints() {
              local want=$1 got
              shift
              if ! bazel build --platforms=@local_config_cc_default//:platform -c opt "$@" //excess_precision:excess_precision; then
                fail "could not build $*"
                return
              fi
              got=$(${wineRunner} bazel-bin/excess_precision/excess_precision.exe | tr -d '\r')
              echo "prints $got: $*"
              [ "$got" = "$want" ] || fail "printed $got, want $want: $*"
            }
            prints 0x0p+0
            prints -0x1p-60 --conlyopt=-std=gnu17
          '';
        };

        # Windows targets' C++ compiles and C++ header parses get -D_GNU_SOURCE,
        # as Linux g++ predefines it; their C compiles and every Linux compile do
        # not. The control: without it, mingw-w64 hides M_PI from //m_pi:m_pi.
        # windows: whether every toolchain targets Windows.
        mkGnuSourceCheck =
          {
            name,
            toolchains,
            windows,
          }:
          let
            cxx = if windows then "with" else "without";
          in
          mkShellCheck {
            inherit name;
            variant = variants.default;
            shell.toolchains = toolchains;
            script = ''
              parse=(--features=parse_headers --process_headers_in_dependencies)
              # Each CppCompile of $2, built for platform $1's toolchain, as one line.
              compiles() {
                bazel aquery "--platforms=@local_config_cc_$1//:platform" "''${parse[@]}" "mnemonic(\"CppCompile\", $2)" --output=jsonproto \
                  | jq -r '(.actions // [])[].arguments | join(" ")'
              }
              # $1: with or without -D_GNU_SOURCE, on every CppCompile of $3 under $2.
              expect() {
                local want=$1 argv
                argv=$(compiles "$2" "$3")
                [ -n "$argv" ] || { fail "$2: no CppCompile of $3"; return; }
                echo "$2 $3: $(grep -c -- ' -D_GNU_SOURCE ' <<<"$argv" || true) of $(wc -l <<<"$argv") compiles pass -D_GNU_SOURCE"
                if [ "$want" = with ]; then
                  if grep -v -q -- ' -D_GNU_SOURCE ' <<<"$argv"; then fail "$2: a compile of $3 lacks -D_GNU_SOURCE"; fi
                elif grep -q -- '_GNU_SOURCE' <<<"$argv"; then
                  fail "$2: a compile of $3 passes _GNU_SOURCE"
                fi
              }
              for tc in ${pkgs.lib.concatStringsSep " " (builtins.attrNames toolchains)}; do
                expect ${cxx} $tc //m_pi:m_pi
                expect ${cxx} $tc //clang_check:self_contained
                expect without $tc //excess_precision:excess_precision
                expect without $tc //clang_check:c_header
              done
              ${pkgs.lib.optionalString windows ''
                if bazel build --platforms=@local_config_cc_default//:platform --cxxopt=-U_GNU_SOURCE //m_pi:m_pi 2>$TMPDIR/build.err; then
                  fail "built //m_pi:m_pi with -U_GNU_SOURCE"
                fi
                grep -m2 'error:' $TMPDIR/build.err || true
                grep -q "M_PI.*was not declared in this scope" $TMPDIR/build.err || fail "-U_GNU_SOURCE did not hide M_PI"
              ''}
            '';
          };
        gnuSource = mkGnuSourceCheck {
          name = "gnu-source";
          toolchains = selectionToolchains;
          windows = false;
        };
        gnuSourceMingw64 = mkGnuSourceCheck {
          name = "gnu-source-mingw64";
          toolchains.default = mingw64Cfg;
          windows = true;
        };
        gnuSourceMingw32 = mkGnuSourceCheck {
          name = "gnu-source-mingw32";
          toolchains.default = mingw32Cfg;
          windows = true;
        };

        # Under every toolchain, each case's actions (mnemonic CppCompile or
        # CppLink, under bazelFlags) of a C and a C++ binary pass every flag of
        # has and none of lacks.
        mkFlagsCheck =
          {
            name,
            toolchains,
            cases,
          }:
          mkShellCheck {
            inherit name;
            variant = variants.default;
            shell.toolchains = toolchains;
            script = ''
              # Every $1 action of $3, under toolchain $2 and the bazel flags after
              # $5, passes every flag in $4 and none in $5.
              expect() {
                local mnemonic=$1 tc=$2 target=$3 has=$4 lacks=$5 argv f
                shift 5
                argv=$(bazel aquery "--platforms=@local_config_cc_$tc//:platform" "$@" "mnemonic(\"$mnemonic\", $target)" --output=jsonproto \
                  | jq -r '(.actions // [])[].arguments | join(" ")')
                [ -n "$argv" ] || { fail "$tc $*: no $mnemonic of $target"; return; }
                for f in $has $lacks; do
                  echo "$tc $* $mnemonic $target: $(grep -c -E -- " $f( |$)" <<<"$argv" || true) of $(wc -l <<<"$argv") pass $f"
                done
                for f in $has; do
                  if grep -v -q -E -- " $f( |$)" <<<"$argv"; then fail "$tc $*: a $mnemonic of $target lacks $f"; fi
                done
                for f in $lacks; do
                  if grep -q -- " $f" <<<"$argv"; then fail "$tc $*: a $mnemonic of $target passes $f"; fi
                done
              }
              for tc in ${pkgs.lib.concatStringsSep " " (builtins.attrNames toolchains)}; do
                for target in //m_pi:m_pi //excess_precision:excess_precision; do
                  ${pkgs.lib.concatMapStrings (c: ''
                    expect ${c.mnemonic} $tc $target "${pkgs.lib.concatStringsSep " " c.has}" "${pkgs.lib.concatStringsSep " " c.lacks}" ${c.bazelFlags}
                  '') cases}
                done
              done
            '';
          };
        # Compiles and links alike, under bazelFlags.
        compilesAndLinks =
          bazelFlags:
          { has, lacks }:
          map
            (mnemonic: {
              inherit
                mnemonic
                bazelFlags
                has
                lacks
                ;
            })
            [
              "CppCompile"
              "CppLink"
            ];

        # Each mingw-w64 GCC toolchain's C and C++ compiles and links get its
        # stack alignment flag and not the other's; Linux ones, clang's among
        # them, get neither. stack-align-mingw* hold the behavioural controls.
        unalignedVectorMovesFlag = "-Wa,-muse-unaligned-vector-move";
        incomingStackBoundaryFlag = "-mincoming-stack-boundary=2";
        stackFlags = mkFlagsCheck {
          name = "stack-flags";
          toolchains = selectionToolchains;
          cases = compilesAndLinks "" {
            has = [ ];
            lacks = [
              unalignedVectorMovesFlag
              incomingStackBoundaryFlag
            ];
          };
        };
        stackFlagsMingw64 = mkFlagsCheck {
          name = "stack-flags-mingw64";
          toolchains.default = mingw64Cfg;
          cases = compilesAndLinks "" {
            has = [ unalignedVectorMovesFlag ];
            lacks = [ incomingStackBoundaryFlag ];
          };
        };
        stackFlagsMingw32 = mkFlagsCheck {
          name = "stack-flags-mingw32";
          toolchains.default = mingw32Cfg;
          cases = compilesAndLinks "" {
            has = [ incomingStackBoundaryFlag ];
            lacks = [ unalignedVectorMovesFlag ];
          };
        };

        # Both mingw-w64 GCC toolchains' C and C++ compiles and links get
        # -mbig-obj, LTO's compiles excepted; Linux ones never do.
        # big-objects-mingw* hold the behavioural controls.
        bigObjFlag = "-Wa,-mbig-obj";
        # gas's limit: binutils reads a COFF symbol's 16-bit section number as signed.
        classicCoffSections = 32767;
        ltoFlags = "-c opt --features=lto";
        bigObjectsFlags = mkFlagsCheck {
          name = "big-objects-flags";
          toolchains = selectionToolchains;
          cases =
            pkgs.lib.concatMap
              (
                flags:
                compilesAndLinks flags {
                  has = [ ];
                  lacks = [ bigObjFlag ];
                }
              )
              [
                ""
                ltoFlags
              ];
        };
        mkBigObjectsFlagsCheck =
          name: cfg:
          mkFlagsCheck {
            inherit name;
            toolchains.default = cfg;
            cases =
              compilesAndLinks "" {
                has = [ bigObjFlag ];
                lacks = [ ];
              }
              ++ [
                {
                  mnemonic = "CppCompile";
                  bazelFlags = ltoFlags;
                  has = [ ];
                  lacks = [ bigObjFlag ];
                }
                {
                  mnemonic = "CppLink";
                  bazelFlags = ltoFlags;
                  has = [ bigObjFlag ];
                  lacks = [ ];
                }
              ];
          };
        bigObjectsFlagsMingw64 = mkBigObjectsFlagsCheck "big-objects-flags-mingw64" mingw64Cfg;
        bigObjectsFlagsMingw32 = mkBigObjectsFlagsCheck "big-objects-flags-mingw32" mingw32Cfg;

        # //stack_align:<bin> under Wine, with and without the toolchain's stack
        # alignment feature, in each mode. With it, symbol's code matches the
        # regex fixed and the program runs; without it, symbol's code matches
        # broken and not fixed, and the program faults. Then <bin>_mixed, which
        # links //stack_align:report_opted_out, built without the feature, under
        # LTO: it is fixed, and relinked without the link's flag, it is what
        # `relinked` says. spread: null, or a function of report_opted_out that
        # the relinked binary must have fixed, and one built with no flag not.
        mkStackAlignCheck =
          {
            name,
            cfg,
            feature,
            flag,
            bin,
            symbol,
            fixed,
            broken,
            relinked,
            spread,
          }:
          mkShellCheck {
            inherit name;
            variant = variants.default;
            shell.toolchains.default = cfg;
            script = ''
              platform=--platforms=@local_config_cc_default//:platform
              objdump=${cfg.binutils}/bin/${cfg.target.triple}-objdump
              # The lines of function $3's code in exe $1 that match the regex $2.
              # GCC may have cloned it, as $3.constprop.0; absolute symbols do not count.
              code() {
                local sym
                sym=$($objdump -t "$1" | awk -v s="$3" '!/\(sec -1\)/ && !found && ($NF == s || index($NF, s ".") == 1) { print $NF; found = 1 }')
                [ -n "$sym" ] || return 0
                $objdump -d --no-show-raw-insn --disassemble="$sym" "$1" | grep -E -- "$2" || true
              }
              instructions='^[[:space:]]+[0-9a-f]+:'

              # $1: ok or fault, what exe $2 does under Wine.
              runs() {
                local out
                out=$(${wineRunner} "$2" | tr -d '\r' || true)
                grep -e 'flazel stack_align ok' -e '^no ' -e 'wrong sum' -e 'Unhandled exception' -e '^0x[0-9a-f]* .*: ' <<<"$out" || true
                if [ "$1" = ok ]; then
                  [ "$out" = "flazel stack_align ok" ]
                else
                  grep -q 'Unhandled exception: page fault' <<<"$out"
                fi
              }
              # $1: fixed or broken, what exe $2 must be; the rest names it.
              expect() {
                local want=$1 exe=$2 good bad
                shift 2
                [ -n "$(code "$exe" "$instructions" ${symbol})" ] || { fail "$*: no code for ${symbol}"; return; }
                good=$(code "$exe" '${fixed}' ${symbol})
                bad=$(code "$exe" '${broken}' ${symbol})
                echo "$*: ${symbol} matches fixed in:" "''${good:-nothing}"
                echo "$*: ${symbol} matches broken in:" "''${bad:-nothing}"
                echo "$*: Wine says:"
                if [ "$want" = fixed ]; then
                  [ -n "$good" ] || fail "$*: ${symbol} does not match fixed"
                  runs ok "$exe" || fail "$*: failed under Wine"
                else
                  [ -z "$good" ] || fail "$*: ${symbol} matches fixed"
                  [ -n "$bad" ] || fail "$*: ${symbol} does not match broken"
                  runs fault "$exe" || fail "$*: did not fault under Wine"
                fi
              }
              for mode in "-c fastbuild" "-c opt" "-c opt --features=lto"; do
                for want in fixed broken; do
                  # $mode is split on purpose.
                  flags=($platform $mode)
                  [ "$want" = fixed ] || flags+=(--features=-${feature})
                  if bazel build "''${flags[@]}" //stack_align:${bin}; then
                    cp -f bazel-bin/stack_align/${bin}.exe $TMPDIR/${bin}.exe
                    expect $want $TMPDIR/${bin}.exe ${bin} "''${flags[@]:1}"
                  else
                    fail "could not build //stack_align:${bin} ''${flags[*]}"
                  fi
                done
              done
              lto=($platform -c opt --features=lto)
              opted=$(bazel aquery "''${lto[@]}" 'mnemonic("CppCompile", //stack_align:report_opted_out)' --output=jsonproto \
                | jq -r '(.actions // [])[].arguments | join(" ")')
              [ -n "$opted" ] || fail "no CppCompile of //stack_align:report_opted_out"
              if grep -q -- ${flag} <<<"$opted"; then
                fail "//stack_align:report_opted_out compiles with ${flag}"
              fi
              if bazel build "''${lto[@]}" //stack_align:${bin}_mixed; then
                cp -f bazel-bin/stack_align/${bin}_mixed.exe $TMPDIR/${bin}_mixed.exe
                expect fixed $TMPDIR/${bin}_mixed.exe ${bin}_mixed "''${lto[@]:1}"
                if relink $TMPDIR/${bin}_mixed_relinked.exe ${flag} //stack_align:${bin}_mixed "''${lto[@]}"; then
                  expect ${relinked} $TMPDIR/${bin}_mixed_relinked.exe ${bin}_mixed "''${lto[@]:1}" linked without ${flag}
                  ${pkgs.lib.optionalString (spread != null) ''
                    # $1: with or without fixed in ${spread}'s code in exe $2; the rest names it.
                    spreads() {
                      local want=$1 exe=$2 good
                      shift 2
                      [ -n "$(code "$exe" "$instructions" ${spread})" ] || { fail "$*: no code for ${spread}"; return; }
                      good=$(code "$exe" '${fixed}' ${spread})
                      echo "$*: ${spread} matches fixed in:" "''${good:-nothing}"
                      if [ "$want" = with ]; then
                        [ -n "$good" ] || fail "$*: ${spread} does not match fixed"
                      else
                        [ -z "$good" ] || fail "$*: ${spread} matches fixed"
                      fi
                    }
                    spreads with $TMPDIR/${bin}_mixed_relinked.exe ${bin}_mixed "''${lto[@]:1}" linked without ${flag}
                    if bazel build "''${lto[@]}" --features=-${feature} //stack_align:${bin}; then
                      cp -f bazel-bin/stack_align/${bin}.exe $TMPDIR/${bin}_none.exe
                      spreads without $TMPDIR/${bin}_none.exe ${bin} "''${lto[@]:1}" --features=-${feature}
                    else
                      fail "could not build //stack_align:${bin} without ${feature}"
                    fi
                  ''}
                else
                  cat $TMPDIR/link.err
                  fail "could not relink //stack_align:${bin}_mixed"
                fi
              else
                fail "could not build //stack_align:${bin}_mixed ''${lto[*]}"
              fi
            '';
          };
        # Under LTO avx_mixed's compiles disagree on the -Wa, which GCC then drops;
        # the link's own keeps doubled_sum fixed, and without it, it is broken.
        stackAlignMingw64 = mkStackAlignCheck {
          name = "stack-align-mingw64";
          cfg = mingw64Cfg;
          feature = "unaligned_vector_moves";
          flag = unalignedVectorMovesFlag;
          bin = "avx";
          symbol = "_Z11doubled_sumPKi";
          fixed = ''vmovdqu[[:space:]]+%ymm[0-9]+,[^ ]*\(%r[bs]p\)'';
          broken = ''vmovdqa[[:space:]]+%ymm[0-9]+,[^ ]*\(%r[bs]p\)'';
          relinked = "broken";
          spread = null;
        };
        # Under LTO one object passing the flag applies it to the whole program:
        # relinked without the link's, sse_mixed stays fixed, and so does report
        # from report_opted_out.
        stackAlignMingw32 = mkStackAlignCheck {
          name = "stack-align-mingw32";
          cfg = mingw32Cfg;
          feature = "assume_4_byte_aligned_stack";
          bin = "sse";
          flag = incomingStackBoundaryFlag;
          symbol = "__Z5spillPKi";
          fixed = ''and[[:space:]]+\$0xfffffff0,%esp'';
          broken = ''movaps[[:space:]]+%xmm[0-9]+,[^ ]*\(%e[bs]p\)'';
          relinked = "fixed";
          spread = "__Z6reportPKc";
        };

        # //big_objects under Wine: each object of big has more sections than
        # classic COFF holds, so without big_objects it does not build, and with
        # it, it runs, in each mode; so does big_mixed, which links a classic
        # object, big_lto, whose link alone passes the flag, and with functions,
        # big_functions, which unwinds through unwind data past the classic
        # count. format: the object file format's CPU part, as objdump names it.
        mkBigObjectsCheck =
          {
            name,
            cfg,
            format,
            functions,
          }:
          mkShellCheck {
            inherit name;
            variant = variants.default;
            shell.toolchains.default = cfg;
            script = ''
              platform=--platforms=@local_config_cc_default//:platform
              objdump=${cfg.binutils}/bin/${cfg.target.triple}-objdump
              # Object $2 is in format $1 (pe or pe-bigobj); bigobj ones have
              # more sections than classic COFF holds.
              object() {
                local want=$1-${format} got count
                got=$($objdump -h "$2" | grep -m1 -o 'file format [^ ]*' || true)
                count=$($objdump -h "$2" | grep -c '^ *[0-9]\+ ' || true)
                echo "$2: $got, $count sections"
                [ "$got" = "file format $want" ] || fail "$2 is not $want"
                [ "$1" = pe ] || [ "$count" -gt ${toString classicCoffSections} ] || fail "$2 has $count sections only"
              }
              # //big_objects:$1, under the bazel flags after it, runs under Wine.
              runs() {
                local bin=$1 out
                shift
                if ! bazel build $platform "$@" //big_objects:$bin; then
                  fail "could not build //big_objects:$bin $*"
                  return
                fi
                cp -f bazel-bin/big_objects/$bin.exe $TMPDIR/$bin.exe
                out=$(${wineRunner} $TMPDIR/$bin.exe | tr -d '\r' || true)
                echo "$bin $*: Wine says: $out"
                [ "$out" = "flazel big_objects ok" ] || fail "$bin $*: failed under Wine"
              }
              # //big_objects:$1, under the bazel flags after $2, fails with a
              # line matching the extended regex $2.
              refuses() {
                local bin=$1 says=$2
                shift 2
                if bazel build $platform "$@" //big_objects:$bin 2>$TMPDIR/build.err; then
                  fail "built //big_objects:$bin $*"
                elif grep -m1 -E -- "$says" $TMPDIR/build.err; then
                  echo "$bin $*: refused"
                else
                  cat $TMPDIR/build.err
                  fail "$bin $*: failed without saying $says"
                fi
              }
              for mode in fastbuild opt; do
                runs big -c $mode
                object pe-bigobj bazel-bin/big_objects/_objs/big/big.o
                refuses big 'too many sections' -c $mode --features=-big_objects
              done
              runs big_mixed -c fastbuild
              object pe-bigobj bazel-bin/big_objects/_objs/big_mixed/big.o
              object pe bazel-bin/big_objects/_objs/report_classic/report.o
              lto=(-c opt --features=lto)
              runs big_lto "''${lto[@]}"
              refuses big_lto 'too many sections' "''${lto[@]}" --features=-big_objects
              # Why LTO's compiles go without: the linker's plugin cannot read bigobj IR.
              refuses big_lto 'ld(\.bfd)?: .*plugin needed to handle lto object' "''${lto[@]}" --copt=${bigObjFlag}
              # Why big_lto has no COMDATs: ld refuses an IR object with too many.
              refuses big '\(symbol from plugin\): too many sections' "''${lto[@]}"
              ${pkgs.lib.optionalString functions ''
                for mode in fastbuild opt; do
                  runs big_functions -c $mode
                  obj=bazel-bin/big_objects/_objs/big_functions/big_functions.o
                  object pe-bigobj $obj
                  last=$($objdump -h $obj | awk '$2 ~ /^\.pdata/ && $1 + 0 > last { last = $1 + 0 } END { print last + 0 }')
                  echo "$obj: last .pdata is section $last"
                  [ "$last" -gt ${toString classicCoffSections} ] || fail "$obj: no .pdata past the classic count"
                  refuses big_functions 'too many sections' -c $mode --features=-big_objects
                done
              ''}
            '';
          };
        bigObjectsMingw64 = mkBigObjectsCheck {
          name = "big-objects-mingw64";
          cfg = mingw64Cfg;
          format = "x86-64";
          functions = true;
        };
        bigObjectsMingw32 = mkBigObjectsCheck {
          name = "big-objects-mingw32";
          cfg = mingw32Cfg;
          format = "i386";
          functions = false;
        };

        # Both compiler flags report the toolchain's compiler identity, and a
        # config_setting on Windows and mingw-gcc (BCR openssl's windows_mingw)
        # matches only where they say mingw-gcc.
        # expected: toolchain name -> "<identity> <branch the select takes>".
        mkCompilerIdCheck =
          {
            name,
            toolchains,
            expected,
          }:
          mkShellCheck {
            inherit name;
            variant = variants.default;
            shell.toolchains = toolchains;
            script = ''
              expect() {
                local tc=$1 id=$2 branch=$3 flags got
                bazel build "--platforms=@local_config_cc_$tc//:platform" //compiler_id:flags //compiler_id:branch \
                  || { fail "$tc: could not build //compiler_id"; return; }
                flags=$(cat bazel-bin/compiler_id/flags.txt)
                got=$(cat bazel-bin/compiler_id/branch.txt)
                echo "$tc: compiler flags $flags, branch $got"
                [ "$flags" = "$id $id" ] || fail "$tc: compiler flags $flags, want $id $id"
                [ "$got" = "$branch" ] || fail "$tc: branch $got, want $branch"
              }
              ${pkgs.lib.concatStrings (pkgs.lib.mapAttrsToList (tc: want: "expect ${tc} ${want}\n") expected)}
            '';
          };
        compilerId = mkCompilerIdCheck {
          name = "compiler-id";
          toolchains = selectionToolchains;
          expected = {
            default = "gcc default";
            clang = "clang default";
            musl = "gcc default";
          };
        };
        compilerIdMingw64 = mkCompilerIdCheck {
          name = "compiler-id-mingw64";
          toolchains.default = mingw64Cfg;
          expected.default = "mingw-gcc windows_mingw";
        };
        compilerIdMingw32 = mkCompilerIdCheck {
          name = "compiler-id-mingw32";
          toolchains.default = mingw32Cfg;
          expected.default = "mingw-gcc windows_mingw";
        };
        # A hosted Linux cross toolchain, run under qemu-user.
        aarch64 = pkgs.pkgsCross.aarch64-multiplatform;
        aarch64Args = {
          inherit pkgs;
          gcc = aarch64.buildPackages.gcc;
          target = {
            triple = aarch64.stdenv.hostPlatform.config;
            libc = aarch64.stdenv.cc.libc;
            libcName = "glibc";
            binutils = aarch64.buildPackages.binutils;
          };
        };
        aarch64Cfg = flazel.lib.cc.mkConfig aarch64Args;

        # The libstdc++ toolchains: a stacktrace-<family> and a stdcxxexp-<family>
        # check each. runner runs a cross toolchain's executables, also on hosts
        # without binfmt, where nothing else would. What a Windows
        # trace holds: README.md, Windows. args are the toolchain's mkConfig arguments.
        stdcxxexpFamilies = builtins.mapAttrs (_: f: f // { cfg = flazel.lib.cc.mkConfig f.args; }) {
          gcc = {
            args = gccArgs;
            windows = false;
            runner = "";
          };
          clang = {
            args = clangArgs;
            windows = false;
            runner = "";
          };
          musl = {
            args = staticArgs;
            windows = false;
            runner = "";
          };
          aarch64 = {
            args = aarch64Args;
            windows = false;
            runner = "${pkgs.qemu-user}/bin/qemu-aarch64";
          };
          mingw64 = {
            args = mkMingwArgs pkgs.pkgsCross.mingwW64;
            windows = true;
            runner = "${wineRunner}";
          };
          mingw32 = {
            args = mkMingwArgs pkgs.pkgsCross.mingw32;
            windows = true;
            runner = "${wineRunner}";
          };
        };

        # The control of stacktrace-<family> and println-mingw*: a link without
        # -lstdc++exp leaves <stacktrace> (and <print>'s Windows console output)
        # undefined, and gives a C program and a C++ one using neither the same binary.
        mkStdcxxexpCheck =
          { name, family }:
          let
            inherit (stdcxxexpFamilies.${family}) cfg windows;
            exe = if windows then ".exe" else "";
          in
          mkShellCheck {
            inherit name;
            variant = variants.default;
            shell.toolchains.default = cfg;
            script = ''
              platform=--platforms=@local_config_cc_default//:platform
              # Each C++ target with the symbol its link without -lstdc++exp leaves undefined.
              needs=(//stacktrace:stacktrace 'std::__stacktrace_impl::_S_current'
                //stacktrace:size 'std::__stacktrace_impl::_S_current'
                ${pkgs.lib.optionalString windows "//println:println 'std::__open_terminal'"})
              same=(//excess_precision:excess_precision //hello:hello)
              targets=("''${same[@]}")
              for ((i = 0; i < ''${#needs[@]}; i += 2)); do targets+=("''${needs[i]}"); done
              bazel build $platform "''${targets[@]}" || fail "could not build ''${targets[*]}"
              for ((i = 0; i < ''${#needs[@]}; i += 2)); do
                t=''${needs[i]} sym=''${needs[i + 1]}
                if relink $TMPDIR/needs${exe} -lstdc++exp $t $platform; then
                  fail "linked $t without -lstdc++exp"
                fi
                # bfd's and lld's wording.
                grep -E -o 'undefined (reference to|symbol:) .*' $TMPDIR/link.err | sort -u || true
                grep -q -F -e "undefined reference to \`$sym" -e "undefined symbol: $sym" $TMPDIR/link.err \
                  || fail "$sym resolved without -lstdc++exp"
              done
              for t in "''${same[@]}"; do
                relink $TMPDIR/with${exe} "" $t $platform || { cat $TMPDIR/link.err; fail "could not relink $t"; }
                relink $TMPDIR/without${exe} -lstdc++exp $t $platform \
                  || { cat $TMPDIR/link.err; fail "could not link $t without -lstdc++exp"; }
                cmp $TMPDIR/with${exe} $TMPDIR/without${exe} \
                  && echo "$t: same binary without -lstdc++exp" \
                  || fail "-lstdc++exp changes the binary $t"
              done
            '';
          };

        stdcxxexpChecks = pkgs.lib.concatMapAttrs (family: f: {
          # C++23 <stacktrace>.
          "stacktrace-${family}" = mkCcCheck {
            name = "flazel-cc-stacktrace-${family}";
            inherit (f) cfg;
            pkg = "stacktrace";
            bin = "stacktrace";
            expect = "flazel stacktrace ok";
            runTest = false;
            inherit (f) runner;
            exe = if f.windows then ".exe" else "";
            bazelFlags = "--platforms=@local_config_cc_default//:platform";
          };
          "stdcxxexp-${family}" = mkStdcxxexpCheck {
            name = "stdcxxexp-${family}";
            inherit family;
          };
        }) stdcxxexpFamilies;

        # C11 <stdatomic.h> in C, from the compiler rather than libstdc++, whose
        # headers only C++ compiles and header parses search, ahead of libc's.
        stdatomicChecks = pkgs.lib.mapAttrs' (
          family: f:
          let
            exe = if f.windows then ".exe" else "";
          in
          pkgs.lib.nameValuePair "stdatomic-${family}" (mkShellCheck {
            name = "stdatomic-${family}";
            variant = variants.default;
            shell.toolchains.default = f.cfg;
            script = ''
              platform=--platforms=@local_config_cc_default//:platform
              parse=(--features=parse_headers --process_headers_in_dependencies)
              # The CppCompile command lines of $1 matching the regex $2, under the flags after them.
              argv() {
                local target=$1 match=$2
                shift 2
                bazel aquery $platform "$@" "mnemonic(\"CppCompile\", $target)" --output=jsonproto \
                  | jq -r '(.actions // [])[].arguments | join(" ")' | { grep -E -- "$match" || true; }
              }
              # $1: with or without libstdc++'s headers, on the $3 actions of $2; the rest are flags.
              expect() {
                local want=$1 target=$2 what=$3 lines
                shift 3
                lines=$(argv $target "$@")
                [ -n "$lines" ] || { fail "no $what of $target"; return; }
                echo "$target: $(grep -c -- '/include/c++/' <<<"$lines" || true) of $(wc -l <<<"$lines") $what actions search libstdc++"
                if [ "$want" = with ]; then
                  if grep -v -q -- '/include/c++/' <<<"$lines"; then fail "a $what of $target does not search libstdc++"; fi
                elif grep -q -- '/include/c++/' <<<"$lines"; then
                  fail "a $what of $target searches libstdc++"
                fi
              }
              expect without //stdatomic:c_test compile ' -c '
              expect with //stdatomic:cxx_test compile ' -c '
              expect without //stdatomic:c_header 'header parse' ' -fsyntax-only' "''${parse[@]}"
              expect with //stdatomic:cxx_header 'header parse' ' -fsyntax-only' "''${parse[@]}"
              bazel build $platform "''${parse[@]}" //stdatomic:c_header //stdatomic:cxx_header \
                || fail "could not parse //stdatomic's headers"
              for lang in c c++; do
                t=''${lang/++/xx}_test
                if bazel build $platform //stdatomic:$t; then
                  got=$(${f.runner} ./bazel-bin/stdatomic/$t${exe} | tr -d '\r') || fail "$t failed"
                  echo "$t: $got"
                  [ "$got" = "flazel stdatomic $lang ok" ] || fail "$t printed $got"
                else
                  fail "could not build //stdatomic:$t"
                fi
              done
            '';
          })
        ) stdcxxexpFamilies;

        # One relocationModel's compiles, executables and shared libraries, exec tools
        # included. //pie:pie and //pie:pde each compile under one model only, so each
        # model is the others' control.
        mkRelocationCheck =
          {
            name,
            family,
            variant,
            model,
          }:
          let
            f = stdcxxexpFamilies.${family};
            exe = if f.windows then ".exe" else "";
            pic = model == "pic";
            shared = pic && family != "musl";
            picObjects = pic && !f.windows;
            # The model's flags on ELF, which "pic" expresses through -fPIC.
            modelFlags =
              {
                pie = {
                  compile = "-fPIE";
                  link = if f.args.static or false then "-static-pie" else "-pie";
                };
                pde = {
                  compile = "-fno-pie";
                  link = "-no-pie";
                };
              }
              .${model} or null;
            explicitModel = !pic && !f.windows;
            # A toolchain whose executables run here also builds the exec tools; a
            # cross one cannot (cross-only).
            buildsExecTools = f.runner == "";
          in
          mkShellCheck {
            inherit name variant;
            shell.toolchains.default = flazel.lib.cc.mkConfig (f.args // { relocationModel = model; });
            script = ''
              p=(--platforms=@local_config_cc_default//:platform)
              # Arguments of the actions with mnemonic $1 of $2 under the bazel flags
              # after them, one action per line.
              actions_of() {
                local mnemonic=$1 target=$2
                shift 2
                bazel aquery "''${p[@]}" "$@" "mnemonic(\"$mnemonic\", $target)" --output=jsonproto \
                  | jq -r '(.actions // [])[].arguments | join(" ")'
              }
              all=
              for mode in opt fastbuild; do
                compiles=$(actions_of CppCompile //hello:greeting -c $mode)
                count=$(grep -c . <<<"$compiles" || true)
                objects=$(grep -o -- ' -o [^ ]*' <<<"$compiles" | sed 's/^ -o //' | tr '\n' ' ')
                echo "//hello:greeting under -c $mode: $count compiles, to $objects"
                [ "$count" = 1 ] || fail "-c $mode compiles greeting.cc $count times"
                ${
                  if picObjects then
                    ''
                      case $objects in */greeting.pic.o\ ) ;; *) fail "-c $mode: greeting.cc does not compile to a PIC object" ;; esac
                    ''
                  else if f.windows then
                    ''
                      case $objects in *.pic.*) fail "-c $mode: a Windows compile writes a PIC object" ;; esac
                    ''
                  else
                    ''
                      case $objects in */greeting.o\ ) ;; *) fail "-c $mode: greeting.cc does not compile to greeting.o" ;; esac
                    ''
                }
                c_compiles=$(actions_of CppCompile //stdatomic:c_test -c $mode)
                c_count=$(grep -c -- ' -c stdatomic/c_test\.c ' <<<"$c_compiles" || true)
                [ "$c_count" = 1 ] || fail "-c $mode has $c_count compiles of c_test.c, want 1"
                all+=$compiles$'\n'$c_compiles$'\n'
              done
              ${pkgs.lib.optionalString buildsExecTools ''
                # Exec-configuration compiles of //hello:hello, built as a tool.
                exec_compiles=$(bazel aquery "''${p[@]}" 'mnemonic("CppCompile", deps(//:hello_exec))' --output=jsonproto \
                  | jq -r '[(.configuration // [])[] | select(.mnemonic | test("-exec")) | .id] as $exec
                    | (.actions // [])[] | select(.configurationId as $c | $exec | index($c)) | .arguments | join(" ")')
                exec_count=$(grep -c -E -- ' -c hello/(greeting|main)\.cc ' <<<"$exec_compiles" || true)
                echo "//:hello_exec: $exec_count exec-configuration compiles of //hello:hello"
                [ "$exec_count" = 2 ] || fail "$exec_count exec-configuration compiles of //hello:hello, want 2"
                all+=$exec_compiles$'\n'
                if bazel build "''${p[@]}" //:hello_exec; then
                  got=$(cat bazel-bin/hello_exec.txt)
                  [ "$got" = "flazel cc ok" ] || fail "the exec tool printed $got"
                else
                  fail "could not build //:hello_exec"
                fi
              ''}
              ${pkgs.lib.optionalString explicitModel ''
                # Preprocessed assembly takes the model too.
                asm=$(actions_of CppCompile //embed:c_part | grep -- ' -c embed/asm_marker\.S ' || true)
                [ -n "$asm" ] || fail "no compile of embed/asm_marker.S"
                all+=$asm$'\n'
                bazel build "''${p[@]}" //embed:c_part || fail "could not build //embed:c_part"
              ''}
              # Every compile, exec tools' included, runs the checked tool; the link the raw compiler.
              compile_tools=$(grep -o '^[^ ]*' <<<"$all" | sort -u)
              link_tools=$(actions_of CppLink //hello:hello -c opt | grep -o '^[^ ]*' | sort -u)
              echo "compile tool: $compile_tools; link tool: $link_tools"
              [[ $compile_tools != *$'\n'* && $compile_tools == */bin/gcc_checked ]] \
                || fail "compiles run $compile_tools, not bin/gcc_checked alone"
              [[ $link_tools != *$'\n'* && $link_tools == */bin/gcc ]] || fail "the link runs $link_tools, not bin/gcc alone"
              for flag in -fPIC -fno-semantic-interposition; do
                ${
                  if picObjects then
                    ''
                      if grep . <<<"$all" | grep -v -q -- " $flag "; then fail "a C or C++ compile lacks $flag"; fi
                    ''
                  else
                    ''
                      if grep -q -- " $flag " <<<"$all"; then fail "a C or C++ compile passes $flag"; fi
                    ''
                }
              done
              ${
                if explicitModel then
                  ''
                    if grep . <<<"$all" | grep -v -q -- " ${modelFlags.compile} "; then fail "a compile lacks ${modelFlags.compile}"; fi
                    # A trailing space, so the last argument matches " flag " too.
                    links=$(actions_of CppLink //hello:hello -c opt | sed 's/$/ /')
                    [ -n "$links" ] || fail "no link of //hello:hello"
                    if grep -v -q -- " ${modelFlags.link} " <<<"$links"; then fail "the link of //hello:hello lacks ${modelFlags.link}"; fi
                    ${pkgs.lib.optionalString (model == "pie" && (f.args.static or false)) ''
                      for flag in -static -pie; do
                        if grep -q -- " $flag " <<<"$links"; then fail "the static-pie link of //hello:hello passes $flag"; fi
                      done
                    ''}
                  ''
                else if f.windows && !pic then
                  ''
                    for flag in -fPIE -fno-pie; do
                      if grep -q -- " $flag " <<<"$all"; then fail "a Windows compile passes $flag"; fi
                    done
                  ''
                else
                  ""
              }
              ${pkgs.lib.optionalString (f.args.static or false) ''
                # fully_static_link adds nothing to a static toolchain's own -static or -static-pie.
                fs_links=$(actions_of CppLink //static_link:fully_static | sed 's/$/ /')
                [ -n "$fs_links" ] || fail "no link of //static_link:fully_static"
                statics=$(grep -o -- ' -static ' <<<"$fs_links" | grep -c . || true)
                echo "//static_link:fully_static links with $statics -static"
                [ "$statics" = ${if model == "pie" then "0" else "1"} ] \
                  || fail "fully_static_link changes the link's -static count to $statics"
              ''}
              ${pkgs.lib.optionalString (!f.windows) ''
                # $1 compiles only where its #error, $3, does not fire; $2: built or refused.
                probe() {
                  if bazel build "''${p[@]}" "$1" 2>$TMPDIR/probe.err; then
                    [ "$2" = built ] && echo "$1 compiles under ${model}" || fail "$1 compiled under ${model}"
                  elif grep -q -- "$3" $TMPDIR/probe.err; then
                    [ "$2" = refused ] && echo "$1 refused under ${model}" \
                      || { cat $TMPDIR/probe.err >&2; fail "$1 did not compile under ${model}"; }
                  else
                    cat $TMPDIR/probe.err >&2
                    fail "$1 failed for another reason"
                  fi
                }
                probe //pie:pie ${if model == "pie" then "built" else "refused"} 'flazel: not compiled as PIE'
                probe //pie:pde ${if model == "pde" then "built" else "refused"} 'flazel: not compiled as PDE'
              ''}
              if bazel build "''${p[@]}" -c opt //hello:hello; then
                got=$(${f.runner} ./bazel-bin/hello/hello${exe} | tr -d '\r') || fail "hello failed"
                echo "hello: $got"
                [ "$got" = "flazel cc ok" ] || fail "hello printed $got"
              else
                fail "could not build //hello:hello under -c opt"
              fi
              ${pkgs.lib.optionalString explicitModel ''
                kind=$(${pkgs.file}/bin/file -L -b bazel-bin/hello/hello)
                echo "hello is: $kind"
                ${
                  if model == "pie" then
                    ''
                      case $kind in *"LSB pie executable"*) ;; *) fail "hello is not a pie executable" ;; esac
                      ${pkgs.lib.optionalString (f.args.static or false) ''
                        case $kind in *"static-pie linked"*) ;; *) fail "hello is not static-pie linked" ;; esac
                      ''}
                    ''
                  else
                    ''
                      case $kind in *"LSB executable"*) ;; *) fail "hello is not a position-dependent executable" ;; esac
                    ''
                }
              ''}
              ${pkgs.lib.optionalString shared ''
                if bazel build "''${p[@]}" -c opt //shared:shared; then
                  got=$(${f.runner} ./bazel-bin/shared/shared${exe} | tr -d '\r') || fail "shared failed"
                  echo "shared: $got"
                  [ "$got" = "flazel cc ok" ] || fail "shared printed $got"
                else
                  fail "could not build //shared:shared under -c opt"
                fi
                bazel build "''${p[@]}" -c opt //shared:libprinter_linkshared.so \
                  || fail "could not build //shared:libprinter_linkshared.so under -c opt"
              ''}
              ${pkgs.lib.optionalString (!pic) ''
                bazel build "''${p[@]}" -c opt //hello:greeting || fail "could not build the archive of //hello:greeting"
                for target in //shared:shared //shared:libprinter_linkshared.so; do
                  if bazel build "''${p[@]}" -c opt $target 2>$TMPDIR/shared.err; then
                    fail "$target linked under ${model}"
                  elif refusal=$(grep -m1 'mkConfig sets relocationModel = "${model}"' $TMPDIR/shared.err); then
                    echo "$target refused: $refusal"
                  else
                    cat $TMPDIR/shared.err >&2
                    fail "under ${model}, $target failed without naming the model"
                  fi
                done
                if bazel build "''${p[@]}" --force_pic //hello:greeting 2>$TMPDIR/force_pic.err; then
                  fail "--force_pic built //hello:greeting under ${model}"
                elif refusal=$(grep -m1 'PIC compilation is requested but the toolchain does not support it' $TMPDIR/force_pic.err); then
                  echo "--force_pic refused: $refusal"
                else
                  cat $TMPDIR/force_pic.err >&2
                  fail "under ${model}, --force_pic failed for another reason"
                fi
              ''}
            '';
          };
        relocationCheck =
          model: family:
          pkgs.lib.nameValuePair "${model}-${family}" (mkRelocationCheck {
            name = "${model}-${family}";
            inherit family model;
            variant = variants.default;
          });
        relocationChecks = builtins.listToAttrs (
          map (relocationCheck "pic") (builtins.attrNames stdcxxexpFamilies)
          ++ map (relocationCheck "pie") (builtins.attrNames stdcxxexpFamilies)
          ++ map (relocationCheck "pde") [
            "gcc"
            "clang"
            "musl"
            "aarch64"
          ]
        );

        # Which relocationModel values mkConfig refuses, each beside an accepted
        # control on the same arguments. Mach-O is evaluated through the resolved
        # relocationModel only, so nothing is built for it.
        relocationModelEval =
          let
            accepts =
              args: model:
              (builtins.tryEval
                (flazel.lib.cc.mkConfig (args // { relocationModel = model; })).bazelNixDeps.drvPath
              ).success;
            machoArgs = {
              inherit pkgs;
              target.triple = "aarch64-apple-darwin";
            };
            machoAccepts =
              model:
              (builtins.tryEval
                (flazel.lib.cc.mkConfig (machoArgs // { relocationModel = model; })).relocationModel
              ).success;
          in
          assert !accepts freestandingArgs "pie";
          assert accepts freestandingArgs "pde";
          assert accepts staticArgs "pie";
          assert !machoAccepts "pde";
          assert machoAccepts "pie";
          assert machoAccepts "pic";
          assert !accepts clangArgs null;
          assert !accepts clangArgs "pdx";
          assert accepts clangArgs "pic";
          pkgs.runCommand "flazel-cc-relocation-model-eval" { } "echo ok > $out";

        # Under every model on ELF, analysis refuses a driver -static, --static or
        # -static-pie in target.<option> (linkFlags or linkLibs), as parsed tokens, and
        # accepts the flags that only look alike; refused is the flag the message names,
        # or null. Analysis only: the option replaces flazel's own list, so these could not link.
        mkStaticLinkFlagsCheck =
          {
            name,
            model,
            option,
            flags,
            refused,
          }:
          mkShellCheck {
            inherit name;
            variant = variants.default;
            shell.toolchains.default = flazel.lib.cc.mkConfig {
              inherit pkgs;
              relocationModel = model;
              target.${option} = flags;
            };
            script = ''
              aquery() {
                bazel aquery 'mnemonic("CppLink", //hello:hello)' --output=jsonproto >/dev/null 2>$TMPDIR/aquery.err
              }
              ${
                if refused == null then
                  ''
                    if aquery; then echo "accepted: "${pkgs.lib.escapeShellArg flags}; else cat $TMPDIR/aquery.err >&2; fail ${pkgs.lib.escapeShellArg flags}" was refused"; fi
                  ''
                else
                  ''
                    if aquery; then
                      fail ${pkgs.lib.escapeShellArg flags}" was accepted under ${model}"
                    elif refusal=$(grep -m1 -- 'flazel: target.${option} passes ${refused}:' $TMPDIR/aquery.err); then
                      echo "refused: $refusal"
                    else
                      cat $TMPDIR/aquery.err >&2
                      fail ${pkgs.lib.escapeShellArg flags}" failed for another reason"
                    fi
                  ''
              }
            '';
          };
        staticLinkFlagsChecks =
          pkgs.lib.mapAttrs'
            (
              case: c:
              pkgs.lib.nameValuePair "pie-link-flags-${case}" (
                mkStaticLinkFlagsCheck (
                  c
                  // {
                    name = "pie-link-flags-${case}";
                    model = "pie";
                    option = "linkFlags";
                  }
                )
              )
            )
            {
              dash-static = {
                flags = ''"-static",'';
                refused = "-static";
              };
              double-dash-static = {
                flags = ''"--static",'';
                refused = "--static";
              };
              single-quoted = {
                flags = "'-static',";
                refused = "-static";
              };
              # The second -Xlinker is the first one's argument, so -static is the driver's.
              xlinker-pair = {
                flags = ''"-Xlinker", "-Xlinker", "-static",'';
                refused = "-static";
              };
              # Ends in a comment with no newline after it, which must not swallow the
              # list's closing bracket.
              accepted = {
                flags = ''"-static-libgcc", "-static-libstdc++", "-Wl,-static", "-Xlinker", "-static", "-Xlinker", "-Xlinker", "-Xlinker", "-static", # comment'';
                refused = null;
              };
              static-pie = {
                flags = ''"-static-pie",'';
                refused = "-static-pie";
              };
            }
          //
            pkgs.lib.mapAttrs'
              (
                model: c:
                pkgs.lib.nameValuePair "${model}-link-flags-static-pie" (
                  mkStaticLinkFlagsCheck (
                    c
                    // {
                      name = "${model}-link-flags-static-pie";
                      inherit model;
                      option = "linkFlags";
                    }
                  )
                )
              )
              {
                pic = {
                  flags = ''"-static-pie",'';
                  refused = "-static-pie";
                };
                pde = {
                  flags = ''"-static-pie",'';
                  refused = "-static-pie";
                };
              }
          // {
            # The runtime libraries are the user's too, under the same rule.
            pie-link-libs-dash-static = mkStaticLinkFlagsCheck {
              name = "pie-link-libs-dash-static";
              model = "pie";
              option = "linkLibs";
              flags = ''"-static",'';
              refused = "-static";
            };
          };

        # From C++ and C, #embed finds a source file and a generated one by workspace
        # path through embed_dirs: the program runs, a .d names each relative to the
        # execroot, the assembly compile passes no --embed-dir and the header parse
        # does, clang warns -Wc23-extensions and GCC by default does not, and without
        # the feature an #embed fails.
        mkEmbedCheck =
          {
            name,
            family,
            variant,
          }:
          let
            f = stdcxxexpFamilies.${family};
            exe = if f.windows then ".exe" else "";
          in
          mkShellCheck {
            inherit name variant;
            shell.toolchains.default = f.cfg;
            script = ''
              p=(--platforms=@local_config_cc_default//:platform)
              if bazel build "''${p[@]}" //embed:embed 2>$TMPDIR/build.err; then
                got=$(${f.runner} ./bazel-bin/embed/embed${exe} | tr -d '\r') || fail "embed failed"
                echo "embed: $got"
                [ "$got" = "flazel embed ok" ] || fail "embed printed $got"
              else
                cat $TMPDIR/build.err >&2
                fail "could not build //embed:embed"
              fi
              deps=$(find "$(bazel info "''${p[@]}" output_path)" -path '*/bin/embed/_objs/*' -name '*.d' -exec cat {} +)
              grep -q -E '(^| )embed/source\.txt( |$)' <<<"$deps" || fail "no .d names embed/source.txt"
              grep -q -E '(^| )bazel-out/[^ ]+/bin/embed/generated\.bin( |$)' <<<"$deps" \
                || fail "no .d names bazel-out/.../embed/generated.bin"
              absolute=$(tr ' ' '\n' <<<"$deps" | grep '^/' | grep -v '^/nix/store/' || true)
              [ -z "$absolute" ] || fail "a .d names an absolute path: $absolute"
              compiles=$(bazel aquery "''${p[@]}" 'mnemonic("CppCompile", //embed:all)' --output=jsonproto \
                | jq -r '(.actions // [])[].arguments | join(" ")')
              for src in embed/c_part.c embed/embed.cc; do
                grep -- " -c $src " <<<"$compiles" | grep -q -- ' --embed-dir=\. ' \
                  || fail "the compile of $src lacks --embed-dir=."
              done
              ${
                if family == "clang" then
                  ''
                    grep -q -- '-Wc23-extensions' $TMPDIR/build.err || { cat $TMPDIR/build.err >&2; fail "clang did not warn -Wc23-extensions"; }
                  ''
                else
                  ''
                    if grep -q -- '#embed' $TMPDIR/build.err; then fail "GCC warned about #embed by default"; fi
                  ''
              }
              parses=$(bazel aquery "''${p[@]}" --features=parse_headers --process_headers_in_dependencies \
                'mnemonic("CppCompile", //embed:c_part)' --output=jsonproto \
                | jq -r '(.actions // [])[].arguments | join(" ")' | grep -- ' -fsyntax-only ' || true)
              [ -n "$parses" ] || fail "no header parse of //embed:c_part"
              if grep -v -q -- ' --embed-dir=\. ' <<<"$parses"; then fail "a header parse lacks --embed-dir=."; fi
              asm=$(grep -- ' -c embed/asm_marker\.S ' <<<"$compiles" || true)
              [ -n "$asm" ] || fail "no compile of embed/asm_marker.S"
              if grep -q -- '--embed-dir' <<<"$asm"; then fail "the assembly compile passes --embed-dir"; fi
              if bazel build "''${p[@]}" --features=-embed_dirs //embed:embed 2>$TMPDIR/control.err; then
                fail "//embed:embed built without embed_dirs"
              elif ! grep -q -e 'source\.txt' -e 'generated\.bin' $TMPDIR/control.err; then
                cat $TMPDIR/control.err >&2
                fail "without embed_dirs the build failed for another reason"
              fi
            '';
          };
        embedChecks = pkgs.lib.mapAttrs' (
          family: _:
          pkgs.lib.nameValuePair "embed-${family}" (mkEmbedCheck {
            name = "embed-${family}";
            inherit family;
            variant = variants.default;
          })
        ) stdcxxexpFamilies;

        # A quoted #embed: clang finds the file through the includer's real path,
        # outside the sandbox, so the compile fails on its dependency file; GCC
        # finds it beside the symlink and writes a relative path.
        mkEmbedQuotedCheck =
          { name, family }:
          mkShellCheck {
            inherit name;
            variant = variants.default;
            shell.toolchains.default = stdcxxexpFamilies.${family}.cfg;
            script = ''
              for target in quoted generated; do
                if bazel build //embed_quoted:$target 2>$TMPDIR/build.err; then
                  ${
                    if family == "clang" then
                      ''fail "clang compiled //embed_quoted:$target, whose quoted #embed names a path outside the sandbox"''
                    else
                      ''
                        deps=$(find "$(bazel info output_path)" -path "*/bin/embed_quoted/_objs/$target/*" -name '*.d' -exec cat {} +)
                        grep -q -E '(^| )(bazel-out/[^ ]+/bin/)?embed_quoted/(generated/)?data\.bin( |$)' <<<"$deps" \
                          || fail "the .d of //embed_quoted:$target does not name its data.bin by a relative path"
                        echo "//embed_quoted:$target: GCC wrote a relative path"
                      ''
                  }
                elif refusal=$(grep -m1 -E -- "names [^ ]*/embed_quoted/(generated/)?data\\.bin, an absolute path outside" $TMPDIR/build.err); then
                  ${
                    if family == "clang" then
                      ''echo "//embed_quoted:$target refused: $refusal"''
                    else
                      ''fail "GCC's quoted #embed in //embed_quoted:$target was refused: $refusal"''
                  }
                else
                  cat $TMPDIR/build.err >&2
                  fail "//embed_quoted:$target failed for another reason"
                fi
              done
              # bin/gcc_checked reads no param file: the toolchain has no
              # compiler_param_file feature, so even a request for one passes none.
              args=$(bazel aquery --features=compiler_param_file 'mnemonic("CppCompile", //embed_quoted:generated)' --output=jsonproto \
                | jq -r '(.actions // [])[].arguments | join(" ")')
              [ -n "$args" ] || fail "no compile of //embed_quoted:generated"
              if grep -q -- ' @' <<<"$args"; then fail "a compile takes a param file, which bin/gcc_checked does not read"; fi
            '';
          };
        # Only Bazel's own dependency files are checked: a compile outside Bazel, such
        # as a cargo build script's, may write absolute paths to a .d elsewhere.
        foreignDependencyFile =
          let
            bin = "${gccCfg.bazelNixDeps}/toolchains/default/cc/bin";
          in
          pkgs.runCommand "flazel-cc-foreign-dependency-file" { } ''
            fail() { echo "FAIL: $*" >&2; exit 1; }
            mkdir work && cd work
            printf 'int f(void) { return 1; }\n' > $TMPDIR/t.c
            ${bin}/gcc_checked -c $TMPDIR/t.c -o t.o -MD -MF $TMPDIR/t.d || fail "a .d outside bazel-out/ was refused"
            grep -q "$TMPDIR/t.c" $TMPDIR/t.d || fail "t.d does not name the absolute source"
            mkdir -p bazel-out
            if ${bin}/gcc_checked -c $TMPDIR/t.c -o t.o -MD -MFbazel-out/t.d 2>err; then
              fail "a bazel-out/ .d naming $TMPDIR/t.c was accepted"
            fi
            grep -q "names $TMPDIR/t.c, an absolute path" err || { cat err >&2; fail "refused for another reason"; }
            # A relative path with an escaped space is one path, not an absolute /b.h.
            mkdir -p "pkg/a "
            : > "pkg/a /b.h"
            printf '#include "pkg/a /b.h"\nint g(void) { return 2; }\n' > s.c
            ${bin}/gcc_checked -iquote . -c s.c -o s.o -MD -MF bazel-out/s.d 2>err \
              || { cat err >&2; fail "a relative path with an escaped space was refused"; }
            grep -q 'pkg/a\\ /b.h' bazel-out/s.d || fail "s.d does not escape the space"
            # The message names the path as written, store-like infix and all.
            mkdir -p inc/nix/store/abc
            : > inc/nix/store/abc/h.h
            printf '#include <h.h>\nint h(void) { return 3; }\n' > u.c
            if ${bin}/gcc_checked -I $PWD/inc/nix/store/abc -c u.c -o u.o -MD -MF bazel-out/u.d 2>err; then
              fail "a .d naming $PWD/inc/nix/store/abc/h.h was accepted"
            fi
            grep -q "names $PWD/inc/nix/store/abc/h.h, an absolute path" err || { cat err >&2; fail "the message misnames the path"; }
            mkdir -p "inc dir"
            : > "inc dir/v.h"
            printf '#include <v.h>\nint v(void) { return 4; }\n' > v.c
            if ${bin}/gcc_checked -I "$PWD/inc dir" -c v.c -o v.o -MD -MF bazel-out/v.d 2>err; then
              fail "a .d naming $PWD/inc dir/v.h was accepted"
            fi
            grep -qF "names $PWD/inc\\ dir/v.h, an absolute path" err || { cat err >&2; fail "the message loses the escaped space"; }
            # An absolute target is the first token, written with its colon.
            if ${bin}/gcc_checked -iquote . -c s.c -o w.o -MD -MT $PWD/w.o -MF bazel-out/w.d 2>err; then
              fail "a .d whose target is $PWD/w.o was accepted"
            fi
            grep -qF "names $PWD/w.o, an absolute path" err || { cat err >&2; fail "the message keeps the target's colon"; }
            echo ok > $out
          '';

        embedQuotedChecks = pkgs.lib.genAttrs [ "clang" "gcc" ] (
          family:
          mkEmbedQuotedCheck {
            name = "embed-quoted-${family}";
            inherit family;
          }
        );

        # A clang toolchain's drivers exist and compile for its target, natively and from
        # a cross wrapper; a wrapper for another target fails evaluation.
        clangDrivers =
          let
            armv7l = pkgs.pkgsCross.armv7l-hf-multiplatform;
            armv7lClang =
              clang:
              flazel.lib.cc.mkConfig {
                inherit pkgs clang;
                compiler = "clang";
                gcc = armv7l.buildPackages.gcc;
                target = {
                  triple = armv7l.stdenv.hostPlatform.config;
                  cpu = "arm";
                  libc = armv7l.stdenv.cc.libc;
                  libcName = "glibc";
                };
              };
            toolchains = {
              native = clangCfg;
              armv7l = armv7lClang armv7l.buildPackages.clang;
            };
            evaluates = cfg: (builtins.tryEval cfg.bazelNixDeps.drvPath).success;
          in
          assert evaluates toolchains.armv7l;
          assert !evaluates (armv7lClang pkgs.clang);
          pkgs.runCommand "flazel-cc-clang-drivers" { } ''
            failed=0
            fail() { echo "FAIL: $*" >&2; failed=1; }
            ${pkgs.lib.concatStrings (
              pkgs.lib.mapAttrsToList (name: cfg: ''
                bin=${cfg.bazelNixDeps}/toolchains/default/cc/bin
                for tool in gcc g++ cpp; do
                  [ -e "$bin/$tool" ] || fail "${name}'s $bin/$tool does not resolve"
                done
                machine=$("$bin/gcc" -dumpmachine) || fail "${name}'s bin/gcc -dumpmachine failed"
                echo "${name}: bin/gcc -dumpmachine: $machine"
                [ "$machine" = ${cfg.target.triple} ] \
                  || fail "${name}'s bin/gcc compiles for $machine, not ${cfg.target.triple}"
              '') toolchains
            )}
            [ "$failed" = 0 ] && echo ok > $out
          '';

        # GCC 14 rejects --embed-dir, so its toolchain has no embed_dirs and no
        # compile passes one.
        gcc14NoEmbedDir = mkShellCheck {
          name = "gcc14-no-embed-dir";
          variant = variants.default;
          shell.toolchains.default = flazel.lib.cc.mkConfig {
            inherit pkgs;
            gcc = pkgs.gcc14;
          };
          script = ''
            bazel query --output=build @local_config_cc_default//:local_config_cc_toolchain_config \
              | grep -q 'supports_embed_dir = False' || fail "the GCC 14 toolchain declares --embed-dir"
            compiles=$(bazel aquery 'mnemonic("CppCompile", //hello/...)' --output=jsonproto \
              | jq -r '(.actions // [])[].arguments | join(" ")')
            [ -n "$compiles" ] || fail "no CppCompile of //hello/..."
            if grep -q -- '--embed-dir' <<<"$compiles"; then fail "a GCC 14 compile passes --embed-dir"; fi
            bazel build //hello:hello || fail "GCC 14 could not build //hello:hello"
          '';
        };

        # Each //sanitizers:<bin> holds a defect one sanitizer feature finds: flag is
        # that feature's, message its report, and stops whether the program ends there
        # (TSan reports, runs on and exits 66).
        sanitizerCases = {
          heap_overflow = {
            feature = "asan";
            flag = "-fsanitize=address";
            message = "AddressSanitizer: heap-buffer-overflow";
            stops = true;
          };
          alloc_dealloc_mismatch = {
            feature = "asan";
            flag = "-fsanitize=address";
            message = "AddressSanitizer: alloc-dealloc-mismatch";
            stops = true;
          };
          signed_overflow = {
            feature = "ubsan";
            flag = "-fsanitize=undefined";
            message = "runtime error: signed integer overflow";
            stops = true;
          };
          race = {
            feature = "tsan";
            flag = "-fsanitize=thread";
            message = "ThreadSanitizer: data race";
            stops = false;
          };
          float_cast_overflow = {
            feature = "float_cast_overflow";
            flag = "-fsanitize=float-cast-overflow";
            message = "runtime error: .* is outside the range of representable values of type 'int'";
            stops = true;
          };
        };

        # Each case's defect is found where `defined` holds its feature, with a clean
        # control and float_cast_overflow composed; elsewhere the request fails analysis.
        mkSanitizerCheck =
          {
            name,
            cfg,
            windows,
            runner,
            defined,
            # "fires" or "runs": float_cast_overflow under ubsan alone, which GCC's omits.
            floatCastUnderUbsan,
            # Per case, the message and stops this runner sees instead.
            reports,
            # The program every case builds instead of its own, or null.
            program,
            # Where a feature is ignored, the raw flags' link error as a regex, or null.
            rawLinkError,
          }:
          let
            exe = if windows then ".exe" else "";
            cases = builtins.mapAttrs (bin: c: c // { inherit bin; } // reports.${bin} or { }) sanitizerCases;
            isDefined = feature: builtins.elem feature defined;
            programOf =
              c:
              if program != null then
                program
              else
                {
                  pkg = "sanitizers";
                  inherit (c) bin;
                  expect = "flazel ${c.bin} unchecked";
                };
            # target, binary path, then the message and whether it stops, or the
            # expected output.
            location =
              c: "//${(programOf c).pkg}:${(programOf c).bin} ${(programOf c).pkg}/${(programOf c).bin}";
            firesArgs =
              c: "${location c} ${pkgs.lib.escapeShellArg c.message} ${if c.stops then "yes" else "no"}";
            runsArgs = c: "${location c} ${pkgs.lib.escapeShellArg (programOf c).expect}";
            targetOf = c: "//${(programOf c).pkg}:${(programOf c).bin}";
            perCase =
              _: c:
              (
                if isDefined c.feature then
                  ''
                    compiles=$(actions_of CppCompile ${targetOf c} --features=${c.feature})
                    links=$(actions_of CppLink ${targetOf c} --features=${c.feature})
                    [ -n "$compiles" ] || fail "no compile of ${targetOf c}"
                    [ -n "$links" ] || fail "no link of ${targetOf c}"
                    if grep -v -q -E -- ' ${c.flag}( |$)' <<<"$compiles"; then fail "a compile of ${targetOf c} lacks ${c.flag}"; fi
                    grep -q -E -- ' ${c.flag}( |$)' <<<"$links" || fail "the link of ${targetOf c} lacks ${c.flag}"
                    fires ${firesArgs c} --features=${c.feature}
                    runs ${runsArgs c}
                  ''
                else
                  ''
                    unsupported ${targetOf c} ${c.feature}
                    runs ${runsArgs c}
                  ''
                  + pkgs.lib.optionalString (rawLinkError != null) ''
                    if bazel build "''${p[@]}" --copt=${c.flag} --linkopt=${c.flag} ${targetOf c} 2>$TMPDIR/raw.err; then
                      fail "the raw ${c.flag} linked ${targetOf c}"
                    elif refusal=$(grep -m1 -E -- ${pkgs.lib.escapeShellArg rawLinkError} $TMPDIR/raw.err); then
                      echo "raw ${c.flag}: $refusal"
                    else
                      cat $TMPDIR/raw.err >&2
                      fail "the raw ${c.flag} failed for another reason"
                    fi
                  ''
              );
            floatCast = cases.float_cast_overflow;
            # A feature whose cases all run as written here.
            runnable =
              feature:
              isDefined feature
              && !builtins.any (bin: sanitizerCases.${bin}.feature == feature) (builtins.attrNames reports);
            composed = builtins.filter runnable [
              "asan"
              "tsan"
            ];
          in
          mkShellCheck {
            inherit name;
            variant = variants.default;
            shell.toolchains.default = cfg;
            script = ''
              p=(--platforms=@local_config_cc_default//:platform)
              # The arguments of $2's $1 actions under the flags after them, one action per line.
              actions_of() {
                local mnemonic=$1 target=$2
                shift 2
                bazel aquery "''${p[@]}" "$@" "mnemonic(\"$mnemonic\", $target)" --output=jsonproto \
                  | jq -r '(.actions // [])[].arguments | join(" ")'
              }
              # Builds $1 under the flags after $2, runs $2 (its path under bazel-bin) and
              # sets printed and status; $out is the derivation's.
              run() {
                local target=$1 bin=$2
                shift 2
                bazel build "''${p[@]}" "$@" $target || { fail "could not build $target $*"; return 1; }
                if printed=$(${runner} ./bazel-bin/$bin${exe} 2>$TMPDIR/run.err); then status=0; else status=$?; fi
                printed=$(tr -d '\r' <<<"$printed")
                echo "$target [$*]: exit $status, printed '$printed'; $(grep -m1 -E 'Sanitizer|runtime error' $TMPDIR/run.err || true)"
              }
              # $1 reports the regex $3, and ends there if $4 is yes.
              fires() {
                local target=$1 bin=$2 message=$3 stops=$4
                shift 4
                run $target $bin "$@" || return 0
                [ "$status" != 0 ] || fail "$target [$*] exited 0"
                grep -q -E -- "$message" $TMPDIR/run.err || { cat $TMPDIR/run.err >&2; fail "$target [$*] did not report $message"; }
                if [ "$stops" = yes ] && [ -n "$printed" ]; then fail "$target [$*] ran past the defect"; fi
              }
              # Requesting the feature $2 for $1 fails analysis, naming it and its marker.
              unsupported() {
                local target=$1 feature=$2
                if bazel build "''${p[@]}" --nobuild --features=$feature $target 2>$TMPDIR/unsupported.err; then
                  fail "$target [--features=$feature] was analysed"
                elif grep -m1 -E -- "Symbol ''${feature}_unsupported is provided by all of the following features: ($feature ''${feature}_runtime_unavailable|''${feature}_runtime_unavailable $feature)" $TMPDIR/unsupported.err; then
                  echo "$target [--features=$feature] refused"
                else
                  cat $TMPDIR/unsupported.err >&2
                  fail "$target [--features=$feature] failed for another reason"
                fi
              }
              # $1 runs clean and prints $3.
              runs() {
                local target=$1 bin=$2 want=$3
                shift 3
                run $target $bin "$@" || return 0
                if [ "$status" != 0 ] || [ "$printed" != "$want" ]; then
                  cat $TMPDIR/run.err >&2
                  fail "$target [$*] exited $status, printed '$printed'"
                fi
              }
              ${pkgs.lib.concatStrings (pkgs.lib.mapAttrsToList perCase cases)}
              ${pkgs.lib.optionalString (isDefined "float_cast_overflow") ''
                fires ${firesArgs floatCast} --features=float_cast_overflow --features=ubsan
                ${floatCastUnderUbsan} ${
                  if floatCastUnderUbsan == "fires" then firesArgs floatCast else runsArgs floatCast
                } --features=ubsan
                ${pkgs.lib.concatMapStrings (feature: ''
                  fires ${firesArgs floatCast} --features=float_cast_overflow --features=${feature}
                '') composed}
              ''}
            '';
          };

        # A hosted cross toolchain whose GCC ships ASan and UBSan, but no TSan.
        gnu32 = pkgs.pkgsCross.gnu32;
        i686Cfg = flazel.lib.cc.mkConfig {
          inherit pkgs;
          gcc = gnu32.buildPackages.gcc;
          target = {
            triple = gnu32.stdenv.hostPlatform.config;
            libc = gnu32.stdenv.cc.libc;
            libcName = "glibc";
            binutils = gnu32.buildPackages.binutils;
          };
        };
        allSanitizers = [
          "asan"
          "ubsan"
          "tsan"
          "float_cast_overflow"
        ];
        sanitizerChecks =
          pkgs.lib.mapAttrs'
            (
              family: args:
              pkgs.lib.nameValuePair "sanitizers-${family}" (
                mkSanitizerCheck ({ name = "sanitizers-${family}"; } // args)
              )
            )
            {
              gcc = {
                inherit (stdcxxexpFamilies.gcc) cfg windows runner;
                defined = allSanitizers;
                floatCastUnderUbsan = "runs";
                reports = { };
                program = null;
                rawLinkError = null;
              };
              clang = {
                inherit (stdcxxexpFamilies.clang) cfg windows runner;
                defined = allSanitizers;
                floatCastUnderUbsan = "fires";
                reports = { };
                program = null;
                rawLinkError = null;
              };
              aarch64 = {
                inherit (stdcxxexpFamilies.aarch64) cfg windows runner;
                defined = allSanitizers;
                floatCastUnderUbsan = "runs";
                # qemu-user hands the guest the host's 47-bit address space, which TSan
                # refuses at startup: the run shows only that its runtime is linked.
                reports.race.message = "ThreadSanitizer: unsupported VMA range";
                program = null;
                rawLinkError = null;
              };
              i686 = {
                cfg = i686Cfg;
                windows = false;
                runner = "";
                defined = [
                  "asan"
                  "ubsan"
                  "float_cast_overflow"
                ];
                floatCastUnderUbsan = "runs";
                reports = { };
                program = null;
                rawLinkError = "cannot find -ltsan";
              };
              mingw64 = {
                inherit (stdcxxexpFamilies.mingw64) cfg windows runner;
                defined = [ ];
                floatCastUnderUbsan = null;
                reports = { };
                program = null;
                rawLinkError = "cannot read spec file [^ ]*libsanitizer\\.spec";
              };
              musl = {
                inherit (stdcxxexpFamilies.musl) cfg windows runner;
                defined = [ ];
                floatCastUnderUbsan = null;
                reports = { };
                program = null;
                rawLinkError = "cannot read spec file [^ ]*libsanitizer\\.spec";
              };
              baremetal = {
                cfg = freestandingCfg;
                windows = false;
                runner = "";
                defined = [ ];
                floatCastUnderUbsan = null;
                reports = { };
                program = {
                  pkg = "freestanding";
                  bin = "freestanding";
                  expect = "flazel freestanding ok";
                };
                rawLinkError = null;
              };
            };

        # What each toolchain repository declares from its sanitizer probe, the static
        # ones linking glibc's archives; and that the probe passes link flags as data.
        sanitizersProbe =
          let
            staticGlibc =
              args:
              flazel.lib.cc.mkConfig (
                {
                  inherit pkgs;
                  gcc = pkgs.gcc;
                  static = true;
                  target = {
                    triple = "x86_64-unknown-linux-gnu";
                    libc = pkgs.glibc.static;
                    libcName = "glibc";
                    fortifyHeaders = null;
                    # pkgsStatic's ld is static and cannot load GCC's LTO plugin.
                    binutils = pkgs.binutils;
                  };
                }
                // args
              );
            armv7l = pkgs.pkgsCross.armv7l-hf-multiplatform;
            noAsanTsan = "asan=False ubsan=True tsan=False";
            cases = {
              static-gcc = {
                cfg = staticGlibc { };
                expect = noAsanTsan;
              };
              static-pie-gcc = {
                cfg = staticGlibc { relocationModel = "pie"; };
                expect = noAsanTsan;
              };
              static-pie-clang = {
                cfg = staticGlibc {
                  relocationModel = "pie";
                  compiler = "clang";
                  clang = pkgs.clang;
                };
                expect = noAsanTsan;
              };
              # compiler-rt names it armhf, and ships no TSan for it.
              armv7l-clang = {
                cfg = flazel.lib.cc.mkConfig {
                  inherit pkgs;
                  compiler = "clang";
                  clang = armv7l.buildPackages.clang;
                  gcc = armv7l.buildPackages.gcc;
                  target = {
                    triple = armv7l.stdenv.hostPlatform.config;
                    cpu = "arm";
                    libc = armv7l.stdenv.cc.libc;
                    libcName = "glibc";
                  };
                };
                expect = "asan=True ubsan=True tsan=False";
              };
            };
            # target.linkFlags replaces flazel's own, so this toolchain cannot link.
            injection = flazel.lib.cc.mkConfig {
              inherit pkgs;
              target.linkFlags = ''"-Wl,-rpath,$ORIGIN/../lib", "$(touch $out/injected)", '`touch $out/injected`','';
            };
          in
          pkgs.runCommand "flazel-cc-sanitizers-probe" { } ''
            failed=0
            # $1 declares the sanitizers $3 in its repository $2.
            declares() {
              local build got
              build=$(grep -ls 'cc_toolchain_config(' $2/* || true)
              [ -n "$build" ] || { echo "FAIL: $1 has no generated BUILD" >&2; failed=1; return; }
              got=$(for n in asan ubsan tsan; do sed -n "s/^ *supports_$n = \(True\|False\),$/$n=\1/p" "$build"; done | paste -sd' ')
              echo "$1: $got"
              if [ "$got" != "$3" ]; then
                echo "FAIL: $1 declares '$got', want '$3'" >&2
                cat $2/sanitizer_probe.log >&2
                failed=1
              fi
            }
            ${pkgs.lib.concatStrings (
              pkgs.lib.mapAttrsToList (name: c: ''
                declares ${name} ${c.cfg.bazelNixDeps}/toolchains/default/cc ${pkgs.lib.escapeShellArg c.expect}
              '') cases
            )}
            repo=${injection.bazelNixDeps}/toolchains/default/cc
            for flag in '-Wl,-rpath,$ORIGIN/../lib' '$(touch $out/injected)' '`touch $out/injected`'; do
              if grep -qxF "link flag: $flag" $repo/sanitizer_probe.log; then
                echo "passed intact: $flag"
              else
                echo "FAIL: the probe did not pass $flag intact" >&2
                failed=1
              fi
            done
            if [ -e $repo/injected ]; then echo "FAIL: the probe executed a link flag" >&2; failed=1; fi
            [ "$failed" = 0 ] && echo ok > $out
          '';

        # C compiles and C header parses get none of warnings_pedantic's C++-only
        # flags, which GCC's cc1 rejects for C; C++ ones get all of them.
        pedanticWarnings = mkShellCheck {
          name = "pedantic-warnings";
          variant = variants.default;
          shell.toolchains = selectionToolchains;
          script = ''
            parse=(--features=parse_headers --process_headers_in_dependencies)
            warn=(--features=warnings --features=warnings_pedantic --features=treat_warnings_as_errors)
            cxx_only=(-Wnon-virtual-dtor -Wold-style-cast -Woverloaded-virtual)
            # $1: with or without every C++-only flag, on every CppCompile of $3 under $2.
            expect() {
              local want=$1 argv f
              argv=$(bazel aquery "--platforms=@local_config_cc_$2//:platform" "''${parse[@]}" "''${warn[@]}" \
                "mnemonic(\"CppCompile\", $3)" --output=jsonproto | jq -r '(.actions // [])[].arguments | join(" ")')
              [ -n "$argv" ] || { fail "$2: no CppCompile of $3"; return; }
              for f in "''${cxx_only[@]}"; do
                echo "$2 $3: $(grep -c -- " $f " <<<"$argv" || true) of $(wc -l <<<"$argv") compiles pass $f"
                if [ "$want" = with ]; then
                  if grep -v -q -- " $f " <<<"$argv"; then fail "$2: a compile of $3 lacks $f"; fi
                elif grep -q -- " $f" <<<"$argv"; then
                  fail "$2: a compile of $3 passes $f"
                fi
              done
            }
            for tc in ${pkgs.lib.concatStringsSep " " allSelection}; do
              bazel build "--platforms=@local_config_cc_$tc//:platform" "''${parse[@]}" "''${warn[@]}" \
                //warnings:c //warnings:cxx //clang_check:c_header //clang_check:self_contained 2>$TMPDIR/build.err \
                || fail "$tc: could not build under every warning feature and -Werror"
              if grep -e 'valid for C++' -e 'not for C' $TMPDIR/build.err; then
                fail "$tc: a C compile got a C++-only flag"
              fi
              expect without $tc //warnings:c
              expect without $tc //clang_check:c_header
              expect with $tc //warnings:cxx
              expect with $tc //clang_check:self_contained
            done
          '';
        };

        # layering_check and parse_headers under clang, and parse_headers under
        # GCC, asserted from the actions aquery lists and from builds that must
        # fail.
        mkClangCheck =
          variant:
          mkShellCheck {
            name = "clang-check";
            inherit variant;
            shell.toolchains = selectionToolchains;
            script = ''
              clang=--platforms=@local_config_cc_clang//:platform
              layering=--features=layering_check
              parse=(--features=parse_headers --process_headers_in_dependencies)
              argv() { bazel aquery "$@" --output=jsonproto | jq -r '(.actions // [])[].arguments | join(" ")' | sort; }
              must_fail() {
                local want=$1
                shift
                if bazel build "$@" 2>$TMPDIR/err; then
                  fail "built $*"
                elif grep -qF "$want" $TMPDIR/err; then
                  echo "fails as wanted: $want"
                else
                  grep -m3 error $TMPDIR/err || true
                  fail "$* did not fail with: $want"
                fi
              }

              # layering_check: module maps on the command line, a transitive
              # include refused, a direct one accepted.
              good=$(argv $clang $layering 'mnemonic("CppCompile", //clang_check:good)')
              for flag in -fmodules-strict-decluse '-fmodule-name=//clang_check:good' \
                '-fmodule-map-file=[^ ]*local_config_cc_clang/module.modulemap' \
                '-fmodule-map-file=[^ ]*/clang_check/base.cppmap'; do
                grep -q -- "$flag" <<<"$good" || fail "layering_check compile lacks $flag"
              done
              bazel build $clang $layering //clang_check:good || fail "layering_check refused a direct dependency"
              must_fail "module //clang_check:undeclared does not depend on a module exporting 'clang_check/base.h'" \
                $clang $layering //clang_check:undeclared

              # parse_headers: a .h.processed per header, a header that is not
              # self-contained refused.
              bazel build $clang "''${parse[@]}" //clang_check:self_contained || fail "parse_headers refused a self-contained header"
              [ -f bazel-bin/clang_check/_objs/self_contained/self_contained.h.processed ] \
                || fail "no self_contained.h.processed"
              must_fail "not_self_contained.h:3:8: error: use of undeclared identifier 'std'" \
                $clang "''${parse[@]}" //clang_check:not_self_contained
              # parse_headers_as_c parses a C header as C, with the C standard.
              bazel build $clang "''${parse[@]}" //clang_check:c_header || fail "parse_headers_as_c refused a C header"
              must_fail "c_only.h:4:45: error: cannot initialize return object of type 'int *'" \
                $clang "''${parse[@]}" //clang_check:c_header_as_cxx
              as_c=$(argv $clang "''${parse[@]}" 'mnemonic("CppCompile", //clang_check:c_header)')
              grep -q -- '-xc-header .*-std=c17\|-std=c17.*-xc-header' <<<"$as_c" || fail "parse_headers_as_c lacks -xc-header or -std=c17"
              if grep -q -- '-std=c++' <<<"$as_c"; then fail "parse_headers_as_c passes the C++ standard"; fi

              # Header parsing under -c opt sees the compile's -O and -D flags,
              # _FORTIFY_SOURCE included, and passes under -Werror.
              actions=$(argv -c opt $clang "''${parse[@]}" 'mnemonic("CppCompile", //clang_check:base)')
              defines() { { grep -- "$1" <<<"$actions" || true; } | { grep -oE -- ' -(O[0-9a-z]*|[DU][^ ]*)' || true; } | sort; }
              parsed=$(defines ' -fsyntax-only')
              compiled=$(defines ' -c clang_check/base.cc -o [^ ]*base.pic.o')
              echo "header parse: $(echo $parsed); compile: $(echo $compiled)"
              grep -q -- '-D_FORTIFY_SOURCE=3' <<<"$parsed" || fail "header parse lacks _FORTIFY_SOURCE"
              [ "$parsed" = "$compiled" ] || fail "header parse and compile differ in -O/-D flags"
              bazel build -c opt $clang "''${parse[@]}" $layering --features=treat_warnings_as_errors \
                //clang_check:base //clang_check:good //clang_check:self_contained \
                || fail "header parsing failed under -c opt and -Werror"

              # A nixpkgs library's headers are not parsed, while the project's are.
              parsing=$(bazel aquery $clang "''${parse[@]}" \
                'mnemonic("CppCompile", deps(//:probe) + //clang_check:self_contained)' --output=text)
              grep -q 'self_contained\.h\.processed' <<<"$parsing" || fail "header parsing is off"
              if grep -q 'zlib_clang/.*\.h\.processed' <<<"$parsing"; then
                fail "zlib's headers are parsed"
              fi
              bazel build $clang "''${parse[@]}" $layering //:probe || fail "the probe failed with both features"

              # Requesting nothing adds nothing: a plain compile equals one with
              # every feature of this change off, module_maps included. (Identity
              # with the previous flazel was measured once, outside this check.)
              targets='mnemonic("CppCompile|CppLink|CppArchive", //clang_check/... + //:probe)'
              off=(--features=-module_maps --features=-parse_headers --features=-layering_check)
              for platform in $clang ""; do
                plain=$(argv $platform "$targets")
                [ "$plain" = "$(argv $platform "''${off[@]}" "$targets")" ] \
                  || fail "''${platform:-gcc}: a plain build differs from one with the features off"
                if grep -qE -- '-fmodule|-fno-cxx-modules|-fsyntax-only|-xc\+\+-header' <<<"$plain"; then
                  fail "''${platform:-gcc}: a plain compile has a module or header-parse flag"
                fi
              done

              # GCC 15+: parse_headers as under clang; layering_check, which
              # needs clang modules, is ignored.
              gcc_plain=$(argv 'mnemonic("CppCompile", //clang_check/...)')
              [ "$gcc_plain" = "$(argv $layering 'mnemonic("CppCompile", //clang_check/...)')" ] \
                || fail "GCC compiles changed under layering_check"
              bazel build $layering //clang_check:undeclared || fail "GCC enforced layering_check"
              bazel build "''${parse[@]}" //clang_check:self_contained || fail "GCC refused a self-contained header"
              [ -f bazel-bin/clang_check/_objs/self_contained/self_contained.h.processed ] \
                || fail "GCC: no self_contained.h.processed"
              must_fail "not_self_contained.h:3:13: error:" \
                "''${parse[@]}" //clang_check:not_self_contained
              bazel build "''${parse[@]}" //clang_check:c_header || fail "GCC parse_headers_as_c refused a C header"
              bazel build "''${parse[@]}" --features=hidden_visibility --features=treat_warnings_as_errors \
                //clang_check:c_header || fail "GCC parse_headers_as_c got a C++-only flag"
              must_fail "c_only.h:4:45: error: invalid conversion from 'void*' to 'int*'" \
                "''${parse[@]}" //clang_check:c_header_as_cxx
              actions=$(argv -c opt "''${parse[@]}" 'mnemonic("CppCompile", //clang_check:base)')
              parsed=$(defines ' -fsyntax-only')
              compiled=$(defines ' -c clang_check/base.cc -o [^ ]*base.pic.o')
              echo "GCC header parse: $(echo $parsed); compile: $(echo $compiled)"
              grep -q -- '-D_FORTIFY_SOURCE=3' <<<"$parsed" || fail "GCC header parse lacks _FORTIFY_SOURCE"
              [ "$parsed" = "$compiled" ] || fail "GCC header parse and compile differ in -O/-D flags"
              bazel build -c opt "''${parse[@]}" --features=treat_warnings_as_errors \
                //clang_check:base //clang_check:good //clang_check:self_contained \
                || fail "GCC header parsing failed under -c opt and -Werror"
            '';
          };

        # GCC 14 cannot parse a #pragma once header cleanly, so its toolchain
        # does not offer parse_headers, and requesting it changes nothing.
        mkGcc14Check =
          variant:
          mkShellCheck {
            name = "gcc14-no-parse-headers";
            inherit variant;
            shell.toolchains.default = flazel.lib.cc.mkConfig {
              inherit pkgs;
              gcc = pkgs.gcc14;
            };
            script = ''
              parse=(--features=parse_headers --process_headers_in_dependencies)
              argv() { bazel aquery "$@" --output=jsonproto | jq -r '(.actions // [])[].arguments | join(" ")' | sort; }
              echo "compiler: $("$(deps_tree)"/toolchains/default/cc/bin/gcc --version | head -1)"
              bazel query --output=build @local_config_cc_default//:local_config_cc_toolchain \
                | grep -q 'supports_header_parsing = False' || fail "the GCC 14 toolchain declares header parsing"
              targets='mnemonic("CppCompile", //clang_check/...)'
              requested=$(argv "''${parse[@]}" "$targets")
              [ "$requested" = "$(argv "$targets")" ] || fail "parse_headers changed GCC 14 compiles"
              if grep -q -- '-fsyntax-only' <<<"$requested"; then fail "GCC 14 has a header-parse action"; fi
              bazel build "''${parse[@]}" //clang_check:self_contained //clang_check:not_self_contained \
                || fail "GCC 14 parsed headers"
              if [ -e bazel-bin/clang_check/_objs/self_contained/self_contained.h.processed ]; then
                fail "GCC 14 wrote a .h.processed"
              fi
            '';
          };

        # Tests under a toolchain's platform run on the host, as do exec tools.
        # Failing-first only on Bazel 9: earlier versions have no default test
        # toolchain, and their tests ran on the host already.
        mkTestToolchainCheck =
          variant:
          mkShellCheck {
            name = "test-toolchain";
            inherit variant;
            shell.toolchains = selectionToolchains;
            script = ''
              clang=--platforms=@local_config_cc_clang//:platform
              bazel test $clang //:script_test //hello:hello_test || fail "tests under the clang platform"
              if bazel query @bazel_tools//tools/test:default_test_toolchain_type >/dev/null 2>&1; then
                bazel cquery $clang //:script_test --toolchain_resolution_debug=default_test_toolchain_type \
                  2>$TMPDIR/debug >/dev/null || true
                grep -A1 'local_config_cc_clang//test:test_toolchain' $TMPDIR/debug || true
                grep -A1 'local_config_cc_clang//test:test_toolchain .*is compatible' $TMPDIR/debug \
                  | grep -q 'Compatible execution platform @@platforms//host' \
                  || fail "the test toolchain did not resolve to the host"
                bazel cquery $clang --use_target_platform_for_tests //:script_test \
                  --toolchain_resolution_debug=default_test_toolchain_type 2>$TMPDIR/debug >/dev/null || true
                grep -q 'Rejected toolchain @@[^ ]*local_config_cc_clang//test:test_toolchain; mismatching target_settings' \
                  $TMPDIR/debug || fail "the test toolchain ignored --use_target_platform_for_tests"
              fi
              runner=$(bazel aquery $clang 'mnemonic("TestRunner", //:script_test)' --output=text \
                | grep -m1 -o 'Execution platform: .*')
              echo "test action: $runner"
              [[ $runner =~ ^Execution\ platform:\ @+platforms//host:host$ ]] || fail "the test runs on $runner"
              exec=$(compilers exec $clang 'mnemonic("CppCompile", //:probe_exec + deps(//:probe_exec))')
              echo "exec tool compiler: $exec"
              [ "$exec" = "local_config_cc_default/bin/gcc_checked " ] || fail "exec tool compiled by $exec"
            '';
          };

        mkVersionShell =
          variant:
          flazel.lib.cc.mkDevShell {
            inherit pkgs;
            inherit (variant) bazel lockfileMode;
            caches = cachesFor variant;
            toolchains.default = gccCfg;
          };

        # A representative check per toolchain kind, for every extra Bazel version.
        versionedChecks = pkgs.lib.concatMapAttrs (_: variant: {
          "gcc${variant.suffix}" = mkCcCheck {
            name = "flazel-cc-gcc${variant.suffix}";
            cfg = gccCfg;
            inherit variant;
          };
          "clang${variant.suffix}" = mkCcCheck {
            name = "flazel-cc-clang${variant.suffix}";
            cfg = clangCfg;
            inherit variant;
          };
          "asan-clang${variant.suffix}" = mkCcCheck {
            name = "flazel-cc-asan-clang${variant.suffix}";
            cfg = clangCfg;
            bazelFlags = "--features=asan";
            inherit variant;
          };
          "static${variant.suffix}" = mkCcCheck {
            name = "flazel-cc-static${variant.suffix}";
            cfg = staticCfg;
            inherit variant;
          };
          "headers${variant.suffix}" = mkCcCheck {
            name = "flazel-cc-headers${variant.suffix}";
            cfg = gccCfg;
            pkg = "headers";
            bin = "headers";
            expect = "flazel headers ok";
            runTest = false;
            inherit variant;
          };
          "tree-gcc${variant.suffix}" = mkCcCheck {
            name = "flazel-cc-tree-gcc${variant.suffix}";
            cfg = gccCfg;
            pkg = "tree";
            bin = "tree";
            sharedLibs = [ "libmessage.so" ];
            inherit variant;
          };
          "selection${variant.suffix}" = mkSelection variant;
          "clang-check${variant.suffix}" = mkClangCheck variant;
          "test-toolchain${variant.suffix}" = mkTestToolchainCheck variant;
          "gcc14-no-parse-headers${variant.suffix}" = mkGcc14Check variant;
          "marker-flip${variant.suffix}" = mkMarkerFlip variant;
          "cross-only${variant.suffix}" = mkCrossOnly variant;
          "pic-gcc${variant.suffix}" = mkRelocationCheck {
            name = "pic-gcc";
            family = "gcc";
            inherit variant;
            model = "pic";
          };
          "mingw64${variant.suffix}" = mkCcCheck {
            name = "flazel-cc-mingw64${variant.suffix}";
            cfg = mingw64Cfg;
            bazelFlags = "--platforms=@local_config_cc_default//:platform";
            exe = ".exe";
            runner = "${wineRunner}";
            inherit variant;
          };
        }) otherVariants;
        generatedChecks =
          versionedChecks
          // stdcxxexpChecks
          // stdatomicChecks
          // relocationChecks
          // staticLinkFlagsChecks
          // embedChecks
          // dataChecks
          // fullyStaticChecks
          // fullyStaticLibraryChecks
          // sanitizerChecks
          // {
            sanitizers-probe = sanitizersProbe;
            fully-static-sanitizers = fullyStaticSanitizers;
            linkopt-order = linkoptOrder;
            transition-sanitizers = transitionSanitizers;
            link-libs-override = linkLibsOverride;
            fully-static-macho = fullyStaticMacho;
          };
      in
      {
        # nix flake check builds all; nix build .#checks.<system>.clang runs one.
        checks = generatedChecks // {
          gcc = mkCcCheck {
            name = "flazel-cc-gcc";
            cfg = gccCfg;
          };
          clang = mkCcCheck {
            name = "flazel-cc-clang";
            cfg = clangCfg;
          };
          # Clang reads its sanitizer ignorelist from the resource directory.
          asan-clang = mkCcCheck {
            name = "flazel-cc-asan-clang";
            cfg = clangCfg;
            bazelFlags = "--features=asan";
          };
          # An LTO archive's index needs the compiler plugin, and the feature
          # name must not collide with Bazel's native ThinLTO.
          lto-gcc = mkCcCheck {
            name = "flazel-cc-lto-gcc";
            cfg = gccCfg;
            bazelFlags = "--features=lto";
          };
          lto-clang = mkCcCheck {
            name = "flazel-cc-lto-clang";
            cfg = clangCfg;
            bazelFlags = "--features=lto";
          };
          static = mkCcCheck {
            name = "flazel-cc-static";
            cfg = staticCfg;
          };
          # A cc_shared_library loaded at run time (supports_pic).
          shared-gcc = mkCcCheck {
            name = "flazel-cc-shared-gcc";
            cfg = gccCfg;
            pkg = "shared";
            bin = "shared";
            runTest = false;
            sharedLibs = [ "printer/libprinter.so" ];
          };
          shared-clang = mkCcCheck {
            name = "flazel-cc-shared-clang";
            cfg = clangCfg;
            pkg = "shared";
            bin = "shared";
            runTest = false;
            sharedLibs = [ "printer/libprinter.so" ];
          };
          # Generated sources reach the linker as an object file group, which
          # must not be wrapped in --start-lib: bfd (gcc's default) rejects it.
          tree-gcc = mkCcCheck {
            name = "flazel-cc-tree-gcc";
            cfg = gccCfg;
            pkg = "tree";
            bin = "tree";
            sharedLibs = [ "libmessage.so" ];
          };
          tree-clang = mkCcCheck {
            name = "flazel-cc-tree-clang";
            cfg = clangCfg;
            pkg = "tree";
            bin = "tree";
            sharedLibs = [ "libmessage.so" ];
          };
          tree-mold = mkCcCheck {
            name = "flazel-cc-tree-mold";
            cfg = moldCfg;
            pkg = "tree";
            bin = "tree";
            sharedLibs = [ "libmessage.so" ];
          };
          tree-mingw32 = mkCcCheck {
            name = "flazel-cc-tree-mingw32";
            cfg = mingw32Cfg;
            pkg = "tree";
            bin = "tree";
            sharedLibs = [ "message.dll" ];
            bazelFlags = "--platforms=@local_config_cc_default//:platform";
            exe = ".exe";
            runner = "${wineRunner}";
          };
          mingw32 = mkCcCheck {
            name = "flazel-cc-mingw32";
            cfg = mingw32Cfg;
            bazelFlags = "--platforms=@local_config_cc_default//:platform";
            exe = ".exe";
            runner = "${wineRunner}";
          };
          # The DLL is copied beside the program, where Windows finds it.
          shared-mingw32 = mkCcCheck {
            name = "flazel-cc-shared-mingw32";
            cfg = mingw32Cfg;
            pkg = "shared";
            bin = "shared";
            runTest = false;
            sharedLibs = [ "printer.dll" ];
            bazelFlags = "--platforms=@local_config_cc_default//:platform";
            exe = ".exe";
            runner = "${wineRunner}";
          };
          # std::thread and std::mutex, natively and on Windows (mcfgthread).
          threads-gcc = mkCcCheck {
            name = "flazel-cc-threads-gcc";
            cfg = gccCfg;
            pkg = "threads";
            bin = "threads";
            runTest = false;
          };
          threads-mingw32 = mkCcCheck {
            name = "flazel-cc-threads-mingw32";
            cfg = mingw32Cfg;
            pkg = "threads";
            bin = "threads";
            runTest = false;
            bazelFlags = "--platforms=@local_config_cc_default//:platform";
            exe = ".exe";
            runner = "${wineRunner}";
          };
          mingw64 = mkCcCheck {
            name = "flazel-cc-mingw64";
            cfg = mingw64Cfg;
            bazelFlags = "--platforms=@local_config_cc_default//:platform";
            exe = ".exe";
            runner = "${wineRunner}";
          };
          threads-mingw64 = mkCcCheck {
            name = "flazel-cc-threads-mingw64";
            cfg = mingw64Cfg;
            pkg = "threads";
            bin = "threads";
            runTest = false;
            bazelFlags = "--platforms=@local_config_cc_default//:platform";
            exe = ".exe";
            runner = "${wineRunner}";
          };
          # --platforms picks exactly that toolchain and its libraries.
          selection = mkSelection variants.default;
          clang-check = mkClangCheck variants.default;
          test-toolchain = mkTestToolchainCheck variants.default;
          gcc14-no-parse-headers = mkGcc14Check variants.default;
          explicit-default = explicitDefault;
          subset-shell = subsetShell;
          cross-default = crossDefault;
          bind-now = bindNow;
          bind-now-mold = bindNowMold;
          bind-now-baremetal = bindNowBareMetal;
          cross-only = mkCrossOnly variants.default;
          missing-library = missingLibrary;
          pkgconfig-rule = pkgconfigRule;
          pkgconfig-description = pkgconfigDescription;
          # A pkg-config module's directories reach the compiler, lib/ included.
          pkgconfig = mkCcCheck {
            name = "flazel-cc-pkgconfig";
            cfg = gccCfg;
            pkg = "";
            bin = "pkgconfig_derived";
            expect = "flazel pkgconfig ok";
            runTest = false;
          };
          marker-flip = mkMarkerFlip variants.default;
          no-import = noImport;
          no-toolchain = noToolchain;
          path-tools = pathTools;
          ambiguous-default = ambiguousDefault;
          gcc-floor = gccFloor;
          undeclared-default = undeclaredDefault;
          # The derivation's one toolchain, not named "default", is the host.
          subset-derivation = mkCcCheck {
            name = "flazel-cc-subset-derivation";
            cfg = selectionToolchains.clang;
            pkg = "";
            bin = "probe";
            expect = probeIdentity.clang;
            runTest = false;
            bazelFlags = "--platforms=@bazel_tools//tools:host_platform";
          };
          # Every file under a nixpkgs library's include/ reaches the sandbox.
          headers = mkCcCheck {
            name = "flazel-cc-headers";
            cfg = gccCfg;
            pkg = "headers";
            bin = "headers";
            expect = "flazel headers ok";
            runTest = false;
          };
          freestanding = mkCcCheck {
            name = "flazel-cc-freestanding";
            cfg = freestandingCfg;
            pkg = "freestanding";
            bin = "freestanding";
            expect = "flazel freestanding ok";
            runTest = false;
          };
          # POSIX declarations without a feature-test macro, in an external
          # repository; posix-strict is the control.
          posix-gcc = mkCcCheck {
            name = "flazel-cc-posix-gcc";
            cfg = gccCfg;
            pkg = "posix";
            bin = "posix";
            expect = "flazel posix ok";
            runTest = false;
          };
          posix-clang = mkCcCheck {
            name = "flazel-cc-posix-clang";
            cfg = clangCfg;
            pkg = "posix";
            bin = "posix";
            expect = "flazel posix ok";
            runTest = false;
          };
          posix-musl = mkCcCheck {
            name = "flazel-cc-posix-musl";
            cfg = staticCfg;
            pkg = "posix";
            bin = "posix";
            expect = "flazel posix ok";
            runTest = false;
          };
          posix-strict = posixStrict;
          feature-macros = featureMacros;
          # M_PI in C on mingw-w64; strict-ansi-mingw64 holds the control.
          m-pi-c-mingw64 = mkCcCheck {
            name = "flazel-cc-m-pi-c-mingw64";
            cfg = mingw64Cfg;
            pkg = "strict_ansi";
            bin = "m_pi";
            expect = "flazel m_pi ok";
            runTest = false;
            bazelFlags = "--platforms=@local_config_cc_default//:platform";
            exe = ".exe";
            runner = "${wineRunner}";
          };
          fp-contract = fpContract;
          strict-ansi = strictAnsi;
          strict-ansi-mingw64 = strictAnsiMingw64;
          strict-ansi-mingw32 = strictAnsiMingw32;
          excess-precision-mingw32 = excessPrecisionMingw32;
          # M_PI and the identifiers unix, linux and WIN32 in C++ on mingw-w64;
          # gnu-source-mingw64 holds the control.
          m-pi-mingw64 = mkCcCheck {
            name = "flazel-cc-m-pi-mingw64";
            cfg = mingw64Cfg;
            pkg = "m_pi";
            bin = "m_pi";
            expect = "flazel m_pi ok";
            runTest = false;
            bazelFlags = "--platforms=@local_config_cc_default//:platform";
            exe = ".exe";
            runner = "${wineRunner}";
          };
          gnu-source = gnuSource;
          gnu-source-mingw64 = gnuSourceMingw64;
          gnu-source-mingw32 = gnuSourceMingw32;
          zig = zigCheck;
          zig-glibc-2_38 = zigGlibc238Check;
          stack-flags = stackFlags;
          stack-flags-mingw64 = stackFlagsMingw64;
          stack-flags-mingw32 = stackFlagsMingw32;
          stack-align-mingw64 = stackAlignMingw64;
          stack-align-mingw32 = stackAlignMingw32;
          big-objects-flags = bigObjectsFlags;
          big-objects-flags-mingw64 = bigObjectsFlagsMingw64;
          big-objects-flags-mingw32 = bigObjectsFlagsMingw32;
          big-objects-mingw64 = bigObjectsMingw64;
          big-objects-mingw32 = bigObjectsMingw32;
          pedantic-warnings = pedanticWarnings;
          gcc14-no-embed-dir = gcc14NoEmbedDir;
          clang-drivers = clangDrivers;
          embed-quoted-clang = embedQuotedChecks.clang;
          embed-quoted-gcc = embedQuotedChecks.gcc;
          foreign-dependency-file = foreignDependencyFile;
          relocation-model-eval = relocationModelEval;
          compiler-id = compilerId;
          compiler-id-mingw64 = compilerIdMingw64;
          compiler-id-mingw32 = compilerIdMingw32;
          # C++23 std::println on mingw-w64; stdcxxexp-mingw64 and -mingw32 hold the control.
          println-mingw64 = mkCcCheck {
            name = "flazel-cc-println-mingw64";
            cfg = mingw64Cfg;
            pkg = "println";
            bin = "println";
            expect = "flazel println ok";
            runTest = false;
            bazelFlags = "--platforms=@local_config_cc_default//:platform";
            exe = ".exe";
            runner = "${wineRunner}";
          };
          println-mingw32 = mkCcCheck {
            name = "flazel-cc-println-mingw32";
            cfg = mingw32Cfg;
            pkg = "println";
            bin = "println";
            expect = "flazel println ok";
            runTest = false;
            bazelFlags = "--platforms=@local_config_cc_default//:platform";
            exe = ".exe";
            runner = "${wineRunner}";
          };
        };

        # nix develop .#bazel8 (or another of otherVariants) runs that Bazel.
        devShells = builtins.mapAttrs (_: mkVersionShell) otherVariants // {
          # Manual exploration: nix develop, then `bazel build //...`.
          default = flazel.lib.cc.mkDevShell {
            inherit pkgs caches;
            toolchains.default = gccCfg;
          };
          # nix develop .#mingw32 (or .#mingw64), then
          # `bazel build --platforms=@local_config_cc_default//:platform //hello:hello`.
          mingw32 = flazel.lib.cc.mkDevShell {
            inherit pkgs caches;
            toolchains.default = mingw32Cfg;
          };
          mingw64 = flazel.lib.cc.mkDevShell {
            inherit pkgs caches;
            toolchains.default = mingw64Cfg;
          };
        };

        # nix run .#update-locks regenerates locks/ (run in this directory).
        apps.update-locks = flazel.lib.mkUpdateLocksApp {
          inherit pkgs;
          shells = builtins.attrNames otherVariants;
          probes = [ [ "//..." ] ];
        };
      }
    );
}
