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
from functools import lru_cache
import json
from pathlib import Path, PurePosixPath
import posixpath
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


# A NUL cannot be part of an actual path. Keep unknown fragments distinct
# from empty strings so a dynamic read never silently becomes another file.
_DYNAMIC = "\0"


def _string_part(node: ast.expr, names: dict[str, tuple[str, ...]]) -> str:
    if isinstance(node, ast.FormattedValue):
        if node.conversion not in (-1, ord("s")) or node.format_spec is not None:
            return _DYNAMIC
        node = node.value
    parts = _path_literals(node, names)
    return "/".join(parts) if parts else _DYNAMIC


def _path_literals(node: ast.expr, names: dict[str, tuple[str, ...]]) -> tuple[str, ...]:
    """Literal suffix of a pathlib expression, independent of the repo variable."""
    if isinstance(node, ast.Constant) and isinstance(node.value, str):
        return (node.value,)
    if isinstance(node, ast.Name):
        return names.get(node.id, ())
    if isinstance(node, ast.JoinedStr):
        return ("".join(_string_part(value, names) for value in node.values),)
    if isinstance(node, ast.BinOp):
        if isinstance(node.op, ast.Div):
            return (*_path_literals(node.left, names), *(_path_literals(node.right, names) or (_DYNAMIC,)))
        if isinstance(node.op, ast.Add):
            return (_string_part(node.left, names) + _string_part(node.right, names),)
        if isinstance(node.op, ast.Mod):
            return (_string_part(node.left, names).partition("%")[0] + _DYNAMIC,)
    if isinstance(node, ast.Call):
        name = getattr(node.func, "id", None) or getattr(node.func, "attr", None)
        if isinstance(node.func, ast.Attribute) and name in ("format", "format_map"):
            return (_string_part(node.func.value, names).partition("{")[0] + _DYNAMIC,)
        if isinstance(node.func, ast.Attribute) and name in ("read_text", "read_bytes", "open"):
            receiver = _path_literals(node.func.value, names)
            if receiver or name != "open":
                return receiver
        if name == "open":
            if node.args:
                return _path_literals(node.args[0], names)
            for keyword in node.keywords:
                if keyword.arg == "file":
                    return _path_literals(keyword.value, names)
        if name in ("Path", "joinpath", "join"):
            args = node.args
            if isinstance(node.func, ast.Attribute) and name == "joinpath":
                args = [node.func.value, *args]
            return tuple(part for arg in args for part in (_path_literals(arg, names) or (_DYNAMIC,)))
    return ()


class _DocumentPaths(ast.NodeVisitor):
    """Follow directory constants and local aliases without executing a tool."""

    def __init__(self) -> None:
        self.names: dict[str, tuple[str, ...]] = {}
        self.paths: set[str] = set()

    def visit_FunctionDef(self, node: ast.FunctionDef | ast.AsyncFunctionDef) -> None:
        outer = self.names
        self.names = outer.copy()
        for arg in (*node.args.posonlyargs, *node.args.args, *node.args.kwonlyargs):
            self.names.pop(arg.arg, None)
        self.generic_visit(node)
        self.names = outer

    visit_AsyncFunctionDef = visit_FunctionDef

    def visit_Assign(self, node: ast.Assign | ast.AnnAssign) -> None:
        if node.value is None:
            return
        parts = _path_literals(node.value, self.names)
        for target in ([node.target] if isinstance(node, ast.AnnAssign) else node.targets):
            if isinstance(target, ast.Name):
                self.names[target.id] = parts
        self.generic_visit(node)

    visit_AnnAssign = visit_Assign

    def visit_Call(self, node: ast.Call | ast.BinOp) -> None:
        parts = _path_literals(node, self.names)
        if parts:
            # The repository root itself need not be a constant.
            path = posixpath.normpath("/".join(parts).removeprefix(_DYNAMIC + "/"))
            if path.startswith("docs/"):
                if _DYNAMIC not in path:
                    self.paths.add(path)
                elif isinstance(node, ast.Call):
                    # Even a nonempty DOC_INPUTS in this tool says nothing
                    # about the values substituted into an unrelated read.
                    name = getattr(node.func, "id", None) or getattr(node.func, "attr", None)
                    if name in ("open", "read_text", "read_bytes") and not any(
                            path.startswith(prefix) and "native" in flags for prefix, flags in RULES):
                        raise ValueError(f"dynamic documentation read on line {node.lineno}: "
                                         "read the paths from DOC_INPUTS instead")
        self.generic_visit(node)

    def visit_BinOp(self, node: ast.BinOp) -> None:
        # Building a string for a fixture or message does not open it. Resolve
        # concatenations only in a path expression or an actual read above.
        if isinstance(node.op, ast.Div):
            self.visit_Call(node)
        else:
            self.generic_visit(node)


