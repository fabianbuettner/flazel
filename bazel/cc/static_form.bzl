"""A nixpkgs library's static form, which only fully_static_binary reads."""

load("@rules_cc//cc/common:cc_info.bzl", "CcInfo")

FlazelStaticFormInfo = provider(
    doc = "A nixpkgs library's static form, beside the dynamic CcInfo every other rule links.",
    fields = {
        "owner": "Label owning the dynamic linker input the static form replaces.",
        "archive": "The GROUP script naming the closure's archives; None where it has none.",
        "error": "Why there is no static form, or None.",
    },
)

def _nix_library_impl(ctx):
    if ctx.file.static and ctx.attr.static_error:
        fail("nix_library takes at most one of static and static_error.")
    dynamic = ctx.attr.dynamic
    return [
        dynamic[CcInfo],
        DefaultInfo(files = dynamic[DefaultInfo].files, runfiles = dynamic[DefaultInfo].default_runfiles),
        FlazelStaticFormInfo(
            owner = dynamic.label,
            archive = ctx.file.static,
            error = ctx.attr.static_error or None,
        ),
    ]

nix_library = rule(
    implementation = _nix_library_impl,
    doc = "The dynamic library every rule links, carrying its static form for fully_static_binary.",
    attrs = {
        "dynamic": attr.label(mandatory = True, providers = [CcInfo]),
        "static": attr.label(allow_single_file = [".a"]),
        "static_error": attr.string(),
    },
    # Declared, not only returned: aspects such as cc_shared_library's select targets by it.
    provides = [CcInfo, FlazelStaticFormInfo],
)
