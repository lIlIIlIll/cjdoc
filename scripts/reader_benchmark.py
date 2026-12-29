#!/usr/bin/env python3
"""Generate actual reader benchmark sites and keep native and browser costs separate."""
from __future__ import annotations

import argparse
import hashlib
import os
from pathlib import Path
import re
import shutil
import subprocess
import sys

sys.dont_write_bytecode = True
try:
    from .reader_process import measured_process
    from .strict_json import strict_dumps, strict_load, strict_loads
except ImportError:
    from reader_process import measured_process
    from strict_json import strict_dumps, strict_load, strict_loads

REPO = Path(__file__).resolve().parent.parent
LIMITS = {"docIrMiB": 64, "artifactMiB": 64, "artifactTotalMiB": 512,
          "outputEntries": 65536, "typeOccurrences": 32768}
LARGE_READER_TARGET_DECLARATIONS = 50000
LARGE_READER_HEAP = "2GB"
LARGE_READER_LIMITS = {"docIrMiB": 2048, "artifactMiB": 96, "artifactTotalMiB": 1536,
                       "outputEntries": 65536, "typeOccurrences": 32768}
MAX_RECORDED_ERRORS = 20


def is_large_reader_corpus(manifest: dict) -> bool:
    """Return True only for the generated 50,000-declaration Reader corpus."""
    provenance = manifest.get("provenance")
    kind = provenance.get("kind", "generated-source") if isinstance(provenance, dict) else "generated-source"
    return (kind == "generated-source"
            and manifest.get("targetDeclarations") == LARGE_READER_TARGET_DECLARATIONS)


def verify_doc_ir_bundle(bundle_dir: Path, root: Path | None = None, *,
                         expected_manifest_sha256: str | None = None,
                         expected_total_bytes: int | None = None) -> dict:
    """Validate a v23 Doc IR bundle directory, manifest, and every shard on disk."""
    manifest_path = bundle_dir / "manifest.json"
    if not manifest_path.is_file() or manifest_path.is_symlink():
        raise ValueError("native Doc IR manifest missing or symbolic link")
    if root is not None and any(p.is_symlink() for p in manifest_path.parents if p.is_relative_to(root)):
        raise ValueError("native Doc IR directory cannot be a symlink")
    encoded = manifest_path.read_bytes()
    manifest_sha256 = hashlib.sha256(encoded).hexdigest()
    if expected_manifest_sha256 is not None and manifest_sha256 != expected_manifest_sha256:
        raise ValueError("native Doc IR receipt hash mismatch")
    manifest = strict_loads(encoded, description="native Doc IR manifest")
    if manifest.get("schemaVersion") != "cjdoc.doc-ir-manifest/23":
        raise ValueError("invalid bundle version")
    shards = manifest.get("shards")
    if not isinstance(shards, list) or not shards:
        raise ValueError("native Doc IR manifest shards missing")
    seen = {"manifest.json"}
    total = len(encoded)
    shard_bytes_sum = 0
    for entry in shards:
        if not isinstance(entry, dict) or not isinstance(entry.get("path"), str):
            raise ValueError("native Doc IR manifest shard entry invalid")
        relative = entry["path"]
        if (relative in seen or "\\" in relative or ":" in relative
                or any(part in ("", ".", "..") for part in relative.split("/"))):
            raise ValueError("invalid shard path")
        seen.add(relative)
        shard_path = bundle_dir / relative
        if root is not None and any(p.is_symlink() for p in shard_path.parents if p.is_relative_to(root)):
            raise ValueError("native Doc IR directory cannot be a symlink")
        if not shard_path.is_file() or shard_path.is_symlink():
            raise ValueError(f"native Doc IR shard missing: {relative}")
        shard_bytes = shard_path.read_bytes()
        if (len(shard_bytes) != entry.get("bytes")
                or "sha256:" + hashlib.sha256(shard_bytes).hexdigest() != entry.get("sha256")):
            raise ValueError(f"native Doc IR shard digest mismatch: {relative}")
        total += len(shard_bytes)
        shard_bytes_sum += len(shard_bytes)
    if expected_total_bytes is not None and total != expected_total_bytes:
        raise ValueError("native Doc IR inventory mismatch")
    actual_files = {p.relative_to(bundle_dir).as_posix() for p in bundle_dir.rglob("*") if p.is_file()}
    if seen != actual_files:
        raise ValueError("native Doc IR inventory mismatch")
    summary = manifest.get("summary")
    if isinstance(summary, dict) and "totalShardBytes" in summary and summary["totalShardBytes"] != shard_bytes_sum:
        raise ValueError("native Doc IR manifest totalShardBytes mismatch")
    return {"manifest": manifest, "manifestSha256": manifest_sha256, "totalBytes": total}


