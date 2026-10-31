"""Run ``aapt2 dump badging`` in the builder container — a whole batch per launch.

Per /services/android/CLAUDE.md the host carries no JDK/SDK/Gradle: the toolchain lives
in the ``android-builder:local`` image, so metadata extraction runs there with the
APKs' directory bind-mounted read-only. That is deliberate and not a fallback — the
host is never searched for an ``aapt2``, so whatever SDK or Gradle cache happens to
be lying around cannot change what the store reads.

The cost that mattered was the container, not the work: ``aapt2`` badges an APK in
about 17ms, while starting a container to do it takes about two seconds. Reading a
61-APK store one container at a time was therefore ~2 minutes of pure start-up, and
made a full index rebuild look hung. ``dump_badging_many`` hands the whole list to a
SINGLE container, which loops inside it and delimits each APK's output with a marker
(see ``parse_batch``) — one start-up per rebuild instead of one per file.

Knobs:
  BAM_STORE_AAPT2        — an explicit aapt2 binary; used directly, no container.
  BAM_STORE_BUILDER_IMAGE / BUILDER_IMAGE — builder image (default android-builder:local).
"""

import os
import shutil
import subprocess

IMAGE = (
    os.environ.get("BAM_STORE_BUILDER_IMAGE")
    or os.environ.get("BUILDER_IMAGE")
    or "android-builder:local"
)

# The batch protocol's delimiter. Each APK's section opens with this marker plus the
# filename and closes with the marker plus `ok`/`fail`; `aapt2 dump badging` never
# emits a line shaped like this, so the framing can't be forged by the payload.
MARK = "@@bam-store@@"

# Globbed inside the image, where the baked SDK root is /opt/android-sdk. stderr is
# folded into each section so a failure's message lands with the file it belongs to,
# and the per-file status is printed rather than aborting: one unreadable APK must
# not cost us the metadata for the other sixty.
_IN_IMAGE_SCRIPT = (
    'set -e; a=$(ls -1 "$ANDROID_SDK_ROOT"/build-tools/*/aapt2 | sort | tail -1); '
    'for f in "$@"; do '
    f'  printf "%s%s\\n" "{MARK}" "$f"; '
    '  if "$a" dump badging /apk/"$f" 2>&1; then s=ok; else s=fail; fi; '
    f'  printf "%s%s\\n" "{MARK}" "$s"; '
    'done'
)


def parse_batch(text: str) -> dict[str, tuple[str, str]]:
    """Split batch output into ``{filename: (status, badging text)}``.

    A section runs from the marker line naming the file to the marker line carrying
    its status. An unterminated section means the container died partway through, so
    it is reported as failed — a truncated batch must never read as a clean one.
    """
    out: dict[str, tuple[str, str]] = {}
    name: str | None = None
    body: list[str] = []
    for line in text.splitlines():
        if line.startswith(MARK):
            tag = line[len(MARK):]
            if name is None:
                name, body = tag, []
            else:
                out[name] = (tag, "\n".join(body))
                name = None
        elif name is not None:
            body.append(line)
    if name is not None:
        out[name] = ("fail", "\n".join(body))
    return out


def _unavailable(err: str) -> str:
    return (
        f"could not read APK metadata: aapt2 unavailable.\n"
        f"  container ({IMAGE}): {err}\n"
        "Build the image with: docker build -f Dockerfile.builder "
        "-t android-builder:local /services/android"
    )


def dump_badging_many(apks: list[str]) -> dict[str, str]:
    """Badging text for every APK, keyed by the path given. One container per batch.

    APKs are grouped by directory because the container sees exactly one bind mount;
    in practice the store keeps them all in one place, so that is one launch.
    """
    if not apks:
        return {}

    explicit = os.environ.get("BAM_STORE_AAPT2")
    if explicit:
        return {a: _run([explicit, "dump", "badging", a], a) for a in apks}

    if not shutil.which("docker"):
        raise SystemExit(_unavailable("docker not found on PATH"))

    groups: dict[str, list[str]] = {}
    for a in apks:
        groups.setdefault(os.path.dirname(os.path.abspath(a)), []).append(a)

    result: dict[str, str] = {}
    for directory, batch in groups.items():
        names = [os.path.basename(a) for a in batch]
        out = subprocess.run(
            [
                "docker", "run", "--rm",
                "-v", f"{directory}:/apk:ro",
                "--entrypoint", "sh",
                IMAGE, "-c", _IN_IMAGE_SCRIPT, "aapt2", *names,
            ],
            capture_output=True, text=True,
        )
        sections = parse_batch(out.stdout)
        if not sections:
            # Nothing framed at all: the container never got as far as the loop.
            raise SystemExit(_unavailable(out.stderr.strip() or f"exit {out.returncode}"))
        for apk, name in zip(batch, names):
            status, text = sections.get(name, ("fail", ""))
            if status != "ok":
                raise SystemExit(f"aapt2 failed on {apk}:\n{text or out.stderr.strip()}")
            result[apk] = text
    return result


def dump_badging(apk: str) -> str:
    """Badging output for a single APK. Prefer ``dump_badging_many`` for a set."""
    return dump_badging_many([apk])[apk]


def _run(cmd: list[str], apk: str) -> str:
    out = subprocess.run(cmd, capture_output=True, text=True)
    if out.returncode != 0:
        raise SystemExit(f"aapt2 failed on {apk}:\n{out.stderr}")
    return out.stdout
