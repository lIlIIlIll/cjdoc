"""Assemble native CLI outputs without inventing declaration or report semantics."""
from __future__ import annotations

import html
import hashlib
import importlib.util
import os
from pathlib import Path
import shutil
import subprocess

from report_views import pages as report_pages, reports
from showcase_contract.contract import check_regressions, resolve_plan
from showcase_contract.offline import create_archive
from showcase_contract.site import ContractError, Site, canonical_json, load_json
from . import homepage, legacy, manifest, navigation
from . import stage_timing
from .packaging import copy_sources, source_archive, tool_version
from .parallel import BranchRunner
from publication_ir import project as publication_projection
from doc_ir_v23_fixture import encode_v23_bundle
from strict_json import strict_loads

FORMATS = ("html", "json", "markdown", "api-surface", "coverage", "symbol-index")
# The cjdoc showcase is its consumer reference, not an implementation inventory.
CJDOC_REFERENCE_PACKAGES = frozenset({
    "cjdoc", "cjdoc.model", "cjdoc.provider", "cjdoc.quality", "cjdoc.render",
    "cjdoc.schema_data",
})
USER_DOCUMENTATION_DIRECTORIES = ("getting-started", "tutorials", "how-to", "reference")
PUBLICATION_ASSET_FILES = {
    "brand": ("mark.svg", "lockup-light.svg", "lockup-dark.svg", "favicon.svg", "favicon.ico"),
    "readme": ("preview-themes.webp",),
}


def copy_file(source: Path, destination: Path) -> None:
    if not source.is_file() or source.is_symlink():
        raise ContractError("missing or unsafe showcase input: " + str(source))
    destination.parent.mkdir(parents=True, exist_ok=True)
    shutil.copy2(source, destination)


def copy_tree(repo: Path, source: Path, destination: Path,
              expected_files: tuple[str, ...] | None = None) -> None:
    """Copy a maintained tree deterministically, rejecting symlinks and special files."""
    relative = source.relative_to(repo)
    current = repo
    for part in relative.parts:
        current /= part
        if current.is_symlink():
            raise ContractError("symlink in showcase publication source: " + current.relative_to(repo).as_posix())
    if not source.is_dir():
        raise ContractError("missing showcase publication directory: " + relative.as_posix())
    directories_to_copy = []
    files_to_copy = []
    for directory, directories, files in os.walk(source, topdown=True, followlinks=False):
        source_directory = Path(directory)
        directories.sort()
        files.sort()
        directories_to_copy.append(source_directory.relative_to(source))
        for name in directories:
            child = source_directory / name
            if child.is_symlink() or not child.is_dir():
                raise ContractError("unsafe showcase publication entry: " + child.relative_to(repo).as_posix())
        for name in files:
            child = source_directory / name
            if child.is_symlink() or not child.is_file():
                raise ContractError("unsafe showcase publication entry: " + child.relative_to(repo).as_posix())
            files_to_copy.append(child)
    if expected_files is not None:
        actual_files = {path.relative_to(source).as_posix() for path in files_to_copy}
        nested_directories = any(directory != Path(".") for directory in directories_to_copy)
        if actual_files != set(expected_files) or nested_directories:
            raise ContractError("showcase publication asset inventory mismatch: " + relative.as_posix())
    for directory in directories_to_copy:
        (destination / directory).mkdir(parents=True, exist_ok=True)
    for path in files_to_copy:
        output = destination / path.relative_to(source)
        copy_file(path, output)


def cjdoc_reference_subjects(document: dict) -> set[str]:
    roots = {module["id"] for module in document["modules"] if module["role"] == "root"}
    declarations = {item["id"]: item for item in document["declarations"]}
    exposed = set()
    for package in document["packages"]:
        if package["moduleId"] in roots and package["name"] in CJDOC_REFERENCE_PACKAGES:
            for reexport in package["reExports"]:
                if reexport["state"] == "resolved":
                    for binding in reexport["bindings"]:
                        exposed.update(binding["targetSymbolIds"])
    selected = set()
    for identity, item in declarations.items():
        if item["moduleId"] in roots and item["packageName"] in CJDOC_REFERENCE_PACKAGES:
            selected.add(identity)
            continue
        # A reexported type's members need the canonical detail page too.
        while item:
            if item["id"] in exposed:
                selected.add(identity)
                break
            item = declarations.get(item["ownerId"])
    return selected


