#!/usr/bin/env python3
"""Classify a pull-request diff into the CI jobs that must actually run.

Fail-safe rules:

* Any path that matches no known rule makes the whole run "full".
* An incomplete diff, an unparsable status line, `workflow_dispatch` or a `main`
  push makes the whole run "full".
* `tools/`, `docs/schema/`, `tests/fixtures/` and `site/` are never treated as
  documentation-only, because they feed native output or the generated site.
* Documentation a gate reads (`tool_inputs()`) is native work too: `docs/` is
  documentation-only only for the files nothing compares against source truth.

Classification only ever skips heavy jobs that are provably unrelated; it never
skips the aggregate `CI required` gate.
"""

from __future__ import annotations

import argparse
import ast
import json
from pathlib import Path
import subprocess
import sys

sys.dont_write_bytecode = True

CHANGES_SCHEMA = "cjdoc.ci-changes/1"
# Every gated job name. `required` and `docs-only` are gates, not build work.
ALL_JOBS = ("candidate-linux", "linux-acceptance", "candidate-other")
# path prefix -> flags it turns on. Missing prefixes are `native`, so an
# unclassified path is impossible to overlook.
RULES: tuple[tuple[str, frozenset[str]], ...] = (
    # Schema sources are generated from the binary and are asserted by the CLI
    # stage, so they can never be treated as documentation-only.
    ("docs/schema/", frozenset({"native"})),
    ("docs/", frozenset({"docs"})),
    ("README.md", frozenset({"docs"})),
    ("site/", frozenset({"site", "native"})),
    ("examples/", frozenset({"site", "native"})),
    ("cjdoc.toml", frozenset({"site", "native"})),
    ("tests/showcase_contract/", frozenset({"site", "native"})),
)
PREFIX_ONLY_NATIVE = ("src/", "tests/", "tools/", "scripts/", "vendor/", ".github/")
FILES_ONLY_NATIVE = ("cjpm.toml", "cjpm.lock", "AGENTS.md")
# Documentation a gate reads rather than only a reader, whose own synchronizer does
# not live in `scripts/sync_api_comment_skill.py` yet. `docs/release-notes.md` is
# asserted against `DOC_IR_SCHEMA_VERSION` and `docs/reference/artifacts.md` against
# the decoder's accepted versions, so a stale edit there fails the stage that reads
# it -- which only runs when the change is classified as native work.
MAINTAINED_DOC_INPUTS = ("docs/release-notes.md", "docs/reference/artifacts.md")


def declared_tool_inputs(scripts: Path | None = None) -> frozenset[str]:
    """Paths the checked-in tools declare as inputs, read from their own sources.

    Gate tools in `scripts/` declare literal `DOC_INPUTS` collections of
    repository-relative POSIX paths. Parse declarations without importing the
    tools; classification runs before their dependencies are available.
    """
    declared: set[str] = set()
    for path in sorted((scripts or Path(__file__).resolve().parent).rglob("*.py")):
        try:
            source = path.read_text(encoding="utf-8")
            if "DOC_INPUTS" not in source:
                continue
            tree = ast.parse(source, filename=path.name)
            values = [node.value for node in tree.body
                      if isinstance(node, (ast.Assign, ast.AnnAssign))
                      and any(isinstance(target, ast.Name) and target.id == "DOC_INPUTS"
                              for target in ([node.target] if isinstance(node, ast.AnnAssign)
                                             else node.targets))]
            if not values:
                continue
            value, = values
            entries = ast.literal_eval(value)
            if not isinstance(entries, (tuple, list)) or not all(
                    isinstance(entry, str) and entry for entry in entries):
                raise ValueError("expected a literal sequence of paths")
            declared.update(entries)
        except (OSError, SyntaxError, ValueError, TypeError) as error:
            raise LookupError(f"{path.name}: cannot read DOC_INPUTS: {error}") from error
    if not declared:
        raise LookupError("no gate documentation inputs declared in scripts/")
    return frozenset(declared)


def tool_inputs() -> frozenset[str]:
    """Documentation that is also a tool/gate input, derived from its own sources.

    `docs/` mixes two kinds of file: prose a reader reads, and inputs a gate
    compares against source truth. Classifying the directory as documentation-only
    skipped the only job that runs `python-tools`, so a stale skill reference or a
    stale release note stayed green. The inventory is therefore not a second list to
    maintain: it is read from the synchronizers that consume those files
    (`sync_api_comment_skill.SOURCES`, `showcase_inputs.source_inputs()`) and from
    the tools that declare their own `DOC_INPUTS`, so a new entry there is routed to
    native work without anyone editing this table.
    """
    try:
        from scripts.showcase_inputs import source_inputs
        from scripts.sync_api_comment_skill import SOURCES as api_comment_sources
    except ImportError:  # Direct script execution: `scripts/` is already on sys.path.
        from showcase_inputs import source_inputs
        from sync_api_comment_skill import SOURCES as api_comment_sources
    return frozenset((*api_comment_sources, *source_inputs(), *MAINTAINED_DOC_INPUTS,
                      *declared_tool_inputs()))


