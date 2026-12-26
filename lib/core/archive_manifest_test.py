"""Unit tests of archive_manifest.py over recorded `bazel mod show_repo` dumps.

Usage: python3 -I archive_manifest_test.py ARCHIVE_MANIFEST_PY TESTDATA_DIR

testdata/show_repo/bazel<N>-<case>.txt is `bazel mod show_repo flazel@_
platforms@_` from tests/archive-override, flazel being a local_path_override
and platforms overridden as <case> says, recorded unedited but for scrubbed
local paths. The remote_patches case names an unresolvable patch URL, which
show_repo prints without fetching.

testdata/show_repo/bazel<N>-registry.txt is `bazel mod show_repo` of three
registry modules from tests/fetched-modules, scrubbed alike.

testdata/show_repo/bazel<N>-all_repos.txt holds blocks of `bazel mod show_repo
--all_repos`, each whole and in order but for scrubbed local paths, from a
project of tests/archive-override's helper module, zlib 1.3.2 (overlay files)
and a use_repo_rule http_file named two_urls with archive-override's urls.
"""
import hashlib
import importlib.util
import io
import os
import shutil
import stat
import subprocess
import sys
import tempfile
import unittest

MODULE_PY, TESTDATA = sys.argv[1], sys.argv[2]
spec = importlib.util.spec_from_file_location("archive_manifest", MODULE_PY)
am = importlib.util.module_from_spec(spec)
spec.loader.exec_module(am)
# Some tests replace observe; this is the one archive_manifest.py defines.
REAL_OBSERVE = am.observe

VERSIONS = (8, 9)
URL = ("https://github.com/bazelbuild/platforms/releases/download/1.0.0/"
       "platforms-1.0.0.tar.gz")
SHA = "3384eb1c30762704fbe38e440204e114154086c8fc8a8c2e3e28441028c019a8"
ARCHIVE = ((URL,), SHA, "")

GIT_PIN = ("https://github.com/bazelbuild/platforms.git",
           "ab99943ab6bed53cff461a3afa99fc79d31e4351")

BCR = "https://bcr.bazel.build/modules/"
LIBPFM = {
    "5da5f8872bde14b3634c9688d980f68bda28b510268723cc12973eedbab9fecc":
    "https://netcologne.dl.sourceforge.net/project/perfmon2/libpfm4/"
    "libpfm-4.11.0.tar.gz",
    "0fb056ad8d168a2842abd5d289589f6562b7b0c2db2367210ac81d74a277f243":
    BCR + "libpfm/4.11.0.bcr.1/patches/module_dot_bazel.patch",
    "89ba4b3f25f6bff7db0f2b54b8ae0f29e665feadf4ddb5ad4914d4f798398f3d":
    BCR + "libpfm/4.11.0.bcr.1/patches/add_build_file.patch",
}
LZ4 = {
    "537512904744b35e232912055ccf8ec66d768639ff3abe5788d90d792ec5f48b":
    "https://github.com/lz4/lz4/releases/download/v1.10.0/lz4-1.10.0.tar.gz",
    "f8f677c31c4440a37a42528a7b2c46ec1862a26a463e5d7f492819ee16b3e3fb":
    BCR + "lz4/1.10.0.bcr.2/overlay/BUILD.bazel",
    "bf2d9ac92dd3b792e514ca412965d78863ba3a05344c77f4109b4daa8dd81dab":
    BCR + "lz4/1.10.0.bcr.2/overlay/MODULE.bazel",
    "4f7bd0a687fb3642eb2189ffcae94f397e7a98d3e6b06b92a2c2a8c4c109a32e":
    BCR + "lz4/1.10.0.bcr.2/overlay/programs/BUILD.bazel",
}
RULES_CC = {
    "6bcf1b46d9e629cbe4c96d7bfc56f61034c2193b7b16001201282ea50bef5d91":
    "https://github.com/bazelbuild/rules_cc/releases/download/0.2.27/"
    "rules_cc-0.2.27.tar.gz",
    "2c0d01afd9f01da60c6e155106b306b43dfeca22bbb0b6360b3fa3e77c855685":
    BCR + "rules_cc/0.2.27/patches/module_dot_bazel_version.patch",
}