def exported_document(binary: Path, output: Path, runner=subprocess) -> dict:
    for relative in (Path("html/agent/docs.json"), Path("html/en/agent/docs.json")):
        rendered = output / relative
        if rendered.is_file() and not rendered.is_symlink():
            return strict_loads(rendered.read_bytes(), description="showcase Doc IR")
    result = runner.run([str(binary), "export", "--input", str(output / "doc-ir"),
                         "--format", "json", "--stdout"], capture_output=True, check=True)
    return strict_loads(result.stdout, description="showcase Doc IR")


def generate_api(binary: Path, project: Path, output: Path, provenance: dict, repo: Path,
                 runner=subprocess) -> None:
    command = [str(binary), "generate", "--project", str(project)]
    if project == repo:
        capture = output.with_name("api-author")
        capture_command = command + [
            "--format", "html", "--output", str(capture), "--no-cache",
            "--locale", "en", "--max-doc-ir-mib", "64",
            "--repository-url", provenance["repository"], "--repository-revision",
            provenance["revision"], "--repository-root", str(project),
        ]
        print("+ " + " ".join(capture_command), flush=True)
        runner.run(capture_command, cwd=repo, check=True)
        author = exported_document(binary, capture, runner)
        publication = publication_projection(author, subjects=cjdoc_reference_subjects(author))
        reference = capture / "reference-doc-ir"
        encode_v23_bundle(publication, reference)
        command = [str(binary), "render", "--input", str(reference)]
    else:
        command += ["--no-cache"]
    for name in FORMATS:
        command += ["--format", name]
    command += ["--output", str(output), "--locale", "en", "--doc-version", "main",
                "--agent-full"]
    print("+ " + " ".join(command), flush=True)
    runner.run(command, cwd=repo, check=True)


def reproduce_module(repo: Path):
    path = repo / "examples/pocketkit/reproduce.py"
    spec = importlib.util.spec_from_file_location("pocketkit_reproduce", path)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


def publish_reports(root: Path, provenance: dict, version: str, locale: str, **options) -> None:
    reports.publish(root, provenance["revision"], version, locale, **options)
    report_pages.publish(root)
    reports.verify(root, provenance["revision"])


def publish_examples(result: dict, site: Path, provenance: dict) -> None:
    sources = {generated["composed"] for generated in result["locales"].values()}
    if len(sources) != 1:
        raise ContractError("showcase requires one native bilingual composition")
    composed = site / "examples"
    copy_composed_publication(next(iter(sources)), composed)
    for locale, generated in result["locales"].items():
        roots = {name: composed / root.relative_to(generated["composed"])
                 for name, root in generated["roots"].items()}
        for version, root in roots.items():
            if "checks" in result:
                shutil.copytree(result["checks"], root / "check-modes")
            publish_reports(root, provenance, version, locale,
                            baseline=roots["demo-v1"], current=roots["demo-v2"],
                            diff_path=generated["diff"])
        diagnostics = site / "diagnostics" / locale
        shutil.copytree(generated["diagnostics"] / "html", diagnostics)
        if "checks" in result:
            shutil.copytree(result["checks"], diagnostics / "check-modes")
        publish_reports(diagnostics, provenance, "diagnostics", locale)


def copy_composed_publication(source: Path, destination: Path) -> None:
    """Publish native pages and their public machine views, excluding author IR.

    Native composition also preserves generation intermediates beside html/.
    Those contain the complete author corpus; each reading root already carries
    its audience-filtered machine files and selected Markdown.
    """
    versions = {source / name for name in ("demo-v1", "demo-v2")}

    def ignore(directory: str, names: list[str]) -> list[str]:
        if Path(directory) not in versions:
            return []
        return [name for name in names if name not in {"html", "index.html", "api-diff.json"}]

    shutil.copytree(source, destination, ignore=ignore)