def inspect_doc_ir_bundle(bundle_dir: Path, root: Path | None = None) -> dict:
    """Verify a v23 bundle and scan diagnostics shards without materializing export JSON."""
    verified = verify_doc_ir_bundle(bundle_dir, root=root)
    manifest = verified["manifest"]
    summary = manifest.get("summary")
    if not isinstance(summary, dict) or type(summary.get("declarationCount")) is not int:
        raise ValueError("native Doc IR manifest summary missing declarationCount")
    shards = manifest["shards"]
    decl_count = sum(entry["entryCount"] for entry in shards if entry.get("role") == "declarations")
    if decl_count != summary["declarationCount"]:
        raise ValueError("native Doc IR declarationCount disagrees with shard entries")
    diagnostic_count = 0
    severity_counts: dict[str, int] = {}
    errors: list[dict] = []
    error_count = 0
    has_cjdoc3027 = False
    for entry in shards:
        if entry.get("role") != "diagnostics":
            continue
        shard = strict_load(bundle_dir / entry["path"])
        items = shard.get("diagnostics")
        if not isinstance(items, list):
            raise ValueError(f"native Doc IR diagnostics shard malformed: {entry['path']}")
        if len(items) != entry.get("entryCount"):
            raise ValueError(f"native Doc IR diagnostics shard entryCount mismatch: {entry['path']}")
        diagnostic_count += len(items)
        for item in items:
            severity = item.get("severity", "unknown")
            severity_counts[severity] = severity_counts.get(severity, 0) + 1
            if item.get("code") == "CJDOC3027":
                has_cjdoc3027 = True
            if severity == "error":
                error_count += 1
                if len(errors) < MAX_RECORDED_ERRORS:
                    errors.append(item)
    if "diagnosticCount" in summary and summary["diagnosticCount"] != diagnostic_count:
        raise ValueError("native Doc IR diagnosticCount disagrees with shard entries")
    return {
        "declarations": summary["declarationCount"],
        "status": manifest.get("status"),
        "diagnostics": errors,
        "diagnosticCount": diagnostic_count,
        "diagnosticCountsBySeverity": severity_counts,
        "errorCount": error_count,
        "hasResourceLimitDiagnostic": has_cjdoc3027,
        "docIrSha256": verified["manifestSha256"],
        "docIrBytes": verified["totalBytes"],
    }


def file_digest(path: Path) -> str:
    digest = hashlib.sha256()
    with path.open("rb") as source:
        for block in iter(lambda: source.read(1024 * 1024), b""):
            digest.update(block)
    return digest.hexdigest()


def write_json(path: Path, value: object) -> None:
    path.write_text(strict_dumps(value, ensure_ascii=False, indent=2, sort_keys=True) + "\n", encoding="utf-8")


def scrub(value: str, paths: dict[Path, str]) -> str:
    for source, replacement in sorted(paths.items(), key=lambda item: len(str(item[0])), reverse=True):
        value = value.replace(str(source), replacement)
    value = re.sub(r"(?m)^\d{4}-\d{2}-\d{2} \d{2}:\d{2}:\d{2}\.\d+ \d+ ([A-Z]) ",
                   r"<runtime-time> <runtime-thread> \1 ", value)
    return value


def verify_corpus(project: Path, manifest: dict) -> None:
    if manifest.get("schemaVersion") != "cjdoc.reader-corpus/1":
        raise ValueError("unsupported reader corpus manifest")
    for source in manifest["sources"]:
        relative = Path(source["path"])
        if relative.is_absolute() or ".." in relative.parts:
            raise ValueError("corpus source escapes the project")
        path = project / relative
        if path.is_symlink() or file_digest(path) != source["sha256"]:
            raise ValueError("corpus source changed: " + relative.as_posix())
    actual = {path.relative_to(project).as_posix() for path in project.rglob("*.cj")
              if not {"target", ".git", "build-script-cache"}.intersection(path.relative_to(project).parts)}
    expected = {item["path"] for item in manifest["sources"] if item["path"].endswith(".cj")}
    if actual != expected:
        raise ValueError("corpus Cangjie inventory does not match its fixed source manifest")


