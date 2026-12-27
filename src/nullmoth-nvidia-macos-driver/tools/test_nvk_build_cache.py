#!/usr/bin/env python3
"""Unit tests for build/nvk_inc.py (the NVK_INCREMENTAL=1 state helper) and the reset/reapply model.

Run: python3 -I tools/test_nvk_build_cache.py
"""
import importlib.util
import os
import shutil
import subprocess
import sys
import tempfile
import time
import traceback

HERE = os.path.dirname(os.path.abspath(__file__))
REPO = os.path.dirname(HERE)
ROOT = os.path.dirname(os.path.dirname(REPO))
INC_PY = os.path.join(REPO, "build", "nvk_inc.py")


def load_nvk_inc():
    spec = importlib.util.spec_from_file_location("nvk_inc", INC_PY)
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod


def test_patch_paths(nvk_inc):
    tmp = tempfile.mkdtemp(prefix="nvk_inc_pat_", dir=os.path.join(ROOT, "tmp"))
    try:
        p1 = os.path.join(tmp, "a.patch")
        with open(p1, "w") as fh:
            fh.write("""diff --git a/src/foo.c b/src/foo.c
index 1111111..2222222 100644
--- a/src/foo.c
+++ b/src/foo.c
@@ -1 +1 @@
-x
+y
diff --git a/src/new.c b/src/new.c
new file mode 100644
--- /dev/null
+++ b/src/new.c
@@ -0,0 +1 @@
+new
diff --git a/src/gone.c b/src/gone.c
deleted file mode 100644
--- a/src/gone.c
+++ /dev/null
@@ -1 +0,0 @@
-old
diff --git a/src/old.c b/src/renamed.c
similarity index 100%
rename from src/old.c
rename to src/renamed.c
""")
        p2 = os.path.join(tmp, "b.patch")
        with open(p2, "w") as fh:
            fh.write("--- a/src/bar.h\t2026-12-27 00:00:00.000000000 +0800\n"
                     "+++ b/src/bar.h\t2026-12-27 00:00:01.000000000 +0800\n"
                     "@@ -1 +1 @@\n-a\n+b\n"
                     "diff -ruN tree.orig/src/baz.rs tree/src/baz.rs\n"
                     "--- tree.orig/src/baz.rs\t2026-10-24 06:44:44\n"
                     "+++ tree/src/baz.rs\t2026-10-24 06:44:44\n"
                     "@@ -1 +1 @@\n-a\n+b\n")
        got = nvk_inc.patch_paths([p1, p2])
        want = ["src/bar.h", "src/baz.rs", "src/foo.c", "src/gone.c", "src/new.c",
                "src/old.c", "src/renamed.c"]
        assert got == want, (got, want)
        # unsafe paths are rejected
        bad = os.path.join(tmp, "bad.patch")
        with open(bad, "w") as fh:
            fh.write("--- a/../escape\n+++ b/../escape\n")
        try:
            nvk_inc.patch_paths([bad])
            raise AssertionError("unsafe path accepted")
        except SystemExit:
            pass
    finally:
        shutil.rmtree(tmp, ignore_errors=True)


def test_dlss_paths(nvk_inc):
    script = os.path.join(REPO, "nvk", "dlss", "patch_dlss_cache.py")
    got = nvk_inc.dlss_paths(script)
    for want in ("src/nouveau/cubin/nv_fatbin.h", "src/nouveau/cubin/nv_fatbin.c",
                 "src/nouveau/cubin/nv_cubin.c", "src/nouveau/vulkan/nvk_cubin.c",
                 "src/nouveau/vulkan/nvk_cmd_dispatch.c",
                 "src/nouveau/vulkan/nvkmd/nvrm/nvkmd_nvrm_mem.c"):
        assert want in got, want
    assert got == sorted(set(got))
    assert len(got) == 11, got


