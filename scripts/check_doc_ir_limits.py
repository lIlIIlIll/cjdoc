#!/usr/bin/env python3
"""Exercise current-only Doc IR input and its documented size limits through the installed CLI."""
from __future__ import annotations

import argparse
import hashlib
import json
from pathlib import Path
import shutil
import subprocess

from doc_ir_v23_fixture import canonical_bytes, encode_v23_bundle

MIB = 1024 * 1024


def check(binary: Path, workdir: Path) -> None:
    workdir.mkdir(parents=True, exist_ok=False)
    calls = 0

    def run(*args: str, expected: int = 0) -> subprocess.CompletedProcess[str]:
        nonlocal calls
        calls += 1
        result = subprocess.run([str(binary), *args], text=True, encoding="utf-8",
                                capture_output=True, timeout=180)
        (workdir / f"command-{calls}.stderr").write_text(result.stderr, encoding="utf-8")
        if result.returncode != expected:
            raise AssertionError(f"command {calls} returned {result.returncode}, expected {expected}: {result.stderr}")
        return result

    project = workdir / "project"
    (project / "src").mkdir(parents=True)
    (project / "cjpm.toml").write_text(
        '[package]\nname = "limits_fixture"\nversion = "1.0.0"\ncjc-version = "1.2.0"\n', encoding="utf-8")
    source = project / "src" / "api.cj"
    source.write_text('package limits_fixture\n/** An API. */\npublic func api(): Int64 { 1 }\n', encoding="utf-8")
    generate = ("generate", "--project", str(project), "--format", "json", "--stdout",
                "--no-cache", "--lint-profile", "off")
    sample = run(*generate).stdout.encode("utf-8")
    document = json.loads(sample)
    assert document["schemaVersion"] == "cjdoc.doc-ir/23"
    bundle_out = workdir / "bundle-out"
    run("generate", "--project", str(project), "--format", "json",
        "--no-cache", "--lint-profile", "off", "--output", str(bundle_out))
    current = bundle_out / "doc-ir"
    assert (current / "manifest.json").is_file()
    assert not (bundle_out / "docs.json").exists()
    run("verify", "--input", str(current))
    exported = run("export", "--input", str(current), "--format", "json", "--stdout")
    assert json.loads(exported.stdout) == document
    current_site = workdir / "current-site"
    run("render", "--input", str(current), "--format", "html", "--output", str(current_site))
    assert (current_site / "html/index.html").is_file()
    logical_file = workdir / "logical.json"
    logical_file.write_bytes(sample)
    file_site = workdir / "file-site"
    run("render", "--input", str(logical_file), "--format", "html", "--output", str(file_site),
        expected=2)
    assert not file_site.exists()
    previous = workdir / "previous-doc-ir"
    shutil.copytree(current, previous)
    manifest_path = previous / "manifest.json"
    manifest = json.loads(manifest_path.read_text(encoding="utf-8"))
    manifest["schemaVersion"] = "cjdoc.doc-ir-manifest/22"
    manifest_path.write_bytes(canonical_bytes(manifest))
    previous_site = workdir / "previous-site"
    refused = run("render", "--input", str(previous), "--format", "html", "--output", str(previous_site),
                  expected=2)
    assert "invalid manifest at /schemaVersion" in refused.stderr, refused.stderr
    assert not previous_site.exists()

    # Re-sign each inconsistent shard so these cases reach the cross-file checks.
    for role, field in (("symbol_index", "declShard"), ("package_index", "declShards")):
        broken = workdir / ("wrong-" + role)
        shutil.copytree(current, broken)
        manifest_path = broken / "manifest.json"
        manifest = json.loads(manifest_path.read_bytes())
        record = next(r for r in manifest["shards"] if r["role"] == role)
        member = broken / record["path"]
        shard = json.loads(member.read_bytes())
        wrong = "declarations/0000000000000000.json"
        shard["entries"][0][field] = wrong if role == "symbol_index" else [wrong]
        payload = canonical_bytes(shard)
        member.write_bytes(payload)
        manifest["summary"]["totalShardBytes"] += len(payload) - record["bytes"]
        record.update(bytes=len(payload), sha256="sha256:" + hashlib.sha256(payload).hexdigest())
        manifest_path.write_bytes(canonical_bytes(manifest))
        assert field in run("verify", "--input", str(broken), expected=2).stderr

    broken = workdir / "inventory"
    shutil.copytree(current, broken)
    stray = broken / "unregistered.json"
    stray.write_bytes(b"{}\n")
    assert "stray file" in run("verify", "--input", str(broken), expected=2).stderr
    stray.unlink()
    table = broken / "tables/files.json"
    table.write_bytes(table.read_bytes().replace(b"api.cj", b"bad.cj", 1))
    assert "digest mismatch" in run("verify", "--input", str(broken), expected=2).stderr
    table.unlink()
    run("verify", "--input", str(broken), expected=2)

    render = ("render", "--input", str(current), "--format", "json", "--stdout")
    assert json.loads(run(*render).stdout)["project"]["name"] == "limits_fixture"
    assert json.loads(run(*render, "--max-doc-ir-mib", "64").stdout)["project"]["name"] == "limits_fixture"
    assert json.loads(run(*render, "--max-doc-ir-mib", "1").stdout)["project"]["name"] == "limits_fixture"

    # Canonical shards cannot be padded with whitespace. Vary one valid
    # diagnostic by a byte and recompute the manifest for each boundary.
    diagnostic = dict(code="CJDOC3027", severity="warning", source=None, symbolId=None, message="x")
    document["diagnostics"] = [diagnostic]
    control = workdir / "size-control"
    encode_v23_bundle(document, control)
    relative = "diagnostics/diagnostics.json"
    overhead = (control / relative).stat().st_size - 1
    for size in (MIB, MIB + 1, 8 * MIB, 8 * MIB + 1):
        diagnostic["message"] = "x" * (size - overhead)
        bundle = workdir / f"size-{size}"
        encode_v23_bundle(document, bundle)
        assert (bundle / relative).stat().st_size == size
        command = ("render", "--input", str(bundle), "--format", "json", "--stdout")
        if size <= 8 * MIB:
            assert json.loads(run(*command).stdout)["diagnostics"][0] == diagnostic
        else:
            assert "excess bytes for " + relative in run(*command, expected=2).stderr
        if size == MIB:
            over_limit = run(*command, "--max-doc-ir-mib", "1", expected=2)
            assert "encoded bytes budget exceeded" in over_limit.stderr
        elif size == MIB + 1:
            assert "excess bytes for " + relative in run(*command, "--max-doc-ir-mib", "1", expected=2).stderr

    source.write_text('package limits_fixture\n/** ' + "x" * (600 * 1024) +
                      ' */\npublic func api(): Int64 { 1 }\n', encoding="utf-8")
    config = project / "cjdoc.toml"
    config.write_text("[limits]\nmax-doc-ir-mib = 1\n", encoding="utf-8")
    limited = json.loads(run(*generate).stdout)
    assert limited["project"]["name"] == "resource-limited"
    assert any(item["code"] == "CJDOC3027" for item in limited["diagnostics"])
    run("check", "--project", str(project), "--no-cache", "--lint-profile", "off", "--deny-warnings", expected=1)
    overridden = run(*generate, "--max-doc-ir-mib", "64")
    assert len(overridden.stdout.encode("utf-8")) > MIB
    assert json.loads(overridden.stdout)["project"]["name"] == "limits_fixture"
    config.unlink()
    assert run(*generate).stdout == overridden.stdout

    for value in ("0", "65", "-1", "invalid", "9223372036854775808"):
        run(*generate, "--max-doc-ir-mib", value, expected=2)
    run(*generate, "--max-doc-ir-mib", expected=2)
    run("diff", "old.json", "new.json", "--max-doc-ir-mib", "32", expected=2)
    config.write_text("[limits]\nmax-doc-ir-mib = 65\n", encoding="utf-8")
    run(*generate, "--max-doc-ir-mib", "64", expected=2)
    for header in ("[[limits]]", "[[ limits ]]", '[["limits"]]', "[limits.extra]"):
        config.write_text(header + "\nmax-doc-ir-mib = 1\n", encoding="utf-8")
        run(*generate, expected=2)
        run(*generate, "--max-doc-ir-mib", "64", expected=2)
    for assignment in ("limits.max-doc-ir-mib = 1", "limits . max-doc-ir-mib = 1",
                       '"limits".max-doc-ir-mib = 1', "'limits' . max-doc-ir-mib = 1",
                       r'"lim\u0069ts".max-doc-ir-mib = 1',
                       "limits = { max-doc-ir-mib = 1 }", "'limits' = { max-doc-ir-mib = 1 }",
                       "limits = 1"):
        config.write_text(assignment + "\n", encoding="utf-8")
        assert "[limits]" in run(*generate, expected=2).stderr
        assert "[limits]" in run(*generate, "--max-doc-ir-mib", "64", expected=2).stderr
    print(f"Doc IR limits: {calls} CLI checks passed")


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--binary", required=True, type=Path)
    parser.add_argument("--workdir", required=True, type=Path)
    args = parser.parse_args()
    check(args.binary.resolve(strict=True), args.workdir)


if __name__ == "__main__":
    main()