def dump(version, case):
    path = os.path.join(TESTDATA, "show_repo", f"bazel{version}-{case}.txt")
    with open(path) as f:
        return f.read()


def entries(downloads):
    """Manifest entries of sha256 -> url, one url each and no canonical id."""
    return [{"urls": [u], "sha256": h, "canonical_id": ""}
            for h, u in downloads.items()]


def answering(text):
    """A stand-in for archive_manifest.bazel that prints text."""
    return lambda *args: text


def declared(text):
    entries = am.declared_entries(am.parse_blocks(text))[0]
    return {d for downloads in entries.values() for d in downloads}


class OverrideEntries(unittest.TestCase):
    def entries(self, text):
        return declared(text)

    def refused(self, text):
        with self.assertRaises(SystemExit) as cm:
            declared(text)
        self.assertIn("module platforms (", str(cm.exception.code))
        self.assertIn("not supported offline", str(cm.exception.code))

    def test_archive_kept_with_hex_sha_and_local_skipped(self):
        for v in VERSIONS:
            with self.subTest(bazel=v):
                self.assertEqual(
                    self.entries(dump(v, "archive")), {ARCHIVE}
                )

    def test_parse_blocks_reads_the_rule(self):
        for v in VERSIONS:
            with self.subTest(bazel=v):
                blocks = am.parse_blocks(dump(v, "archive"))
                self.assertEqual(
                    [b["rule"] for b in blocks],
                    ["local_repository", "http_archive"],
                )

    def test_a_git_commit_is_no_archive(self):
        for v in VERSIONS:
            with self.subTest(bazel=v):
                text = dump(v, "git")
                self.assertEqual(self.entries(text), set())
                self.assertEqual(am.parse_blocks(text)[1]["git"], GIT_PIN)

    def test_a_git_branch_or_short_commit_refused(self):
        for commit in ('commit = "ab99943"', 'branch = "main"'):
            with self.subTest(commit):
                text = dump(9, "git").replace(
                    f'commit = "{GIT_PIN[1]}"', commit
                )
                self.assertIn(commit, text)
                self.refused(text)

    def test_missing_integrity_refused(self):
        for v in VERSIONS:
            with self.subTest(bazel=v):
                self.refused(dump(v, "nointegrity"))

    def test_remote_patches_kept_also_with_the_archive_bytes(self):
        # The recorded patch names the archive's own integrity.
        patch = "https://example.invalid/fix.patch"
        for v in VERSIONS:
            with self.subTest(bazel=v):
                self.assertEqual(
                    self.entries(dump(v, "remote_patches")),
                    {ARCHIVE, ((patch,), SHA, "")},
                )

    def test_remote_file_without_integrity_refused(self):
        text = dump(9, "archive").replace(
            '  integrity = "',
            '  remote_file_urls = {"BUILD.bazel": ["https://x.invalid/B"]},\n'
            '  integrity = "',
        )
        self.assertIn("remote_file_urls", text)
        self.refused(text)

    def test_remote_patch_with_another_algorithm_refused(self):
        text = dump(9, "remote_patches").replace(
            '"https://example.invalid/fix.patch": "sha256-',
            '"https://example.invalid/fix.patch": "sha384-',
        )
        self.assertIn("sha384-", text)
        self.refused(text)


