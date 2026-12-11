"""Builds its deps for another platform, with or without the sanitizer features."""

load("@flazel//bazel/cc:sanitizers.bzl", "without_sanitizer_features")

_FEATURES = "//command_line_option:features"
_PLATFORMS = "//command_line_option:platforms"

def _to_platform_impl(settings, attr):
    features = settings[_FEATURES]
    return {
        _FEATURES: without_sanitizer_features(features) if attr.drop_sanitizers else features,
        _PLATFORMS: [str(attr.platform)],
    }

_to_platform = transition(
    implementation = _to_platform_impl,
    inputs = [_FEATURES],
    outputs = [_FEATURES, _PLATFORMS],
)

def _on_platform_impl(ctx):
    return [DefaultInfo(files = depset(transitive = [dep[DefaultInfo].files for dep in ctx.attr.deps]))]

on_platform = rule(
    implementation = _on_platform_impl,
    attrs = {
        "deps": attr.label_list(cfg = _to_platform),
        "drop_sanitizers": attr.bool(mandatory = True),
        "platform": attr.label(mandatory = True),
    },
)