def resource_failure(text: str, diagnostics: list[dict], result: dict) -> str | None:
    if result["timedOut"]:
        return None
    if "CJDOC3027" in text or any(item.get("code") == "CJDOC3027" for item in diagnostics):
        return "native Doc IR resource budget rejected the corpus (CJDOC3027)"
    if "Out of Memory" in text or "Out of memory" in text:
        return "fixed Cangjie runtime heap exhausted"
    # Native transaction errors are classified only by explicit budget messages.
    phrases = ("exceeds per-artifact limit", "output artifacts exceed total limit",
               "render artifacts exceed", "exceeds transaction tree entry limit",
               "staged output tree exceeds entry limit")
    if any(phrase in text for phrase in phrases):
        return "native output or Doc IR resource budget rejected the corpus"
    return None


def capture(command: list[str], name: str, root: Path, timeout: float,
            paths: dict[Path, str], env: dict[str, str] | None = None) -> dict:
    stdout, stderr = root / (name + ".stdout.log"), root / (name + ".stderr.log")
    result = measured_process(command, stdout, stderr, timeout, env=env)
    for path in (stdout, stderr):
        path.write_text(scrub(path.read_text(encoding="utf-8", errors="replace"), paths), encoding="utf-8")
    result["command"] = [scrub(argument, paths) for argument in command]
    result["stdout"] = stdout.name
    result["stderr"] = stderr.name
    return result


def artifact_inventory(root: Path) -> dict:
    files = []
    total = 0
    for path in sorted(root.rglob("*")):
        if path.is_symlink():
            raise ValueError("native output contains a symbolic link")
        if path.is_file():
            size = path.stat().st_size
            total += size
            files.append({"path": path.relative_to(root).as_posix(), "bytes": size, "sha256": file_digest(path)})
    return {"bytes": total, "files": files}


def browser_command(args: argparse.Namespace, site: Path, output: Path, locale: str) -> list[str]:
    command = ["node", str(REPO / "tests/browser/measure-reader-scale.mjs"),
               "--site", str(site), "--manifest", str(args.manifest),
               "--output", str(output), "--label", args.label,
               "--samples", str(args.samples), "--locale", locale,
               "--transports", args.transports]
    if args.screenshots:
        command.append("--screenshots")
    return command