def publish_compatibility(repo: Path, site: Path, current: Path, result: dict, *,
                          author: dict, demo_author: dict) -> None:
    shutil.copytree(current / "html", site / "api")
    shutil.copytree(current / "markdown", site / "markdown")
    artifacts = site / "artifacts"
    artifacts.mkdir(parents=True, exist_ok=True)
    for name, document in (("docs.json", author), ("demo-docs.json", demo_author)):
        (artifacts / name).write_bytes(canonical_json(publication_projection(document)))
    inputs = {"api-surface.json": current / "api-surface/api-surface.json",
              "coverage.json": current / "coverage/coverage.json",
              "quality.json": current / "coverage/quality.json",
              "api-diff.json": result["locales"]["en"]["diff"],
              "native-check.json": result["checks"] / "native-check.json"}
    # v2 enumerates through real continuation files, and the aggregate full
    # reference does the same, so every deployed part is copied, not just part 0.
    for name in sorted(path.name for path in (current / "html").glob("navigation-index*.json")):
        inputs[name] = current / "html" / name
    for name in sorted(path.name for path in (current / "html").glob("llms-full*.txt")):
        inputs[name] = current / "html" / name
    for name in ("symbol-index.json", "search-index.json", "llms.txt",
                 "agent-full-index.json"):
        inputs[name] = current / "html" / name
    for name, path in inputs.items():
        copy_file(path, artifacts / name)
    copy_tree(repo, repo / "docs/schema", site / "schemas")
    links = ''.join('<li><a href="' + html.escape(path.name) + '">' + html.escape(path.name) + '</a></li>'
                    for path in sorted((site / "schemas").glob("*.json")))
    (site / "schemas/index.html").write_text(
        '<!doctype html><html lang="en"><head><meta charset="utf-8"><title>Schema registry</title></head><body><a href="../index.html">Showcase</a><h1>Schema registry</h1><ul>'
        + links + '</ul></body></html>', encoding="utf-8")
    copy_file(repo / "README.md", site / "README.md")
    copy_file(repo / "docs/README.md", site / "docs/README.md")
    for name in USER_DOCUMENTATION_DIRECTORIES:
        copy_tree(repo, repo / "docs" / name, site / "docs" / name)
    for name, files in PUBLICATION_ASSET_FILES.items():
        copy_tree(repo, repo / "docs/assets" / name, site / "docs/assets" / name,
                  expected_files=files)


def pin_documentation_links(site: Path, provenance: dict, *, own_api_index: bool) -> None:
    """Pin copied manuals, plus cjdoc's own API index, without changing author IR."""
    prefixes = [(f"https://github.com/lIlIIlIll/cjdoc/{view}/main/",
                 provenance["repository"] + f"/{view}/" + provenance["revision"] + "/")
                for view in ("blob", "tree")]
    if own_api_index:
        for relative in ("api/index.html", "api/concepts/index.html"):
            index = site / relative
            if not index.is_file():
                continue
            content = index.read_text(encoding="utf-8")
            for source_prefix, target_prefix in prefixes:
                content = content.replace('href="' + source_prefix,
                                          'href="' + html.escape(target_prefix, quote=True))
            index.write_text(content, encoding="utf-8")
    markdown = [site / "README.md"]
    docs = site / "docs"
    if docs.is_dir():
        markdown.extend(sorted(docs.rglob("*.md")))
    if own_api_index:
        markdown.append(site / "markdown/concepts/index.md")
    for path in markdown:
        if path.is_symlink():
            raise ContractError("symlink in published documentation: " + path.relative_to(site).as_posix())
        if path.is_file():
            content = path.read_text(encoding="utf-8")
            for source_prefix, target_prefix in prefixes:
                content = content.replace("](" + source_prefix, "](" + target_prefix)
            path.write_text(content, encoding="utf-8")