class Downloads(unittest.TestCase):
    """What parse_blocks reads of a spec's urls and canonical id."""

    def archive(self, attrs):
        text = dump(9, "archive").replace(
            '  urls = ["' + URL + '"],\n', attrs
        )
        self.assertIn(attrs, text)
        return am.parse_blocks(text)[1]["archive"]

    def test_every_url_in_order_url_first(self):
        self.assertEqual(
            self.archive('  url = "https://a/x",\n'
                         '  urls = ["https://b/x", "https://c/x"],\n'),
            (("https://a/x", "https://b/x", "https://c/x"), SHA, ""),
        )

    def test_the_canonical_id_reaches_every_download(self):
        text = dump(9, "remote_patches").replace(
            '  integrity = "', '  canonical_id = "cid",\n  integrity = "'
        )
        self.assertIn("canonical_id", text)
        block = am.parse_blocks(text)[1]
        self.assertEqual(block["archive"], ((URL,), SHA, "cid"))
        self.assertEqual(
            block["extra"],
            [(("https://example.invalid/fix.patch",), SHA, "cid")],
        )


class RegistryModules(unittest.TestCase):
    def test_archive_patches_and_overlay_files_declared(self):
        for v in VERSIONS:
            with self.subTest(bazel=v):
                self.assertEqual(
                    declared(dump(v, "registry")),
                    {((u,), h, "")
                     for h, u in {**LIBPFM, **LZ4, **RULES_CC}.items()},
                )


ZLIB = {
    "bb329a0a2cd0274d05519d61c667c062e06990d72e125ee2dfa8de64f0119d16":
    "https://github.com/madler/zlib/releases/download/v1.3.2/"
    "zlib-1.3.2.tar.gz",
    "aa22f6604831f5f4eb06dd30d95adc4cc4608fbc9551aca3f26a64b8c6565997":
    BCR + "zlib/1.3.2/overlay/BUILD.bazel",
    "7303cb87d80e438f313194fc640e38475a8d337b8c70ff6a0725f55236566a33":
    BCR + "zlib/1.3.2/overlay/MODULE.bazel",
}
ZLIB_SHA = "bb329a0a2cd0274d05519d61c667c062e06990d72e125ee2dfa8de64f0119d16"
TWO_URLS = (
    ("https://example.invalid/module_dot_bazel.patch",
     BCR + "zlib/1.3.1.bcr.3/patches/module_dot_bazel.patch"),
    "11b71e04dd3a38a80a06ec92b77a99bcded6e91c008b3f613528262329b45e73",
    "",
)
ZLIB_INTEGRITY = "sha256-uzKaCizQJ00FUZ1hxmfAYuBpkNcuEl7i36jeZPARnRY="
PYBIND11 = "https://github.com/pybind/pybind11/archive/v2.12.0.zip"
SPOKE_REPO = "helper++ext+spoke"
SPOKE = (
    (BCR + "lz4/1.9.4/patches/module_dot_bazel.patch",),
    "57c193f93f7fce3b03ddcebb989e2a549a0e911e156655e7a5797a6ff14a23f6",
    "",
)


PYBIND11_REPO = "pybind11_bazel++internal_configure_extension+pybind11"
# An archive sha256 no repository of the all_repos dumps declares.
OWN_SHA = "abcdef0123456789" * 4


def with_generated_archive(archive_hash, patch_integrity):
    """The Bazel 9 all_repos dump with pybind11's generated http_archive
    given the spec line archive_hash and a remote patch of
    patch_integrity."""
    old = '  strip_prefix = "pybind11-2.12.0",\n'
    text = dump(9, "all_repos")
    assert text.count(old) == 1
    return text.replace(
        old,
        old + '  ' + archive_hash + ',\n'
        '  remote_patches = {"https://x.invalid/fix.patch": "'
        + patch_integrity + '"},\n',
    )


