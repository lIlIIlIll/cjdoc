#!/usr/bin/env python3
"""Audit the Python test suite's layout and the modules a gate may collect.

Two defects this refuses, both of which stayed invisible because CI collects with
`-m unittest` while a developer runs a file directly:

* **A `unittest.main()` block in the middle of a file.** Everything defined after it
  is never collected when the file is executed, so a local run reported "OK" with
  fewer cases than CI ran. A module's main block must therefore be its last
  statement.
* **A module collected as a passing suite that asserts nothing.** A file with no
  `TestCase` counted as one more green module while contributing zero checks, so
  "modules collected" stopped meaning anything. A module is collectable only if it
  declares real test methods; anything else must be a driver that a stage script
  actually runs by name -- otherwise nothing runs it at all. Declarations are read
  where `unittest` looks for them, module scope: a `TestCase` written inside a
  function, inside another class, or inside the `__main__` guard binds nothing
  a collector can see, so it is not a test case.

`--print-modules` lists the static candidates. The gate uses `--run-registered`,
which loads and runs those modules and the showcase discovery suite, rejecting
any selected module that contributes no tests after import.
`--verify-direct-collection` also proves that the three repaired modules run
the same nonzero number of cases directly and through `-m unittest`.
"""

from __future__ import annotations

import argparse
import ast
from collections.abc import Iterator
import os
from pathlib import Path
import re
import subprocess
import sys
from types import ModuleType
import unittest

sys.dont_write_bytecode = True

ROOT = Path(__file__).resolve().parents[1]
# Directories whose `test_*.py` files the python-tools stage owns. The showcase
# suite is discovered by path; the script suite is collected by module name.
MODULE_DIRS = ("scripts", "tests/showcase_contract")
# Files that decide what the gate runs. A driver module is legitimate when one of
# these names it, because then a stage executes it explicitly.
GATE_SOURCES = ("scripts/check.sh", "scripts/check_cli.sh")
# Modules the preflight stage already runs, so the python-tools list does not repeat
# them (which would make the same SDK tests run twice per job).
PREFLIGHT_MODULES = frozenset({"test_install_cangjie_sdk.py", "test_with_stdx.py"})
DIRECT_COLLECTION_FILES = (
    "scripts/test_ci_stage.py",
    "scripts/test_ci_candidate_source.py",
    "tests/showcase_contract/test_build_integration.py",
)
RUN_TEST_TOTAL = re.compile(r"^[ \t]*Ran ([0-9]+) tests?\b", re.MULTILINE)


def test_files(root: Path = ROOT) -> list[Path]:
    """Every `test_*.py` the python-tools stage is responsible for, sorted."""
    found: list[Path] = []
    for directory in MODULE_DIRS:
        found += sorted((root / directory).glob("test_*.py"))
    return found


def _collects_unittest(node: ast.stmt) -> bool:
    """A module-level runner collects now, even when its guard is indirect."""
    if not isinstance(node, ast.Expr) or not isinstance(node.value, ast.Call):
        return False
    target = node.value.func
    return (isinstance(target, ast.Attribute) and target.attr == "main"
            and isinstance(target.value, ast.Name) and target.value.id == "unittest")


def trailing_definitions(tree: ast.Module) -> list[str]:
    """Module definitions a direct-execution guard can leave unexecuted."""
    trailing: list[str] = []

    def scan(body: list[ast.stmt], guarded: bool = False) -> bool:
        for node in body:
            if guarded:
                trailing.extend(definition.name for definition in module_definitions([node]))
            elif isinstance(node, ast.If) and _is_main_guard(node.test):
                guarded = True
                trailing.extend(definition.name for definition in module_definitions(node.orelse))
            elif isinstance(node, ast.If) and node.orelse and _is_main_guard(node.test, when_true=False):
                guarded = True
                trailing.extend(definition.name for definition in module_definitions(node.body))
            elif _collects_unittest(node):
                guarded = True
            elif isinstance(node, (ast.Try, ast.TryStar)):
                # A successful body continues into else; every exit also
                # reaches finally. None can change a suite already collected.
                normal = scan(node.orelse, scan(node.body))
                for handler in node.handlers:
                    normal = scan(handler.body) or normal
                guarded = scan(node.finalbody, normal)
            else:
                # A guard can cut off the rest of its block and the enclosing
                # continuation, not definitions in a mutually exclusive branch.
                for block in module_blocks(node):
                    guarded = scan(block) or guarded
        return guarded

    scan(tree.body)
    return trailing


