#!/usr/bin/env python3
"""Audit the Python test suite's layout and the modules a gate may collect.

Two defects this refuses, both of which stayed invisible because CI collects with
`-m unittest` while a developer runs a file directly:

* **A `unittest.main()` invocation before later definitions.** The runner can
  report "OK" before the later tests are defined. A direct-only setup block is
  fine as long as it does not collect tests.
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
from collections import Counter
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


_Bindings = dict[str, tuple[tuple[int, int], str | bool]]


def _module_nodes(node: ast.AST) -> Iterator[ast.AST]:
    yield node
    if not isinstance(node, (ast.ClassDef, ast.FunctionDef, ast.AsyncFunctionDef, ast.Lambda)):
        for child in ast.iter_child_nodes(node):
            yield from _module_nodes(child)


def _bound_names(node: ast.AST) -> Iterator[str]:
    if isinstance(node, (ast.ClassDef, ast.FunctionDef, ast.AsyncFunctionDef)):
        yield node.name
    elif isinstance(node, ast.Name) and isinstance(node.ctx, (ast.Store, ast.Del)):
        yield node.id
    elif isinstance(node, (ast.Import, ast.ImportFrom)):
        for item in node.names:
            yield item.asname or item.name.split(".", 1)[0]
    elif isinstance(node, (ast.ExceptHandler, ast.MatchAs, ast.MatchStar)) and node.name is not None:
        yield node.name
    elif isinstance(node, ast.MatchMapping) and node.rest is not None:
        yield node.rest


def _binding_value(expression: ast.expr | None, bindings: _Bindings | None) -> str | bool | None:
    if isinstance(expression, ast.Constant) and isinstance(expression.value, bool):
        return expression.value
    if bindings is None:
        return None
    if isinstance(expression, ast.Name):
        binding = bindings.get(expression.id)
        if binding is not None and binding[0] < (expression.lineno, expression.col_offset):
            return binding[1]
    elif isinstance(expression, ast.Attribute) and expression.attr == "main":
        if _binding_value(expression.value, bindings) == "unittest":
            return "runner"
    return None


def _unittest_bindings(tree: ast.Module) -> _Bindings:
    # Only follow simple bindings at module execution time. Do not assume a
    # name still refers to unittest or a literal flag after another write.
    nodes = list(_module_nodes(tree))
    writes = Counter(name for node in nodes for name in _bound_names(node))
    top_level = set(tree.body)
    bindings: _Bindings = {}

    def record(node: ast.stmt, name: str, value: str | bool) -> None:
        if writes[name] == 1:
            bindings[name] = ((node.lineno, node.col_offset), value)

    for node in nodes:
        if isinstance(node, ast.Import):
            for item in node.names:
                if item.name == "unittest":
                    record(node, item.asname or item.name, "unittest")
        elif isinstance(node, ast.ImportFrom) and node.level == 0 and node.module == "unittest":
            for item in node.names:
                if item.name == "main":
                    record(node, item.asname or item.name, "runner")
        elif isinstance(node, (ast.Assign, ast.AnnAssign)):
            value = _binding_value(node.value, bindings)
            if value is None or isinstance(value, bool) and node not in top_level:
                continue
            targets = node.targets if isinstance(node, ast.Assign) else [node.target]
            for target in targets:
                if isinstance(target, ast.Name):
                    record(node, target.id, value)
    return bindings


def _collects_unittest(node: ast.stmt, bindings: _Bindings) -> bool:
    """Look in evaluated expressions, not in nested statement blocks or deferred bodies."""
    pending: list[ast.AST] = [node]
    while pending:
        item = pending.pop()
        if isinstance(item, ast.Call) and _binding_value(item.func, bindings) == "runner":
            return True
        if isinstance(item, ast.BoolOp):
            for operand in item.values:
                pending.append(operand)
                if not _can_take_branch(operand, direct=True, when_true=isinstance(item.op, ast.And),
                                        bindings=bindings):
                    break
        elif not isinstance(item, (ast.Lambda, ast.GeneratorExp)):
            pending.extend(child for child in ast.iter_child_nodes(item)
                           if isinstance(child, (ast.expr, ast.keyword)))
    return False


def trailing_definitions(tree: ast.Module) -> list[str]:
    """Import-visible definitions a direct unittest invocation can miss."""
    trailing: list[str] = []
    bindings = _unittest_bindings(tree)

    def scan(body: list[ast.stmt], collected: bool = False, *, importable: bool = True) -> bool:
        for node in body:
            if collected:
                if importable:
                    trailing.extend(definition.name for definition in module_definitions([node]))
            elif _collects_unittest(node, bindings):
                collected = True
            elif isinstance(node, ast.If):
                collected = scan_if(node, importable)
            elif isinstance(node, (ast.Try, ast.TryStar)):
                # A successful body continues into else; every exit also
                # reaches finally. None can change a suite already collected.
                normal = scan(node.orelse, scan(node.body, importable=importable), importable=importable)
                for handler in node.handlers:
                    normal = scan(handler.body, importable=importable) or normal
                collected = scan(node.finalbody, normal, importable=importable)
            else:
                # Collection can cut off an enclosing continuation, but not
                # definitions in a mutually exclusive branch.
                for block in module_blocks(node):
                    collected = scan(block, importable=importable) or collected
        return collected

    def scan_if(node: ast.If, importable: bool) -> bool:
        collected = False
        for when_true, body, other in ((True, node.body, node.orelse), (False, node.orelse, node.body)):
            if not _can_take_branch(node.test, direct=True, when_true=when_true, bindings=bindings):
                continue
            visible = importable and _can_take_branch(node.test, direct=False, when_true=when_true)
            ran = scan(body, importable=visible)
            if ran and importable and not visible:
                trailing.extend(definition.name for definition in module_definitions(other))
            collected = ran or collected
        return collected

    scan(tree.body)
    return trailing


def _can_take_branch(test: ast.expr, *, direct: bool, when_true: bool,
                     bindings: _Bindings | None = None) -> bool:
    """Conservatively evaluate module-name conditions for direct runs or imports."""
    if isinstance(test, ast.UnaryOp) and isinstance(test.op, ast.Not):
        return _can_take_branch(test.operand, direct=direct, when_true=not when_true, bindings=bindings)
    if isinstance(test, ast.BoolOp):
        possible = (_can_take_branch(value, direct=direct, when_true=when_true, bindings=bindings)
                    for value in test.values)
        return all(possible) if isinstance(test.op, ast.And) == when_true else any(possible)
    # Import inventory keeps candidates for the loader's zero-test check.
    if direct and isinstance(value := _binding_value(test, bindings), bool):
        return value == when_true
    if isinstance(test, ast.Name) and test.id == "TYPE_CHECKING":
        return not when_true
    if not isinstance(test, ast.Compare) or len(test.ops) != 1:
        return True
    left, comparator = test.left, test.comparators[0]
    operator = test.ops[0]
    if isinstance(operator, (ast.Eq, ast.NotEq)):
        if isinstance(comparator, ast.Name):
            left, comparator = comparator, left
        candidates = [comparator]
    elif isinstance(operator, (ast.In, ast.NotIn)) and isinstance(comparator, (ast.Tuple, ast.List, ast.Set)):
        candidates = comparator.elts
    else:
        return True
    if not (isinstance(left, ast.Name) and left.id == "__name__"):
        return True
    if not all(isinstance(element, ast.Constant) and isinstance(element.value, str) for element in candidates):
        return True
    if not direct and any(element.value != "__main__" for element in candidates):
        return True
    matches = direct and any(element.value == "__main__" for element in candidates)
    negated = isinstance(operator, (ast.NotEq, ast.NotIn))
    return (matches != negated) == when_true


def module_blocks(node: ast.stmt) -> Iterator[list[ast.stmt]]:
    """Child blocks that can bind at import, without entering a new scope."""
    if isinstance(node, ast.If):
        if _can_take_branch(node.test, direct=False, when_true=True):
            yield node.body
        if _can_take_branch(node.test, direct=False, when_true=False):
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
            problems.append(f"{relative}: unittest runner can collect before: "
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