@lru_cache(maxsize=128)
def _script_inputs(source: str, filename: str) -> tuple[tuple[str, ...], frozenset[str]]:
    """Also catch direct reads by tools that forgot to declare their inputs."""
    tree = ast.parse(source, filename=filename)
    values = [node.value for node in tree.body
              if isinstance(node, (ast.Assign, ast.AnnAssign))
              and any(isinstance(target, ast.Name) and target.id == "DOC_INPUTS"
                      for target in ([node.target] if isinstance(node, ast.AnnAssign) else node.targets))]
    declared = ()
    if values:
        value, = values
        entries = ast.literal_eval(value)
        if not isinstance(entries, (tuple, list)) or not all(
                isinstance(entry, str) and entry for entry in entries):
            raise ValueError("expected a literal sequence of paths")
        declared = tuple(entries)

    visitor = _DocumentPaths()
    visitor.visit(tree)
    # A local fixture name alone is not a read. Module-level inventories
    # also cover tools that iterate a set of documentation paths.
    for node in tree.body:
        if isinstance(node, (ast.Assign, ast.AnnAssign)) and isinstance(
                node.value, (ast.Constant, ast.Tuple, ast.List, ast.Set, ast.Dict)):
            visitor.paths.update(item.value for item in ast.walk(node.value)
                                 if isinstance(item, ast.Constant) and isinstance(item.value, str)
                                 and item.value.removeprefix("./").startswith("docs/")
                                 and len(PurePosixPath(item.value).parts) > 1)
    return declared, frozenset(visitor.paths)


def declared_tool_inputs(scripts: Path | None = None) -> frozenset[str]:
    """Paths the checked-in tools declare as inputs, read from their own sources.

    Gate tools in `scripts/` declare literal `DOC_INPUTS` collections of
    repository-relative POSIX paths. Parse declarations without importing the
    tools; classification runs before their dependencies are available. Direct
    path literals are a backstop. Iterate DOC_INPUTS for variable paths; an
    independent dynamic read cannot be proved covered by a literal inventory.
    """
    declared: set[str] = set()
    literals: set[str] = set()
    for path in sorted((scripts or Path(__file__).resolve().parent).rglob("*.py")):
        try:
            source = path.read_text(encoding="utf-8")
            if "DOC_INPUTS" not in source and not any(marker in source for marker in ("docs/", '"docs"', "'docs'")):
                continue
            entries, direct = _script_inputs(source, path.name)
            declared.update(entries)
            literals.update(direct)
        except (OSError, SyntaxError, ValueError, TypeError) as error:
            raise LookupError(f"{path.name}: cannot read DOC_INPUTS: {error}") from error
    if not declared:
        raise LookupError("no gate documentation inputs declared in scripts/")
    return frozenset(declared | literals)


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
    # Git reports repository-relative paths without dot segments, even if
    # the consumer opens the same input under a different spelling.
    inputs = set()
    for raw in (*api_comment_sources, *source_inputs(), *declared_tool_inputs()):
        path = posixpath.normpath(raw)
        if path in (".", "..") or path.startswith(("/", "../")) or "\\" in raw:
            raise LookupError(f"not a repository-relative POSIX input: {raw!r}")
        inputs.add(path)
    return frozenset(inputs)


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