def run(args: argparse.Namespace) -> int:
    if not re.fullmatch(r"[0-9a-f]{40}", args.revision):
        raise ValueError("--revision must identify the actual compiled source revision")
    project, binary = args.project.resolve(strict=True), args.binary.resolve(strict=True)
    args.manifest = args.manifest.resolve(strict=True)
    manifest = strict_load(args.manifest)
    verify_corpus(project, manifest)
    large_reader = is_large_reader_corpus(manifest)
    configured_heap = os.environ.get("cjHeapSize")
    if large_reader:
        if configured_heap is not None and configured_heap != LARGE_READER_HEAP:
            raise ValueError(
                f"generated 50000 reader corpus requires cjHeapSize={LARGE_READER_HEAP}, got {configured_heap}"
            )
        native_heap = LARGE_READER_HEAP
        subprocess_env = {**os.environ, "cjHeapSize": LARGE_READER_HEAP}
    else:
        native_heap = configured_heap or "runtime-default"
        subprocess_env = None
    configuration = {
        "audience": "external", "semantic": "source", "lintProfile": "off",
        "sourceCache": "disabled", "nativeHeap": native_heap,
        "limits": LARGE_READER_LIMITS if large_reader else LIMITS,
        "locales": args.locales,
        "osFileCache": "uncontrolled; no cold-OS-cache claim",
    }
    if large_reader:
        configuration["renderFormat"] = "reader"
    root = args.output.absolute()
    root.mkdir(parents=True, exist_ok=False)
    paths = {Path.home(): "$HOME", REPO: "<repo>", project: "<corpus>",
             root: "<evidence>", binary: "cjdoc", args.manifest: "<corpus>/reader-corpus.json"}
    for key in ("CANGJIE_HOME", "CANGJIE_SDK_ROOT", "CANGJIE_STDX_PATH"):
        if os.environ.get(key):
            paths[Path(os.environ[key])] = "<" + key.lower() + ">"
    report = {"schemaVersion": "cjdoc.reader-generation/1", "label": args.label,
              "rendererRevision": args.revision, "binarySha256": file_digest(binary),
              "recipe": manifest["recipe"], "sourceSha256": manifest["sourceSha256"],
              "taskManifestSha256": file_digest(args.manifest), "sources": manifest["sources"],
              "provenance": manifest.get("provenance", {"kind": "generated-source", "recipe": manifest["recipe"]}),
              "configuration": configuration,
              "toolchain": {key: os.environ.get(key) for key in
                            ("CJDOC_TOOLCHAIN_VERSION", "CJDOC_TOOLCHAIN_TARGET", "CJDOC_TOOLCHAIN_FINGERPRINT", "CJDOC_STDX_DIGEST")},
              "stages": [], "locales": [], "status": "running"}
    try:
        version = subprocess.run([str(binary), "--version"], capture_output=True, text=True, check=True, timeout=30)
        report["generatorVersion"] = version.stdout.strip()
        for name in ("cjc", "cjpm"):
            executable = shutil.which(name)
            if not executable:
                raise ValueError(f"{name} is unavailable in the selected SDK environment")
            identity = capture([executable, "-v"], name + "-version", root, 30, {**paths, Path(executable): name})
            if identity["exitCode"] or identity["timedOut"]:
                raise ValueError(f"{name} -v failed in the selected SDK environment")
            report["toolchain"][name] = {"sha256": file_digest(Path(executable)),
                                         "version": (root / identity["stdout"]).read_text(encoding="utf-8").strip(),
                                         "logs": identity}
        ir_root = root / "native-json"
        command = [str(binary), "generate", "--project", str(project), "--format", "json",
                   "--audience", "external", "--semantic", "source", "--lint-profile", "off",
                   "--no-cache", "--output", str(ir_root)]
        generated = capture(command, "generate", root, args.timeout, paths, env=subprocess_env)
        report["stages"].append({"name": "source-to-doc-ir", **generated})
        bundle_dir = ir_root / "doc-ir"
        manifest_path = bundle_dir / "manifest.json"
        legacy_docs_path = ir_root / "docs.json"
        has_bundle = manifest_path.exists()
        has_legacy = legacy_docs_path.exists()
        if has_bundle and has_legacy:
            raise ValueError("ambiguous native Doc IR output: both doc-ir/manifest.json and docs.json exist")
        document = {}
        bundle_info = None
        render_input = None
        if not generated["exitCode"] and not generated["timedOut"]:
            if has_bundle:
                render_input = bundle_dir
                if large_reader:
                    bundle_info = inspect_doc_ir_bundle(bundle_dir, root=root)
                else:
                    exported = capture([str(binary), "export", "--input", str(bundle_dir),
                                        "--format", "json", "--stdout"], "export", root, args.timeout, paths,
                                       env=subprocess_env)
                    report["stages"].append({"name": "doc-ir-export", **exported})
                    if not exported["exitCode"] and not exported["timedOut"]:
                        document = strict_load(root / exported["stdout"])
            elif has_legacy:
                if large_reader:
                    raise ValueError("generated 50000 reader corpus requires a v23 doc-ir bundle")
                if legacy_docs_path.is_symlink():
                    raise ValueError("native Doc IR docs.json cannot be a symbolic link")
                render_input = legacy_docs_path
                document = strict_load(legacy_docs_path)
        if bundle_info is not None:
            diagnostics = bundle_info["diagnostics"]
            declaration_count = bundle_info["declarations"]
            has_output = True
            has_errors = bundle_info["errorCount"] > 0
            has_cjdoc3027 = bundle_info["hasResourceLimitDiagnostic"]
            report["nativeResult"] = {
                "irMode": "bundle",
                "declarations": declaration_count,
                "status": bundle_info["status"],
                "diagnostics": diagnostics,
                "diagnosticCount": bundle_info["diagnosticCount"],
                "diagnosticCountsBySeverity": bundle_info["diagnosticCountsBySeverity"],
                "hasResourceLimitDiagnostic": has_cjdoc3027,
                "docIrSha256": bundle_info["docIrSha256"],
                "docIrBytes": bundle_info["docIrBytes"],
                "exportSha256": None,
            }
        else:
            diagnostics = document.get("diagnostics", [])
            declaration_count = len(document.get("declarations", []))
            has_output = bool(document)
            has_errors = any(item.get("severity") == "error" for item in diagnostics)
            has_cjdoc3027 = any(item.get("code") == "CJDOC3027" for item in diagnostics)
            if has_bundle:
                doc_ir_sha256 = file_digest(manifest_path) if manifest_path.is_file() else None
                doc_ir_bytes = sum(p.stat().st_size for p in bundle_dir.rglob("*") if p.is_file())
            elif has_legacy and not legacy_docs_path.is_symlink():
                doc_ir_sha256 = file_digest(legacy_docs_path)
                doc_ir_bytes = legacy_docs_path.stat().st_size
            else:
                doc_ir_sha256 = None
                doc_ir_bytes = None
            report["nativeResult"] = {
                "declarations": declaration_count,
                "status": document.get("status"),
                "diagnostics": diagnostics,
                "docIrSha256": doc_ir_sha256,
                "docIrBytes": doc_ir_bytes,
                "exportSha256": file_digest(root / "export.stdout.log") if (has_bundle and document) else None,
            }
        text = (root / generated["stderr"]).read_text(encoding="utf-8")
        limited = (
            "native Doc IR resource budget rejected the corpus (CJDOC3027)"
            if (has_cjdoc3027 and not generated["timedOut"])
            else resource_failure(text, diagnostics, generated)
        )
        if limited:
            report.update(status="resource-limited", reason=limited)
            return 1
        if generated["exitCode"] or generated["timedOut"] or has_errors or not has_output:
            report.update(status="failed", reason="native source generation exceeded the fixed observation timeout"
                          if generated["timedOut"] else "native source generation failed")
            return 1
        if declaration_count < manifest["targetDeclarations"]:
            report.update(status="failed", reason="native corpus contains fewer declarations than the fixed target")
            return 1
        render_format = "reader" if large_reader else "html"
        for locale in args.locales:
            destination = root / ("locale-" + locale)
            rendered = capture([str(binary), "render", "--input", str(render_input), "--format", render_format,
                                "--locale", locale, "--output", str(destination)], "render-" + locale,
                               root, args.timeout, paths, env=subprocess_env)
            report["stages"].append({"name": "doc-ir-to-html", "locale": locale, **rendered})
            text = (root / rendered["stderr"]).read_text(encoding="utf-8")
            limited = resource_failure(text, [], rendered)
            if limited or rendered["exitCode"] or rendered["timedOut"]:
                report.update(status="resource-limited" if limited else "failed",
                              reason=limited or ("native HTML replay exceeded the fixed observation timeout"
                                                if rendered["timedOut"] else "native HTML replay failed"))
                return 1
            site = destination / "html"
            locale_report = {"locale": locale, "site": site.relative_to(root).as_posix(),
                             "artifacts": artifact_inventory(destination)}
            if not args.no_browser:
                measured = capture(browser_command(args, site, root / ("browser-" + locale), locale),
                                   "browser-" + locale, root, args.browser_timeout, paths)
                report["stages"].append({"name": "browser-reading", "locale": locale, **measured})
                locale_report["browserReport"] = f"browser-{locale}/reader-browser.json"
                if measured["exitCode"]:
                    report.update(status="failed", reason="browser benchmark could not complete; retain failure report")
                    report["locales"].append(locale_report)
                    return 1
            report["locales"].append(locale_report)
        verify_corpus(project, manifest)
        report["status"] = "measured"
        # Measured is not PASS: baseline reader-task failures remain in browser reports.
        return 0
    except (OSError, ValueError, subprocess.SubprocessError) as error:
        report.update(status="failed", reason=scrub(str(error), paths))
        return 1
    finally:
        write_json(root / "reader-generation.json", report)
        print(strict_dumps({"label": args.label, "status": report["status"],
                            "declarations": report.get("nativeResult", {}).get("declarations"),
                            "reason": report.get("reason")}))


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--binary", required=True, type=Path)
    parser.add_argument("--project", required=True, type=Path)
    parser.add_argument("--manifest", required=True, type=Path)
    parser.add_argument("--output", required=True, type=Path)
    parser.add_argument("--revision", required=True)
    parser.add_argument("--label", choices=("baseline", "after"), required=True)
    parser.add_argument("--locales", nargs="+", choices=("en", "zh-CN"), default=["en", "zh-CN"])
    parser.add_argument("--samples", type=int, default=20)
    parser.add_argument("--transports", default="root,subpath,file")
    parser.add_argument("--screenshots", action="store_true")
    parser.add_argument("--no-browser", action="store_true")
    parser.add_argument("--timeout", type=float, default=1800)
    parser.add_argument("--browser-timeout", type=float, default=1800)
    args = parser.parse_args()
    if not 2 <= args.samples <= 100 or args.timeout <= 0 or args.browser_timeout <= 0:
        parser.error("samples must be2..100 and timeouts positive")
    return run(args)


if __name__ == "__main__":
    raise SystemExit(main())