class AllRepos(unittest.TestCase):
    """declared_entries over show_repo --all_repos: modules and the
    repositories extensions and use_repo_rule generate alike."""

    def test_every_download_of_every_repository_is_declared(self):
        for v in VERSIONS:
            with self.subTest(bazel=v):
                self.assertEqual(
                    declared(dump(v, "all_repos")),
                    {((u,), h, "") for h, u in ZLIB.items()}
                    | {TWO_URLS, SPOKE},
                )

    def test_generated_repositories_are_told_by_their_original_name(self):
        for v in VERSIONS:
            with self.subTest(bazel=v):
                generated = {
                    b["canonical"]
                    for b in am.parse_blocks(dump(v, "all_repos"))
                    if b["generated"]
                }
                self.assertIn("helper++ext+spoke", generated)
                self.assertIn("helper++ext+versions", generated)
                self.assertNotIn("zlib+", generated)
                self.assertNotIn("helper+", generated)

    def test_a_generated_archive_without_sha256_is_skipped(self):
        # pybind11's http_archive names urls and no integrity.
        for v in VERSIONS:
            with self.subTest(bazel=v):
                text = dump(v, "all_repos")
                (pybind11,) = [
                    b for b in am.parse_blocks(text)
                    if (b["canonical"] or "").endswith("+pybind11")
                ]
                urls, sha256, _ = pybind11["archive"]
                self.assertTrue(urls)
                self.assertIsNone(sha256)
                self.assertNotIn(
                    urls[0], {u for us, _, _ in declared(text) for u in us}
                )

    def test_a_generated_archive_and_its_patch_are_declared_together(self):
        self.assertTrue(
            {((PYBIND11,), ZLIB_SHA, ""),
             (("https://x.invalid/fix.patch",), ZLIB_SHA, "")}
            <= declared(with_generated_archive(
                f'integrity = "{ZLIB_INTEGRITY}"', ZLIB_INTEGRITY
            ))
        )

    def test_a_generated_repository_with_an_incomplete_download_skipped(self):
        urls = {
            u for us, _, _ in declared(with_generated_archive(
                f'integrity = "{ZLIB_INTEGRITY}"', "sha384-x"
            ))
            for u in us
        }
        self.assertNotIn(PYBIND11, urls)
        self.assertNotIn("https://x.invalid/fix.patch", urls)

    def test_a_module_without_sha256_is_refused(self):
        text = dump(9, "all_repos").replace(
            '  integrity = "' + ZLIB_INTEGRITY + '",\n', ""
        )
        self.assertNotIn("uzKaCiz", text)
        with self.assertRaises(SystemExit) as cm:
            declared(text)
        self.assertIn("module zlib+ (http_archive)", str(cm.exception.code))

    def test_the_builtin_marker_makes_a_spec_without_a_rule_local(self):
        blocks = am.parse_blocks(dump(9, "all_repos"))
        (tools,) = [b for b in blocks if b["builtin"]]
        self.assertEqual((tools["canonical"], tools["rule"]),
                         ("bazel_tools", None))
        for v in VERSIONS:
            with self.subTest(bazel=v):
                declared(dump(v, "all_repos"))

    def test_a_spec_without_a_rule_or_the_marker_is_refused(self):
        text = dump(9, "all_repos").replace(am.BUILTIN_MARKER, "Elsewhere: ")
        self.assertNotIn(am.BUILTIN_MARKER, text)
        with self.assertRaises(SystemExit) as cm:
            declared(text)
        self.assertIn("module bazel_tools (no rule)", str(cm.exception.code))


