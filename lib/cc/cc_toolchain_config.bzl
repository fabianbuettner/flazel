"""Flazel CC toolchain config rule.

Checked-in (so buildifier and `bazel`/parse can see it) instead of embedded as a
Nix string. The dynamic, per-toolchain values (target identifiers, include
directories, isystem/link flags, std versions, compiler flavor) come in as rule
attributes; everything else is static. lib/cc/toolchain.nix copies this file into
each generated toolchain repo and instantiates the rule with the right attrs.
"""

load("@flazel//bazel/cc:sanitizers.bzl", "SANITIZER_FEATURES")
load("@rules_cc//cc:action_names.bzl", "ACTION_NAMES")
load(
    "@rules_cc//cc:cc_toolchain_config_lib.bzl",
    "action_config",
    "artifact_name_pattern",
    "feature",
    "feature_set",
    "flag_group",
    "flag_set",
    "tool",
    "tool_path",
    "variable_with_value",
    "with_feature_set",
)
load("@rules_cc//cc/common:cc_common.bzl", "cc_common")
load("@rules_cc//cc/toolchains:cc_toolchain_config_info.bzl", "CcToolchainConfigInfo")

_COMPILE_ACTIONS = [
    ACTION_NAMES.c_compile,
    ACTION_NAMES.cpp_compile,
    ACTION_NAMES.cpp_header_parsing,
    ACTION_NAMES.cpp_module_compile,
    ACTION_NAMES.cpp_module_codegen,
    ACTION_NAMES.linkstamp_compile,
    ACTION_NAMES.assemble,
    ACTION_NAMES.preprocess_assemble,
]

# Not assembly: clang's integrated assembler rejects --embed-dir.
_EMBED_DIR_ACTIONS = [
    ACTION_NAMES.c_compile,
    ACTION_NAMES.cpp_compile,
    ACTION_NAMES.cpp_header_parsing,
]
_CXX_ACTIONS = [
    ACTION_NAMES.cpp_compile,
    ACTION_NAMES.cpp_header_parsing,
    ACTION_NAMES.cpp_module_compile,
    ACTION_NAMES.cpp_module_codegen,
    ACTION_NAMES.linkstamp_compile,
]
_CXX_CODEGEN_ACTIONS = [a for a in _CXX_ACTIONS if a != ACTION_NAMES.cpp_header_parsing]

# The C++ actions, header parsing included unless it parses C
# (parse_headers_as_c); every C++-only flag goes through this. A flag_group takes no
# empty list (zig's C++ include directories are its own).
def _cxx_flag_sets(flags):
    if not flags:
        return []
    return [
        flag_set(
            actions = _CXX_CODEGEN_ACTIONS,
            flag_groups = [flag_group(flags = flags)],
        ),
        flag_set(
            actions = [ACTION_NAMES.cpp_header_parsing],
            flag_groups = [flag_group(flags = flags)],
            with_features = [with_feature_set(not_features = ["parse_headers_as_c"])],
        ),
    ]

# Header parsing gets the compile's -O and -D flags, as in rules_cc, whose opt
# and dbg flags cover all_compile_actions (unix_cc_toolchain_config.bzl).
_SOURCE_ACTIONS = [
    ACTION_NAMES.c_compile,
    ACTION_NAMES.cpp_compile,
    ACTION_NAMES.cpp_header_parsing,
]

# Actions that read module maps, as in rules_cc's layering_check_features.
_MODULE_MAP_ACTIONS = [
    ACTION_NAMES.c_compile,
    ACTION_NAMES.cpp_compile,
    ACTION_NAMES.cpp_header_parsing,
    ACTION_NAMES.cpp_module_compile,
]
_LINK_ACTIONS = [
    ACTION_NAMES.cpp_link_executable,
    ACTION_NAMES.cpp_link_dynamic_library,
    ACTION_NAMES.cpp_link_nodeps_dynamic_library,
]

def _link_input(type, flag):
    return flag_group(
        flags = [flag],
        expand_if_equal = variable_with_value(name = "libraries_to_link.type", value = type),
    )

def _whole_archive(flag):
    return flag_group(
        flags = [flag],
        expand_if_true = "libraries_to_link.is_whole_archive",
        expand_if_equal = variable_with_value(name = "libraries_to_link.type", value = "static_library"),
    )

