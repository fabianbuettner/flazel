"""target_name: the selected C++ toolchain's target_gnu_system_name, written to <name>.txt."""

load("@rules_cc//cc:find_cc_toolchain.bzl", "find_cc_toolchain", "use_cc_toolchain")

def _target_name_impl(ctx):
    out = ctx.actions.declare_file(ctx.label.name + ".txt")
    ctx.actions.write(out, find_cc_toolchain(ctx).target_gnu_system_name + "\n")
    return [DefaultInfo(files = depset([out]))]

target_name = rule(
    implementation = _target_name_impl,
    toolchains = use_cc_toolchain(),
    fragments = ["cpp"],
)