class GitCommits(unittest.TestCase):
    """as_git_entry over a repository on this disk, and what of it is kept."""

    def setUp(self):
        self.dir = tempfile.TemporaryDirectory()
        self.addCleanup(self.dir.cleanup)
        self.git("init", "--quiet")
        with open(os.path.join(self.dir.name, "file"), "w") as f:
            f.write("text")
        self.git("add", "file")

    def git(self, *args):
        return subprocess.run(
            ["git", "-C", self.dir.name, "-c", "user.name=n",
             "-c", "user.email=e", *args],
            check=True, capture_output=True,
        ).stdout

    def commit(self, *args):
        self.git(*args, "commit", "--quiet", "-m", "m\u00fc")
        return "file://" + self.dir.name, self.git(
            "rev-parse", "HEAD").decode().strip()

    def test_the_entry_holds_the_object_that_names_the_commit(self):
        remote, commit = self.commit()
        entry = am.as_git_entry((remote, commit))
        self.assertEqual((entry["git"], entry["commit"]), (remote, commit))
        body = entry["object"].encode()
        header = b"commit %d\0" % len(body)
        self.assertEqual(hashlib.sha1(header + body).hexdigest(), commit)

    def refused(self, pin, why):
        with self.assertRaises(SystemExit) as cm:
            am.as_git_entry(pin)
        self.assertIn(why, str(cm.exception.code))

    def test_submodules_are_refused(self):
        self.git("update-index", "--add", "--cacheinfo",
                 "160000," + "1" * 40 + ",sub")
        self.refused(self.commit(), "submodules")

    def test_a_commit_that_is_not_utf8_is_refused(self):
        self.refused(self.commit("-c", "i18n.commitEncoding=latin1",
                                 "-c", "user.name=" + "\udcfc"), "UTF-8")

    def test_an_unknown_commit_is_refused(self):
        remote, _ = self.commit()
        self.refused((remote, "1" * 40), "failed")

    def test_only_commits_the_build_fetched_are_kept(self):
        remote, commit = self.commit()
        blocks = [{"git": (remote, commit), "canonical": "used"},
                  {"git": (remote, "1" * 40), "canonical": "unused"},
                  {"git": None, "canonical": "archive"}]
        kept = am.git_entries(blocks, {"used", "archive"})
        self.assertEqual([e["commit"] for e in kept], [commit])


class Derive(unittest.TestCase):
    """derive() asks one show_repo --all_repos and keeps what is fetched."""

    def setUp(self):
        self.saved = (am.bazel, am.observe)

    def tearDown(self):
        am.bazel, am.observe = self.saved

    def all_repos(self, fetched_per_group, text=None):
        text = dump(9, "all_repos") if text is None else text

        def fake_bazel(*args):
            if args[:3] != ("mod", "show_repo", "--all_repos"):
                raise AssertionError(f"unexpected bazel call: {args}")
            return text

        am.bazel = fake_bazel
        am.observe = lambda build_args: fetched_per_group[build_args[0]]

    def test_a_fetched_skipped_repository_is_refused_naming_it(self):
        self.all_repos(
            {"//...": {PYBIND11_REPO}},
            with_generated_archive(f'sha256 = "{OWN_SHA}"', "sha384-x"),
        )
        with self.assertRaises(SystemExit) as cm:
            am.derive([["//..."]])
        self.assertIn(f"repository {PYBIND11_REPO} ", str(cm.exception.code))
        self.assertIn("https://x.invalid/fix.patch names no sha256",
                      str(cm.exception.code))

    def test_an_unfetched_skipped_repository_stays_out(self):
        self.all_repos(
            {"//...": {SPOKE_REPO}},
            with_generated_archive(f'sha256 = "{OWN_SHA}"', "sha384-x"),
        )
        self.assertEqual(
            [e["sha256"] for e in am.derive([["//..."]])], [SPOKE[1]]
        )

    def test_an_unimported_spoke_reaches_the_manifest(self):
        self.all_repos({"//...": {SPOKE_REPO}})
        self.assertEqual(
            am.derive([["//..."]]),
            [{"urls": list(SPOKE[0]), "sha256": SPOKE[1], "canonical_id": ""}],
        )

    def test_a_repository_no_build_fetches_stays_out(self):
        self.all_repos({"//...": {"zlib+", "bazel_tools"}})
        self.assertEqual(
            {e["sha256"] for e in am.derive([["//..."]])}, set(ZLIB)
        )

    def test_the_groups_observed_are_unioned(self):
        self.all_repos({"a": {"zlib+"}, "b": {SPOKE_REPO}})
        self.assertEqual(
            {e["sha256"] for e in am.derive([["a"], ["b"]])},
            set(ZLIB) | {SPOKE[1]},
        )
        self.assertEqual(
            {e["sha256"] for e in am.derive([["a"]])}, set(ZLIB)
        )