# Replaces Bazel's legacy libraries_to_link, which wraps object file groups
# (generated sources) in --start-lib/--end-lib: ld.bfd rejects that, and other
# linkers drop the objects from a shared library. This toolchain declares no
# supports_start_end_lib, so groups link as plain objects. A driver without -l:<file>
# (zig) takes a versioned library by its path; its DT_NEEDED entry is still the soname.
def _libraries_to_link_feature(versioned_by_path):
    return feature(
        name = "libraries_to_link",
        flag_sets = [flag_set(
            actions = _LINK_ACTIONS,
            flag_groups = [
                flag_group(
                    iterate_over = "libraries_to_link",
                    expand_if_available = "libraries_to_link",
                    flag_groups = [
                        _whole_archive("-Wl,-whole-archive"),
                        flag_group(
                            flags = ["%{libraries_to_link.object_files}"],
                            iterate_over = "libraries_to_link.object_files",
                            expand_if_equal = variable_with_value(
                                name = "libraries_to_link.type",
                                value = "object_file_group",
                            ),
                        ),
                        _link_input("object_file", "%{libraries_to_link.name}"),
                        _link_input("interface_library", "%{libraries_to_link.name}"),
                        _link_input("static_library", "%{libraries_to_link.name}"),
                        _link_input("dynamic_library", "-l%{libraries_to_link.name}"),
                        _link_input(
                            "versioned_dynamic_library",
                            "%{libraries_to_link.path}" if versioned_by_path else "-l:%{libraries_to_link.name}",
                        ),
                        _whole_archive("-Wl,-no-whole-archive"),
                    ],
                ),
            ],
        )],
    )

# After the libraries and every toolchain link flag, so a target's linkopts can override
# one (-fno-sanitize-link-c++-runtime); only the runtime libraries follow them.
def _user_link_flags_feature():
    return feature(
        name = "user_link_flags",
        flag_sets = [flag_set(
            actions = _LINK_ACTIONS,
            flag_groups = [flag_group(
                flags = ["%{user_link_flags}"],
                iterate_over = "user_link_flags",
                expand_if_available = "user_link_flags",
            )],
        )],
    )

# Last, as an archive in the libraries or in linkopts may need them.
def _default_link_libs_features(ctx):
    if not ctx.attr.link_libs:
        return []
    return [feature(
        name = "default_link_libs",
        enabled = True,
        flag_sets = [flag_set(
            actions = _LINK_ACTIONS,
            flag_groups = [flag_group(flags = _with_deps_root(ctx, ctx.attr.link_libs))],
        )],
    )]

# PIC objects, one compile per source in every mode: prefer_pic_for_opt_binaries
# links them into -c opt executables too, which would otherwise compile each
# source twice. Executables link their libraries statically (no
# supports_dynamic_linker). Not on Windows, where -fPIC only warns; symbol
# interposition is ELF's, and clang warns that the flag is unused on Mach-O.
def _pic_features(elf):
    return [
        feature(name = "supports_pic", enabled = True),
        feature(name = "prefer_pic_for_opt_binaries", enabled = True),
        feature(
            name = "pic",
            enabled = True,
            flag_sets = [
                flag_set(
                    actions = _COMPILE_ACTIONS,
                    flag_groups = [flag_group(
                        flags = ["-fPIC"],
                        expand_if_available = "pic",
                    )],
                ),
            ] + ([
                flag_set(
                    actions = [ACTION_NAMES.c_compile] + _CXX_CODEGEN_ACTIONS,
                    flag_groups = [flag_group(
                        flags = ["-fno-semantic-interposition"],
                        expand_if_available = "pic",
                    )],
                ),
            ] if elf else []),
        ),
    ]

# ELF only. Neither mingw's ld nor ld64 has -z, and for PE -gsplit-dwarf makes
# gcc call an unprefixed objcopy.
def _elf_features(loads_shared_objects):
    return ([
        feature(
            # Eager binding, which makes the linker's default RELRO full RELRO. A
            # bare-metal ld has no dynamic linking and warns "-z now ignored".
            name = "bind_now",
            enabled = True,
            flag_sets = [flag_set(
                actions = _LINK_ACTIONS,
                flag_groups = [flag_group(flags = ["-Wl,-z,now"])],
            )],
        ),
    ] if loads_shared_objects else []) + [
        feature(
            name = "split_debug",
            enabled = True,
            flag_sets = [flag_set(
                actions = [ACTION_NAMES.c_compile, ACTION_NAMES.cpp_compile],
                flag_groups = [flag_group(flags = ["-gsplit-dwarf"])],
                with_features = [with_feature_set(features = ["dbg"])],
            )],
        ),
    ]

# Windows: .exe and .dll names, and DLLs copied beside the binaries
# that load them.
def _windows_features():
    return [
        feature(name = "targets_windows", enabled = True),
        feature(name = "copy_dynamic_libraries_to_binary", enabled = True),
    ]

# On C and C++ code generation, links included: LTO generates code there, and
# drops every -Wa when its objects disagree on them. lto_compiles: whether
# compiles under LTO, which write IR only, pass the flags too.
def _codegen_feature(name, flags, lto_compiles):
    return feature(
        name = name,
        enabled = True,
        flag_sets = [
            flag_set(
                actions = [ACTION_NAMES.c_compile] + _CXX_CODEGEN_ACTIONS,
                flag_groups = [flag_group(flags = flags)],
                with_features = [] if lto_compiles else [with_feature_set(not_features = ["lto"])],
            ),
            flag_set(
                actions = _LINK_ACTIONS,
                flag_groups = [flag_group(flags = flags)],
            ),
        ],
    )