def test_manifest(nvk_inc):
    tmp = tempfile.mkdtemp(prefix="nvk_inc_state_", dir=os.path.join(ROOT, "tmp"))
    try:
        p = os.path.join(tmp, "p.patch")
        with open(p, "w") as fh:
            fh.write("--- a/src/one.c\n+++ b/src/one.c\n@@ -1 +1 @@\n-a\n+b\n")
        dlss = os.path.join(tmp, "dlss.py")
        with open(dlss, "w") as fh:
            fh.write('def edit(rel, old, new):\n    pass\n'
                     'edit("src/two.c", "a", "b")\n'
                     'def gdq():\n    rel = "src/three.c"\n')
        a = nvk_inc.manifest("90a959eb", "3.1", "15.0", "ogkm1", "dlss1", dlss,
                             [("nouveau", "0")], [("p", p)])
        b = nvk_inc.manifest("90a959eb", "3.1", "15.0", "ogkm1", "dlss1", dlss,
                             [("nouveau", "0")], [("p", p)])
        assert a == b
        for line in ("base\t90a959eb\n", "rel\t3.1\n", "floor\t15.0\n",
                     "ogkm\togkm1\n", "dlss\tdlss1\n", "opt\tnouveau\t0\n",
                     "patch\tp\t", "touched\tsrc/one.c\n",
                     "touched\tsrc/two.c\n", "touched\tsrc/three.c\n"):
            assert line in a, (line, a)
        with open(p, "w") as fh:
            fh.write("--- a/src/one.c\n+++ b/src/one.c\n@@ -1 +1 @@\n-a\n+c\n")
        c = nvk_inc.manifest("90a959eb", "3.1", "15.0", "ogkm1", "dlss1", dlss,
                             [("nouveau", "0")], [("p", p)])
        assert c != a
        assert c.splitlines()[7].startswith("patch\tp\t") and c.splitlines()[7] != a.splitlines()[7]
        os.makedirs(os.path.join(tmp, "tree", "src"), exist_ok=True)
        with open(os.path.join(tmp, "tree", "src", "one.c"), "w") as fh:
            fh.write("v1\n")
        paths = os.path.join(tmp, "paths.txt")
        with open(paths, "w") as fh:
            fh.write("src/one.c\nmissing.c\n")
        snap = os.path.join(tmp, "snap.txt")
        nvk_inc.snapshot(os.path.join(tmp, "tree"), paths, snap)
        with open(snap) as fh:
            lines = fh.read().splitlines()
        assert lines[0].split("\t")[:2] == ["missing.c", "0"], lines
        old_ns = 1600000000000000000
        os.utime(os.path.join(tmp, "tree", "src", "one.c"), ns=(old_ns, old_ns))
        nvk_inc.snapshot(os.path.join(tmp, "tree"), paths, snap)
        # content unchanged: restore puts the old mtime back
        nvk_inc.restore(os.path.join(tmp, "tree"), snap)
        st = os.stat(os.path.join(tmp, "tree", "src", "one.c"))
        assert st.st_mtime_ns == old_ns, st.st_mtime_ns
        # content changed: mtime is left alone
        with open(os.path.join(tmp, "tree", "src", "one.c"), "w") as fh:
            fh.write("v2\n")
        new_ns = time.time_ns()
        os.utime(os.path.join(tmp, "tree", "src", "one.c"), ns=(new_ns, new_ns))
        nvk_inc.restore(os.path.join(tmp, "tree"), snap)
        st = os.stat(os.path.join(tmp, "tree", "src", "one.c"))
        assert st.st_mtime_ns == new_ns, st.st_mtime_ns
    finally:
        shutil.rmtree(tmp, ignore_errors=True)


def _git(repo, *args, env=None):
    e = dict(os.environ)
    e.update({"GIT_AUTHOR_NAME": "t", "GIT_AUTHOR_EMAIL": "t@e", "GIT_COMMITTER_NAME": "t",
              "GIT_COMMITTER_EMAIL": "t@e"})
    if env:
        e.update(env)
    return subprocess.check_output(["git", "-C", repo] + list(args), env=e, text=True).strip()