class Check(unittest.TestCase):
    def setUp(self):
        fd, self.path = tempfile.mkstemp()
        os.close(fd)

    def tearDown(self):
        os.unlink(self.path)

    def committed(self, manifest):
        with open(self.path, "w") as f:
            am.json.dump(manifest, f)

    def test_a_missing_module_entry_is_stale(self):
        derived = entries(RULES_CC)
        self.committed(derived[1:])
        self.assertEqual(am.check(derived, self.path), 3)

    def test_an_extra_module_entry_is_stale(self):
        derived = entries(RULES_CC)
        self.committed(derived + entries(LIBPFM))
        self.assertEqual(am.check(derived, self.path), 3)

    def test_another_canonical_id_is_stale(self):
        derived = entries(RULES_CC)
        self.committed([dict(e, canonical_id="x") for e in derived])
        self.assertEqual(am.check(derived, self.path), 3)

    def test_a_manifest_without_urls_is_refused(self):
        self.committed([{"url": URL, "sha256": SHA}])
        self.assertEqual(am.check(entries({SHA: URL}), self.path), 3)

    def test_the_same_set_is_current(self):
        derived = entries(RULES_CC)
        self.committed(list(reversed(derived)))
        self.assertEqual(am.check(derived, self.path), 0)


class CheckStatus(unittest.TestCase):
    """main() with --check: 3 for a manifest that differs, another non-zero
    status for every other failure."""

    def setUp(self):
        self.saved = {
            name: getattr(am, name) for name in ("bazel", "observe", "probe")
        }
        self.handlers = {s: am.signal.getsignal(s) for s in am.SIGNALS}
        self.argv = sys.argv
        # show_repo answers with no repository, so nothing is declared.
        am.bazel = answering("")
        am.observe = REAL_OBSERVE
        self.dir = tempfile.mkdtemp()
        self.path = os.path.join(self.dir, "flazel-archives.json")
        with open(self.path, "w") as f:
            am.json.dump(entries({SHA: URL}), f)

    def tearDown(self):
        for name, value in self.saved.items():
            setattr(am, name, value)
        for s, handler in self.handlers.items():
            am.signal.signal(s, handler)
        sys.argv = self.argv
        shutil.rmtree(self.dir)

    def status(self):
        """The process's exit status from main()."""
        sys.argv = ["flazel-lock-archives", "--check", "--output", self.path]
        with self.assertRaises(SystemExit) as cm:
            am.main()
        self.code = cm.exception.code
        return self.code if isinstance(self.code, int) else 1

    def test_a_manifest_that_differs_exits_3(self):
        am.probe = lambda *args: (set(), None)
        self.assertEqual(self.status(), 3)

    def test_a_failed_observing_build_is_another_failure(self):
        am.probe = lambda *args: (None, "")
        self.assertEqual(self.status(), 1)
        self.assertIn("the observing build failed", self.code)

    def test_a_missing_manifest_is_another_failure(self):
        os.unlink(self.path)
        self.assertEqual(self.status(), 1)
        self.assertIn("nothing to check", self.code)