def _is_main_guard(test: ast.expr, *, when_true: bool = True) -> bool:
    """Whether taking the selected branch requires direct execution."""
    if isinstance(test, ast.UnaryOp) and isinstance(test.op, ast.Not):
        return _is_main_guard(test.operand, when_true=not when_true)
    if isinstance(test, ast.BoolOp):
        # A conjunction needs every operand, while a disjunction can take any
        # one. For the false branch the roles reverse (De Morgan's laws).
        guarded = (_is_main_guard(value, when_true=when_true) for value in test.values)
        return any(guarded) if isinstance(test.op, ast.And) == when_true else all(guarded)
    if not isinstance(test, ast.Compare) or len(test.ops) != 1:
        return False
    left, comparator = test.left, test.comparators[0]
    operator = test.ops[0]
    equality = ast.Eq if when_true else ast.NotEq
    if isinstance(operator, equality) and isinstance(comparator, ast.Name):
        left, comparator = comparator, left
    if not (isinstance(left, ast.Name) and left.id == "__name__"):
        return False
    if isinstance(operator, equality):
        return isinstance(comparator, ast.Constant) and comparator.value == "__main__"
    membership = ast.In if when_true else ast.NotIn
    if isinstance(operator, membership) and isinstance(comparator, (ast.Tuple, ast.List, ast.Set)):
        return bool(comparator.elts) and all(
            isinstance(element, ast.Constant) and element.value == "__main__"
            for element in comparator.elts
        )
    return False


def module_blocks(node: ast.stmt) -> Iterator[list[ast.stmt]]:
    """Child blocks that can bind at import, without entering a new scope."""
    if isinstance(node, ast.If):
        if not (_is_main_guard(node.test)
                or isinstance(node.test, ast.Name) and node.test.id == "TYPE_CHECKING"):
            yield node.body
        if not _is_main_guard(node.test, when_true=False):
            yield node.orelse
    elif isinstance(node, (ast.Try, ast.TryStar)):
        yield node.body
        for handler in node.handlers:
            yield handler.body
        yield node.orelse
        yield node.finalbody
    elif isinstance(node, (ast.With, ast.AsyncWith)):
        yield node.body
    elif isinstance(node, (ast.For, ast.AsyncFor, ast.While)):
        yield node.body
        yield node.orelse
    elif isinstance(node, ast.Match):
        for case in node.cases:
            yield case.body


def module_definitions(body: list[ast.stmt]) -> Iterator[
    ast.ClassDef | ast.FunctionDef | ast.AsyncFunctionDef
]:
    """Definitions that can bind at module import, excluding main and typing guards."""
    for node in body:
        if isinstance(node, (ast.ClassDef, ast.FunctionDef, ast.AsyncFunctionDef)):
            yield node
        else:
            for block in module_blocks(node):
                yield from module_definitions(block)


def declared_tests(tree: ast.Module) -> int:
    """Count declared test candidates, independently of environment-dependent code.

    Only `TestCase` subclasses count, and only their `test*` methods: a module-level
    helper named `test_something` is not a test, and a fixture base class such as
    `CaptureTestCase` declares setup for its children rather than cases of its own.
    A module whose own `setUpModule` skips keeps its declared tests -- an optional
    suite that is skipped without its input is not an empty one, and forcing it to
    run would only make the gate depend on an unavailable toolchain.

    A subclass is recognised through the bases that are resolvable in the same
    module, so `class Cases(CaptureTestCase)` counts while a class nested inside a
    function -- which the loader never reaches -- does not.
    """
    classes = {node.name: node for node in module_definitions(tree.body)
               if isinstance(node, ast.ClassDef)}

    def is_case(node: ast.ClassDef, seen: frozenset[str]) -> bool:
        for base in node.bases:
            name = ast.unparse(base)
            if name.split(".")[-1] == "TestCase":
                return True
            local = classes.get(name)
            if local is not None and name not in seen and is_case(local, seen | {name}):
                return True
        return False

    return sum(
        sum(1 for item in node.body
            if isinstance(item, (ast.FunctionDef, ast.AsyncFunctionDef)) and item.name.startswith("test"))
        for name, node in classes.items()
        if is_case(node, frozenset({name}))
    )


def gate_text(root: Path = ROOT) -> str:
    return "\n".join((root / name).read_text(encoding="utf-8")
                     for name in GATE_SOURCES if (root / name).is_file())


def is_invoked(name: str, text: str) -> bool:
    """True when a gate script names this module or file, i.e. runs it itself."""
    return f"{name}.py" in text


def is_shared_helper(name: str, root: Path = ROOT) -> bool:
    """True when another test module imports this one, i.e. it is a helper library.

    `test_search_semantics.py` is imported by `test_query_mcp.py` rather than run:
    it is support code that happens to live under a `test_` name, not a suite that
    pretends to pass. It is still kept out of the collected module list.
    """
    for path in test_files(root):
        if path.stem == name:
            continue
        tree = ast.parse(path.read_text(encoding="utf-8"), filename=path.name)
        for node in ast.walk(tree):
            if isinstance(node, ast.Import) and any(alias.name.split(".")[-1] == name
                                                    for alias in node.names):
                return True
            if isinstance(node, ast.ImportFrom):
                if (node.module or "").split(".")[-1] == name:
                    return True
                if any(alias.name == name for alias in node.names):
                    return True
    return False