def _write_patch(path, rel, old, new, new_file=False, delete=False):
    tmp = path + ".cmp"
    d = os.path.dirname(tmp)
    os.makedirs(d, exist_ok=True)
    if new_file:
        with open(tmp, "w") as fh:
            fh.write(new)
        out = subprocess.run(["diff", "-u", "--label", "/dev/null", "--label", "b/" + rel, "/dev/null", tmp],
                             capture_output=True, text=True).stdout
        out = out.replace("--- /dev/null\n", "--- /dev/null\n")
    elif delete:
        with open(tmp, "w") as fh:
            fh.write(old)
        out = subprocess.run(["diff", "-u", "--label", "a/" + rel, "--label", "/dev/null", tmp, "/dev/null"],
                             capture_output=True, text=True).stdout
    else:
        a = path + ".a"
        b = path + ".b"
        with open(a, "w") as fh:
            fh.write(old)
        with open(b, "w") as fh:
            fh.write(new)
        out = subprocess.run(["diff", "-u", "--label", "a/" + rel, "--label", "b/" + rel, a, b],
                             capture_output=True, text=True).stdout
        os.unlink(a)
        os.unlink(b)
    with open(path, "w") as fh:
        fh.write(out)
    if os.path.exists(tmp):
        os.unlink(tmp)
    if not out:
        raise AssertionError("empty patch for " + rel)