class Write(unittest.TestCase):
    def setUp(self):
        self.dir = tempfile.mkdtemp()
        self.path = os.path.join(self.dir, "flazel-archives.json")
        with open(self.path, "w") as f:
            f.write("old\n")
        os.chmod(self.path, 0o640)

    def tearDown(self):
        shutil.rmtree(self.dir)

    def test_the_file_is_replaced_and_nothing_else_is_left(self):
        am.write(entries({SHA: URL}), self.path)
        with open(self.path) as f:
            self.assertEqual(am.json.load(f), entries({SHA: URL}))
        self.assertEqual(os.listdir(self.dir), ["flazel-archives.json"])
        self.assertEqual(stat.S_IMODE(os.stat(self.path).st_mode), 0o640)

    def test_a_new_file_honours_the_umask(self):
        os.unlink(self.path)
        umask = os.umask(0o027)
        try:
            am.write(entries({SHA: URL}), self.path)
        finally:
            os.umask(umask)
        self.assertEqual(stat.S_IMODE(os.stat(self.path).st_mode), 0o640)

    def test_a_symlink_keeps_pointing_at_the_replaced_target(self):
        target = os.path.join(self.dir, "elsewhere", "manifest.json")
        os.mkdir(os.path.dirname(target))
        os.rename(self.path, target)
        os.symlink(target, self.path)
        am.write(entries({SHA: URL}), self.path)
        self.assertTrue(os.path.islink(self.path))
        with open(target) as f:
            self.assertEqual(am.json.load(f), entries({SHA: URL}))
        self.assertEqual(stat.S_IMODE(os.stat(target).st_mode), 0o640)
        self.assertEqual(
            os.listdir(os.path.dirname(target)), ["manifest.json"]
        )

    def test_a_failed_write_leaves_the_old_file(self):
        with self.assertRaises(TypeError):
            am.write([{"urls": [object()]}], self.path)
        with open(self.path) as f:
            self.assertEqual(f.read(), "old\n")
        self.assertEqual(os.listdir(self.dir), ["flazel-archives.json"])


class BuildArgGroups(unittest.TestCase):
    def test_one_group_without_a_separator(self):
        self.assertEqual(
            am.build_arg_groups(["--config=x", "//..."]),
            [["--config=x", "//..."]],
        )

    def test_groups_split_at_the_separator_and_bazel_dashes_kept(self):
        self.assertEqual(
            am.build_arg_groups(
                ["//...", "--and", "-c", "opt", "--", "//a", "-//a:b"]
            ),
            [["//..."], ["-c", "opt", "--", "//a", "-//a:b"]],
        )

    def test_an_empty_group_is_refused(self):
        for args in (["--and", "//..."], ["//...", "--and"]):
            with self.subTest(args=args):
                with self.assertRaises(SystemExit):
                    am.build_arg_groups(args)

    def test_parse_args_defaults_to_one_group_of_everything(self):
        self.assertEqual(am.parse_args([]).build_arg_groups, [["//..."]])
        self.assertEqual(
            am.parse_args(["--check", "--", "//a", "--and", "//b"])
            .build_arg_groups,
            [["//a"], ["//b"]],
        )


class ManifestOf(unittest.TestCase):
    def test_two_urls_sharing_their_bytes_are_both_kept(self):
        other = ((URL + ".mirror",), SHA, "")
        self.assertEqual(
            am.manifest_of({"a": [ARCHIVE], "b": [other]}, {"a", "b"}),
            [am.as_entry(ARCHIVE), am.as_entry(other)],
        )

    def test_nothing_declared_gives_an_empty_manifest(self):
        self.assertEqual(am.manifest_of({}, {"a"}), [])

    def test_nothing_fetched_of_a_declared_set_is_refused(self):
        with self.assertRaises(SystemExit) as cm:
            am.manifest_of({"a": [ARCHIVE]}, {"b"})
        self.assertIn("refusing an empty manifest", str(cm.exception.code))


