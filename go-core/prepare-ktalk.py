#!/usr/bin/env python3
"""Stage the pinned OLC2 core under a module path distinct from legacy olcrtc."""

from hashlib import sha256
from pathlib import Path
from tempfile import TemporaryDirectory
from urllib.request import urlopen
import tarfile

REVISION = "00189effcb03c7a3ca1f5a8d0dc46b8f64283b7e"
ARCHIVE_HASH = "3a7f98f9ff77726e84b9f2a995401416097dcc405e023f1edfc4621e670c7ac5"
UPSTREAM = "github.com/openlibrecommunity/olcrtc"
MODULE = "github.com/myorg/nitro-xray-bridge/ktalkcore"
ROOT = Path(__file__).resolve().parent
DESTINATION = ROOT / ".ktalkcore"
MARKER = ".prepared-" + REVISION

if (DESTINATION / MARKER).is_file():
    raise SystemExit(0)
if DESTINATION.exists():
    raise SystemExit(f"Remove the stale generated directory {DESTINATION} and retry")

with TemporaryDirectory(dir=ROOT) as temp:
    scratch = Path(temp)
    archive = scratch / "source.tar.gz"
    url = f"https://codeload.github.com/ghostlane-project/olcrtc/tar.gz/{REVISION}"
    with urlopen(url, timeout=30) as response:
        payload = response.read(16 * 1024 * 1024)
    if sha256(payload).hexdigest() != ARCHIVE_HASH:
        raise SystemExit("Unexpected SHA-256 for pinned ktalk source")
    archive.write_bytes(payload)
    with tarfile.open(archive, "r:gz") as source:
        members = source.getmembers()
        for member in members:
            target = (scratch / member.name).resolve()
            if not target.is_relative_to(scratch) or not (member.isdir() or member.isfile()):
                raise SystemExit(f"Unexpected entry in pinned source: {member.name}")
        source.extractall(scratch, members=members)
    core = scratch / f"olcrtc-{REVISION}"
    mod = core / "go.mod"
    mod.write_text(mod.read_text().replace(f"module {UPSTREAM}\n", f"module {MODULE}\n", 1))
    for file in core.rglob("*.go"):
        original = file.read_text()
        namespaced = original.replace(f'"{UPSTREAM}/', f'"{MODULE}/')
        if namespaced != original:
            file.write_text(namespaced)
    (core / MARKER).touch()
    core.rename(DESTINATION)
