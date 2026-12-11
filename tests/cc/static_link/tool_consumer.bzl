"""A rule taking a tool as an exec-configured single-file executable, and running it."""

def _impl(ctx):
    printed = ctx.actions.declare_file(ctx.label.name + ".txt")
    ctx.actions.run_shell(
        outputs = [printed],
        tools = [ctx.executable.tool],
        command = '"$1" > "$2"',
        arguments = [ctx.executable.tool.path, printed.path],
    )
    tool = ctx.actions.declare_file(ctx.label.name + ".tool")
    ctx.actions.symlink(output = tool, target_file = ctx.file.tool)
    return [DefaultInfo(files = depset([printed, tool]))]

tool_consumer = rule(
    implementation = _impl,
    attrs = {"tool": attr.label(executable = True, allow_single_file = True, cfg = "exec")},
)
