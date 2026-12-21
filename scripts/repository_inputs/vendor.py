from __future__ import annotations

import hashlib
from pathlib import Path
import tomllib

from .contracts import (
    MARKDOWN_COMMIT,
    MARKDOWN_LICENSE_SHA256,
    MARKDOWN_UPSTREAM,
    OROS_COMMIT,
    OROS_MANIFEST_SHA256,
)
from .files import read_toml, safe_relative, sha256


def verify_third_party(repo: Path) -> dict[str, str]:
    licenses = {
        name: sha256(repo / name) for name in (
            "third_party/licenses/markdown-LICENSE",
            "vendor/oros/LICENSE",
            "vendor/oros/third_party/yjson/LICENSE",
        )
    }
    if licenses["third_party/licenses/markdown-LICENSE"] != MARKDOWN_LICENSE_SHA256:
        raise ValueError("markdown license does not match the pinned dependency")
    notice_path = repo / "THIRD_PARTY_NOTICES.md"
    notice = notice_path.read_text(encoding="utf-8")
    for required in (
        MARKDOWN_COMMIT, OROS_COMMIT, *licenses,
        "licenses/markdown-MIT.txt", "licenses/oros-Apache-2.0.txt",
        "licenses/yjson-Apache-2.0.txt", "vendor/oros/vendor-manifest.toml",
    ):
        if required not in notice:
            raise ValueError(f"third-party notices omit {required!r}")
    return {"THIRD_PARTY_NOTICES.md": sha256(notice_path), **licenses}


def verify_vendor(repo: Path) -> dict[str, object]:
    markdown = {"git": MARKDOWN_UPSTREAM, "commitId": MARKDOWN_COMMIT, "output-type": "static"}
    expected = {
        "markdown": markdown,
        "oros": {"path": "vendor/oros/core", "output-type": "static"},
        "oros_json_algorithms": {"path": "vendor/oros/json_algorithms", "output-type": "static"},
        "cjdoc_chir_protocol": {"path": "tools/chir-protocol", "output-type": "static"},
    }
    if read_toml(repo / "cjpm.toml").get("dependencies") != expected:
        raise ValueError("root dependency inventory does not match audited provenance")
    if read_toml(repo / "cjpm.lock") != {"version": 0, "requires": {"markdown": markdown}}:
        raise ValueError("cjpm.lock dependency inventory does not match audited provenance")

    root = repo / "vendor/oros"
    if (repo / "vendor").is_symlink() or root.is_symlink() or not root.is_dir():
        raise ValueError("vendored dependency root must be a regular repository directory")
    # Pin the whole inventory, including both package manifests, not just the listed sources.
    raw = (root / "vendor-manifest.toml").read_bytes()
    if hashlib.sha256(raw).hexdigest() != OROS_MANIFEST_SHA256:
        raise ValueError("Oros vendor manifest hash mismatch")
    manifest = tomllib.loads(raw.decode("utf-8"))
    if manifest["commit"] != OROS_COMMIT:
        raise ValueError("Oros vendor commit does not match audited provenance")
    files = manifest["files"]
    actual = set()
    for path in root.rglob("*"):
        relative = path.relative_to(root).as_posix()
        if path.is_symlink() or not (path.is_file() or path.is_dir()):
            raise ValueError(f"unexpected vendor entry: {relative}")
        if path.is_file():
            actual.add(relative)
    if actual != {*files, "vendor-manifest.toml"}:
        raise ValueError("vendor inventory mismatch")
    for relative, digest in files.items():
        if sha256(root / safe_relative(relative, "vendor input")) != digest:
            kind = "audited manifest" if relative.endswith("/cjpm.toml") else "vendor input"
            raise ValueError(f"{kind} hash mismatch: {relative}")
    return {
        "schemaVersion": manifest["schema-version"],
        "upstream": manifest["upstream"],
        "commit": OROS_COMMIT,
        "manifestSha256": OROS_MANIFEST_SHA256,
        "sourceSha256": {name: digest for name, digest in files.items() if name.endswith(".cj")},
    }
