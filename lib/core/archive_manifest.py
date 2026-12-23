"""flazel-lock-archives: writes flazel-archives.json, the downloads a build
makes (urls, sha256, canonical_id) and the git commits it fetches (git,
commit, object), for mkBcrCaches' archives. See the README for usage.

The lockfile records every module of the resolution, also those resolved
only for their version, and omits reproducible extensions, the root
module's use_repo_rule repos and archive_override archives, so the tool asks
Bazel instead of scraping ruleset sources: one `bazel mod show_repo
--all_repos` prints the spec of every repository of the current resolution,
and each download it names is declared: the archive, remote patches and
overlay files. A Bazel older than flazel's floor (lib/core/bazel-floor.nix),
which brought `--all_repos`, is refused by the dev shell.

A repository's downloads are declared together, and only if each names
urls and a sha256. A repository a module extension or use_repo_rule
generates carries `_original_name` in its spec; one that falls short is
skipped, and refused if a build downloads its archive, where the archive
names a sha256. Any other is a module's: one that falls short is skipped if
it is local, and refused otherwise, since the manifest could not make it
offline.

A git repository is declared by its remote and commit. Its entry carries the
commit object, from which, with the sources, the offline build makes the
commit again (bcr-cache.nix).

The declared set is cut down to what analyses of the build, one per
argument group, each in a probe output base, download into an empty
repository cache; each probe's directories and server are removed on every
exit. Every bazel call reads MODULE.bazel.lock and none writes it.
"""
import argparse
import base64
import json
import os
import re
import secrets
import shutil
import signal
import stat
import subprocess
import sys
import tempfile

SIGNALS = (signal.SIGINT, signal.SIGTERM, signal.SIGHUP)

# The resolution the offline build uses is the locked one: read the lock,
# never write it, and fail when it is stale.
LOCKFILE = "--lockfile_mode=error"

# Separates the observing builds' Bazel argument groups; Bazel takes no such
# option or target pattern.
GROUP_SEPARATOR = "--and"

# --check's exit status for a manifest that differs from the derived one, and
# no other outcome's. update-locks.nix reads this line.
DIFFERS = 3

# Module repositories that fetch nothing.
LOCAL_RULES = ("local_repository", "local_config_platform")

GIT_RULES = ("git_repository", "new_git_repository")

# How Bazel 9 prints a repository it has no rule call for, such as
# bazel_tools or an --override_repository target, both local.
BUILTIN_MARKER = "Builtin or overridden repo located at: "

# While a probe exists, a signal is recorded instead of raised (see
# on_signal), so that nothing can interrupt the probe's cleanup.
deferred = {"active": False, "signum": None, "child": None}


def bazel(*args):
    res = subprocess.run(
        ["bazel", *args], capture_output=True, text=True, check=False
    )
    if res.returncode != 0:
        sys.stderr.write(res.stderr)
        sys.exit(f"bazel {' '.join(args[:2])}... failed")
    return res.stdout


def sri_hex(integrity):
    """A sha256 SRI integrity as the hex bazel keys its repo cache by, or
    None for any other algorithm."""
    if not integrity.startswith("sha256-"):
        return None
    return base64.b64decode(integrity[len("sha256-"):]).hex()


def literal_attr(block, attr, empty):
    """A one-line attribute of a spec; show_repo prints strings, lists and
    dicts of them in a form JSON reads."""
    m = re.search(rf"^  {attr} = (.*?),?$", block, re.M)
    return json.loads(m.group(1)) if m else empty


def source_urls(block):
    """The urls Bazel's http rules download from, in their order: url first,
    then urls."""
    url = literal_attr(block, "url", "")
    return ([url] if url else []) + literal_attr(block, "urls", [])


def download(urls, sha256, canonical_id):
    """One download: the urls tried in order, the sha256 of its bytes and
    the canonical id the spec sets, "" for none."""
    return (urls, sha256, canonical_id)


