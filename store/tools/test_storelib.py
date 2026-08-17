#!/usr/bin/env python3
"""Tests for the store index/retention logic. Run: python3 tools/test_storelib.py

Dependency-free on purpose, like the tools themselves — plain asserts, no pytest.
The retention path DELETES APKs, so it is worth pinning: these tests run against a
throwaway store directory with `aapt2 dump badging` stubbed out, so nothing touches
the real repo and no container is needed.
"""

from __future__ import annotations

import json
import os
import shutil
import sys
import tempfile

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))

_TMP = tempfile.mkdtemp(prefix="bam-store-test-")
# storelib reads its paths at import time, so point them at the sandbox first.
os.environ["BAM_STORE_REPO"] = _TMP
os.environ.pop("BAM_STORE_APKS", None)
os.environ["BAM_STORE_KEEP"] = "3"

import aapt2  # noqa: E402
import storelib as S  # noqa: E402

# filename -> (package, versionCode), consulted by the stubbed badging call. Kept
# separate from the filename so a test can assert grouping uses the APK's real
# metadata rather than what the name claims.
BADGING: dict[str, tuple[str, int]] = {}


def _stub_badging(apk: str) -> str:
    pkg, code = BADGING[os.path.basename(apk)]
    return (
        f"package: name='{pkg}' versionCode='{code}' versionName='1.{code}'\n"
        f"application-label:'{pkg}'\n"
        f"minSdkVersion:'26'\n"
    )


def _stub_badging_many(apks: list[str]) -> dict[str, str]:
    return {a: _stub_badging(a) for a in apks}


aapt2.dump_badging = _stub_badging
aapt2.dump_badging_many = _stub_badging_many


def make_apk(name: str, pkg: str, code: int, changelog: str | None = None) -> str:
    path = os.path.join(S.APKS_DIR, name)
    os.makedirs(S.APKS_DIR, exist_ok=True)
    with open(path, "wb") as f:
        f.write(b"x" * (100 + code))
    BADGING[name] = (pkg, code)
    if changelog:
        with open(S.sidecar_path(path), "w") as f:
            json.dump({"changelog": changelog}, f)
    return path


def reset() -> None:
    shutil.rmtree(S.APKS_DIR, ignore_errors=True)
    os.makedirs(S.APKS_DIR, exist_ok=True)
    BADGING.clear()


def on_disk() -> set[str]:
    return {f for f in os.listdir(S.APKS_DIR) if f.endswith(".apk")}


def test_keeps_the_newest_three_and_deletes_the_rest() -> None:
    reset()
    for code in (1, 2, 3, 4, 5):
        make_apk(f"com.a-{code}.apk", "com.a", code)
    apps, pruned = S.rebuild_index(keep=3)
    assert on_disk() == {"com.a-3.apk", "com.a-4.apk", "com.a-5.apk"}, on_disk()
    assert {os.path.basename(p.apk) for p in pruned} == {"com.a-1.apk", "com.a-2.apk"}
    # The index still advertises only the newest build.
    assert [a.versionCode for a in apps] == [5]


def test_retention_is_per_package() -> None:
    reset()
    for code in (1, 2, 3, 4):
        make_apk(f"com.a-{code}.apk", "com.a", code)
    make_apk("com.b-9.apk", "com.b", 9)
    S.rebuild_index(keep=3)
    assert on_disk() == {"com.a-2.apk", "com.a-3.apk", "com.a-4.apk", "com.b-9.apk"}


def test_prunes_the_sidecar_with_its_apk() -> None:
    reset()
    make_apk("com.a-1.apk", "com.a", 1, changelog="old")
    make_apk("com.a-2.apk", "com.a", 2, changelog="new")
    S.rebuild_index(keep=1)
    assert on_disk() == {"com.a-2.apk"}
    assert not os.path.exists(S.sidecar_path("com.a-1.apk")), "stale sidecar left behind"
    assert os.path.exists(S.sidecar_path("com.a-2.apk")), "live sidecar was deleted"


