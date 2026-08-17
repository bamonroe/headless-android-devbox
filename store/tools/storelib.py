"""Shared helpers for the BAM Store repository tooling.

The repository is a plain directory of APKs plus a generated ``index.json``:

    repo/
      apks/   <package>-<versionCode>.apk   + <package>-<versionCode>.json sidecar
      icons/  <package>.<ext>
      index.json

The APK binaries are the one part that must **not** sit on the system disk (they
run to hundreds of MB), so ``BAM_STORE_APKS`` may point them at a big disk while
the tiny committed changelog sidecars stay in ``repo/apks/`` inside git. When it
is unset both live together and the layout above is literal. Either way the
``apk`` field in the index stays the repo-relative ``apks/<file>`` the client
expects, so the split is invisible over HTTP as long as the server maps
``/apks/`` at the same directory (see repo/Caddyfile.example).

Metadata is read straight out of each APK with ``aapt2 dump badging`` so the
index is always fully regenerable from the APK files on disk (see reindex).

Only the newest ``KEEP_VERSIONS`` builds of each package are kept; anything older
is deleted, along with its changelog sidecar, whenever the index is rebuilt.
"""

from __future__ import annotations

import glob
import hashlib
import json
import os
import re
import zipfile
from dataclasses import dataclass, asdict

import aapt2

REPO_DIR = os.environ.get(
    "BAM_STORE_REPO",
    os.path.join(os.path.dirname(os.path.dirname(os.path.abspath(__file__))), "repo"),
)
SIDECARS_DIR = os.path.join(REPO_DIR, "apks")
APKS_DIR = os.environ.get("BAM_STORE_APKS") or SIDECARS_DIR
ICONS_DIR = os.path.join(REPO_DIR, "icons")
INDEX_PATH = os.path.join(REPO_DIR, "index.json")

# How many builds of each package to keep on disk. Every APK ever published used
# to be kept forever, which cost hundreds of MB and made each publish slower than
# the build it followed (the index re-reads every APK with `aapt2 dump badging`,
# one container per file). Retention lives in ``rebuild_index`` — the one seam
# both ``tools/publish`` and ``tools/reindex`` already funnel through — so the
# store cannot grow unbounded whichever way an APK arrives.
KEEP_VERSIONS = max(1, int(os.environ.get("BAM_STORE_KEEP") or 3))


def sha256(path: str) -> str:
    h = hashlib.sha256()
    with open(path, "rb") as f:
        for chunk in iter(lambda: f.read(1 << 20), b""):
            h.update(chunk)
    return h.hexdigest()


@dataclass
class AppMeta:
    packageName: str
    label: str
    versionName: str
    versionCode: int
    minSdk: int
    size: int
    sha256: str
    apk: str          # repo-relative path
    icon: str | None  # repo-relative path
    changelog: str | None


def _badging(apk: str, text: str | None = None) -> dict:
    # `text` lets a caller supply badging it already has — see scan(), which reads
    # the whole store in one container instead of one per APK.
    if text is None:
        text = aapt2.dump_badging(apk)

    pkg = re.search(r"package: name='([^']+)' versionCode='([^']*)' versionName='([^']*)'", text)
    if not pkg:
        raise SystemExit(f"could not parse package line for {apk}")
    label = re.search(r"application-label:'([^']*)'", text)
    min_sdk = re.search(r"minSdkVersion:'([0-9]+)'", text)

    # Prefer the highest-density raster icon; skip adaptive-icon XML entries.
    icons = re.findall(r"application-icon-(\d+):'([^']+)'", text)
    icon_path = None
    for _, path in sorted(icons, key=lambda t: int(t[0])):
        if not path.endswith(".xml"):
            icon_path = path
    if icon_path is None:
        generic = re.search(r"application:.*icon='([^']+)'", text)
        if generic and not generic.group(1).endswith(".xml"):
            icon_path = generic.group(1)

    return {
        "packageName": pkg.group(1),
        "versionCode": int(pkg.group(2) or 0),
        "versionName": pkg.group(3) or "?",
        "label": label.group(1) if label else pkg.group(1),
        "minSdk": int(min_sdk.group(1)) if min_sdk else 0,
        "iconEntry": icon_path,
    }


