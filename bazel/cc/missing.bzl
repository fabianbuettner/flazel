"""A target that fails analysis, for a library or file set a configuration cannot provide.

Not a fetch or load failure: an unconfigured query follows every select() branch, so it
would fail on a target no build of the queried one uses.
"""

def _impl(ctx):
    fail(ctx.attr.message)

missing_library = rule(
    implementation = _impl,
    attrs = {"message": attr.string(mandatory = True)},
)