def classify_paths(paths: list[str]) -> dict[str, bool]:
    native = site = docs = False
    inputs = tool_inputs()
    for path in paths:
        rule = next((flags for prefix, flags in RULES if path == prefix or path.startswith(prefix)), None)
        if rule is None:
            if path.startswith(PREFIX_ONLY_NATIVE) or path in FILES_ONLY_NATIVE:
                rule = frozenset({"native"})
            else:
                raise LookupError(path)
        if path in inputs:
            rule = rule | {"native"}
        native = native or "native" in rule
        site = site or "site" in rule
        docs = docs or "docs" in rule
    jobs = {
        "candidate-linux": native or site,
        "linux-acceptance": native,
        "candidate-other": native,
    }
    return {"native": native, "site": site, "docs": docs,
            "jobSet": {name: jobs[name] for name in ALL_JOBS}}


def diff_paths(repo: Path, base: str, head: str, *, two_dot: bool = False) -> list[str]:
    """List changed paths.

    A push range must be compared with two dots: `A...B` resolves to
    `merge-base(A, B)..B`, which on a force push (no merge base on the pushed
    branch) can report files that the pushed tip does not actually contain, or
    miss ones it does. Pull requests keep the three-dot form so the comparison
    is against the merge base, as GitHub's own PR diff does.
    """
    spec = f"{base}..{head}" if two_dot else f"{base}...{head}"
    completed = subprocess.run(
        ["git", "-C", str(repo), "diff", "--name-only", "--no-renames", spec],
        capture_output=True, text=True)
    if completed.returncode != 0:
        raise SystemExit(f"ci_changes.py: git diff failed: {completed.stderr.strip()}")
    return [line for line in completed.stdout.splitlines() if line]


def full_plan(reason: str) -> dict[str, object]:
    jobs = {name: True for name in ALL_JOBS}
    jobs["docs-only"] = False
    return {"schemaVersion": CHANGES_SCHEMA, "mode": "full", "reason": reason,
            "native": True, "site": True, "docs": True, "jobSet": jobs}


def plan_for(repo: Path, base: str, head: str, event: str, ref: str) -> dict[str, object]:
    if event == "workflow_dispatch":
        return full_plan("workflow_dispatch always runs the complete matrix")
    if event == "push" and ref.endswith("/main"):
        return full_plan("main pushes always run the complete matrix")
    try:
        # A push compares its two endpoints; a pull request compares against the
        # merge base so unrelated base-branch commits are not attributed here.
        paths = diff_paths(repo, base, head, two_dot=event == "push")
    except SystemExit as error:
        return full_plan(str(error))
    if not paths:
        return full_plan("empty or incomparable diff")
    try:
        classified = classify_paths(paths)
    except LookupError as error:
        return full_plan(f"unclassified path: {error}")
    return {"schemaVersion": CHANGES_SCHEMA, "mode": "classified", "reason": "matched",
            **classified, "paths": paths}


def write_github_output(path: Path, document: dict[str, object]) -> None:
    lines = [
        f"native={'true' if document['native'] else 'false'}",
        f"site={'true' if document['site'] else 'false'}",
        f"docs={'true' if document['docs'] else 'false'}",
        "plan=" + json.dumps(document, ensure_ascii=False, sort_keys=True, separators=(",", ":")),
    ]
    with path.open("a", encoding="utf-8", newline="\n") as stream:
        stream.write("\n".join(lines) + "\n")


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--repo", type=Path, default=Path.cwd())
    parser.add_argument("--base", required=True)
    parser.add_argument("--head", required=True)
    parser.add_argument("--event", default="pull_request")
    parser.add_argument("--ref", default="")
    parser.add_argument("--out", type=Path, help="GitHub output file")
    parser.add_argument("--json", action="store_true", help="print the plan to stdout")
    args = parser.parse_args()
    document = plan_for(args.repo, args.base, args.head, args.event, args.ref)
    if args.out:
        write_github_output(args.out, document)
    if args.json or not args.out:
        print(json.dumps(document, ensure_ascii=False, indent=2, sort_keys=True))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