def git_pin(block, rule):
    """(remote, commit) of a git repository's spec, or None for any other
    and for one that names no full commit."""
    commit = literal_attr(block, "commit", "")
    if rule not in GIT_RULES or not re.fullmatch("[0-9a-f]{40}", commit):
        return None
    return (literal_attr(block, "remote", ""), commit)


def parse_blocks(dump):
    """Split a show_repo dump into blocks, in argument order."""
    blocks = []
    for block in re.split(r"^## ", dump, flags=re.M)[1:]:
        rule = re.search(r"^(\w+)\($", block, re.M)
        # A spec without a rule call names its repository in the heading.
        name = re.search(r'^  name = "([^"]+)"', block, re.M) or re.match(
            r"@@([^:\s]+):", block
        )
        sha = re.search(r'^  sha256 = "([^"]+)"', block, re.M)
        sri = re.search(r'^  integrity = "([^"]+)"', block, re.M)
        digest = sha.group(1) if sha else (
            sri_hex(sri.group(1)) if sri else None
        )
        # Bazel's http rules download the archive under the canonical id
        # the spec sets, else under its urls joined, and the remote patches
        # and overlay files under the one the spec sets.
        canonical_id = literal_attr(block, "canonical_id", "")
        # Downloads besides the archive: remote patches, and the overlay
        # files a registry layers onto sources that ship no Bazel build.
        extra = [
            download((u,), sri_hex(i), canonical_id)
            for u, i in literal_attr(block, "remote_patches", {}).items()
        ]
        integrity = literal_attr(block, "remote_file_integrity", {})
        for path, urls in literal_attr(block, "remote_file_urls", {}).items():
            i = integrity.get(path)
            extra.append(
                download(tuple(urls), sri_hex(i) if i else None, canonical_id)
            )
        blocks.append({
            "rule": rule.group(1) if rule else None,
            "canonical": name.group(1) if name else None,
            "generated": bool(
                re.search(r"^  _original_name = ", block, re.M)
            ),
            "builtin": bool(
                re.search("^" + re.escape(BUILTIN_MARKER), block, re.M)
            ),
            "archive": download(
                tuple(source_urls(block)), digest, canonical_id
            ),
            "extra": extra,
            "git": git_pin(block, rule.group(1) if rule else None),
        })
    return blocks


def complete(d):
    """Whether a download names a url and a sha256."""
    urls, sha256, _ = d
    return bool(urls and all(urls) and sha256)


def declared_entries(blocks):
    """(every download the repositories declare, the generated repositories
    skipped for an incomplete download); see the module docstring."""
    entries = set()
    skipped = []
    for block in blocks:
        source = [] if block["git"] else [block["archive"]]
        downloads = [*source, *block["extra"]]
        if all(map(complete, downloads)):
            entries.update(downloads)
        elif block["generated"]:
            skipped.append(block)
        elif not (block["builtin"] or block["rule"] in LOCAL_RULES):
            sys.exit(
                f"module {block['canonical']} "
                f"({block['rule'] or 'no rule'}) is not supported offline: "
                "only a git commit, or an archive whose every download has "
                "a sha256 integrity, is"
            )
    return entries, skipped


def refuse_fetched_skipped(skipped, observed):
    """Exits if a build downloaded the archive of a skipped repository: the
    offline build would fail on the download the manifest cannot hold."""
    for block in skipped:
        sha256 = block["archive"][1]
        if sha256 and sha256.lower() in observed:
            urls, _, _ = next(
                d for d in [block["archive"], *block["extra"]]
                if not complete(d)
            )
            missing = "sha256 integrity" if urls and all(urls) else "url"
            sys.exit(
                f"repository {block['canonical']} is fetched by the build "
                "but not supported offline: its download "
                f"{' '.join(filter(None, urls)) or '(no urls)'} names no "
                f"{missing}"
            )