def _mingw_gcc_features(target_cpu):
    if target_cpu not in ("x86_64", "i686"):
        return []

    # COFF counts sections in 16 bits, GCC emits one or more per COMDAT. GCC's
    # LTO plugin cannot read IR objects in the bigobj format.
    big_objects = _codegen_feature("big_objects", ["-Wa,-mbig-obj"], lto_compiles = False)
    if target_cpu == "x86_64":
        # GCC places some 32-byte-aligned stack objects 16 bytes off the Win64
        # stack's alignment, yet moves them with aligned AVX moves (GCC PR 54412).
        return [big_objects, _codegen_feature("unaligned_vector_moves", ["-Wa,-muse-unaligned-vector-move"], lto_compiles = True)]

    # Win32 aligns the stack to 4 bytes; GCC assumes 16 and spills SSE
    # values with movaps without realigning.
    return [big_objects, _codegen_feature("assume_4_byte_aligned_stack", ["-mincoming-stack-boundary=2"], lto_compiles = True)]

_WINDOWS_ARTIFACT_NAMES = [
    artifact_name_pattern(category_name = "executable", prefix = "", extension = ".exe"),
    artifact_name_pattern(category_name = "dynamic_library", prefix = "", extension = ".dll"),
]

# Clang-only features: emitted only for clang toolchains (see is_clang attr).
def _clang_features():
    return [
        feature(
            name = "template_diagnostics",
            flag_sets = _cxx_flag_sets([
                "-fdiagnostics-show-template-tree",
                "-ftemplate-backtrace-limit=0",
            ]),
        ),
        # As rules_cc's layering_check_features (unix_cc_toolchain_config.bzl).
        # module_maps only has a .cppmap written per target; it adds no flag.
        feature(name = "module_maps", enabled = True),
        feature(
            name = "use_module_maps",
            requires = [feature_set(features = ["module_maps"])],
            flag_sets = [flag_set(
                actions = _MODULE_MAP_ACTIONS,
                flag_groups = [flag_group(flags = [
                    "-fmodule-name=%{module_name}",
                    "-fmodule-map-file=%{module_map_file}",
                    # C++20 and later enable C++ modules, which Bazel's module
                    # maps are not; rules_cc adds this for clang 14+.
                    "-Xclang",
                    "-fno-cxx-modules",
                ])],
            )],
        ),
        feature(
            name = "layering_check",
            implies = ["use_module_maps"],
            flag_sets = [flag_set(
                actions = _MODULE_MAP_ACTIONS,
                flag_groups = [
                    flag_group(flags = [
                        "-fmodules-strict-decluse",
                        "-Wprivate-header",
                    ]),
                    flag_group(
                        iterate_over = "dependent_module_map_files",
                        flags = ["-fmodule-map-file=%{dependent_module_map_files}"],
                    ),
                ],
            )],
        ),
    ]

# "pie" and "pde": executables only, their model explicit on ELF rather than
# the compiler's configured default. PE has no such model; Mach-O executables
# are always PIE, and toolchain.nix refuses "pde" there. A pic feature without
# flags keeps rules_cc from adding its legacy one, which passes -fPIC, so
# --force_pic fails analysis. A static "pie" link is -static-pie alone: with
# -static the driver drops -pie, and with -pie it links a dynamic PIE.
def _executable_relocation_features(model, elf, links_statically):
    no_pic = [feature(name = "pic")]
    if not elf:
        return no_pic
    pie_link = "-static-pie" if links_statically else "-pie"
    compile_flag, link_flag = {"pde": ("-fno-pie", "-no-pie"), "pie": ("-fPIE", pie_link)}[model]
    return no_pic + [feature(
        name = "relocation_model",
        enabled = True,
        flag_sets = [
            flag_set(
                actions = _COMPILE_ACTIONS,
                flag_groups = [flag_group(flags = [compile_flag])],
            ),
            flag_set(
                actions = [ACTION_NAMES.cpp_link_executable],
                flag_groups = [flag_group(flags = [link_flag])],
                # fully_static_link links -static-pie in place of -pie.
                with_features = [with_feature_set(not_features = ["fully_static_link"])] if model == "pie" and not links_statically else [],
            ),
        ],
    )]

# Only static = true and fully_static_link link statically, as -static or -static-pie.
# The token after each -Xlinker is the linker's, as -Wl,-static is.
def _refuse_static_driver_flag(option, flags):
    linker_token = False
    for flag in flags:
        if linker_token:
            linker_token = False
        elif flag == "-Xlinker":
            linker_token = True
        elif flag in ["-static", "--static", "-static-pie"]:
            fail("flazel: target.%s passes %s: remove it and set static = true, which links -static, or -static-pie under relocationModel = \"pie\"." % (option, flag))

