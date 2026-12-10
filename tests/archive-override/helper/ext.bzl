"""The extension of helper's MODULE.bazel: a hub whose target is the spoke's file."""

load("@bazel_tools//tools/build_defs/repo:http.bzl", "http_file")

def _hub_impl(rctx):
    rctx.file("BUILD.bazel", 'alias(name = "data", actual = "@spoke//file", visibility = ["//visibility:public"])\n')

_hub = repository_rule(implementation = _hub_impl)

def _plain_impl(rctx):
    rctx.file("BUILD.bazel", "")

_plain = repository_rule(implementation = _plain_impl)

def _ext_impl(_mctx):
    http_file(
        name = "spoke",
        sha256 = "57c193f93f7fce3b03ddcebb989e2a549a0e911e156655e7a5797a6ff14a23f6",
        urls = ["https://bcr.bazel.build/modules/lz4/1.9.4/patches/module_dot_bazel.patch"],
    )
    _hub(name = "hub")
    _plain(name = "versions")
    _plain(name = "devonly")

ext = module_extension(implementation = _ext_impl)