def test_dry_run_deletes_nothing_and_writes_nothing() -> None:
    reset()
    for code in (1, 2):
        make_apk(f"com.a-{code}.apk", "com.a", code)
    if os.path.exists(S.INDEX_PATH):
        os.remove(S.INDEX_PATH)
    apps, pruned = S.rebuild_index(keep=1, dry_run=True)
    assert on_disk() == {"com.a-1.apk", "com.a-2.apk"}, "dry run deleted files"
    assert not os.path.exists(S.INDEX_PATH), "dry run wrote an index"
    assert [os.path.basename(p.apk) for p in pruned] == ["com.a-1.apk"]
    assert [a.versionCode for a in apps] == [2]


def test_groups_by_real_metadata_not_filename() -> None:
    # A hand-renamed file must still be matched to the package it actually is, or
    # a prune would delete the wrong binary.
    reset()
    make_apk("com.a-1.apk", "com.a", 1)
    make_apk("com.a-2.apk", "com.a", 2)
    make_apk("mystery.apk", "com.a", 3)
    S.rebuild_index(keep=2)
    assert on_disk() == {"com.a-2.apk", "mystery.apk"}, on_disk()


def test_nothing_pruned_when_under_the_window() -> None:
    reset()
    make_apk("com.a-1.apk", "com.a", 1)
    apps, pruned = S.rebuild_index(keep=3)
    assert pruned == []
    assert on_disk() == {"com.a-1.apk"}
    assert json.load(open(S.INDEX_PATH))["apps"][0]["versionCode"] == 1


# --- the batch protocol (aapt2.parse_batch) -------------------------------------
# One container badges the whole store, so the framing between APKs is now
# load-bearing: mis-parsing it would silently attribute one APK's metadata to
# another, or hide a failure.

M = aapt2.MARK


def test_batch_splits_sections_per_file() -> None:
    text = (
        f"{M}a.apk\npackage: name='com.a'\nminSdkVersion:'26'\n{M}ok\n"
        f"{M}b.apk\npackage: name='com.b'\n{M}ok\n"
    )
    got = aapt2.parse_batch(text)
    assert set(got) == {"a.apk", "b.apk"}, got
    assert got["a.apk"] == ("ok", "package: name='com.a'\nminSdkVersion:'26'")
    assert got["b.apk"] == ("ok", "package: name='com.b'")


def test_batch_reports_a_failed_file_without_losing_the_others() -> None:
    text = f"{M}a.apk\nbroken: no manifest\n{M}fail\n{M}b.apk\npackage: name='com.b'\n{M}ok\n"
    got = aapt2.parse_batch(text)
    assert got["a.apk"][0] == "fail"
    assert "broken" in got["a.apk"][1]
    assert got["b.apk"][0] == "ok", "a failure must not swallow later files"


def test_batch_treats_a_truncated_section_as_failed() -> None:
    # The container died mid-file: no closing marker. This must not read as clean.
    got = aapt2.parse_batch(f"{M}a.apk\npackage: name='com.a'\n{M}ok\n{M}b.apk\nhalf")
    assert got["a.apk"][0] == "ok"
    assert got["b.apk"][0] == "fail", got


def test_batch_of_nothing_is_empty() -> None:
    assert aapt2.parse_batch("") == {}


def main() -> int:
    tests = [v for k, v in sorted(globals().items()) if k.startswith("test_")]
    failed = 0
    for t in tests:
        try:
            t()
            print(f"  ok    {t.__name__}")
        except AssertionError as e:
            failed += 1
            print(f"  FAIL  {t.__name__}: {e}")
    shutil.rmtree(_TMP, ignore_errors=True)
    print(f"{len(tests) - failed}/{len(tests)} passed")
    return 1 if failed else 0


if __name__ == "__main__":
    raise SystemExit(main())
