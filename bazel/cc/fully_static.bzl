"""fully_static_binary: an executable linked fully static from ordinary cc_library objects."""

load("@rules_cc//cc:find_cc_toolchain.bzl", "find_cc_toolchain", "use_cc_toolchain")
load("@rules_cc//cc/common:cc_common.bzl", "cc_common")
load("@rules_cc//cc/common:cc_info.bzl", "CcInfo")
load(":static_form.bzl", "FlazelStaticFormInfo")

_StaticFormsInfo = provider(
    doc = "The static forms of the nixpkgs libraries under a target.",
    fields = {"forms": "depset of FlazelStaticFormInfo"},
)

_DEP_ATTRS = ["deps", "implementation_deps"]

def _static_forms_aspect_impl(target, ctx):
    direct = [target[FlazelStaticFormInfo]] if FlazelStaticFormInfo in target else []
    transitive = []
    for name in _DEP_ATTRS:
        for dep in getattr(ctx.rule.attr, name, []):
            if _StaticFormsInfo in dep:
                transitive.append(dep[_StaticFormsInfo].forms)
    return [_StaticFormsInfo(forms = depset(direct, transitive = transitive))]

_static_forms_aspect = aspect(
    implementation = _static_forms_aspect_impl,
    attr_aspects = _DEP_ATTRS,
)

# Every non-alwayslink archive, the consumer's and each nixpkgs library's static form, goes
# into one GROUP, last, so the link needs no order among them: no Bazel edge says that
# libclang needs llvm, or that a nixpkgs library calls back into a consumer library.
def _static_linking_context(ctx, linking_context, forms, feature_configuration, cc_toolchain):
    nixpkgs = {}
    for form in forms:
        if form.error:
            fail(form.error)
        nixpkgs[form.owner] = form.archive
    kept = []
    grouped = {}
    for li in linking_context.linker_inputs.to_list():
        if li.owner in nixpkgs:
            continue
        libraries = []
        for library in li.libraries:
            # An executable links static_library where both exist, as rules_cc does.
            archive = library.static_library or library.pic_static_library
            if archive and not library.alwayslink:
                grouped[archive] = None
            else:
                libraries.append(library)
        kept.append(cc_common.create_linker_input(
            owner = li.owner,
            libraries = depset(libraries),
            user_link_flags = li.user_link_flags,
            additional_inputs = depset(li.additional_inputs),
            linkstamps = depset(li.linkstamps),
        ))
    for archive in nixpkgs.values():
        if archive:
            grouped[archive] = None
    archives = grouped.keys()
    if archives:
        group = ctx.actions.declare_file(ctx.label.name + ".group.a")
        ctx.actions.write(group, "GROUP (\n" + "".join([a.path + "\n" for a in archives]) + ")\n")
        library = cc_common.create_library_to_link(
            actions = ctx.actions,
            feature_configuration = feature_configuration,
            cc_toolchain = cc_toolchain,
            static_library = group,
        )
        kept.append(cc_common.create_linker_input(owner = ctx.label, libraries = depset([library])))

    # rules_cc reads linker inputs in topological order; another order would reverse them.
    return cc_common.create_linking_context(linker_inputs = depset(kept, order = "topological")), archives

def _fully_static_binary_impl(ctx):
    cc_toolchain = find_cc_toolchain(ctx)
    configured = cc_common.configure_features(
        ctx = ctx,
        cc_toolchain = cc_toolchain,
        requested_features = ctx.features,
        unsupported_features = ctx.disabled_features,
    )
    linking_context = cc_common.merge_cc_infos(cc_infos = [dep[CcInfo] for dep in ctx.attr.deps]).linking_context
    additional_inputs = []

    # Their runtimes do not link statically, and a tool the configuration instruments
    # stays instrumented: the target links as cc_binary would.
    instrumented = any([
        cc_common.is_enabled(feature_configuration = configured, feature_name = name)
        for name in ["asan", "tsan"]
    ])
    if instrumented:
        feature_configuration = configured
    else:
        feature_configuration = cc_common.configure_features(
            ctx = ctx,
            cc_toolchain = cc_toolchain,
            requested_features = ctx.features + ["fully_static_link"],
            # The GROUP script names its archives by unmapped paths.
            unsupported_features = ctx.disabled_features + ["cpp_link_path_mapping"],
        )
        if not cc_common.is_enabled(feature_configuration = feature_configuration, feature_name = "fully_static_link"):
            fail("{}: the C++ toolchain has no fully_static_link feature, or the build disables it.".format(ctx.label))
        forms = depset(transitive = [dep[_StaticFormsInfo].forms for dep in ctx.attr.deps]).to_list()
        linking_context, additional_inputs = _static_linking_context(
            ctx,
            linking_context,
            forms,
            feature_configuration,
            cc_toolchain,
        )

    outputs = cc_common.link(
        actions = ctx.actions,
        name = ctx.label.name,
        feature_configuration = feature_configuration,
        cc_toolchain = cc_toolchain,
        linking_contexts = [linking_context],
        output_type = "executable",
        link_deps_statically = True,
        additional_inputs = additional_inputs,
    )
    executable = outputs.executable
    runfiles = ctx.runfiles(files = [executable]).merge_all([dep[DefaultInfo].default_runfiles for dep in ctx.attr.deps])
    return [
        DefaultInfo(files = depset([executable]), executable = executable, runfiles = runfiles),
        coverage_common.instrumented_files_info(ctx, dependency_attributes = ["deps"]),
    ]

fully_static_binary = rule(
    implementation = _fully_static_binary_impl,
    doc = """An executable linked from `deps` with no dynamic dependency at all.

Compiles nothing: `deps` are the same cc_library objects every other target links, and
`main` lives in one of them. Each nixpkgs library in the closure links its static form,
and every non-alwayslink archive links from one GROUP.
Under asan or tsan, whose runtimes do not link statically, it links as cc_binary would.
""",
    attrs = {
        "deps": attr.label_list(
            mandatory = True,
            providers = [CcInfo],
            aspects = [_static_forms_aspect],
        ),
    },
    executable = True,
    fragments = ["cpp"],
    toolchains = use_cc_toolchain(),
)