def build(repo: Path, binary: Path, project: Path, site: Path, work: Path,
          provenance: dict, previous: Path | None = None) -> dict:
    with stage_timing.phase("showcase.tool-versions"):
        versions = {"cjdoc": tool_version([str(binary), "--version"], repo),
                    "cjc": tool_version(["cjc", "-v"], repo),
                    "cjpm": tool_version(["cjpm", "-v"], repo),
                    "cjdocSha256": hashlib.sha256(binary.read_bytes()).hexdigest()}
    current = work / "api"
    source = work / "source"

    def api_branch(runner):
        with stage_timing.phase("showcase.api"):
            generate_api(binary, project, current, provenance, repo, runner)

    def pocketkit_branch(runner):
        with stage_timing.phase("showcase.source-copy"):
            copy_sources(repo, source)
        # This module is private to the branch, not installed in sys.modules.
        # Leave the independently reproduced source archive byte-for-byte intact.
        reproduce = reproduce_module(repo)
        reproduce.subprocess = runner
        return reproduce.build(binary, source / "examples/pocketkit", work / "generated",
                               repository=provenance["repository"],
                               revision=provenance["revision"], repository_root=source)

    # API needs only immutable inputs. PocketKit fixes its own support index
    # before its serial locale/version chain. Join both before sharing the site.
    result = BranchRunner().pair(api_branch, pocketkit_branch)
    with stage_timing.phase("showcase.site-copy"):
        shutil.copytree(repo / "site", site)
        not_found = site / "404.html"
        base = "/" + provenance["repository"].rstrip("/").rsplit("/", 1)[-1] + "/"
        not_found.write_text(not_found.read_text(encoding="utf-8").replace("__PAGES_BASE__", base), encoding="utf-8")
    with stage_timing.phase("showcase.reports"):
        publish_examples(result, site, provenance)
        demo = result["locales"]["en"]["generated"]["demo-v2"]
        publish_compatibility(repo, site, current, result, author=exported_document(binary, current),
                              demo_author=exported_document(binary, demo))
        pin_documentation_links(site, provenance, own_api_index=project == repo)
    # `legacy` is a separately listed surface in the issue's phase inventory, so it
    # is timed on its own instead of being folded into the report phase.
    with stage_timing.phase("showcase.legacy"):
        legacy.publish(binary, repo, site, work)
    with stage_timing.phase("showcase.authoring"):
        from check_showcase_authoring import check as check_authoring
        check_authoring(binary, source / "examples/pocketkit", site / "artifacts/authoring.json")
    if hashlib.sha256(binary.read_bytes()).hexdigest() != versions["cjdocSha256"]:
        raise ContractError("native executable changed during showcase generation")
    with stage_timing.phase("showcase.navigation"):
        navigation.publish(site)
    with stage_timing.phase("showcase.downloads"):
        homepage.downloads(site)
        download = source_archive(source, site, {**provenance, "tools": versions})
    with stage_timing.phase("showcase.plan-baseline"):
        plan = manifest.compile_plan(repo, site)
        routes = Site(site)
        resolved = resolve_plan(plan, routes, repo, provenance["revision"])
        from showcase_contract.baseline import check_baseline
        check_baseline(load_json(repo / "site/showcase-baseline.json"), resolved)
    if previous is not None:
        with stage_timing.phase("showcase.regressions"):
            check_regressions(load_json(previous), resolved)
    metadata = {"schemaVersion": "cjdoc.showcase/2", "source": provenance, "tools": versions,
                "currentDocIr": reports.IR, "locales": ["zh-CN", "en"],
                "exampleVersions": ["demo-v1", "demo-v2"], "sourceDownload": download,
                "surfaces": ["examples", "diagnostics", "api", "demo", "markdown", "artifacts", "schemas"],
                "acceptance": {"browser": "required", "evidence": "separate final-tree evidence artifact"}}
    (site / "showcase-plan.json").write_bytes(canonical_json(plan))
    (site / "showcase-features.json").write_bytes(canonical_json(resolved))
    (site / "build.json").write_bytes(canonical_json(metadata))
    with stage_timing.phase("showcase.homepage"):
        homepage.publish(repo, site, resolved, metadata)
    with stage_timing.phase("showcase.offline-archive"):
        create_archive(site)
    with stage_timing.phase("showcase.link-validate"):
        Site(site).validate_links()
    stage_timing.flush()
    return metadata


def install_output(staged: Path, output: Path) -> None:
    """Publish only a fully assembled, statically checked directory."""
    backup = staged.parent / "previous-output"
    if output.exists():
        if output.is_symlink() or not output.is_dir():
            raise ContractError("existing showcase output must be a regular directory")
        metadata = load_json(output / "build.json")
        if metadata.get("schemaVersion") != "cjdoc.showcase/2":
            raise ContractError("refusing to replace an unowned output directory")
        os.replace(output, backup)
    try:
        os.replace(staged, output)
    except OSError:
        if backup.exists():
            os.replace(backup, output)
        raise