# README.md, "Fully static executables". Its no-op form keeps out rules_cc's legacy one,
# -static on every link; a marker fails analysis where it cannot be honoured.
def _fully_static_link_features(ctx, elf):
    if ctx.attr.object_format == "macho":
        return _unsupported_fully_static_link("macho_executables_are_dynamic")
    if not elf or ctx.attr.links_statically:
        return [feature(name = "fully_static_link")]
    if ctx.attr.link_flags_replaced:
        return _unsupported_fully_static_link("target_link_flags_replace_flazels")
    if not ctx.attr.libc_static:
        return _unsupported_fully_static_link("libc_has_no_static_archives")
    return [feature(
        name = "fully_static_link",
        provides = ["dynamic_sanitizer_runtime"],
        flag_sets = [flag_set(
            actions = [ACTION_NAMES.cpp_link_executable],
            flag_groups = [flag_group(flags = [
                "-static-pie" if ctx.attr.relocation_model == "pie" else "-static",
                "-L" + _with_deps_root(ctx, [ctx.attr.libc_static])[0],
            ])],
        )],
    )]

def _dynamic_link_flags_features(ctx):
    if not ctx.attr.dynamic_link_flags:
        return []
    return [feature(
        name = "dynamic_link_flags",
        enabled = True,
        flag_sets = [flag_set(
            actions = _LINK_ACTIONS,
            flag_groups = [flag_group(flags = _with_deps_root(ctx, ctx.attr.dynamic_link_flags))],
            with_features = [with_feature_set(not_features = ["fully_static_link"])],
        )],
    )]

def _unsupported_fully_static_link(marker):
    return [
        feature(name = marker, enabled = True, provides = ["fully_static_link_unsupported"]),
        feature(name = "fully_static_link", provides = ["fully_static_link_unsupported"]),
    ]

# A static ELF toolchain's -static; under "pie", _executable_relocation_features links -static-pie.
def _static_link_features(elf, links_statically, model):
    if not (elf and links_statically and model != "pie"):
        return []
    return [feature(
        name = "static_link",
        enabled = True,
        flag_sets = [flag_set(
            actions = _LINK_ACTIONS,
            flag_groups = [flag_group(flags = ["-static"])],
        )],
    )]

# Under "pie" and "pde" a shared library link fails, naming the model:
# README.md, relocationModel, says why it may not link silently.
def _no_shared_library_action_configs():
    return [
        action_config(
            action_name = name,
            enabled = True,
            tools = [tool(path = "bin/no_shared_libraries")],
        )
        for name in [ACTION_NAMES.cpp_link_dynamic_library, ACTION_NAMES.cpp_link_nodeps_dynamic_library]
    ]

# The legacy action configs' own implies, which an action_config replacing one
# must repeat.
_COMPILE_ACTION_IMPLIES = [
    "legacy_compile_flags",
    "user_compile_flags",
    "sysroot",
    "unfiltered_compile_flags",
    "compiler_input_flags",
    "compiler_output_flags",
]

# The compiles that write a Bazel dependency file run bin/gcc_checked
# (toolchain.nix), which refuses one naming an absolute path outside the store.
# Links and every other action keep the raw compiler.
def _checked_compile_action_configs():
    return [
        action_config(
            action_name = name,
            enabled = True,
            tools = [tool(path = "bin/gcc_checked")],
            implies = _COMPILE_ACTION_IMPLIES,
        )
        for name in [
            ACTION_NAMES.c_compile,
            ACTION_NAMES.cpp_compile,
            ACTION_NAMES.assemble,
            ACTION_NAMES.preprocess_assemble,
            ACTION_NAMES.cpp_module_compile,
        ]
    ]

# As rules_cc's parse_headers_support: a wrapper creates the .h.processed
# that the compiler does not write under -fsyntax-only, and parse_headers_as_c
# parses a target's headers as C.
def _parse_headers(ctx):
    if not ctx.attr.supports_header_parsing:
        return [], []
    flags = ["-fsyntax-only"] + ctx.attr.parse_headers_flags
    action_configs = [action_config(
        action_name = ACTION_NAMES.cpp_header_parsing,
        tools = [tool(path = "bin/gcc_checked")],
        flag_sets = [
            flag_set(
                flag_groups = [flag_group(flags = ["-xc++-header"] + flags)],
                with_features = [with_feature_set(not_features = ["parse_headers_as_c"])],
            ),
            flag_set(
                flag_groups = [flag_group(flags = ["-xc-header"] + flags)],
                with_features = [with_feature_set(features = ["parse_headers_as_c"])],
            ),
        ],
        implies = _COMPILE_ACTION_IMPLIES,
    )]
    features = [
        feature(name = "parse_headers"),
        feature(name = "parse_headers_as_c"),
    ]
    return action_configs, features

# #embed searches where a quoted #include does; README.md, embed_dirs, says why.
def _embed_dir_features(supported):
    if not supported:
        return []
    return [feature(
        name = "embed_dirs",
        enabled = True,
        flag_sets = [flag_set(
            actions = _EMBED_DIR_ACTIONS,
            flag_groups = [flag_group(
                flags = ["--embed-dir=%{quote_include_paths}"],
                iterate_over = "quote_include_paths",
                expand_if_available = "quote_include_paths",
            )],
        )],
    )]