def test_reset_reapply_roundtrip(nvk_inc):
    """Simulate build_nvk.sh's update path: reset old+new touched paths to base, apply the new chain,
    restore mtimes of unchanged files; a round trip returns the old content with the old mtime."""
    tmp = tempfile.mkdtemp(prefix="nvk_inc_rr_", dir=os.path.join(ROOT, "tmp"))
    try:
        repo = os.path.join(tmp, "mesa")
        os.makedirs(repo)
        _git(repo, "init", "-q")
        for rel, text in (("a.txt", "A0\n"), ("b.txt", "B0\n"), ("keep/c.txt", "C0\n")):
            os.makedirs(os.path.dirname(os.path.join(repo, rel)), exist_ok=True)
            with open(os.path.join(repo, rel), "w") as fh:
                fh.write(text)
        _git(repo, "add", ".")
        _git(repo, "commit", "-q", "-m", "base")
        base = _git(repo, "rev-parse", "HEAD")

        pa = os.path.join(tmp, "a.patch")
        pb = os.path.join(tmp, "b.patch")
        _write_patch(pa, "a.txt", "A0\n", "A1\n")
        # a second hunk in the same patch adds new_a.txt
        with open(pa, "a") as fh:
            fh.write("\ndiff --git a/new_a.txt b/new_a.txt\nnew file mode 100644\n"
                     "--- /dev/null\n+++ b/new_a.txt\n@@ -0,0 +1 @@\n+NA\n")
        _write_patch(pb, "a.txt", "A0\n", "A2\n")
        with open(pb, "a") as fh:
            fh.write("\ndiff --git a/b.txt b/b.txt\n"
                     "--- a/b.txt\n+++ b/b.txt\n@@ -1 +1 @@\n-B0\n+B2\n")
        with open(pb, "a") as fh:
            fh.write("\ndiff --git a/new_b.txt b/new_b.txt\nnew file mode 100644\n"
                     "--- /dev/null\n+++ b/new_b.txt\n@@ -0,0 +1 @@\n+NB\n")

        touched_a = nvk_inc.patch_paths([pa])
        touched_b = nvk_inc.patch_paths([pb])
        assert touched_a == ["a.txt", "new_a.txt"], touched_a
        assert touched_b == ["a.txt", "b.txt", "new_b.txt"], touched_b

        def apply(tree, p):
            subprocess.check_call(["patch", "-p1", "-s", "--no-backup-if-mismatch", "-d", tree],
                                  stdin=open(p, "rb"))

        def update(tree, old_touched, new_touched, new_patch):
            paths_file = os.path.join(tmp, "reset_paths.txt")
            with open(paths_file, "w") as fh:
                for p in sorted(set(old_touched) | set(new_touched)):
                    fh.write(p + "\n")
            snap = os.path.join(tmp, "snap.txt")
            nvk_inc.snapshot(tree, paths_file, snap)
            existing = []
            for rel in sorted(set(old_touched) | set(new_touched)):
                r = subprocess.run(["git", "-C", repo, "cat-file", "-e", base + ":" + rel],
                                   capture_output=True)
                if r.returncode == 0:
                    existing.append(rel)
                else:
                    p = os.path.join(tree, rel)
                    if os.path.exists(p):
                        os.unlink(p)
            if existing:
                arch = subprocess.run(["git", "-C", repo, "archive", base, "--"] + existing,
                                      stdout=subprocess.PIPE, check=True).stdout
                subprocess.run(["tar", "-x", "-C", tree], input=arch, check=True)
                for rel in existing:
                    os.utime(os.path.join(tree, rel), None)
            apply(tree, new_patch)
            nvk_inc.restore(tree, snap)

        apply(repo, pa)
        old_ns = 1600000000000000000
        for rel in touched_a:
            os.utime(os.path.join(repo, rel), ns=(old_ns, old_ns))

        update(repo, touched_a, touched_b, pb)
        with open(os.path.join(repo, "a.txt")) as fh:
            assert fh.read() == "A2\n"
        with open(os.path.join(repo, "b.txt")) as fh:
            assert fh.read() == "B2\n"
        assert os.path.exists(os.path.join(repo, "new_b.txt"))
        assert not os.path.exists(os.path.join(repo, "new_a.txt"))
        assert os.stat(os.path.join(repo, "a.txt")).st_mtime_ns > old_ns  # changed -> rebuild

        # switch back to chain A: a.txt content returns to A1, new_a.txt is recreated (new mtime),
        # b.txt returns to B0 (old B2 vanished; base content restored with mtime now because it changed)
        t_before = os.stat(os.path.join(repo, "a.txt")).st_mtime_ns
        update(repo, touched_b, touched_a, pa)
        with open(os.path.join(repo, "a.txt")) as fh:
            assert fh.read() == "A1\n"
        with open(os.path.join(repo, "b.txt")) as fh:
            assert fh.read() == "B0\n"
        assert os.path.exists(os.path.join(repo, "new_a.txt"))
        assert not os.path.exists(os.path.join(repo, "new_b.txt"))
        assert os.stat(os.path.join(repo, "a.txt")).st_mtime_ns > t_before

        # same-chain update: every path unchanged -> every mtime restored
        stamp = 1700000000000000000
        for rel in touched_a:
            os.utime(os.path.join(repo, rel), ns=(stamp, stamp))
        update(repo, touched_a, touched_a, pa)
        for rel in touched_a:
            assert os.stat(os.path.join(repo, rel)).st_mtime_ns == stamp, rel
    finally:
        shutil.rmtree(tmp, ignore_errors=True)


def main():
    nvk_inc = load_nvk_inc()
    tests = [
        ("patch_paths", test_patch_paths),
        ("dlss_paths", test_dlss_paths),
        ("manifest", test_manifest),
        ("reset_reapply_roundtrip", test_reset_reapply_roundtrip),
    ]
    failed = 0
    for name, fn in tests:
        try:
            fn(nvk_inc)
            print("PASS: " + name)
        except Exception as e:  # noqa: BLE001
            failed += 1
            print("FAIL: %s: %r" % (name, e))
            traceback.print_exc()
    if failed:
        print("FAILED %d/%d" % (failed, len(tests)))
        return 1
    print("PASS all %d tests" % len(tests))
    return 0


if __name__ == "__main__":
    sys.exit(main())