def probe_args(build_args, repository_cache):
    """build_args with the probe's own options last among the options, so a
    --config the caller passes cannot override them.

    The probe analyzes only, on the premise that analysis fetches what the
    build reads. Where a full build observes more (compare both with
    --output), pass --build. The verb is `build`: options under `test:` and
    downloads only `bazel test` makes are not observed unless passed here.
    """
    own = [
        "--repository_cache=" + repository_cache,
        # The workspace's bazel-* links would point into the deleted probe.
        "--symlink_prefix=/",
        LOCKFILE,
    ]
    cut = build_args.index("--") if "--" in build_args else len(build_args)
    return ["--nobuild"] + build_args[:cut] + own + build_args[cut:]


def on_signal(signum, _frame):
    """Exit with 128 + signum; while a probe exists, record the signal, kill
    the probe build, and leave the exit to observe()."""
    if deferred["active"]:
        deferred["signum"] = deferred["signum"] or signum
        if deferred["child"] is not None:
            deferred["child"].kill()
        return
    exit_for(signum)


def exit_for(signum):
    for s in SIGNALS:
        signal.signal(s, signal.SIG_IGN)
    sys.exit(128 + signum)


def handle_signals():
    for s in SIGNALS:
        signal.signal(s, on_signal)


def remove_tree(root):
    """Delete root, including what Bazel made read-only. Returns None, or
    the reason root could not be deleted."""
    root = os.path.abspath(root)

    def make_parent_writable(func, failed, exc):
        parent = os.path.dirname(os.path.abspath(failed))
        inside = parent == root or parent.startswith(root + os.sep)
        # PermissionError is EACCES or EPERM.
        if not (func in (os.unlink, os.rmdir) and inside
                and isinstance(exc, PermissionError)):
            raise exc
        os.chmod(parent, stat.S_IRWXU)
        func(failed)

    try:
        shutil.rmtree(root, onexc=make_parent_writable)
    except OSError as e:
        return f"could not delete {root}: {e}"
    if os.path.lexists(root):
        return f"could not delete {root}"
    return None


def probe_path(prefix):
    """A fresh path, named before its directory exists, so that a signal
    cannot leave a directory behind that the cleanup does not know."""
    return os.path.join(tempfile.gettempdir(), prefix + secrets.token_hex(8))


def probe(base, repository_cache, build_args):
    """Runs the observing build: (observed sha256s and names of fetched
    repositories, None), or (None, its stderr) if it failed or a signal
    stopped it."""
    os.mkdir(repository_cache, 0o700)
    os.mkdir(base, 0o700)
    if deferred["signum"]:
        return None, ""
    child = subprocess.Popen(
        [
            "bazel",
            "--output_base=" + base,
            # Bounds the probe server's life if this process is killed
            # before it can shut the server down.
            "--max_idle_secs=60",
            "build",
            *probe_args(build_args, repository_cache),
        ],
        stdout=subprocess.DEVNULL,
        stderr=subprocess.PIPE,
        text=True,
    )
    deferred["child"] = child
    if deferred["signum"]:
        child.kill()
    try:
        _, err = child.communicate()
    finally:
        deferred["child"] = None
    if child.returncode != 0:
        return None, err
    cadir = os.path.join(repository_cache, "content_addressable", "sha256")
    observed = set(os.listdir(os.path.join(base, "external")))
    if os.path.isdir(cadir):
        observed |= {h.lower() for h in os.listdir(cadir)}
    return observed, None


def shutdown_probe(base):
    """Stops the probe's server. In a session of its own, so that the Ctrl-C
    the cleanup defers cannot reach this client too."""
    subprocess.run(
        ["bazel", "--output_base=" + base, "shutdown"],
        capture_output=True,
        check=False,
        start_new_session=True,
    )


