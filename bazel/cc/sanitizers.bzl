"""The sanitizer features every flazel toolchain defines, and what a transition drops of them."""

# Every toolchain defines each of these, refusing the ones it cannot link (cc_toolchain_config.bzl).
SANITIZER_FEATURES = ["asan", "ubsan", "float_cast_overflow", "tsan"]

def without_sanitizer_features(features):
    """`features` without the sanitizer features, every other entry kept in order.

    --features reaches every target configuration, a transition's included, and a
    toolchain refuses a sanitizer it cannot link, so a transition to a platform that may
    lack one sets `//command_line_option:features` to this.

    Args:
      features: the transition's `settings["//command_line_option:features"]`.

    Returns:
      The list to return for `//command_line_option:features`.
    """
    return [f for f in features if f not in SANITIZER_FEATURES]