# Every toolchain defines every sanitizer, since Bazel ignores a request for an undefined
# feature: where toolchain.nix's probe did not link the runtime, a request fails analysis.
def _sanitizer_features(ctx):
    # A driver that builds the runtimes at the link (zig) links the sanitizer's C++ runtime itself.
    link_flags = ["-fsanitize-link-c++-runtime"] if ctx.attr.is_clang and not ctx.attr.runtimes_built_at_link else []
    sanitizers = {
        "asan": (ctx.attr.supports_asan, _sanitizer_feature(
            "asan",
            ["-fsanitize=address", "-fno-omit-frame-pointer", "-fno-sanitize-recover=all"],
            ["-fsanitize=address"] + link_flags,
            provides = ["sanitizer", "dynamic_sanitizer_runtime"],
        )),
        "ubsan": (ctx.attr.supports_ubsan, _sanitizer_feature(
            "ubsan",
            ["-fsanitize=undefined", "-fno-sanitize-recover=undefined"],
            ["-fsanitize=undefined"] + link_flags,
            provides = [],
        )),
        "float_cast_overflow": (ctx.attr.supports_ubsan, _sanitizer_feature(
            "float_cast_overflow",
            ["-fsanitize=float-cast-overflow", "-fno-sanitize-recover=float-cast-overflow"],
            ["-fsanitize=float-cast-overflow"] + link_flags,
            provides = [],
        )),
        "tsan": (ctx.attr.supports_tsan, _sanitizer_feature(
            "tsan",
            ["-fsanitize=thread", "-fno-omit-frame-pointer"],
            ["-fsanitize=thread"] + link_flags,
            provides = ["sanitizer", "dynamic_sanitizer_runtime"],
        )),
    }
    if sorted(sanitizers.keys()) != sorted(SANITIZER_FEATURES):
        fail("flazel: the sanitizers defined here differ from SANITIZER_FEATURES")
    features = []
    for name in SANITIZER_FEATURES:
        supported, sanitizer = sanitizers[name]
        features += [sanitizer] if supported else _unsupported_sanitizer(name)
    return features

# The enabled marker and the request provide one symbol, so requesting the feature fails
# analysis with a message naming both.
def _unsupported_sanitizer(name):
    unsupported = name + "_unsupported"
    return [
        feature(name = name + "_runtime_unavailable", enabled = True, provides = [unsupported]),
        feature(name = name, provides = [unsupported]),
    ]

def _sanitizer_feature(name, compile_flags, link_flags, provides):
    return feature(
        name = name,
        provides = provides,
        flag_sets = [
            flag_set(
                actions = _COMPILE_ACTIONS,
                flag_groups = [flag_group(flags = compile_flags)],
            ),
            flag_set(
                actions = _LINK_ACTIONS,
                flag_groups = [flag_group(flags = link_flags)],
            ),
        ],
    )

# A link that builds the runtimes it links (zig's libc++, libunwind and compiler-rt) builds
# them at the optimization level it is given, unoptimized without one.
def _runtime_optimization(ctx, flag):
    if not ctx.attr.runtimes_built_at_link:
        return []
    return [flag_set(
        actions = _LINK_ACTIONS,
        flag_groups = [flag_group(flags = [flag])],
    )]

# The name of Bazel's legacy feature that gives executables a runpath to their shared
# libraries; defined here without flags, it keeps the legacy one out.
def _no_runpath_features(no_runpath):
    return [feature(name = "runtime_library_search_directories")] if no_runpath else []

# Likewise for the legacy feature that passes -Wl,-S, which zig's lld reads as dropping the
# whole symbol table and which keys the runtimes a link builds afresh.
def _no_link_strip_features(no_link_strip):
    return [feature(name = "strip_debug_symbols")] if no_link_strip else []

# @DEPS@ in flags is the deps repo's execroot path, known only here under
# bzlmod.
def _with_deps_root(ctx, flags):
    root = ctx.attr.deps.label.workspace_root
    return [flag.replace("@DEPS@", root) for flag in flags]