def observe(build_args):
    """sha256s a build downloads into an empty repository cache, and the
    names of the repositories it fetches.

    A fresh output base is required, not optional: this process has already
    run `bazel mod`, so the warm one holds every external repo and a probe
    against it would observe nothing.
    """
    repository_cache = probe_path("flazel-observe-")
    base = probe_path("flazel-obase-")
    deferred["active"] = True
    try:
        observed, error = probe(base, repository_cache, build_args)
    finally:
        if os.path.isdir(base):
            shutdown_probe(base)
        failures = [
            reason
            for reason in (
                remove_tree(p) for p in (base, repository_cache)
                if os.path.lexists(p)
            )
            if reason
        ]
        deferred["active"] = False
    for reason in failures:
        print(reason, file=sys.stderr)
    if deferred["signum"]:
        exit_for(deferred["signum"])
    if failures:
        sys.exit(1)
    if observed is None:
        sys.stderr.write(error)
        sys.exit("the observing build failed; check its arguments")
    return observed


def manifest_of(entries, observed):
    """The declared downloads the builds make, sorted by url. Each is kept,
    also where two share their bytes, since Bazel looks a download up by its
    urls or canonical id too. Empty only when nothing is declared: a
    declared set the probes saw none of means they observed the wrong
    builds."""
    kept = {d for d in entries if d[1].lower() in observed}
    if entries and not kept:
        sys.exit(
            f"observed none of the {len(entries)} declared archives; "
            "refusing an empty manifest"
        )
    print(
        f"observed {len(kept)} of {len(entries)} declared archives",
        file=sys.stderr,
    )
    return [as_entry(d) for d in sorted(kept)]


def as_entry(d):
    urls, sha256, canonical_id = d
    return {"urls": list(urls), "sha256": sha256,
            "canonical_id": canonical_id}


def git(*args):
    res = subprocess.run(["git", *args], capture_output=True, check=False)
    if res.returncode != 0:
        sys.stderr.write(res.stderr.decode(errors="replace"))
        sys.exit(f"git {args[-1]} failed")
    return res.stdout


def as_git_entry(pin):
    """The manifest entry of a commit, with its object asked of the remote."""
    remote, commit = pin
    with tempfile.TemporaryDirectory(prefix="flazel-git-") as repo:
        at = "--git-dir=" + repo
        git("init", "--quiet", "--bare", repo)
        git(at, "fetch", "--quiet", "--depth=1", "--filter=blob:none",
            remote, commit)
        tree = git(at, "ls-tree", "-r", commit)
        if re.search(rb"^160000 ", tree, re.M):
            sys.exit(f"{remote} at {commit} has submodules; not supported "
                     "offline")
        try:
            text = git(at, "cat-file", "commit", commit).decode()
        except UnicodeDecodeError:
            sys.exit(f"{remote}: commit {commit} is not UTF-8; not supported "
                     "offline")
    return {"git": remote, "commit": commit, "object": text}


def git_entries(blocks, observed):
    """The entries of the commits the builds fetch, sorted by remote."""
    return [
        as_git_entry(pin)
        for pin in sorted({
            b["git"] for b in blocks if b["git"] and b["canonical"] in observed
        })
    ]


def derive(build_arg_groups):
    """The manifest, from the current resolution and one observing build
    per argument group."""
    blocks = parse_blocks(bazel("mod", "show_repo", "--all_repos", LOCKFILE))
    entries, skipped = declared_entries(blocks)
    # Every repo a ruleset could create is declared, and Bazel fetches them
    # lazily, so crate_universe declares one repo per Cargo-lockfile crate
    # while a build links a fraction.
    observed = set()
    for build_args in build_arg_groups:
        observed |= observe(build_args)
    refuse_fetched_skipped(skipped, observed)
    return manifest_of(entries, observed) + git_entries(blocks, observed)


def as_set(manifest):
    return {
        ((e["git"],), e["commit"], e["object"]) if "git" in e
        else (tuple(e["urls"]), e["sha256"].lower(), e["canonical_id"])
        for e in manifest
    }


