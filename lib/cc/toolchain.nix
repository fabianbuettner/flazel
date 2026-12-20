# CC Toolchain configuration for hermetic Bazel builds
#
# Creates a complete build configuration including:
# - GCC or Clang toolchain with configurable version
# - Static (musl) or dynamic (glibc) linking
# - Cross-compilation support via target parameter
# - Configurable C/C++ standards
# - Bazel repository generation for nixpkgs libraries
# - layering_check (clang), parse_headers (clang, GCC 15+)
#
# Usage (native build with GCC):
#   cfg = flazel.lib.cc.mkConfig {
#     inherit pkgs;
#     static = true;  # optional, defaults to false
#     gcc = pkgs.pkgsStatic.gcc15;  # optional
#     nixpkgsLibs = { openssl = pkgs.openssl; };
#   };
#
# Usage (native build with Clang):
#   cfg = flazel.lib.cc.mkConfig {
#     inherit pkgs;
#     toolchainName = "clang";
#     compiler = "clang";
#     clang = pkgs.clang_19;
#     nixpkgsLibs = { openssl = pkgs.openssl; };
#   };
#
# Usage (cross-compilation to bare metal MIPS64):
#   cfg = flazel.lib.cc.mkConfig {
#     inherit pkgs;
#     toolchainName = "mips64";  # Name for this toolchain
#     gcc = pkgs.pkgsCross.mips64-unknown-linux-gnuabi64.buildPackages.gcc;
#     target = {
#       triple = "mips64-unknown-elf";
#       # cpu/os normally derive from the triple; set them explicitly only for
#       # triples mkSystemFromString cannot parse, like this 3-component one.
#       cpu = "mips64";
#       os = "none";
#       libc = null;          # bare metal (link side): -nostdlib, static auto-inferred
#       freestanding = true;  # compile side: -ffreestanding (__STDC_HOSTED__ == 0)
#     };
#   };
#
# Usage (cross-compilation to 32-bit Windows, run under Wine):
#   cfg = flazel.lib.cc.mkConfig {
#     inherit pkgs;
#     toolchainName = "mingw32";
#     gcc = pkgs.pkgsCross.mingw32.buildPackages.gcc;
#     target = {
#       triple = "i686-w64-mingw32";
#       libc = pkgs.pkgsCross.mingw32.windows.mingw_w64;
#       libcName = "mingw";
#       threads = pkgs.pkgsCross.mingw32.windows.mcfgthreads;  # the compiler's thread runtime
#     };
#   };
# Windows binaries link the C and C++ runtimes statically.
#
# Usage (zig, for a glibc floor):
#   cfg = flazel.lib.cc.mkConfig {
#     inherit pkgs;
#     toolchainName = "dist";
#     compiler = "zig";
#     zig = pkgs.zig;
#     llvmBintools = <bintools of zig's LLVM major>;
#     target = {
#       triple = "x86_64-unknown-linux-gnu";
#       libcVersion = "2.28";  # the oldest glibc the binaries run on
#     };
#   };
# Executables link libc++ statically, need nothing from glibc newer than libcVersion,
# have the FHS interpreter and no runpath (README.md, "Zig").
#
# A no-libc build also wants the libc-dependent hardening off:
#   --features=-stack_protector_strong (and avoid -c opt, whose fortify_source
#   pulls libc __*_chk symbols). They emit calls a freestanding link cannot resolve.
#
{
  pkgs,
  # Name for this toolchain (used in Bazel repo names: local_config_cc_<name>)
  toolchainName ? "default",
  static ? false,
  # Compiler selection: "gcc" (default), "clang" or "zig"
  compiler ? "gcc",
  # GCC package to use (caller provides appropriate version for target)
  # Also used by Clang toolchains for libstdc++ headers
  gcc ? null,
  # Clang package to use (only when compiler = "clang")
  clang ? null,
  # LLVM bintools package (compiler = "clang": auto-derived if not provided; "zig": required)
  llvmBintools ? null,
  # zig package (only when compiler = "zig")
  zig ? null,
  # Linker selection: "bfd" (default for gcc), "lld" (default for clang), "gold", "mold"
  # When null, auto-selects based on compiler
  linker ? null,
  cStandard ? "c17",
  cxxStandard ? "c++23",
  # Target configuration for cross-compilation
  # If not provided, defaults based on `static` parameter
  target ? { },
  # Mapping of bazel repo name -> nixpkgs package
  nixpkgsLibs ? { },
  # "pic": PIC objects, for projects that build shared libraries; "pie" or
  # "pde": executables only, and a shared library link fails (README.md).
  relocationModel ? "pic",
}:
let
  inherit (import ../core/constants.nix) generatedBuild;
  mkNixpkgsRepo = import ./nixpkgs-repo.nix;
  getTransitiveDeps = import ../core/utils.nix pkgs;
  platform = import ../core/platform.nix;

  # Compiler mode
  isClang = compiler == "clang";
  isZig = compiler == "zig";
  # zig cc is clang: it takes clang's flags and reads module maps.
  clangFamily = isClang || isZig;
  # What Bazel's compiler flag reports, named as rules_cc's //cc/compiler does.
  compilerIdentity =
    if isZig then
      "clang"
    else if isWindows && !isClang then
      "mingw-gcc"
    else
      compiler;

  # Check if this is a bare metal target (no libc)
  isBaremetal = target ? libc && target.libc == null;

  # Bare metal implies static linking - no dynamic linker available
  effectiveStatic = static || isBaremetal;

  buildPkgs = if effectiveStatic then pkgs.pkgsStatic else pkgs;

  # Use provided gcc or default from buildPkgs
  # For Clang toolchains, gcc is still needed for libstdc++ headers
  effectiveGcc = if gcc != null then gcc else buildPkgs.gcc;
  # A cross compiler's own binutils.
  binutils =
    target.binutils or (if isWindows then effectiveGcc.bintools.bintools else buildPkgs.binutils);
  gccVersion = effectiveGcc.version;

  # Clang-specific bindings
  effectiveClang = if clang != null then clang else buildPkgs.clang;
  # clang.cc is the unwrapped clang (has the actual clang binary)
  clangUnwrapped = effectiveClang.cc;
  # LLVM major version for resource directory path (e.g., "19" from "19.1.7")
  clangMajorVersion = builtins.head (pkgs.lib.splitString "." clangUnwrapped.version);
  # LLVM bintools (ar, nm, objdump, etc.) taken from the LLVM release that
  # matches the clang in use, so the resource-dir version and the bintools
  # cannot disagree. Override via llvmBintools for a clang nixpkgs has no
  # matching llvmPackages_<major> for.
  effectiveLlvmBintools =
    if llvmBintools != null then
      llvmBintools
    else if isZig then
      throw "flazel: a zig toolchain needs llvmBintools, the bintools of the LLVM release its zig is built on (`zig cc --version` names it)"
    else
      pkgs."llvmPackages_${clangMajorVersion}".bintools-unwrapped
        or (throw "nixpkgs has no llvmPackages_${clangMajorVersion} (from clang ${clangUnwrapped.version}); pass llvmBintools explicitly to lib.cc.mkConfig");

  # Linker resolution
  effectiveLinker =
    if linker != null then
      linker
    else if clangFamily then
      "lld"
    else
      "bfd";

  # Linker integration via bintools override
  #
  # The Nix GCC/Clang wrappers prepend bintools-wrapper/bin to PATH, which is
  # how collect2 finds the linker. To use an alternative linker (mold, lld, gold),
  # we override the bintools wrapper to include the linker binary (e.g. ld.mold),
  # then override the compiler to use the new bintools. This works WITH the Nix
  # wrapper model: collect2 finds ld.mold via PATH, no -B hacks needed.
  #
  # bfd and gold are already in standard binutils, so no override needed.
  # lld needs a symlink for GCC toolchains (Clang toolchains already have it).
  # mold always needs a symlink (external package).
  linkerBintoolsOverride =
    {
      mold = "ln -sf ${pkgs.mold}/bin/ld.mold $out/bin/ld.mold";
      lld = "ln -sf ${effectiveLlvmBintools}/bin/ld.lld $out/bin/ld.lld";
    }
    .${effectiveLinker} or null;

  # Override a compiler's bintools to include the chosen linker
  withLinker =
    cc:
    if linkerBintoolsOverride != null then
      cc.override {
        bintools = cc.bintools.override {
          extraBuildCommands = linkerBintoolsOverride;
        };
      }
    else
      cc;

  toolchainGcc = withLinker effectiveGcc;
  toolchainClang = withLinker effectiveClang;

  # -fuse-ld flag for non-default linkers (tells the compiler which linker flavor to use)
  fuseLinkerFlag =
    {
      mold = ''"-fuse-ld=mold",'';
      lld = ''"-fuse-ld=lld",'';
      gold = ''"-fuse-ld=gold",'';
    }
    .${effectiveLinker} or "";

  # Default target configuration based on effectiveStatic parameter
  defaultTarget =
    if effectiveStatic then
      {
        triple = "x86_64-unknown-linux-musl";
        libc = effectiveGcc.libc;
        libcName = "musl";
        fortifyHeaders = buildPkgs.fortify-headers;
      }
    else
      {
        triple = "x86_64-unknown-linux-gnu";
        libc = pkgs.glibc;
        libcName = "glibc";
        fortifyHeaders = null;
      };

  # Merge user-provided target with defaults
  effectiveTarget = defaultTarget // target;

  # Extract target values
  targetTriple = effectiveTarget.triple;
  # cpu/os are redundant with the triple, so derive them from it. parsedTriple is
  # forced lazily: an explicit cpu/os override still works (and is required) for
  # triples mkSystemFromString cannot parse, e.g. the 3-component bare-metal
  # `mips64-unknown-elf`. libcName stays explicit on purpose: the triple's abi for
  # glibc is "gnu", not "glibc", and it feeds target_libc below.
  parsedTriple = pkgs.lib.systems.parse.mkSystemFromString targetTriple;
  targetCpu = effectiveTarget.cpu or parsedTriple.cpu.name;
  targetOs = effectiveTarget.os or parsedTriple.kernel.name;
  isWindows = targetOs == "windows";
  # Thread runtime for Windows targets.
  threads = effectiveTarget.threads or null;
  # Its headers, which libstdc++'s gthr-default.h includes.
  threadsDev = if threads != null then threads.dev or threads else null;
  # zig brings its own libc headers and links against stubs for the libc version it targets,
  # so a zig toolchain reads no libc package.
  libc = if isZig then null else effectiveTarget.libc or null;
  libcDev = if libc != null then libc.dev else null;
  libcName = effectiveTarget.libcName or (if libc == null then "none" else "unknown");

  # -ffreestanding (compile side). Opt-in and orthogonal to libc = null (link
  # side): bare metal typically wants both, but they are set independently.
  freestanding = effectiveTarget.freestanding or false;

  effectiveZig = if zig != null then zig else pkgs.zig;
  # zig's target, cpu-os-abi with the glibc version after the abi: the version is what
  # every symbol the binaries import is bound against.
  zigOs = { darwin = "macos"; }.${targetOs} or targetOs;
  zigAbi = parsedTriple.abi.name;
  zigTarget =
    if effectiveTarget ? zigTarget then
      effectiveTarget.zigTarget
    else if effectiveTarget ? libcVersion && !pkgs.lib.hasPrefix "gnu" zigAbi then
      throw "flazel: target.libcVersion is a glibc version, and ${targetTriple} is not a glibc target; name any other target's version in target.zigTarget"
    else
      "${targetCpu}-${zigOs}"
      + pkgs.lib.optionalString (zigAbi != "unknown") "-${zigAbi}"
      + pkgs.lib.optionalString (effectiveTarget ? libcVersion) ".${effectiveTarget.libcVersion}";
  # A zig toolchain's own checks: one that cannot hold fails evaluation, naming it.
  zigChecked =
    if !isZig then
      true
    else if effectiveStatic then
      throw "flazel: a zig toolchain links libc dynamically; static = true is for the gcc and clang toolchains"
    else if isBaremetal || freestanding then
      throw "flazel: a zig toolchain is hosted; bare metal is for the gcc and clang toolchains"
    else
      true;

  # Extract fortify-headers path from GCC wrapper's libc-cflags if it exists
  # The GCC wrapper injects -isystem paths that include fortify-headers
  gccWrapperIncludePaths =
    let
      libcCflagsPath = "${effectiveGcc}/nix-support/libc-cflags";
      hasLibcCflags = builtins.pathExists libcCflagsPath;
      cflagsContent = if hasLibcCflags then builtins.readFile libcCflagsPath else "";
      # Split by space and filter for /nix/store paths (these are include directories)
      parts = pkgs.lib.splitString " " cflagsContent;
      nixStorePaths = builtins.filter (p: builtins.match "/nix/store/.*" p != null) parts;
    in
    nixStorePaths;

  # User-provided fortifyHeaders takes precedence, otherwise extract from GCC wrapper
  fortifyHeaders = effectiveTarget.fortifyHeaders or null;

  # Determine if we need the dynamic linker (only for non-static, non-baremetal Linux)
  needsDynamicLinker = !effectiveStatic && !isBaremetal && targetOs == "linux";

  # Target dynamic linker, read from the cc-wrapper (so it is per-arch:
  # ld-linux-x86-64.so.2, ld-linux-aarch64.so.1, ...) instead of hardcoded.
  # Only forced for dynamic Linux targets, so static/baremetal never hit it.
  dynamicLinker =
    let
      f = "${effectiveGcc}/nix-support/dynamic-linker";
    in
    if builtins.pathExists f then
      pkgs.lib.removeSuffix "\n" (builtins.readFile f)
    else
      throw "flazel: ${effectiveGcc} has no nix-support/dynamic-linker; set target.linkFlags for this toolchain";

  # Deps repo name (parameterized by toolchain name); flags refer to its
  # path as @DEPS@ (see cc_toolchain_config.bzl).
  depsRepoName = "local_config_cc_${toolchainName}_deps";

  # libstdc++exp holds C++23/26 library parts that refer into libstdc++, so it comes first.
  libstdcxxLinkFlags =
    if pkgs.lib.versionOlder gccVersion "13" then
      throw "flazel: ${effectiveGcc} is GCC ${gccVersion}; its libstdc++ has no libstdc++exp, which every hosted toolchain links. Use GCC 13 or later, or set target.linkLibs."
    else
      ''"-lstdc++exp", "-lstdc++",'';

  # Link flags - can be overridden via target.linkFlags
  # Clang on NixOS uses GCC's libstdc++ by default, so link flags reference gcc-lib
  defaultLinkFlags =
    if isZig then
      # zig finds its runtimes and libc stubs itself, and names the target's interpreter.
      ""
    else if isWindows then
      # Fully static: libgcc, libstdc++ and the thread runtime are linked in.
      # The compiler wrapper supplies its own binutils, so no -B here.
      ''
        "-static",
        "-L@DEPS@/gcc-lib/lib/gcc/${targetTriple}/${gccVersion}",
        "-L@DEPS@/gcc-lib/${targetTriple}/lib",
        "-L@DEPS@/libc/lib",
        ${if threads != null then ''"-L@DEPS@/threads/lib",'' else ""}
        "-no-canonical-prefixes",
      ''
    else if isBaremetal then
      ''
        "-nostdlib",
        "-L@DEPS@/gcc-lib/lib/gcc/${targetTriple}/${gccVersion}",
        "-B@DEPS@/binutils/bin",
        "-no-canonical-prefixes",
      ''
    else if effectiveStatic then
      ''
        ${fuseLinkerFlag}
        "-L@DEPS@/gcc-lib/lib/gcc/${targetTriple}/${gccVersion}",
        "-L@DEPS@/gcc-lib/lib",
        "-L@DEPS@/libc/lib",
        "-B@DEPS@/binutils/bin",
        "-no-canonical-prefixes",
      ''
    else if isClang then
      ''
        ${fuseLinkerFlag}"-L@DEPS@/gcc-lib-shared/lib",
        "-L@DEPS@/gcc-lib/lib",
        "-L@DEPS@/libc/lib",
        "-B@DEPS@/binutils/bin",
        "-no-canonical-prefixes",
      ''
    else
      ''
        ${fuseLinkerFlag}"-L@DEPS@/gcc-lib/lib/gcc/${targetTriple}/${gccVersion}",
        "-L@DEPS@/gcc-lib-shared/lib",
        "-L@DEPS@/gcc-lib/lib",
        "-L@DEPS@/libc/lib",
        "-B@DEPS@/binutils/bin",
        "-no-canonical-prefixes",
      '';

  # The runtime libraries, which follow a target's linkopts so that an archive named there
  # resolves against them.
  defaultLinkLibs =
    if isZig then
      # zig c++, every action's driver, links libc++ and libm itself.
      ""
    else if isBaremetal then
      ''"-lgcc",''
    else if isWindows || effectiveStatic then
      libstdcxxLinkFlags
    else
      libstdcxxLinkFlags + ''"-lm",'';

  # Only a dynamic executable may carry them: a static-pie with an rpath or an
  # interpreter links and then crashes at startup (cc_toolchain_config.bzl,
  # fully_static_link).
  defaultDynamicLinkFlags = pkgs.lib.optionalString (!isZig && !isWindows && !effectiveStatic) ''
    "-Wl,-rpath,${effectiveGcc.cc.lib or effectiveGcc.cc}/lib",
    "-Wl,-rpath,${effectiveGcc.cc}/lib",
    "-Wl,-rpath,${libc}/lib",
    "-Wl,--dynamic-linker=${dynamicLinker}",
  '';

  linkFlagsReplaced = effectiveTarget ? linkFlags;
  linkFlags = effectiveTarget.linkFlags or defaultLinkFlags;
  dynamicLinkFlags = if linkFlagsReplaced then "" else defaultDynamicLinkFlags;
  # A choice separate from target.linkFlags, since the libraries follow a target's linkopts.
  linkLibs = effectiveTarget.linkLibs or (if linkFlagsReplaced then "" else defaultLinkLibs);

  # glibc's archives, for fully_static_link on a dynamic Linux toolchain.
  libcStatic =
    if needsDynamicLinker && libc != null && builtins.elem "static" (libc.outputs or [ ]) then
      libc.static
    else
      null;

  # Include directories for libc (empty if bare metal)
  libcIncludeDirs =
    pkgs.lib.optional (libcDev != null) "${libcDev}/include"
    ++ pkgs.lib.optional (threadsDev != null) "${threadsDev}/include";

  libcIsystemFlags =
    (
      if libcDev != null then
        ''
          "-isystem", "@DEPS@/libc-dev/include",
        ''
      else
        ""
    )
    + (
      if threadsDev != null then
        ''
          "-isystem", "@DEPS@/threads-dev/include",
        ''
      else
        ""
    );

  fortifyIncludeDirs = pkgs.lib.optional (fortifyHeaders != null) "${fortifyHeaders}/include";

  # Bazel platform constraints
  cpuConstraint = platform.cpuConstraint targetCpu;
  osConstraint = platform.osConstraint targetOs;

  # The C environment, so that toolchain resolution can tell a freestanding
  # toolchain from a hosted one for the same triple, and a target that needs
  # one can say so with target_compatible_with.
  envConstraint =
    if freestanding then
      "@flazel//bazel/constraints:freestanding"
    else
      "@flazel//bazel/constraints:hosted";

  # cpu, os and C environment cannot tell apart toolchains for one target;
  # the generated cc_toolchain value can.
  targetConstraints = ''["${cpuConstraint}", "${osConstraint}", "${envConstraint}", "//constraint:cc_toolchain"]'';

  # Exec platform = the host that runs the compiler, derived from the build
  # platform instead of assuming x86_64-linux.
  execCpuConstraint = platform.cpuConstraint pkgs.stdenv.buildPlatform.parsed.cpu.name;
  execOsConstraint = platform.osConstraint pkgs.stdenv.buildPlatform.parsed.kernel.name;

  # Whether the target has the build machine's CPU and OS.
  targetsBuildMachine = cpuConstraint == execCpuConstraint && osConstraint == execOsConstraint;
  # Whether it can build for the build machine, and so build exec tools.
  targetsBuildPlatform = targetsBuildMachine && !freestanding;

  # A clang wrapper names its drivers with its target prefix, empty for the build
  # machine; flazel passes no --target, so the wrapper must be the target's.
  clangPrefix = toolchainClang.targetPrefix;
  clangDriver =
    name:
    if clangPrefix == "${targetTriple}-" || (clangPrefix == "" && targetsBuildMachine) then
      "${toolchainClang}/bin/${clangPrefix}${name}"
    else
      throw (
        "flazel: clang ${toolchainClang.name} has targetPrefix \"${clangPrefix}\", "
        + "which does not compile for this toolchain's target ${targetTriple}; "
        + "pass a clang wrapper for that target, such as a pkgsCross set's buildPackages.clang."
      );

  # Generate Bazel repos for each nixpkgs library
  nixpkgsRepos = builtins.mapAttrs (
    name: pkg:
    mkNixpkgsRepo {
      inherit
        pkgs
        name
        pkg
        ;
      static = effectiveStatic;
      inherit getTransitiveDeps;
      linkStub = if isZig then zigLinkStub else null;
    }
  ) nixpkgsLibs;

  # The real libraries may need a newer glibc than the target's, which lld refuses, so a zig
  # link takes stubs of their interface (README, Zig).
  zigLinkStub = {
    cc = pkgs.lib.concatStringsSep " " (
      [ "${ccToolchainBinaries}/bin/gcc" ] ++ zigDefaultFlags ++ zigNondebugFlags
    );
    readelf = "${effectiveLlvmBintools}/bin/llvm-readelf";
  };

  # CC toolchain binaries
  # Cross-compilers use prefixed names (e.g., aarch64-unknown-linux-musl-gcc)
  # Native compilers use unprefixed names (e.g., gcc)
  # Bazel tool_path names are canonical (gcc, g++, ar, etc.) regardless of actual compiler.
  # gcov wrapper: Bazel's collect_cc_coverage.sh uses gcov -i, but GCC 15+
  # removed the -i flag (replaced by -j/--json-format, available since GCC 9).
  # This wrapper translates -i to -j for GCC >= 9 so both old and new GCC work.
  mkGcovWrapper =
    realGcov:
    pkgs.writeShellScript "gcov-wrapper" ''
      REAL_GCOV="${realGcov}"
      major=$("$REAL_GCOV" --version | sed -n -E 's/^.*\s([0-9]+)\.[0-9]+\.[0-9]+\s?.*$/\1/p')
      if [ "''${major:-0}" -ge 9 ]; then
        args=()
        for arg in "$@"; do
          [ "$arg" = "-i" ] && arg="-j"
          args+=("$arg")
        done
        exec "$REAL_GCOV" "''${args[@]}"
      fi
      exec "$REAL_GCOV" "$@"
    '';

  # GNU ar and nm cannot see symbols inside LTO bitcode members without the
  # compiler's plugin: an archive indexed blind links undefined. LLVM's need none.
  ltoPlugin = "${effectiveGcc.cc}/libexec/gcc/${targetTriple}/${gccVersion}/liblto_plugin.so";

  # Header parsing passes -c, which clang reports unused under -fsyntax-only.
  # GCC reports `#pragma once` in the parsed header instead, which only GCC 15
  # can silence, so earlier GCC does not offer parse_headers at all.
  supportsHeaderParsing = clangFamily || pkgs.lib.versionAtLeast gccVersion "15";
  # --embed-dir came with #embed, in GCC 15 and clang 19; earlier ones reject it.
  supportsEmbedDir =
    if isZig then
      pkgs.lib.versionAtLeast effectiveLlvmBintools.version "19"
    else if isClang then
      pkgs.lib.versionAtLeast clangUnwrapped.version "19"
    else
      pkgs.lib.versionAtLeast gccVersion "15";
  # Clang's C driver leaves ASan's operator new and delete out unasked; zig links its own
  # sanitizer runtimes.
  sanitizerLinkFlags = pkgs.lib.optional isClang "-fsanitize-link-c++-runtime";
  # A sanitizer is supported where the toolchain's own link of a program needing
  # its runtime succeeds, for a cross toolchain as for a native one.
  sanitizerProbeFlags = {
    asan = "-fsanitize=address";
    ubsan = "-fsanitize=undefined,float-cast-overflow";
    tsan = "-fsanitize=thread";
  };
  # As cc_toolchain_config.bzl compiles and links an executable.
  executableProbeFlags =
    pkgs.lib.optionalString (objectFormat == "elf")
      {
        pic = "-fPIC";
        pie = "-fPIE ${if effectiveStatic then "-static-pie" else "-pie"}";
        pde = "-fno-pie -no-pie";
      }
      .${checkedRelocationModel}
    + pkgs.lib.optionalString (
      objectFormat == "elf" && effectiveStatic && checkedRelocationModel != "pie"
    ) " -static"
    + pkgs.lib.concatMapStrings (flag: " ${flag}") sanitizerLinkFlags;
  sanitizerProbeSource = pkgs.writeText "sanitizer_probe.c" ''
    volatile int i = 1;
    volatile double d = 1.5;
    int g[2];
    int main(void) { int s = i + 1; g[i] = s; return (int)d - 1 + g[0]; }
  '';
  # A static ASan or TSan executable does not start.
  probesSanitizer = name: name == "ubsan" || !effectiveStatic;
  linkFlagsFile = pkgs.writeText "link_flags" (linkFlags + "\n" + dynamicLinkFlags + "\n" + linkLibs);
  # The Starlark list's strings, NUL-separated: parsed, never evaluated.
  parseLinkFlags = pkgs.writeText "parse_link_flags.py" ''
    import ast, sys
    sys.stdout.write("\0".join(ast.literal_eval("[" + open(sys.argv[1]).read() + "\n]")))
  '';
  starlarkBool = b: if b then "True" else "False";
  moduleMapAttr = pkgs.lib.optionalString clangFamily "\n    module_map = \":module.modulemap\",";
  parseHeadersFlags =
    if clangFamily then
      [ "-Wno-unused-command-line-argument" ]
    else
      [ "-Wno-pragma-once-outside-header" ];

  objectFormat = platform.objectFormat targetOs;
  checkedRelocationModel =
    if
      !builtins.elem relocationModel [
        "pic"
        "pie"
        "pde"
      ]
    then
      throw "flazel: relocationModel is ${builtins.toJSON relocationModel}; it must be \"pic\", \"pie\" or \"pde\""
    else if relocationModel == "pie" && isBaremetal then
      throw "flazel: relocationModel = \"pie\" is impossible on bare metal: no startup code relocates a bare-metal executable. Use \"pde\" or \"pic\"."
    else if relocationModel == "pde" && objectFormat == "macho" then
      throw "flazel: relocationModel = \"pde\" is impossible on Mach-O, whose executables are always PIE. Use \"pie\" or \"pic\"."
    else
      relocationModel;

  # bin/gcc_checked, the compile and header-parse tool; links run bin/gcc. A header
  # parse gets the .h.processed that -fsyntax-only does not write, as rules_cc's
  # cc_wrapper.sh. A Bazel dependency file (under bazel-out/) naming an absolute
  # path outside the store fails the compile (README.md, embed_dirs). Builtins
  # only: this runs on every compile.
  checkedCompile = pkgs.writeShellScript "gcc_checked" ''
    out= dep_file= next=
    for arg in "$@"; do
      case $next in
        o) out=$arg next= ;;
        MF) dep_file=$arg next= ;;
        *)
          case $arg in
            -o) next=o ;;
            -MF) next=MF ;;
            -MF?*) dep_file=''${arg#-MF} ;;
          esac
          ;;
      esac
    done
    "''${0%/*}/gcc" "$@" || exit
    case $out in *.h.processed) : >"$out" ;; esac
    case $dep_file in bazel-out/*) ;; *) exit 0 ;; esac
    store=${builtins.storeDir}/
    read -r -d "" deps <"$dep_file"
    # An escaped space joins a path's words. A store path climbing out through ..
    # is not caught.
    deps=''${deps//\\ /$'\x1f'}
    stripped=''${deps//"$store"/}
    [[ $stripped =~ (^|[[:space:]])/ ]] || exit 0
    set -f
    for path in $deps; do
      case $path in
        "$store"*) ;;
        /*)
          path=''${path%:}
          echo "flazel: $dep_file names ''${path//$'\x1f'/\\ }, an absolute path outside ${builtins.storeDir}; the usual cause is a quoted #embed under clang: use #embed <pkg/file>." >&2
          exit 1
          ;;
      esac
    done
  '';

  # The shared library links' tool under "pie" and "pde".
  noSharedLibraries = pkgs.writeShellScript "no_shared_libraries" ''
    echo 'flazel: this toolchain links no shared libraries: they need PIC objects, and its mkConfig sets relocationModel = "${checkedRelocationModel}"' >&2
    exit 1
  '';

  # One zig cache per invocation, since a shared one would be an input no action declares; a
  # link starts from zigRuntimeSeed. A bare -g becomes -g2, which an earlier -g0 does not beat (README).
  zigDriver =
    name: args:
    pkgs.writeShellScript "zig-${name}" ''
      cache=$(${pkgs.coreutils}/bin/mktemp -d "''${TMPDIR:-/tmp}/flazel-zig.XXXXXXXX") || exit
      trap '${pkgs.coreutils}/bin/rm -rf -- "$cache"' EXIT
      links=${if name == "c++" then "1" else ""}
      argv=()
      for arg in "$@"; do
        case $arg in -c | -E | -S | -fsyntax-only) links= ;; esac
        ${pkgs.lib.optionalString (name == "c++") "[ \"$arg\" != -g ] || arg=-g2"}
        argv+=("$arg")
      done
      if [ -n "$links" ]; then
        # zig rewrites the manifests it hits, and only reads the objects they name.
        ${pkgs.coreutils}/bin/cp -r --no-preserve=mode ${zigRuntimeSeed}/h "$cache/h" &&
          ${pkgs.coreutils}/bin/mkdir "$cache/o" &&
          ${pkgs.coreutils}/bin/ln -s ${zigRuntimeSeed}/o/* "$cache/o/" || exit
      fi
      status=0
      ZIG_GLOBAL_CACHE_DIR=$cache ZIG_LOCAL_CACHE_DIR=$cache ${effectiveZig}/bin/zig ${args} "''${argv[@]}" \
        2>"$cache/stderr" || status=$?
      built=0
      [ -z "$links" ] ||
        built=$(${pkgs.findutils}/bin/find "$cache/o" -mindepth 1 -maxdepth 1 ! -type l | ${pkgs.coreutils}/bin/wc -l)
      miss="flazel: this link built $built runtime objects zigRuntimeSeed lacks (README, Zig)"
      # Half of Bazel's default --experimental_ui_max_stdouterr_bytes, past which it shows none of it.
      bound=524288
      size=$(${pkgs.coreutils}/bin/wc -c <"$cache/stderr")
      if [ "$size" -le "$bound" ]; then
        ${pkgs.coreutils}/bin/cat "$cache/stderr" >&2
        [ "$built" = 0 ] || echo "$miss" >&2
      else
        [ "$built" = 0 ] || echo "$miss" >&2
        echo "flazel: zig printed $size bytes; the last $bound follow" >&2
        ${pkgs.coreutils}/bin/tail -c "$bound" "$cache/stderr" >&2
      fi
      exit $status
    '';

  zigCompilerArgs = "-target ${zigTarget}";
  # Undo zig's defaults that gcc and clang lack (README, Zig); -g0 stays out of dbg, where it
  # would beat the dbg feature's -g.
  zigDefaultFlags = [ "-fno-sanitize=undefined" ];
  zigNondebugFlags = [ "-g0" ];
  # The link flags of opt, fastbuild and dbg, which alone decide the runtimes a link builds.
  zigSeedModes =
    let
      defaults = pkgs.lib.concatStringsSep " " zigDefaultFlags;
      nondebug = pkgs.lib.concatStringsSep " " zigNondebugFlags;
    in
    [
      "-O2 ${defaults} ${nondebug}"
      "-O0 ${defaults} ${nondebug}"
      "-O0 ${defaults}"
    ];

  # zig's own licence, which covers the compiler_rt it links in, ships only with its source.
  zigSourceLicense =
    if effectiveZig ? src then
      "${effectiveZig.src}/LICENSE"
    else
      throw "flazel: zig has no `src` to take its LICENSE from; pass a zig derivation that has one";

  zigRuntimeSeed = pkgs.runCommand "flazel-zig-runtime-${zigTarget}" { } ''
    export ZIG_GLOBAL_CACHE_DIR=$out ZIG_LOCAL_CACHE_DIR=$out
    echo 'int main() {}' > seed.cc
    ${pkgs.lib.concatMapStrings (mode: ''
      ${effectiveZig}/bin/zig c++ ${zigCompilerArgs} ${mode} ${executableProbeFlags} seed.cc -o seed 2>seed.err ||
        { cat seed.err >&2; exit 1; }
    '') zigSeedModes}
    rm -rf $out/tmp $out/z
  '';

  ccToolchainBinaries = pkgs.runCommand "cc-toolchain-bin" { } (
    if isZig then
      ''
        mkdir -p $out/bin

        link_or_stub() {
          if [ -e "$1" ]; then ln -s "$1" "$out/bin/$2"
          else ln -s "${pkgs.coreutils}/bin/false" "$out/bin/$2"; fi
        }

        ln -s ${zigDriver "c++" "c++ ${zigCompilerArgs}"} $out/bin/gcc
        ln -s ${zigDriver "c++" "c++ ${zigCompilerArgs}"} $out/bin/g++
        ln -s ${zigDriver "cpp" "c++ ${zigCompilerArgs} -E"} $out/bin/cpp
        ln -s ${zigDriver "ar" "ar"} $out/bin/ar
        ln -s ${effectiveLlvmBintools}/bin/llvm-nm $out/bin/nm
        ln -s ${effectiveLlvmBintools}/bin/llvm-objdump $out/bin/objdump
        ln -s ${effectiveLlvmBintools}/bin/llvm-objcopy $out/bin/objcopy
        ln -s ${effectiveLlvmBintools}/bin/llvm-strip $out/bin/strip
        ln -s ${effectiveLlvmBintools}/bin/ld.lld $out/bin/ld
        link_or_stub "${effectiveLlvmBintools}/bin/llvm-cov" gcov
        link_or_stub "${effectiveLlvmBintools}/bin/llvm-dwp" dwp
        link_or_stub "${effectiveLlvmBintools}/bin/llvm-profdata" llvm-profdata
      ''
    else if isClang then
      ''
        mkdir -p $out/bin

        link_or_stub() {
          if [ -e "$1" ]; then ln -s "$1" "$out/bin/$2"
          else ln -s "${pkgs.coreutils}/bin/false" "$out/bin/$2"; fi
        }

        ln -s ${clangDriver "clang"} $out/bin/gcc
        ln -s ${clangDriver "clang++"} $out/bin/g++
        ln -s ${clangDriver "cpp"} $out/bin/cpp
        ln -s ${effectiveLlvmBintools}/bin/ar $out/bin/ar
        ln -s ${effectiveLlvmBintools}/bin/llvm-nm $out/bin/nm
        ln -s ${effectiveLlvmBintools}/bin/llvm-objdump $out/bin/objdump
        ln -s ${effectiveLlvmBintools}/bin/llvm-objcopy $out/bin/objcopy
        ln -s ${effectiveLlvmBintools}/bin/llvm-strip $out/bin/strip
        ln -s ${effectiveLlvmBintools}/bin/ld.lld $out/bin/ld
        link_or_stub "${effectiveLlvmBintools}/bin/llvm-cov" gcov
        link_or_stub "${effectiveLlvmBintools}/bin/llvm-dwp" dwp
        link_or_stub "${effectiveLlvmBintools}/bin/llvm-profdata" llvm-profdata
      ''
    else
      ''
        mkdir -p $out/bin

        link_prefixed() {
          local dir=$1 name=$2
          if [ -e "$dir/${targetTriple}-$name" ]; then
            ln -s "$dir/${targetTriple}-$name" "$out/bin/$name"
          elif [ -e "$dir/$name" ]; then
            ln -s "$dir/$name" "$out/bin/$name"
          else
            ln -s "${pkgs.coreutils}/bin/false" "$out/bin/$name"
          fi
        }

        for name in gcc g++ cpp; do link_prefixed "${toolchainGcc}/bin" "$name"; done
        for name in ar nm objdump objcopy strip ld dwp; do link_prefixed "${binutils}/bin" "$name"; done

        # The plugin must precede ar's operation, so it cannot be a toolchain flag.
        if [ -e "${ltoPlugin}" ]; then
          for name in ar nm; do
            real=$(readlink -f $out/bin/$name)
            rm $out/bin/$name
            printf '#!%s\nexec "%s" --plugin "%s" "$@"\n' \
              "${pkgs.runtimeShell}" "$real" "${ltoPlugin}" > $out/bin/$name
            chmod +x $out/bin/$name
          done
        fi

        # gcov wrapper for Bazel coverage compatibility (see mkGcovWrapper)
        if [ -e "${effectiveGcc.cc}/bin/${targetTriple}-gcov" ]; then
          ln -s ${mkGcovWrapper "${effectiveGcc.cc}/bin/${targetTriple}-gcov"} $out/bin/gcov
        elif [ -e "${effectiveGcc.cc}/bin/gcov" ]; then
          ln -s ${mkGcovWrapper "${effectiveGcc.cc}/bin/gcov"} $out/bin/gcov
        else
          ln -s ${pkgs.coreutils}/bin/false $out/bin/gcov
        fi

        ln -s ${pkgs.coreutils}/bin/false $out/bin/llvm-profdata
      ''
  );

  # Builtin include directories: Clang needs both its own resource headers
  # and GCC's libstdc++ headers (Clang on NixOS uses libstdc++, not libc++).
  # share/ holds the sanitizer ignorelists Clang reads implicitly.
  builtinIncludeDirs =
    if isZig then
      map (dir: "${effectiveZig}/lib/zig/${dir}") [
        "include"
        "libcxx/include"
        "libcxxabi/include"
        "libunwind/include"
        "libc/include"
      ]
    else
      (
        if isClang then
          [
            "${toolchainClang}/resource-root/include"
            "${toolchainClang}/resource-root/share"
            "${effectiveGcc.cc}/include/c++/${gccVersion}"
            "${effectiveGcc.cc}/include/c++/${gccVersion}/${targetTriple}"
          ]
        else
          [
            "${effectiveGcc.cc}/include/c++/${gccVersion}"
            "${effectiveGcc.cc}/include/c++/${gccVersion}/${targetTriple}"
            "${effectiveGcc.cc}/lib/gcc/${targetTriple}/${gccVersion}/include"
            "${effectiveGcc.cc}/lib/gcc/${targetTriple}/${gccVersion}/include-fixed"
            "${effectiveGcc.cc}/${targetTriple}/sys-include"
            "${effectiveGcc.cc}/${targetTriple}/include"
          ]
      )
      ++ libcIncludeDirs
      ++ fortifyIncludeDirs
      ++ gccWrapperIncludePaths;

  # Every header of the builtin include directories, as rules_cc's
  # generate_system_module_map.sh; layering_check accepts system includes by it.
  systemModuleMap = pkgs.runCommand "module.modulemap" { } ''
    {
      echo 'module "crosstool" [system] {'
      for dir in ${pkgs.lib.escapeShellArgs builtinIncludeDirs}; do
        find -L "$dir" -type f 2>/dev/null
      done | LC_ALL=C sort -u | while read -r header; do
        echo "  textual header \"$header\""
      done
      echo '}'
    } > $out
  '';

  # Headers through the deps repo's symlinks, as Bazel's sandbox sees them; clang's builtin
  # ones by the path its -resource-dir names, which it then searches once: the first copy
  # of stdatomic.h would #include_next a second, which its include guard leaves empty.
  compileIsystemFlags =
    if isZig then
      ""
    else if isClang then
      ''
        "-isystem", "${toolchainClang}/resource-root/include",
        ${libcIsystemFlags}"-no-canonical-prefixes",
      ''
    else
      ''
        "-isystem", "@DEPS@/gcc-lib/lib/gcc/${targetTriple}/${gccVersion}/include",
        "-isystem", "@DEPS@/gcc-lib/lib/gcc/${targetTriple}/${gccVersion}/include-fixed",
        ${libcIsystemFlags}"-no-canonical-prefixes",
        "-fno-canonical-system-headers",
      '';

  # libstdc++'s headers, for C++ compiles only: its stdatomic.h would shadow the C one.
  cxxIsystemFlags = pkgs.lib.optionalString (!isZig) ''
    "-isystem", "@DEPS@/gcc-lib/include/c++/${gccVersion}",
    "-isystem", "@DEPS@/gcc-lib/include/c++/${gccVersion}/${targetTriple}",
  '';

  # module_map: clang only (layering_check); header parsing: supportsHeaderParsing.
  # The zig kind's attributes, each line ending at the next one's indent; every other kind
  # leaves them at cc_toolchain_config.bzl's defaults and its BUILD unchanged.
  zigBuildAttrs =
    let
      list = flags: "[${pkgs.lib.concatMapStringsSep ", " (flag: "\"${flag}\"") flags}]";
    in
    pkgs.lib.optionalString isZig (
      pkgs.lib.concatMapStrings (attr: "${attr},\n    ") [
        "runtimes_built_at_link = True"
        "no_runpath = True"
        "no_link_strip = True"
        "versioned_libraries_by_path = True"
        "driver_default_flags = ${list zigDefaultFlags}"
        "driver_nondebug_flags = ${list zigNondebugFlags}"
      ]
    );

  ccToolchainBuild = pkgs.writeText "BUILD.bazel" ''
    load("@rules_cc//cc:defs.bzl", "cc_toolchain")
    load(":cc_toolchain_config.bzl", "cc_toolchain_config")

    package(default_visibility = ["//visibility:public"])

    filegroup(name = "empty")
    filegroup(name = "all_files", srcs = glob(["bin/*"]) + ["@${depsRepoName}//:all"])
    filegroup(name = "compiler_files", srcs = glob(["bin/*"]) + ["@${depsRepoName}//:all"])
    filegroup(name = "linker_files", srcs = glob(["bin/*"]) + ["@${depsRepoName}//:all"])

    cc_toolchain_config(
        name = "local_config_cc_toolchain_config",
        target_system_name = "${if isZig then zigTarget else targetTriple}",
        target_cpu = "${targetCpu}",
        target_libc = "${libcName}",
        compiler = "${compilerIdentity}",
        builtin_include_directories = [
    ${pkgs.lib.concatMapStrings (dir: "        \"${dir}\",\n") builtinIncludeDirs}    ],
        deps = "@${depsRepoName}//:all",
        compile_isystem_flags = [
    ${compileIsystemFlags}    ],
        cxx_isystem_flags = [
    ${cxxIsystemFlags}    ],
        link_flags = [${linkFlags}
    ],
        dynamic_link_flags = [${dynamicLinkFlags}
    ],
        link_libs = [${linkLibs}
    ],
        libc_static = "${pkgs.lib.optionalString (libcStatic != null) "@DEPS@/libc-static/lib"}",
        link_flags_replaced = ${starlarkBool linkFlagsReplaced},
        cxx_standard = "${cxxStandard}",
        c_standard = "${cStandard}",
        freestanding = ${if freestanding then "True" else "False"},
        object_format = "${objectFormat}",
        loads_shared_objects = ${starlarkBool (platform.loadsSharedObjects targetOs)},
        is_clang = ${starlarkBool clangFamily},
        lto_flag = "${if clangFamily then "-flto=thin" else "-flto=auto"}",
        ${zigBuildAttrs}parse_headers_flags = [${
          pkgs.lib.concatMapStringsSep ", " (flag: "\"${flag}\"") parseHeadersFlags
        }],
        supports_embed_dir = ${starlarkBool supportsEmbedDir},
        supports_header_parsing = ${starlarkBool supportsHeaderParsing},
        supports_asan = @SUPPORTS_ASAN@,
        supports_ubsan = @SUPPORTS_UBSAN@,
        supports_tsan = @SUPPORTS_TSAN@,
        relocation_model = "${checkedRelocationModel}",
        links_statically = ${starlarkBool effectiveStatic},
    )

    cc_toolchain(
        name = "local_config_cc_toolchain",
        all_files = ":all_files",
        ar_files = ":all_files",
        as_files = ":all_files",
        compiler_files = ":compiler_files",
        dwp_files = ":empty",
        linker_files = ":linker_files",
        objcopy_files = ":all_files",
        strip_files = ":all_files",
        toolchain_config = ":local_config_cc_toolchain_config",
        supports_header_parsing = ${starlarkBool supportsHeaderParsing},${moduleMapAttr}
    )

    toolchain(
        name = "cc_toolchain",
        exec_compatible_with = ["${execCpuConstraint}", "${execOsConstraint}"],
        target_compatible_with = ${targetConstraints},
        toolchain = ":local_config_cc_toolchain",
        toolchain_type = "@bazel_tools//tools/cpp:toolchain_type",
    )

    # Platform for --platforms flag selection
    platform(
        name = "platform",
        constraint_values = ${targetConstraints},
    )
  '';

  # Bazel 9's default test toolchain wants every target constraint on the exec
  # platform, cc_toolchain too, which names a compiler, not a machine. This one
  # wants the target's cpu and os only. Dropped before Bazel 9 (nix_cc.bzl).
  testToolchainBuild = pkgs.writeText "BUILD.bazel" ''
    package(default_visibility = ["//visibility:public"])

    # Off under --use_target_platform_for_tests, as Bazel's default test
    # toolchain. Its other switch, incompatible_use_default_test_toolchain, is
    # private to @bazel_tools, so no config_setting here can read it.
    config_setting(
        name = "use_default_test_toolchain",
        values = {"use_target_platform_for_tests": "false"},
    )

    toolchain(
        name = "test_toolchain",
        exec_compatible_with = ["${cpuConstraint}", "${osConstraint}"],
        target_compatible_with = ${targetConstraints},
        target_settings = [":use_default_test_toolchain"],
        toolchain = "@bazel_tools//tools/test:empty_toolchain",
        toolchain_type = "@bazel_tools//tools/test:default_test_toolchain_type",
    )
  '';

  # Checked-in static rule (buildifier/parse covered); the BUILD below
  # instantiates it with this toolchain's dynamic values as attributes.
  ccToolchainConfigBzl = ./cc_toolchain_config.bzl;

  localConfigCc = pkgs.runCommand "local_config_cc" { nativeBuildInputs = [ pkgs.python3 ]; } ''
    mkdir -p $out/bin $out/test
    cp ${ccToolchainBuild} $out/${generatedBuild}
    cp ${testToolchainBuild} $out/test/${generatedBuild}
    cp ${ccToolchainConfigBzl} $out/cc_toolchain_config.bzl
    ${pkgs.lib.optionalString clangFamily "cp ${systemModuleMap} $out/module.modulemap"}
    ${pkgs.lib.optionalString isZig ''
      # llvmBintools has to be zig's own LLVM release: its objdump and nm read zig's objects.
      zig_llvm=$(ZIG_GLOBAL_CACHE_DIR=$TMPDIR/zig ${effectiveZig}/bin/zig cc --version | sed -n 's/^clang version \([0-9]*\)\..*/\1/p')
      bintools_llvm=$(${effectiveLlvmBintools}/bin/llvm-nm --version | sed -n 's/.*LLVM version \([0-9]*\)\..*/\1/p')
      if [ -z "$zig_llvm" ] || [ "$zig_llvm" != "$bintools_llvm" ]; then
        echo "flazel: zig is built on LLVM ''${zig_llvm:-?}, llvmBintools is LLVM ''${bintools_llvm:-?}; pass the bintools of zig's release" >&2
        exit 1
      fi
    ''}
    cp -r ${ccToolchainBinaries}/bin/* $out/bin/
    ln -s ${checkedCompile} $out/bin/gcc_checked
    ${pkgs.lib.optionalString (
      checkedRelocationModel != "pic"
    ) "ln -s ${noSharedLibraries} $out/bin/no_shared_libraries"}
    python3 ${parseLinkFlags} ${linkFlagsFile} >link_flags
    mapfile -d "" -t link_flags <link_flags
    link_flags=("''${link_flags[@]//@DEPS@/${localConfigCcDeps}}")
    log=$out/sanitizer_probe.log
    printf 'link flag: %s\n' "''${link_flags[@]}" >>$log
    probe() {
      local status=0
      ${ccToolchainBinaries}/bin/gcc ${sanitizerProbeSource} -o probe $1 ${executableProbeFlags} "''${link_flags[@]}" \
        >>$log 2>&1 || status=$?
      echo "exit $status" >>$log
      [ $status = 0 ] && echo True || echo False
    }
    ${pkgs.lib.concatStrings (
      pkgs.lib.mapAttrsToList (name: flags: ''
        echo "== ${name}" >>$log
        substituteInPlace $out/${generatedBuild} --replace-fail @SUPPORTS_${pkgs.lib.toUpper name}@ ${
          if probesSanitizer name then
            ''"$(probe ${pkgs.lib.escapeShellArg flags})"''
          else
            "False; echo 'static link: not probed' >>$log"
        }
      '') sanitizerProbeFlags
    )}
  '';

  # Toolchain dependencies - conditionally include libc
  # Both GCC and Clang toolchains need gcc-lib (for libstdc++ headers)
  localConfigCcDeps = pkgs.runCommand "local_config_cc_toolchain_deps" { } (
    if isZig then
      # bin/ names zig's store paths, so the deps repo carries only the licences of what a link
      # puts in every executable: libc++, libc++abi, libunwind, and zig's compiler_rt.
      ''
        mkdir -p $out/licenses
        echo 'package(default_visibility = ["//visibility:public"])' > $out/${generatedBuild}
        echo 'filegroup(name = "all", srcs = glob(["**/*"]))' >> $out/${generatedBuild}
        echo 'filegroup(name = "runtime_licenses", srcs = glob(["licenses/*"]))' >> $out/${generatedBuild}
        for runtime in libcxx libcxxabi libunwind; do
          ln -s ${effectiveZig}/lib/zig/$runtime/LICENSE.TXT $out/licenses/$runtime.txt
        done
        ln -s ${zigSourceLicense} $out/licenses/zig.txt
      ''
    else
      ''
        mkdir -p $out
        echo 'package(default_visibility = ["//visibility:public"])' > $out/${generatedBuild}
        echo 'filegroup(name = "all", srcs = glob(["**/*"]))' >> $out/${generatedBuild}
        ln -s ${effectiveGcc} $out/gcc
        ln -s ${effectiveGcc.cc} $out/gcc-lib
        # gcc's "lib" output holds the shared libstdc++.so (the "out" output above
        # has only the static .a). Exposed so the link search path can prefer the
        # shared C++ runtime for both gcc and clang.
        ln -s ${effectiveGcc.cc.lib or effectiveGcc.cc} $out/gcc-lib-shared
        ${if libc != null then "ln -s ${libc} $out/libc" else ""}
        ${if libcStatic != null then "ln -s ${libcStatic} $out/libc-static" else ""}
        ${if libcDev != null then "ln -s ${libcDev} $out/libc-dev" else ""}
        ln -s ${if isClang then effectiveLlvmBintools else binutils} $out/binutils
        ${if threads != null then "ln -s ${threads} $out/threads" else ""}
        ${if threadsDev != null then "ln -s ${threadsDev} $out/threads-dev" else ""}
      ''
  );

  # Nix store paths for toolchain and libs (read-only)
  # Structure: toolchains/<name>/cc/, toolchains/<name>/deps/, libs/<lib>_<name>/
  bazelNixDeps =
    assert zigChecked;
    pkgs.runCommand "bazel-nix-deps-${toolchainName}" { } ''
      mkdir -p $out/toolchains/${toolchainName} $out/libs
      ln -s ${localConfigCc} $out/toolchains/${toolchainName}/cc
      ln -s ${localConfigCcDeps} $out/toolchains/${toolchainName}/deps
      ${builtins.concatStringsSep "\n" (
        pkgs.lib.mapAttrsToList (name: repo: ''
          ln -s ${repo} $out/libs/${name}_${toolchainName}
        '') nixpkgsRepos
      )}
    '';
in
{
  inherit
    buildPkgs
    binutils
    libc
    libcDev
    nixpkgsLibs
    nixpkgsRepos
    bazelNixDeps
    isBaremetal
    toolchainName
    targetsBuildPlatform
    ;
  # Export effectiveStatic as 'static' so consumers see the resolved value
  static = effectiveStatic;
  relocationModel = checkedRelocationModel;
  gcc = effectiveGcc;
  target = effectiveTarget;
}