class Observe(unittest.TestCase):
    """observe() with a stand-in for Bazel that runs a shell line."""

    def setUp(self):
        self.dir = tempfile.TemporaryDirectory()
        self.addCleanup(self.dir.cleanup)
        for name, value in (("PATH", self.dir.name + ":" + os.environ["PATH"]),
                            ("TMPDIR", self.dir.name)):
            before = os.environ.get(name)
            os.environ[name] = value
            self.addCleanup(self.restore, name, before)
        tempfile.tempdir = None

    @staticmethod
    def restore(name, before):
        tempfile.tempdir = None
        if before is None:
            del os.environ[name]
        else:
            os.environ[name] = before

    def bazel(self, build):
        path = os.path.join(self.dir.name, "bazel")
        with open(path, "w") as f:
            f.write(f"""#!{shutil.which("sh")}
base=${{1#--output_base=}}
case "$*" in *" build "*) {build} ;; esac
""")
        os.chmod(path, 0o755)

    def test_the_repositories_in_the_output_base_are_the_fetched_ones(self):
        # A repository taken from a cache is a link there.
        self.bazel('mkdir -p $base/external/a; ln -s /cache $base/external/b')
        self.assertEqual(am.observe(["//..."]), {"a", "b"})
        self.assertEqual(os.listdir(self.dir.name), ["bazel"])

    def test_a_failed_build_shows_its_error(self):
        self.bazel("echo why >&2; exit 1")
        stderr, sys.stderr = sys.stderr, io.StringIO()
        try:
            with self.assertRaises(SystemExit) as cm:
                am.observe(["//..."])
            self.assertEqual(sys.stderr.getvalue(), "why\n")
        finally:
            sys.stderr = stderr
        self.assertIn("the observing build failed", str(cm.exception.code))
        self.assertEqual(os.listdir(self.dir.name), ["bazel"])


class Signals(unittest.TestCase):
    def tearDown(self):
        am.deferred.update(active=False, signum=None, child=None)

    def test_a_signal_while_a_probe_exists_is_recorded_not_raised(self):
        am.deferred["active"] = True
        am.on_signal(15, None)
        am.on_signal(2, None)
        self.assertEqual(am.deferred["signum"], 15)

    def test_the_probe_shutdown_runs_in_a_session_of_its_own(self):
        calls = []
        real = am.subprocess.run
        am.subprocess.run = lambda args, **kw: calls.append((args, kw))
        try:
            am.shutdown_probe("/probe")
        finally:
            am.subprocess.run = real
        [(args, kw)] = calls
        self.assertEqual(args[1:], ["--output_base=/probe", "shutdown"])
        self.assertTrue(kw.get("start_new_session"))

    def test_a_signal_otherwise_exits(self):
        with self.assertRaises(SystemExit) as cm:
            am.on_signal(15, None)
        self.assertEqual(cm.exception.code, 143)


class RemoveTree(unittest.TestCase):
    def setUp(self):
        self.work = tempfile.mkdtemp()

    def tearDown(self):
        for d, dirs, _ in os.walk(self.work):
            for name in dirs:
                p = os.path.join(d, name)
                if not os.path.islink(p):
                    os.chmod(p, stat.S_IRWXU)
        os.chmod(self.work, stat.S_IRWXU)
        am.shutil.rmtree(self.work)

    def test_read_only_tree_removed_and_links_not_followed(self):
        outside = os.path.join(self.work, "outside")
        os.makedirs(outside)
        open(os.path.join(outside, "f"), "w").close()
        os.chmod(outside, 0o555)
        root = os.path.join(self.work, "tree")
        os.makedirs(os.path.join(root, "a", "b"))
        open(os.path.join(root, "a", "b", "f"), "w").close()
        os.symlink(outside, os.path.join(root, "a", "link"))
        os.chmod(os.path.join(root, "a", "b"), 0o555)
        os.chmod(os.path.join(root, "a"), 0o555)
        self.assertIsNone(am.remove_tree(root))
        self.assertFalse(os.path.lexists(root))
        self.assertEqual(os.stat(outside).st_mode & 0o777, 0o555)

    def test_unreadable_directory_is_reported(self):
        root = os.path.join(self.work, "tree")
        os.makedirs(os.path.join(root, "x"))
        os.chmod(os.path.join(root, "x"), 0)
        self.assertIn("could not delete", am.remove_tree(root))

    def test_parent_outside_the_tree_is_left_alone(self):
        parent = os.path.join(self.work, "parent")
        os.makedirs(os.path.join(parent, "tree"))
        os.chmod(parent, 0o555)
        reason = am.remove_tree(os.path.join(parent, "tree"))
        self.assertIn("could not delete", reason)
        self.assertEqual(os.stat(parent).st_mode & 0o777, 0o555)


if __name__ == "__main__":
    unittest.main(argv=sys.argv[:1], verbosity=2)