def _extract_icon(apk: str, package: str, icon_entry: str | None) -> str | None:
    if not icon_entry:
        return None
    os.makedirs(ICONS_DIR, exist_ok=True)
    ext = os.path.splitext(icon_entry)[1] or ".png"
    dest = os.path.join(ICONS_DIR, f"{package}{ext}")
    try:
        with zipfile.ZipFile(apk) as z:
            data = z.read(icon_entry)
    except KeyError:
        return None
    with open(dest, "wb") as f:
        f.write(data)
    return os.path.relpath(dest, REPO_DIR)


def meta_for_apk(apk: str, changelog: str | None, badging: str | None = None) -> AppMeta:
    b = _badging(apk, badging)
    icon = _extract_icon(apk, b["packageName"], b["iconEntry"])
    return AppMeta(
        packageName=b["packageName"],
        label=b["label"],
        versionName=b["versionName"],
        versionCode=b["versionCode"],
        minSdk=b["minSdk"],
        size=os.path.getsize(apk),
        sha256=sha256(apk),
        apk=f"apks/{os.path.basename(apk)}",
        icon=icon,
        changelog=changelog,
    )


def sidecar_path(apk: str) -> str:
    """Where an APK's changelog sidecar lives — beside it, or in the git dir."""
    name = os.path.splitext(os.path.basename(apk))[0] + ".json"
    return os.path.join(SIDECARS_DIR, name)


def write_index(apps: list[AppMeta], name: str = "BAM Store") -> None:
    payload = {
        "repo": {"name": name},
        "apps": [asdict(a) for a in sorted(apps, key=lambda a: a.label.lower())],
    }
    with open(INDEX_PATH, "w") as f:
        json.dump(payload, f, indent=2)
        f.write("\n")


def scan() -> list[AppMeta]:
    """Read metadata for every APK currently in apks/, with its changelog sidecar.

    Badging for the whole store is fetched in ONE container launch — the per-APK
    launch it replaced dominated the runtime of every rebuild (see aapt2.py).
    """
    paths = sorted(glob.glob(os.path.join(APKS_DIR, "*.apk")))
    dumps = aapt2.dump_badging_many(paths)
    metas = []
    for apk in paths:
        changelog = None
        sc = sidecar_path(apk)
        if os.path.exists(sc):
            with open(sc) as f:
                changelog = json.load(f).get("changelog")
        metas.append(meta_for_apk(apk, changelog, badging=dumps[apk]))
    return metas


def by_package(metas: list[AppMeta]) -> dict[str, list[AppMeta]]:
    """Group by package name, each group ordered newest build first."""
    groups: dict[str, list[AppMeta]] = {}
    for m in metas:
        groups.setdefault(m.packageName, []).append(m)
    for g in groups.values():
        g.sort(key=lambda m: (m.versionCode, m.apk), reverse=True)
    return groups


def prune(metas: list[AppMeta], keep: int = KEEP_VERSIONS, dry_run: bool = False) -> list[AppMeta]:
    """Delete all but the newest ``keep`` builds of each package, and their sidecars.

    Grouping uses the package and versionCode read out of each APK, never the
    filename — a file that was renamed or hand-copied in is still matched to its
    real package, because a prune that guessed would delete the wrong binary.
    Returns the builds removed (or, with ``dry_run``, the ones that would be).
    """
    doomed = [m for group in by_package(metas).values() for m in group[keep:]]
    if not dry_run:
        for m in doomed:
            os.remove(os.path.join(APKS_DIR, os.path.basename(m.apk)))
            sc = sidecar_path(m.apk)
            if os.path.exists(sc):
                os.remove(sc)
    return doomed


def rebuild_index(
    keep: int = KEEP_VERSIONS, dry_run: bool = False
) -> tuple[list[AppMeta], list[AppMeta]]:
    """Rescan apks/, prune superseded builds, index the newest per package.

    Returns ``(indexed apps, pruned builds)``. With ``dry_run`` nothing is
    deleted and no index is written — the pruned list is just a report.
    """
    metas = scan()
    doomed = prune(metas, keep, dry_run)
    gone = {m.apk for m in doomed}
    kept = [m for m in metas if m.apk not in gone]
    apps = [group[0] for group in by_package(kept).values()]
    if not dry_run:
        write_index(apps)
    return apps, doomed