def _impl(ctx):
    targets_windows = ctx.attr.object_format == "pe"
    elf = ctx.attr.object_format == "elf"
    pic = ctx.attr.relocation_model == "pic"
    if elf:
        _refuse_static_driver_flag("linkFlags", ctx.attr.link_flags + ctx.attr.dynamic_link_flags)
        _refuse_static_driver_flag("linkLibs", ctx.attr.link_libs)
    if pic:
        relocation_features = [] if targets_windows else _pic_features(elf)
    else:
        relocation_features = _executable_relocation_features(ctx.attr.relocation_model, elf, ctx.attr.links_statically)
    parse_headers_action_configs, parse_headers_features = _parse_headers(ctx)

    # libc headers' GNU declarations via -U__STRICT_ANSI__, the GNU keywords an ISO dialect turns off via -fasm; ISO semantics stay.
    c_flags = ["-std=" + ctx.attr.c_standard, "-U__STRICT_ANSI__", "-fasm"]
    features = [
        _libraries_to_link_feature(ctx.attr.versioned_libraries_by_path),
        feature(
            # Headers of external repositories (every nixpkgs library) are system
            # headers, on every Bazel version: Bazel 9's cc_library passes its
            # `includes` with -I, earlier versions with -isystem.
            name = "external_include_paths",
            enabled = True,
            flag_sets = [flag_set(
                actions = _COMPILE_ACTIONS,
                flag_groups = [flag_group(
                    flags = ["-isystem", "%{external_include_paths}"],
                    iterate_over = "external_include_paths",
                    expand_if_available = "external_include_paths",
                )],
            )],
        ),
        feature(
            name = "compile_flags",
            enabled = True,
            # The C++ directories come first, as their headers #include_next the C ones.
            flag_sets = _cxx_flag_sets(_with_deps_root(ctx, ctx.attr.cxx_isystem_flags)) + [flag_set(
                actions = _COMPILE_ACTIONS,
                # mcfgthread's atomic.h includes __FILE__, an execroot-relative path;
                # Bazel adds "-iquote ." only for the main repository.
                flag_groups = [flag_group(flags = ["-iquote", "."] + _with_deps_root(ctx, ctx.attr.compile_isystem_flags))],
            )],
        ),
        feature(
            # Ahead of the sanitizer features, whose flags then win.
            name = "driver_defaults",
            enabled = True,
            flag_sets = ([flag_set(
                actions = _COMPILE_ACTIONS + _LINK_ACTIONS,
                flag_groups = [flag_group(flags = ctx.attr.driver_default_flags)],
            )] if ctx.attr.driver_default_flags else []) + ([flag_set(
                actions = _COMPILE_ACTIONS + _LINK_ACTIONS,
                flag_groups = [flag_group(flags = ctx.attr.driver_nondebug_flags)],
                with_features = [with_feature_set(not_features = ["dbg"])],
            )] if ctx.attr.driver_nondebug_flags else []),
        ),
        feature(
            # -ffreestanding asserts a freestanding environment (no hosted libc
            # semantics, program entry need not be main, __STDC_HOSTED__ == 0).
            # Compile-side counterpart to the bare-metal -nostdlib link posture;
            # driven by target.freestanding, not normally toggled per build.
            name = "freestanding",
            enabled = ctx.attr.freestanding,
            flag_sets = [flag_set(
                actions = _COMPILE_ACTIONS,
                flag_groups = [flag_group(flags = ["-ffreestanding"])],
            )],
        ),
        feature(
            name = "cxx_flags",
            enabled = True,
            # Linux g++ predefines _GNU_SOURCE for C++, mingw-w64's does not.
            flag_sets = _cxx_flag_sets(["-std=" + ctx.attr.cxx_standard] + (["-D_GNU_SOURCE"] if targets_windows else [])),
        ),
        feature(
            name = "c_flags",
            enabled = True,
            flag_sets = [
                flag_set(
                    actions = [ACTION_NAMES.c_compile],
                    flag_groups = [flag_group(flags = c_flags)],
                ),
                flag_set(
                    actions = [ACTION_NAMES.cpp_header_parsing],
                    flag_groups = [flag_group(flags = c_flags)],
                    with_features = [with_feature_set(features = ["parse_headers_as_c"])],
                ),
            ],
        ),
        feature(
            name = "link_flags",
            enabled = True,
            flag_sets = [flag_set(
                actions = _LINK_ACTIONS,
                flag_groups = [flag_group(flags = _with_deps_root(ctx, ctx.attr.link_flags))],
            )] if ctx.attr.link_flags else [],
        ),
        feature(
            name = "opt",
            flag_sets = [flag_set(
                actions = _SOURCE_ACTIONS,
                flag_groups = [flag_group(flags = ["-O2", "-DNDEBUG"])],
            )] + _runtime_optimization(ctx, "-O2"),
        ),
        feature(
            name = "dbg",
            flag_sets = [flag_set(
                actions = _SOURCE_ACTIONS,
                flag_groups = [flag_group(flags = ["-g", "-O0"])],
            )] + _runtime_optimization(ctx, "-O0"),
        ),
        feature(
            name = "warnings",
            flag_sets = [flag_set(
                actions = _COMPILE_ACTIONS,
                flag_groups = [flag_group(flags = [
                    "-Wall",
                    "-Wextra",
                ])],
            )],
        ),
        feature(
            name = "warnings_pedantic",
            flag_sets = [flag_set(
                actions = _COMPILE_ACTIONS,
                flag_groups = [flag_group(flags = [
                    "-Wpedantic",
                    "-Wconversion",
                    "-Wshadow",
                    "-Wcast-align",
                    "-Wdouble-promotion",
                    "-Wformat=2",
                ])],
            )] + _cxx_flag_sets([
                "-Wnon-virtual-dtor",
                "-Wold-style-cast",
                "-Woverloaded-virtual",
            ]),
        ),
        feature(
            name = "treat_warnings_as_errors",
            flag_sets = [flag_set(
                actions = _COMPILE_ACTIONS,
                flag_groups = [flag_group(flags = ["-Werror"])],
            )],
        ),
        feature(
            name = "glibcxx_assertions",
            enabled = True,
            flag_sets = _cxx_flag_sets(["-D_GLIBCXX_ASSERTIONS"]),
        ),
        feature(
            # _FORTIFY_SOURCE is a no-op without optimization: at -O0 glibc
            # disables it and warns. Gate it on the opt feature (the only one
            # that adds -O) so it applies exactly where it works, like
            # gc_sections below and split_debug.
            name = "fortify_source",
            enabled = True,
            flag_sets = [flag_set(
                actions = _COMPILE_ACTIONS,
                flag_groups = [flag_group(flags = ["-D_FORTIFY_SOURCE=3"])],
                with_features = [with_feature_set(features = ["opt"])],
            )],
        ),
        feature(
            name = "stack_protector_strong",
            enabled = True,
            flag_sets = [
                flag_set(
                    actions = _COMPILE_ACTIONS,
                    flag_groups = [flag_group(flags = ["-fstack-protector-strong"])],
                ),
                flag_set(
                    actions = _LINK_ACTIONS,
                    flag_groups = [flag_group(flags = ["-fstack-protector-strong"])],
                ),
            ],
        ),
        feature(
            name = "lto",
            flag_sets = [
                flag_set(
                    actions = _COMPILE_ACTIONS,
                    flag_groups = [flag_group(flags = [ctx.attr.lto_flag])],
                ),
                flag_set(
                    actions = _LINK_ACTIONS,
                    flag_groups = [flag_group(flags = [ctx.attr.lto_flag])],
                ),
            ],
        ),
        feature(
            name = "gc_sections",
            enabled = True,
            flag_sets = [
                flag_set(
                    actions = _SOURCE_ACTIONS,
                    flag_groups = [flag_group(flags = [
                        "-ffunction-sections",
                        "-fdata-sections",
                    ])],
                    with_features = [with_feature_set(features = ["opt"])],
                ),
                flag_set(
                    actions = _LINK_ACTIONS,
                    flag_groups = [flag_group(flags = ["-Wl,--gc-sections"])],
                    with_features = [with_feature_set(features = ["opt"])],
                ),
            ],
        ),
        feature(
            name = "hidden_visibility",
            flag_sets = _cxx_flag_sets([
                "-fvisibility=hidden",
                "-fvisibility-inlines-hidden",
            ]),
        ),
        feature(
            # -Wl,--gdb-index requires gold, lld, or mold; ld.bfd does not support it.
            # Off by default so projects that link with bfd (or run `bazel coverage`,
            # which forces dbg mode) do not break. Opt in via `--features=gdb_index`.
            name = "gdb_index",
            enabled = False,
            flag_sets = [flag_set(
                actions = _LINK_ACTIONS,
                flag_groups = [flag_group(flags = ["-Wl,--gdb-index"])],
                with_features = [with_feature_set(features = ["dbg"])],
            )],
        ),
        feature(
            name = "colored_diagnostics",
            enabled = True,
            flag_sets = [flag_set(
                actions = _COMPILE_ACTIONS,
                flag_groups = [flag_group(flags = ["-fdiagnostics-color=always"])],
            )],
        ),
        feature(
            name = "debug_prefix_map",
            enabled = True,
            flag_sets = [flag_set(
                actions = _COMPILE_ACTIONS,
                flag_groups = [flag_group(flags = [
                    "-ffile-prefix-map=/proc/self/cwd=.",
                ])],
            )],
        ),
        feature(
            name = "frame_pointer",
            enabled = True,
            flag_sets = [flag_set(
                actions = _SOURCE_ACTIONS,
                flag_groups = [flag_group(flags = ["-fno-omit-frame-pointer"])],
                with_features = [with_feature_set(features = ["dbg"])],
            )],
        ),
    ] + (_windows_features() if targets_windows else []) + relocation_features + _static_link_features(elf, ctx.attr.links_statically, ctx.attr.relocation_model) + _dynamic_link_flags_features(ctx) + _fully_static_link_features(ctx, elf) + (_elf_features(ctx.attr.loads_shared_objects) if elf else []) + (_clang_features() if ctx.attr.is_clang else []) + (_mingw_gcc_features(ctx.attr.target_cpu) if ctx.attr.compiler == "mingw-gcc" else []) + parse_headers_features + _embed_dir_features(ctx.attr.supports_embed_dir) + _sanitizer_features(ctx) + _no_runpath_features(ctx.attr.no_runpath) + _no_link_strip_features(ctx.attr.no_link_strip) + [_user_link_flags_feature()] + _default_link_libs_features(ctx)

    return cc_common.create_cc_toolchain_config_info(
        ctx = ctx,
        toolchain_identifier = "local_" + ctx.attr.target_system_name,
        host_system_name = "local",
        target_system_name = ctx.attr.target_system_name,
        target_cpu = ctx.attr.target_cpu,
        target_libc = ctx.attr.target_libc,
        compiler = ctx.attr.compiler,
        abi_version = "local",
        abi_libc_version = "local",
        cxx_builtin_include_directories = ctx.attr.builtin_include_directories,
        tool_paths = [
            tool_path(name = "gcc", path = "bin/gcc"),
            tool_path(name = "g++", path = "bin/g++"),
            tool_path(name = "cpp", path = "bin/cpp"),
            tool_path(name = "ar", path = "bin/ar"),
            tool_path(name = "nm", path = "bin/nm"),
            tool_path(name = "objdump", path = "bin/objdump"),
            tool_path(name = "objcopy", path = "bin/objcopy"),
            tool_path(name = "strip", path = "bin/strip"),
            tool_path(name = "ld", path = "bin/ld"),
            tool_path(name = "gcov", path = "bin/gcov"),
            tool_path(name = "dwp", path = "bin/dwp"),
            tool_path(name = "llvm-profdata", path = "bin/llvm-profdata"),
        ],
        features = features,
        action_configs = _checked_compile_action_configs() + parse_headers_action_configs + ([] if pic else _no_shared_library_action_configs()),
        artifact_name_patterns = _WINDOWS_ARTIFACT_NAMES if targets_windows else [],
    )