def check(manifest, path):
    """Exit status of comparing manifest with the file at path."""
    with open(path) as f:
        loaded = json.load(f)
    if any("urls" not in e and "git" not in e for e in loaded):
        print(f"{path} has entries without urls or git; regenerate it",
              file=sys.stderr)
        return DIFFERS
    committed = as_set(loaded)
    derived = as_set(manifest)
    for urls, _, _ in sorted(derived - committed):
        print(f"missing: {' '.join(urls)}", file=sys.stderr)
    for urls, _, _ in sorted(committed - derived):
        print(f"extra: {' '.join(urls)}", file=sys.stderr)
    if derived != committed:
        print(f"{path} is stale; regenerate it", file=sys.stderr)
        return DIFFERS
    print(f"{path} is current ({len(derived)} archives)", file=sys.stderr)
    return 0


def write(manifest, path):
    """Replaces the file at path, or a symlink's target, with manifest
    whole, keeping its mode: a reader, or a run cut short, sees the old file
    or the new one."""
    path = os.path.realpath(path)
    try:
        mode = stat.S_IMODE(os.stat(path).st_mode)
    except FileNotFoundError:
        umask = os.umask(0)
        os.umask(umask)
        mode = 0o666 & ~umask
    fd, tmp = tempfile.mkstemp(
        dir=os.path.dirname(path), prefix=os.path.basename(path) + "."
    )
    try:
        with os.fdopen(fd, "w") as f:
            json.dump(manifest, f, indent=2)
            f.write("\n")
        os.chmod(tmp, mode)
        os.replace(tmp, path)
    except BaseException:
        os.unlink(tmp)
        raise


def build_arg_groups(args):
    """The observing builds' Bazel arguments, split at each GROUP_SEPARATOR;
    Bazel's own `--` before negative target patterns stays in its group."""
    groups = [[]]
    for arg in args:
        if arg == GROUP_SEPARATOR:
            groups.append([])
        else:
            groups[-1].append(arg)
    if not all(groups):
        sys.exit(f"empty Bazel argument group around {GROUP_SEPARATOR}")
    return groups


def parse_args(argv):
    """Flags before `--`, the observing builds' Bazel arguments after."""
    cut = argv.index("--") if "--" in argv else len(argv)
    parser = argparse.ArgumentParser(
        prog="flazel-lock-archives",
        usage="%(prog)s [--check] [--output PATH] "
        f"[-- BAZEL_BUILD_ARGS... [{GROUP_SEPARATOR} BAZEL_BUILD_ARGS...]...]",
        description="Write the archive manifest of the builds that the "
        f"BAZEL_BUILD_ARGS groups, separated by {GROUP_SEPARATOR}, describe "
        "(default //...): the union of what each downloads.",
    )
    parser.add_argument(
        "--check",
        action="store_true",
        help="derive the manifest and compare it with PATH as a set of "
        "(urls, sha256, canonical_id), printing each missing and extra "
        f"one; exit {DIFFERS} on any difference. Any other failure, a "
        "missing PATH among them, exits with another non-zero status. Never "
        "writes PATH.",
    )
    parser.add_argument(
        "--output",
        metavar="PATH",
        help="the manifest (default: <workspace>/flazel-archives.json)",
    )
    opts = parser.parse_args(argv[:cut])
    opts.build_arg_groups = build_arg_groups(argv[cut + 1:] or ["//..."])
    return opts


def main():
    handle_signals()
    opts = parse_args(sys.argv[1:])
    if opts.output:
        out = os.path.abspath(opts.output)
    else:
        workspace = bazel("info", LOCKFILE, "workspace").strip()
        out = os.path.join(workspace, "flazel-archives.json")
    if opts.check and not os.path.isfile(out):
        sys.exit(f"{out} does not exist; nothing to check")

    manifest = derive(opts.build_arg_groups)
    if opts.check:
        sys.exit(check(manifest, out))
    write(manifest, out)
    print(f"wrote {out} ({len(manifest)} archives)", file=sys.stderr)


if __name__ == "__main__":
    main()