def audit(root: Path = ROOT) -> list[str]:
    """Structural problems, in a form a failing assertion can name individually."""
    problems: list[str] = []
    text = gate_text(root)
    for path in test_files(root):
        relative = path.relative_to(root).as_posix()
        tree = ast.parse(path.read_text(encoding="utf-8"), filename=relative)
        trailing = trailing_definitions(tree)
        if trailing:
            problems.append(f"{relative}: defined after `if __name__ == \"__main__\"`: "
                            f"{', '.join(trailing)}; direct execution can omit those definitions")
        tests = declared_tests(tree)
        if tests:
            continue
        # Not a unittest suite. It is only acceptable as support code: a driver a
        # stage runs by name, or a helper another test module imports. Otherwise the
        # collection list counts it as a passing module that asserts nothing.
        if not is_invoked(path.stem, text) and not is_shared_helper(path.stem, root):
            problems.append(f"{relative}: declares no test cases and no stage runs it; "
                            "collecting it reports zero assertions as a pass")
    return problems


def collectable_modules(root: Path = ROOT) -> list[str]:
    """`scripts.test_*` names that really declare test cases.

    Preflight already runs its own two SDK modules, so they are not repeated here:
    the list is exactly what the python-tools stage should collect.
    """
    names: list[str] = []
    for path in sorted((root / "scripts").glob("test_*.py")):
        if path.name in PREFLIGHT_MODULES:
            continue
        tree = ast.parse(path.read_text(encoding="utf-8"), filename=path.name)
        if declared_tests(tree):
            names.append(f"scripts.{path.stem}")
    return names


class NonEmptyTestLoader(unittest.TestLoader):
    def loadTestsFromModule(self, module: ModuleType, *, pattern: str | None = None) -> unittest.TestSuite:
        tests = super().loadTestsFromModule(module, pattern=pattern)
        path = getattr(module, "__file__", None)
        if path and Path(path).match("test_*.py") and tests.countTestCases() == 0:
            raise SystemExit(f"{module.__name__}: unittest collected no tests")
        return tests


def run_registered(root: Path, group: str) -> int:
    """Load and run a suite once, refusing an empty contributing module."""
    root = root.resolve()
    sys.path[:0] = [str(root), str(root / "scripts")]
    loader = NonEmptyTestLoader()
    if group == "scripts":
        names = collectable_modules(root)
        if not names:
            raise SystemExit("no script unittest modules found")
        tests = loader.loadTestsFromNames(names)
    else:
        tests = loader.discover(str(root / "tests/showcase_contract"), pattern="test_*.py")
        if tests.countTestCases() == 0:
            raise SystemExit("no showcase unittest tests found")
    result = unittest.TextTestRunner().run(tests)
    if result.testsRun == 0:
        print(f"{group}: unittest ran no tests", file=sys.stderr)
        return 1
    return 0 if result.wasSuccessful() else 1


def positive_unittest_counts(output: str) -> list[int]:
    """Read unittest summaries without letting a positive count hide a zero run."""
    counts = [int(value) for value in RUN_TEST_TOTAL.findall(output)]
    if 0 in counts:
        raise ValueError("unittest log contains a zero-test run")
    return counts


def verify_direct_collection(root: Path) -> None:
    root = root.resolve()
    environment = dict(
        os.environ, PYTHONDONTWRITEBYTECODE="1",
        PYTHONPATH=os.pathsep.join(str(root / name) for name in MODULE_DIRS),
    )
    for filename in DIRECT_COLLECTION_FILES:
        module = filename.removesuffix(".py").replace("/", ".")
        counts = []
        for mode, arguments in (("direct", [filename]), ("discovery", ["-m", "unittest", module])):
            result = subprocess.run(
                [sys.executable, *arguments], cwd=root, env=environment, text=True,
                stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
            )
            if result.returncode != 0:
                raise ValueError(f"{filename}: {mode} unittest exited {result.returncode}")
            try:
                totals = positive_unittest_counts(result.stdout)
            except ValueError as error:
                raise ValueError(f"{filename}: {mode}: {error}") from error
            if len(totals) != 1:
                raise ValueError(f"{filename}: {mode} run did not report exactly one positive unittest count")
            counts.append(totals[0])
        direct, discovery = counts
        if direct != discovery:
            raise ValueError(f"{filename}: direct ran {direct} tests, discovery ran {discovery}")
        print(f"{filename}: direct and discovery each ran {direct} tests")


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--print-modules", action="store_true",
                        help="print the `scripts.test_*` modules a stage should collect")
    parser.add_argument("--run-registered", choices=("scripts", "showcase"),
                        help="run the actual script and showcase suites, refusing empty modules")
    parser.add_argument("--verify-direct-collection", action="store_true",
                        help="compare positive test counts from direct and unittest runs of the repaired files")
    parser.add_argument("--repo", type=Path, default=ROOT)
    args = parser.parse_args(argv)
    if args.verify_direct_collection:
        try:
            verify_direct_collection(args.repo)
        except (OSError, ValueError) as error:
            parser.exit(1, f"test suite: {error}\n")
        return 0
    if args.run_registered:
        return run_registered(args.repo, args.run_registered)
    if args.print_modules:
        print(" ".join(collectable_modules(args.repo)))
        return 0
    problems = audit(args.repo)
    for problem in problems:
        print(f"test suite: {problem}", file=sys.stderr)
    return 1 if problems else 0


if __name__ == "__main__":
    raise SystemExit(main())