cc_toolchain_config = rule(
    implementation = _impl,
    attrs = {
        "builtin_include_directories": attr.string_list(mandatory = True),
        "c_standard": attr.string(mandatory = True),
        "compile_isystem_flags": attr.string_list(mandatory = True),
        "compiler": attr.string(mandatory = True),
        "cxx_isystem_flags": attr.string_list(mandatory = True),
        "cxx_standard": attr.string(mandatory = True),
        # The toolchain's deps repo, for the @DEPS@ substitution.
        "deps": attr.label(mandatory = True),
        # The rpath and interpreter flags only a dynamic executable may carry.
        "dynamic_link_flags": attr.string_list(mandatory = True),
        "freestanding": attr.bool(mandatory = True),
        # The zig kind's attributes (toolchain.nix, zigBuildAttrs) default to every other
        # kind's value, so only a zig toolchain's BUILD names them.
        # Flags that undo a compiler driver's defaults gcc and clang lack, on every compile and link.
        "driver_default_flags": attr.string_list(),
        # As driver_default_flags, outside the dbg compilation mode.
        "driver_nondebug_flags": attr.string_list(),
        "is_clang": attr.bool(mandatory = True),
        # glibc's archive directory under @DEPS@, or empty where libc has none.
        "libc_static": attr.string(mandatory = True),
        "link_flags": attr.string_list(mandatory = True),
        # Whether target.linkFlags replaced flazel's link flags.
        "link_flags_replaced": attr.bool(mandatory = True),
        # The runtime libraries: target.linkLibs, else flazel's unless target.linkFlags is set.
        "link_libs": attr.string_list(mandatory = True),
        # Whether the target OS loads shared objects; bare metal does not.
        "loads_shared_objects": attr.bool(mandatory = True),
        # Whether executables carry no runpath: their shared libraries resolve by soname on
        # the system they run on.
        "no_runpath": attr.bool(),
        # Whether links never strip, whatever --strip asks.
        "no_link_strip": attr.bool(),
        "lto_flag": attr.string(mandatory = True),
        # What the linker writes: pe is Windows.
        "object_format": attr.string(mandatory = True, values = ["elf", "macho", "pe"]),
        # Appended to the header-parse action's own flags.
        "parse_headers_flags": attr.string_list(mandatory = True),
        # Whether a link builds the runtimes it links, and so takes the mode's -O.
        "runtimes_built_at_link": attr.bool(),
        "target_cpu": attr.string(mandatory = True),
        "target_libc": attr.string(mandatory = True),
        "target_system_name": attr.string(mandatory = True),
        # Whether the compiler takes --embed-dir.
        "supports_embed_dir": attr.bool(mandatory = True),
        "supports_header_parsing": attr.bool(mandatory = True),
        # Whether the toolchain's own link of each sanitizer's runtime succeeded.
        "supports_asan": attr.bool(mandatory = True),
        "supports_tsan": attr.bool(mandatory = True),
        "supports_ubsan": attr.bool(mandatory = True),
        # Whether a versioned shared library links by its path rather than -l:<file>.
        "versioned_libraries_by_path": attr.bool(),
        # mkConfig's relocationModel.
        "relocation_model": attr.string(mandatory = True, values = ["pde", "pic", "pie"]),
        # Whether executables link statically; toolchain.nix leaves "pie"'s -static out.
        "links_statically": attr.bool(mandatory = True),
    },
    provides = [CcToolchainConfigInfo],
)
