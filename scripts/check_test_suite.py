#!/usr/bin/env python3
"""Audit the Python test suite's layout and the modules a gate may collect.

Two defects this refuses, both of which stayed invisible because CI collects with
`-m unittest` while a developer runs a file directly:

* **A `unittest.main()` invocation before later definitions.** The runner can
  report "OK" before the later tests are defined. A direct-only setup block is
  fine as long as it does not collect tests.
* **A module collected as a passing suite that asserts nothing.** A file with no
  `TestCase` counted as one more green module while contributing zero checks, so
  "modules collected" stopped meaning anything. The registered runner asks
  unittest what it can actually load before allowing empty driver/helper files
  to sit outside the suite. Static inspection checks layout, not collectability.

`--print-modules` lists candidates with a statically visible check, without
running test bodies. Only `--run-registered` verifies checks actually ran.
`--verify-direct-collection` also proves that the three repaired modules run
the same nonzero number of cases directly and through `-m unittest`.
"""

from __future__ import annotations

import argparse
import ast
from collections import Counter
from collections.abc import Callable, Iterator
from concurrent.futures import Future, ThreadPoolExecutor
from concurrent.futures.thread import _WorkItem
from contextlib import contextmanager, redirect_stdout
from dataclasses import dataclass
from dis import get_instructions, opmap, stack_effect
from functools import cache, partial
from hashlib import sha256
from importlib import import_module
from inspect import CO_ASYNC_GENERATOR, CO_COROUTINE, CO_GENERATOR, Parameter, Signature, getattr_static
from itertools import islice
import json
import linecache
import os
from pathlib import Path
import re
from runpy import run_path
import shutil
import subprocess
import symtable
import sys
import tempfile
from threading import get_ident
from types import (BuiltinFunctionType, ClassMethodDescriptorType, CodeType, FunctionType,
                   MethodDescriptorType, MethodType, MethodWrapperType, ModuleType, WrapperDescriptorType)
import unittest
from unittest._log import _AssertLogsContext
from unittest.case import _AssertRaisesContext, _AssertWarnsContext
from weakref import WeakSet

sys.dont_write_bytecode = True

ROOT = Path(__file__).resolve().parents[1]
# Directories whose `test_*.py` files the python-tools stage owns. The showcase
# suite is discovered by path; the script suite is collected by module name.
MODULE_DIRS = ("scripts", "tests/showcase_contract")
SHOWCASE_PATTERN = "test_*.py"
# Files that decide what the gate runs. A driver module is legitimate when one of
# these names it, because then a stage executes it explicitly.
GATE_SOURCES = ("scripts/check.sh", "scripts/check_cli.sh")
# Only these unittest suites need a native binary and a generated snapshot.
CLI_SUITES = frozenset({"scripts/test_query_mcp.py", "scripts/test_doc_ir_gc.py"})
# Preflight runs these SDK modules in full; python-tools does not collect them
# wholesale (it runs the print-env contract explicitly).
PREFLIGHT_MODULES = frozenset({"test_install_cangjie_sdk.py", "test_with_stdx.py"})
DIRECT_COLLECTION_FILES = (
    "scripts/test_ci_stage.py",
    "scripts/test_ci_candidate_source.py",
    "tests/showcase_contract/test_build_integration.py",
)
RUN_TEST_TOTAL = re.compile(r"^[ \t]*Ran ([0-9]+) tests?\b", re.MULTILINE)


def test_files(root: Path = ROOT) -> list[Path]:
    """Mirror the script module list and unittest's recursive showcase discovery."""
    scripts, showcase = (root / directory for directory in MODULE_DIRS)
    found = list(scripts.glob("test_*.py"))
    packages = [(showcase, ())]
    while packages:
        directory, ancestors = packages.pop()
        # Discovery imports each alias under its own module name. Resolve only
        # for cycle detection, and never deduplicate sibling aliases.
        target = directory.resolve()
        if target in ancestors:
            raise ValueError(f"{directory.relative_to(root).as_posix()}: cyclic showcase test package")
        found.extend(directory.glob(SHOWCASE_PATTERN))
        parents = (*ancestors, target)
        packages.extend((init.parent, parents) for init in directory.glob("*/__init__.py") if init.is_file())
    return sorted(found)


@dataclass(frozen=True)
class _Literal:
    value: object

    def __bool__(self) -> bool:
        return bool(self.value)


@dataclass(frozen=True)
class _CallArguments:
    positional: tuple[_Values, ...]
    keywords: tuple[tuple[str, _Values], ...]
    first_expansion: int | None
    expanded_keywords: bool

    def followed_by(self, call: _CallArguments) -> _CallArguments:
        expansion = self.first_expansion
        if expansion is None and call.first_expansion is not None:
            expansion = len(self.positional) + call.first_expansion
        keywords = dict(self.keywords)
        keywords.update(call.keywords)
        return _CallArguments(self.positional + call.positional, tuple(keywords.items()),
                              expansion, self.expanded_keywords or call.expanded_keywords)


@dataclass(frozen=True)
class _PartialCall:
    target: _Values
    arguments: _CallArguments


@dataclass(eq=False)
class _LocalModule:
    path: Path
    bindings: _Bindings


@dataclass(frozen=True, eq=False)
class _EntryMap:
    entries: _Bindings

    def __bool__(self) -> bool:
        return bool(self.entries)


_EntryCallable = ast.FunctionDef | ast.Lambda
_Values = frozenset[str | bool | _EntryCallable | _Literal | _PartialCall | _LocalModule | _EntryMap | None]
_Bindings = dict[str, _Values]
_ImportLookup = Callable[[int, str], _LocalModule | None]
_UNKNOWN = frozenset({None})
_IMPORTED_NAME = object()
_UNITTEST_RUNNERS = frozenset({"main", "TestProgram"})
_UNITTEST_RUNNER_EXPORTS = dict.fromkeys(_UNITTEST_RUNNERS, "runner")
_ENTRY_IMPORTS = {
    "unittest": (unittest, _UNITTEST_RUNNER_EXPORTS),
    "unittest.main": (import_module("unittest.main"), _UNITTEST_RUNNER_EXPORTS),
    "functools": (import_module("functools"), {"partial": "partial"}),
}
_UNITTEST_CASE_TYPES = frozenset({"TestCase", "IsolatedAsyncioTestCase"})
_UNITTEST_CASE_MODULES = frozenset({"unittest", "unittest.case", "unittest.async_case"})


def _binding_values(expression: ast.expr | None, bindings: _Bindings) -> _Values:
    if isinstance(expression, ast.Constant):
        return frozenset({_Literal(expression.value)})
    if isinstance(expression, ast.Name):
        return bindings.get(expression.id, _UNKNOWN)
    if isinstance(expression, ast.NamedExpr):
        return _binding_values(expression.value, bindings)
    if isinstance(expression, ast.Lambda):
        return frozenset({expression})
    if isinstance(expression, ast.Attribute):
        values: _Values = frozenset()
        for value in _binding_values(expression.value, bindings):
            if isinstance(value, _LocalModule):
                values |= value.bindings.get(expression.attr, _UNKNOWN)
            elif value == "unittest" and expression.attr in _UNITTEST_RUNNERS:
                values |= {"runner"}
            elif value == "functools" and expression.attr == "partial":
                values |= {"partial"}
            else:
                values |= _UNKNOWN
        return values
    if isinstance(expression, ast.Dict):
        entries = _literal_keywords(expression)
        if None not in entries:
            return frozenset({_EntryMap({key: _binding_values(item, bindings) for key, item in entries.items()})})
    if isinstance(expression, ast.Subscript):
        keys = _entry_map_keys(expression.slice, bindings)
        result: _Values = frozenset()
        for mapping in _binding_values(expression.value, bindings):
            if isinstance(mapping, _EntryMap):
                choices = mapping.entries if keys is None else keys
                result |= frozenset().union(*(mapping.entries.get(key, _UNKNOWN) for key in choices))
            else:
                result |= _UNKNOWN
        return result or _UNKNOWN
    if isinstance(expression, ast.Compare) and len(expression.ops) == 1:
        return _comparison_values(expression.left, expression.comparators[0], expression.ops[0], bindings)
    if isinstance(expression, ast.UnaryOp) and isinstance(expression.op, ast.Not):
        values = _binding_values(expression.operand, bindings)
        return frozenset(None if value is None else _Literal(not value) for value in values)
    if isinstance(expression, ast.BoolOp):
        result: _Values = frozenset()
        for operand in expression.values[:-1]:
            values = _binding_values(operand, bindings)
            continue_on = isinstance(expression.op, ast.And)
            result |= frozenset(value for value in values if value is None or bool(value) != continue_on)
            if all(value is not None and bool(value) != continue_on for value in values):
                return result
        return result | _binding_values(expression.values[-1], bindings)
    if isinstance(expression, ast.IfExp):
        return frozenset().union(*(_binding_values(arm, bindings) for arm in _selected_expressions(expression, bindings)))
    if isinstance(expression, ast.Call) and "partial" in _binding_values(expression.func, bindings):
        target = _binding_values(next(_literal_positionals(expression.args), None), bindings)
        if any(isinstance(value, (_EntryCallable, _PartialCall)) or value == "runner" for value in target):
            try:
                return frozenset({_PartialCall(target, _call_arguments(expression, bindings, drop_first=True))})
            except ValueError:
                return _UNKNOWN
    return _UNKNOWN


def _selected_expressions(expression: ast.IfExp, bindings: _Bindings) -> Iterator[ast.expr]:
    test = _binding_values(expression.test, bindings)
    for choice, arm in ((True, expression.body), (False, expression.orelse)):
        if None in test or any(bool(value) == choice for value in test):
            yield arm


def _entry_map_keys(expression: ast.expr, bindings: _Bindings) -> set[str] | None:
    keys = _binding_values(expression, bindings)
    if not all(isinstance(key, _Literal) and isinstance(key.value, str) for key in keys):
        return None
    return {key.value for key in keys}


def _replace_entry_maps(bindings: _Bindings, replacements: dict[_EntryMap, _EntryMap | None]) -> None:
    if not replacements:
        return
    for name, values in bindings.items():
        if any(value in replacements for value in values):
            bindings[name] = frozenset(replacements.get(value, value) for value in values)


def _forget_escaped_maps(call: ast.Call, bindings: _Bindings) -> None:
    arguments = [*(arg.value if isinstance(arg, ast.Starred) else arg for arg in call.args),
                 *(item.value for item in call.keywords)]
    if isinstance(call.func, ast.Attribute):
        arguments.append(call.func.value)
    _replace_entry_maps(bindings, {value: None for arg in arguments
                                   for value in _binding_values(arg, bindings)
                                   if isinstance(value, _EntryMap)})


def _bind_target(target: ast.expr, bindings: _Bindings, values: _Values = _UNKNOWN, *, delete: bool = False) -> None:
    if isinstance(target, ast.Name):
        if values == _UNKNOWN:
            bindings.pop(target.id, None)
        else:
            bindings[target.id] = values
    elif isinstance(target, (ast.Tuple, ast.List)):
        for item in target.elts:
            _bind_target(item, bindings, delete=delete)
    elif isinstance(target, ast.Starred):
        _bind_target(target.value, bindings)
    elif isinstance(target, ast.Subscript):
        keys = _entry_map_keys(target.slice, bindings)
        replacements: dict[_EntryMap, _EntryMap | None] = {}
        for mapping in _binding_values(target.value, bindings):
            if isinstance(mapping, _EntryMap):
                if keys is not None and len(keys) == 1:
                    key, = keys
                    entries = mapping.entries.copy()
                    if delete:
                        entries.pop(key, None)
                    else:
                        entries[key] = values
                    replacements[mapping] = _EntryMap(entries)
                else:
                    replacements[mapping] = None
        _replace_entry_maps(bindings, replacements)


def _unpacked_assignment(target: ast.expr, expression: ast.expr | None,
                         bindings: _Bindings) -> Iterator[tuple[ast.expr, _Values]]:
    if not isinstance(target, (ast.Tuple, ast.List)) or not isinstance(expression, (ast.Tuple, ast.List)):
        yield target, _binding_values(expression, bindings)
        return
    values = list(_literal_positionals(expression.elts))
    star = next((index for index, item in enumerate(target.elts) if isinstance(item, ast.Starred)), None)
    required = len(target.elts) if star is None else len(target.elts) - 1
    if None in values or len(values) < required or (star is None and len(values) != required):
        yield target, _UNKNOWN
        return
    if star is not None:
        # The starred target receives a new list, not one of its callables.
        values[star:star + len(values) - required] = [None]
    for item, value in zip(target.elts, values, strict=True):
        yield from _unpacked_assignment(item, value, bindings)


def _update_bindings(node: ast.stmt, bindings: _Bindings, lookup: _ImportLookup | None = None) -> None:
    """Apply writes after evaluating the current statement's expressions."""
    if isinstance(node, (ast.Import, ast.ImportFrom)):
        imported = (_ENTRY_IMPORTS.get(node.module or "")
                    if isinstance(node, ast.ImportFrom) and node.level == 0 else None)
        for item in node.names:
            if imported is not None and item.name == "*":
                module, known = imported
                exported_names = getattr(module, "__all__", None)
                if exported_names is None:
                    exported_names = (name for name in vars(module) if not name.startswith("_"))
                for exported in exported_names:
                    if exported in known:
                        bindings[exported] = frozenset({known[exported]})
                    else:
                        bindings.pop(exported, None)
                continue
            name = item.asname or item.name.split(".", 1)[0]
            if imported is not None and item.name in imported[1]:
                bindings[name] = frozenset({imported[1][item.name]})
            elif isinstance(node, ast.Import) and item.name in {"unittest", "functools"}:
                bindings[name] = frozenset({item.name})
            elif isinstance(node, ast.Import) and item.name.startswith("unittest.") and item.asname is None:
                bindings[name] = frozenset({"unittest"})
            elif isinstance(node, ast.Import) and item.name == "unittest.main":
                bindings[name] = frozenset({"runner"})
            elif lookup is not None:
                if isinstance(node, ast.ImportFrom):
                    local = lookup(node.level, node.module or "")
                    values = local.bindings.get(item.name, _UNKNOWN) if local is not None else _UNKNOWN
                else:
                    local = lookup(0, item.name if item.asname else name)
                    values = frozenset({local}) if local is not None else _UNKNOWN
                if values != _UNKNOWN:
                    bindings[name] = values
                else:
                    bindings.pop(name, None)
            else:
                bindings.pop(name, None)
    elif isinstance(node, ast.Assign):
        if isinstance(node.value, (ast.Tuple, ast.List)) and any(
            isinstance(target, (ast.Tuple, ast.List)) for target in node.targets
        ):
            # Evaluate every RHS element before updating any target, as in a swap.
            writes = [write for target in node.targets
                      for write in _unpacked_assignment(target, node.value, bindings)]
            for target, values in writes:
                _bind_target(target, bindings, values)
        else:
            values = _binding_values(node.value, bindings)
            for target in node.targets:
                _bind_target(target, bindings, values)
    elif isinstance(node, ast.AnnAssign) and node.value is not None:
        _bind_target(node.target, bindings, _binding_values(node.value, bindings))
    elif isinstance(node, ast.Expr) and isinstance(node.value, ast.NamedExpr):
        _bind_target(node.value.target, bindings, _binding_values(node.value.value, bindings))
    elif isinstance(node, ast.AugAssign):
        _bind_target(node.target, bindings)
    elif isinstance(node, ast.Delete):
        for target in node.targets:
            _bind_target(target, bindings, delete=True)
    elif isinstance(node, ast.FunctionDef) and not node.decorator_list:
        bindings[node.name] = frozenset({node})
    elif isinstance(node, (ast.ClassDef, ast.FunctionDef, ast.AsyncFunctionDef)):
        bindings.pop(node.name, None)


def _merge_bindings(bindings: _Bindings, branches: list[_Bindings]) -> None:
    if len(branches) == 1:
        bindings.clear()
        bindings.update(branches[0])
        return
    joined = {}
    for name in set().union(*branches):
        values = frozenset().union(*(branch.get(name, _UNKNOWN) for branch in branches))
        if values != _UNKNOWN:
            joined[name] = values
    bindings.clear()
    bindings.update(joined)


def _collects_unittest(node: ast.stmt, bindings: _Bindings, invokes: Callable[[ast.Call], bool],
                       record_lambda: Callable[[ast.Lambda], None]) -> bool:
    """Look in evaluated expressions, not in nested statement blocks or deferred bodies."""
    pending: list[ast.AST | tuple[ast.Call]] = [node]
    while pending:
        item = pending.pop()
        if isinstance(item, tuple):
            call, = item
            if "runner" in _binding_values(call.func, bindings) or invokes(call):
                return True
            continue
        if isinstance(item, ast.Call):
            # Callback arguments (including lambdas) are evaluated before
            # entering the callee.
            pending.append((item,))
        if isinstance(item, (ast.FunctionDef, ast.AsyncFunctionDef, ast.Lambda)):
            if isinstance(item, ast.Lambda):
                record_lambda(item)
            pending.extend(item.args.defaults)
            pending.extend(default for default in item.args.kw_defaults if default is not None)
        if isinstance(item, ast.BoolOp):
            for operand in item.values:
                pending.append(operand)
                if not _can_take_branch(operand, direct=True, when_true=isinstance(item.op, ast.And),
                                        bindings=bindings):
                    break
        elif isinstance(item, ast.IfExp):
            pending.append(item.test)
            for when_true, branch in ((True, item.body), (False, item.orelse)):
                if _can_take_branch(item.test, direct=True, when_true=when_true, bindings=bindings):
                    pending.append(branch)
        elif not isinstance(item, (ast.Lambda, ast.GeneratorExp)):
            pending.extend(child for child in reversed(list(ast.iter_child_nodes(item)))
                           if isinstance(child, (ast.expr, ast.keyword, ast.withitem)))
    return False


def _is_generator(function: _EntryCallable) -> bool:
    pending: list[ast.AST] = [function.body] if isinstance(function, ast.Lambda) else list(function.body)
    while pending:
        node = pending.pop()
        if isinstance(node, (ast.Yield, ast.YieldFrom)):
            return True
        if not isinstance(node, (ast.FunctionDef, ast.AsyncFunctionDef, ast.ClassDef, ast.Lambda)):
            pending.extend(ast.iter_child_nodes(node))
    return False


def _entry_defaults(args: ast.arguments, bindings: _Bindings) -> _Bindings:
    positional = (args.posonlyargs + args.args)[len(args.posonlyargs) + len(args.args) - len(args.defaults):]
    defaults = {param.arg: _binding_values(value, bindings) for param, value in zip(positional, args.defaults)}
    defaults.update((param.arg, _binding_values(value, bindings))
                    for param, value in zip(args.kwonlyargs, args.kw_defaults) if value is not None)
    return defaults


def _entry_signature(args: ast.arguments, defaults: _Bindings) -> Signature:
    parameters = []
    for kind, group in (
        (Parameter.POSITIONAL_ONLY, args.posonlyargs),
        (Parameter.POSITIONAL_OR_KEYWORD, args.args),
        (Parameter.VAR_POSITIONAL, [args.vararg] if args.vararg is not None else []),
        (Parameter.KEYWORD_ONLY, args.kwonlyargs),
        (Parameter.VAR_KEYWORD, [args.kwarg] if args.kwarg is not None else []),
    ):
        parameters.extend(Parameter(param.arg, kind, default=defaults.get(param.arg, Parameter.empty))
                          for param in group)
    return Signature(parameters)


def _literal_positionals(args: list[ast.expr]) -> Iterator[ast.expr | None]:
    for arg in args:
        if not isinstance(arg, ast.Starred):
            yield arg
        elif isinstance(arg.value, (ast.Tuple, ast.List)):
            yield from _literal_positionals(arg.value.elts)
        else:
            yield None


def _literal_keywords(value: ast.expr) -> dict[str | None, ast.expr]:
    if not isinstance(value, ast.Dict):
        return {None: value}
    result: dict[str | None, ast.expr] = {}
    for key, item in zip(value.keys, value.values):
        if key is None:
            result.update(_literal_keywords(item))
        elif isinstance(key, ast.Constant) and isinstance(key.value, str):
            result[key.value] = item
        else:
            result[None] = item
    return result


def _fresh_keyword_pack(node: ast.stmt, bindings: _Bindings) -> tuple[str, _Bindings] | None:
    if not (isinstance(node, ast.Assign) and len(node.targets) == 1
            and isinstance(node.targets[0], ast.Name) and isinstance(node.value, ast.Dict)):
        return None
    values: _Bindings = {}
    for name, expression in _literal_keywords(node.value).items():
        if name is None:
            return None
        values[name] = _binding_values(expression, bindings)
    return node.targets[0].id, values


def _call_arguments(call: ast.Call, bindings: _Bindings,
                    keyword_pack: tuple[str, _Bindings] | None = None, *,
                    drop_first: bool = False) -> _CallArguments:
    positional: list[_Values] = []
    first_expansion = None
    arguments = _literal_positionals(call.args)
    if drop_first:
        next(arguments, None)
    for arg in arguments:
        if arg is not None:
            positional.append(_binding_values(arg, bindings))
        elif first_expansion is None:
            first_expansion = len(positional)
    keywords: _Bindings = {}
    expanded_keywords = False
    for item in call.keywords:
        if (item.arg is None and isinstance(item.value, ast.Name) and keyword_pack is not None
                and item.value.id == keyword_pack[0]):
            entries = keyword_pack[1]
        else:
            expressions = _literal_keywords(item.value) if item.arg is None else {item.arg: item.value}
            entries = {name: _binding_values(value, bindings) for name, value in expressions.items()}
        for name, values in entries.items():
            if name is None:
                expanded_keywords = True
            elif name in keywords:
                raise ValueError("duplicate keyword in wrapper call")
            else:
                keywords[name] = values
    return _CallArguments(tuple(positional), tuple(keywords.items()), first_expansion, expanded_keywords)


def _bind_entry_call(signature: Signature, call: _CallArguments) -> _Bindings:
    positional, first_expansion = call.positional, call.first_expansion
    keywords, expanded_keywords = dict(call.keywords), call.expanded_keywords

    if first_expansion is None and not expanded_keywords:
        bound = signature.bind(*positional, **keywords)
    else:
        # The unresolved packs may be empty. Bind just the known arguments
        # first, then keep the parameters that a pack can fill indeterminate.
        bound = signature.bind_partial(*positional, **keywords)
    bound.apply_defaults()
    result: _Bindings = {}
    shifted = (_UNKNOWN.union(*positional[first_expansion:])
               if first_expansion is not None else _UNKNOWN)
    for index, parameter in enumerate(signature.parameters.values()):
        name, kind = parameter.name, parameter.kind
        value = bound.arguments.get(name)
        if kind in (Parameter.VAR_POSITIONAL, Parameter.VAR_KEYWORD):
            expanded = first_expansion is not None if kind == Parameter.VAR_POSITIONAL else expanded_keywords
            result[name] = _UNKNOWN if expanded and not value else frozenset({bool(value)})
            continue
        positional_parameter = kind in (Parameter.POSITIONAL_ONLY, Parameter.POSITIONAL_OR_KEYWORD)
        movable = positional_parameter and first_expansion is not None and index >= first_expansion
        keyword_capable = kind in (Parameter.POSITIONAL_OR_KEYWORD, Parameter.KEYWORD_ONLY)
        via_keyword = (expanded_keywords and keyword_capable and name not in keywords
                       and (not positional_parameter or movable or index >= len(positional)))
        if (movable and (not keyword_capable or name not in keywords)) or via_keyword:
            possible = shifted if movable else _UNKNOWN
            result[name] = possible if value is None else possible | value
        elif value is None:
            raise TypeError("missing required wrapper argument")
        else:
            result[name] = value
    return result


@dataclass
class _EntryDefinition:
    defaults: _Bindings
    enclosing: _EntryCallable | None
    owner: _LocalModule | None


def trailing_definitions(tree: ast.Module, path: Path | None = None, root: Path = ROOT) -> list[str]:
    """Definitions a direct unittest invocation can silently miss."""
    trailing = set()
    direct_cases: set[ast.ClassDef] | None = None
    imported_nodes: set[ast.stmt] = set()
    direct = False
    functions: dict[_EntryCallable, _EntryDefinition] = {}
    active_frames: dict[_EntryCallable, _Bindings] = {}
    modules: dict[Path, _LocalModule] = {}
    root = root.resolve()
    path = path.resolve() if path is not None else None

    def load_module(source: Path | None, level: int, name: str) -> _LocalModule | None:
        if source is None:
            return None
        target = _case_module_path(root, source, level, name)
        if target is None or target == path:
            return None
        if target in modules:
            return modules[target]
        module = _LocalModule(target, {"__name__": frozenset({_Literal(_IMPORTED_NAME)})})
        modules[target] = module
        parsed = ast.parse(target.read_text(encoding="utf-8"), filename=str(target))
        for node in _module_statements(parsed.body):
            if isinstance(node, ast.FunctionDef) and not node.decorator_list:
                functions[node] = _EntryDefinition(_entry_defaults(node.args, module.bindings), None, module)
            _update_bindings(node, module.bindings, lambda level, name: load_module(target, level, name))
        return module

    def invokes_entry(call: ast.Call, bindings: _Bindings, globals_: _Bindings,
                      keyword_pack: tuple[str, _Bindings] | None) -> bool:
        targets = _binding_values(call.func, bindings)
        if not any(isinstance(value, (_EntryCallable, _PartialCall)) for value in targets):
            return False
        try:
            arguments = _call_arguments(call, bindings, keyword_pack)
        except ValueError:
            return False
        return invoke(targets, arguments, globals_)

    def invoke(targets: _Values, arguments: _CallArguments, globals_: _Bindings) -> bool:
        for value in targets:
            if value == "runner":
                return True
            if isinstance(value, _PartialCall) and invoke(value.target, value.arguments.followed_by(arguments), globals_):
                return True
            if not isinstance(value, _EntryCallable) or value not in functions or value in active_frames:
                continue
            definition = functions[value]
            if definition.owner is not None:
                lexical_globals = definition.owner.bindings
            else:
                lexical_globals = globals_
            inherited = (lexical_globals if definition.enclosing is None
                         else active_frames.get(definition.enclosing))
            if inherited is None:
                continue
            signature = _entry_signature(value.args, definition.defaults)
            try:
                parameters = _bind_entry_call(signature, arguments)
            except (TypeError, ValueError):
                continue
            if _is_generator(value):
                continue
            locals_ = inherited.copy()
            locals_.update(parameters)
            active_frames[value] = locals_
            try:
                body = [ast.Expr(value=value.body)] if isinstance(value, ast.Lambda) else value.body
                if scan(body, locals_, importable=False, module_bindings=lexical_globals, scope=value):
                    return True
            finally:
                del active_frames[value]
        return False

    def add_definitions(body: list[ast.stmt]) -> None:
        trailing.update(node for node in _module_statements(body)
                        if node in imported_nodes
                        and isinstance(node, (ast.ClassDef, ast.FunctionDef, ast.AsyncFunctionDef)))

    def is_direct_case(node: ast.stmt) -> bool:
        nonlocal direct_cases
        if not isinstance(node, ast.ClassDef):
            return False
        if direct_cases is None:
            direct_cases = {case for case, _ in _test_case_classes(tree, path, root, direct=True)}
        return node in direct_cases

    def scan(body: list[ast.stmt], bindings: _Bindings, collected: bool = False, *,
             importable: bool = True, module_bindings: _Bindings | None = None,
             scope: _EntryCallable | None = None) -> bool:
        globals_ = bindings if module_bindings is None else module_bindings
        owner = functions[scope].owner if scope is not None else None

        def lookup(level: int, name: str) -> _LocalModule | None:
            return load_module(path if owner is None else owner.path, level, name)

        def invokes(call: ast.Call) -> bool:
            if scope is not None:
                # Use the current branch of the defining frame, not the
                # nested helper's caller or a snapshot taken at definition.
                active_frames[scope] = bindings
            # A just-created dict can be evaluated exactly by the immediately
            # following bare call. Do not carry a snapshot of a mutable dict
            # across other statements or argument evaluation with side effects.
            simple_forward = (isinstance(node, ast.Expr) and node.value is call and not call.args
                              and all(isinstance(item.value, (ast.Constant, ast.Name))
                                      for item in call.keywords))
            if invokes_entry(call, bindings, globals_, available_pack if simple_forward else None):
                return True
            _forget_escaped_maps(call, bindings)
            return False

        def record_lambda(function: ast.Lambda) -> None:
            functions[function] = _EntryDefinition(_entry_defaults(function.args, bindings), scope, owner)

        fresh_pack = None
        for node in body:
            if not direct and module_bindings is None:
                imported_nodes.add(node)
            available_pack = fresh_pack
            fresh_pack = _fresh_keyword_pack(node, bindings)
            if collected:
                if importable:
                    add_definitions([node])
                if module_bindings is None:
                    trailing.update(case for case in _module_statements([node], direct=True)
                                    if is_direct_case(case))
            elif direct and _collects_unittest(node, bindings, invokes, record_lambda):
                collected = True
            elif isinstance(node, ast.ClassDef):
                # The class body executes now, but its names are not module
                # bindings. A nested class looks up globals in the module.
                collected = scan(node.body, globals_.copy(), importable=False, module_bindings=globals_)
                if collected and module_bindings is None and is_direct_case(node):
                    trailing.add(node)
                _update_bindings(node, bindings)
            elif isinstance(node, ast.If):
                collected = scan_if(node, bindings, importable, module_bindings, scope)
            elif isinstance(node, (ast.Try, ast.TryStar)):
                normal = bindings.copy()
                # A successful body continues into else; every exit also
                # reaches finally. None can change a suite already collected.
                collected = scan(node.body, normal, importable=importable,
                                 module_bindings=module_bindings, scope=scope)
                collected = scan(node.orelse, normal, collected, importable=importable,
                                 module_bindings=module_bindings, scope=scope)
                branches = [normal]
                for handler in node.handlers:
                    branch = bindings.copy()
                    if handler.name is not None:
                        branch.pop(handler.name, None)
                    ran = scan(handler.body, branch, importable=importable,
                               module_bindings=module_bindings, scope=scope)
                    collected = ran or collected
                    if handler.name is not None:
                        branch.pop(handler.name, None)
                    branches.append(branch)
                _merge_bindings(bindings, branches)
                collected = scan(node.finalbody, bindings, collected,
                                 importable=importable, module_bindings=module_bindings, scope=scope)
            elif isinstance(node, (ast.For, ast.AsyncFor, ast.While)):
                if _can_iterate(node, direct=direct, bindings=bindings):
                    iteration = bindings.copy()
                    if isinstance(node, (ast.For, ast.AsyncFor)):
                        iterable = node.iter
                        values = _UNKNOWN
                        if isinstance(node, ast.For) and isinstance(iterable, (ast.Tuple, ast.List, ast.Set)):
                            values = frozenset(value for item in _literal_positionals(iterable.elts)
                                               for value in _binding_values(item, bindings))
                        _bind_target(node.target, iteration, values)
                    collected = scan(node.body, iteration, importable=importable,
                                     module_bindings=module_bindings, scope=scope)
                    _merge_bindings(bindings, [bindings, iteration])
                if (not isinstance(node, ast.While) or
                        _can_take_branch(node.test, direct=direct, when_true=False, bindings=bindings)):
                    collected = scan(node.orelse, bindings, collected,
                                     importable=importable, module_bindings=module_bindings, scope=scope)
            elif isinstance(node, (ast.With, ast.AsyncWith)):
                for item in node.items:
                    if item.optional_vars is not None:
                        _bind_target(item.optional_vars, bindings)
                collected = scan(node.body, bindings, importable=importable,
                                 module_bindings=module_bindings, scope=scope)
            elif isinstance(node, ast.Match):
                branches = [bindings]
                for case in node.cases:
                    branch = bindings.copy()
                    for pattern in ast.walk(case.pattern):
                        if isinstance(pattern, (ast.MatchAs, ast.MatchStar)) and pattern.name is not None:
                            branch.pop(pattern.name, None)
                        elif isinstance(pattern, ast.MatchMapping) and pattern.rest is not None:
                            branch.pop(pattern.rest, None)
                    ran = scan(case.body, branch, importable=importable,
                               module_bindings=module_bindings, scope=scope)
                    collected = ran or collected
                    branches.append(branch)
                _merge_bindings(bindings, branches)
            elif isinstance(node, (ast.Return, ast.Raise)):
                break
            else:
                if direct and isinstance(node, ast.FunctionDef) and (scope is not None or module_bindings is None):
                    functions[node] = _EntryDefinition(_entry_defaults(node.args, bindings), scope, owner)
                _update_bindings(node, bindings, lookup)
        return collected

    def scan_if(node: ast.If, bindings: _Bindings, importable: bool,
                module_bindings: _Bindings | None, scope: _EntryCallable | None) -> bool:
        collected = False
        branches = []
        for when_true, body, other in ((True, node.body, node.orelse), (False, node.orelse, node.body)):
            if not _can_take_branch(node.test, direct=direct, when_true=when_true, bindings=bindings):
                continue
            visible = importable and (not direct or any(item in imported_nodes for item in body))
            branch = bindings.copy()
            ran = scan(body, branch, importable=visible, module_bindings=module_bindings, scope=scope)
            if ran and importable and not visible:
                add_definitions(other)
            collected = ran or collected
            branches.append(branch)
        _merge_bindings(bindings, branches)
        return collected

    # Follow imports and assignment aliases in two separate module frames.
    # A value written only on the direct path must not decide import visibility.
    scan(tree.body, {"__name__": frozenset({_Literal(_IMPORTED_NAME)})})
    direct = True
    scan(tree.body, {"__name__": frozenset({_Literal("__main__")})})
    return [node.name for node in sorted(trailing, key=lambda node: (node.lineno, node.col_offset))]


def _comparison_values(left: ast.expr, right: ast.expr, operator: ast.cmpop,
                       bindings: _Bindings) -> _Values:
    # Known call-site values need not take every branch of their wrapper.
    if not isinstance(operator, (ast.Eq, ast.NotEq, ast.In, ast.NotIn)):
        return _UNKNOWN
    left_values = _binding_values(left, bindings)
    if not all(isinstance(value, _Literal) for value in left_values):
        return _UNKNOWN
    if isinstance(operator, (ast.Eq, ast.NotEq)):
        right_values = _binding_values(right, bindings)
        if not all(isinstance(value, _Literal) for value in right_values):
            return _UNKNOWN
        if not _known_module_names([a.value for a in left_values], [b.value for b in right_values]):
            return _UNKNOWN
        matches = (a.value == b.value for a in left_values for b in right_values)
    else:
        if not isinstance(right, (ast.Tuple, ast.List, ast.Set)) or not all(
            isinstance(item, ast.Constant) for item in right.elts
        ):
            return _UNKNOWN
        options = tuple(item.value for item in right.elts)
        if not _known_module_names([a.value for a in left_values], options):
            return _UNKNOWN
        matches = (a.value in options for a in left_values)
    negated = isinstance(operator, (ast.NotEq, ast.NotIn))
    return frozenset(_Literal(match != negated) for match in matches)


def _known_module_names(left: list[object], right: list[object] | tuple[object, ...]) -> bool:
    # During discovery the real module name is not necessarily its file stem.
    # Comparisons with "__main__" are exact; other names stay indeterminate.
    return not ((_IMPORTED_NAME in left and any(value not in (_IMPORTED_NAME, "__main__") for value in right))
                or (_IMPORTED_NAME in right and any(value not in (_IMPORTED_NAME, "__main__") for value in left)))


def _can_take_branch(test: ast.expr, *, direct: bool | None, when_true: bool,
                     bindings: _Bindings | None = None) -> bool:
    """Conservatively evaluate direct/import and known-literal conditions."""
    if isinstance(test, ast.UnaryOp) and isinstance(test.op, ast.Not):
        return _can_take_branch(test.operand, direct=direct, when_true=not when_true, bindings=bindings)
    if isinstance(test, ast.BoolOp):
        possible = (_can_take_branch(value, direct=direct, when_true=when_true, bindings=bindings)
                    for value in test.values)
        return all(possible) if isinstance(test.op, ast.And) == when_true else any(possible)
    if isinstance(test, ast.IfExp):
        return any(
            _can_take_branch(test.test, direct=direct, when_true=selected, bindings=bindings)
            and _can_take_branch(branch, direct=direct, when_true=when_true, bindings=bindings)
            for selected, branch in ((True, test.body), (False, test.orelse))
        )
    # The import inventory deliberately keeps conditional suite candidates for
    # the loader's zero-test check. Direct execution uses the live bindings.
    if bindings is not None:
        values = _binding_values(test, bindings)
        if None not in values:
            return any(bool(value) == when_true for value in values)
    if direct is None:
        return True  # Assertion operands do not assume an import or direct execution mode.
    if isinstance(test, ast.Name) and test.id == "TYPE_CHECKING":
        return not when_true
    if not isinstance(test, ast.Compare) or len(test.ops) != 1:
        return True
    left, comparator = test.left, test.comparators[0]
    operator = test.ops[0]
    if bindings is not None:
        if isinstance(operator, (ast.Is, ast.IsNot)):
            if isinstance(left, ast.Constant) and left.value is None:
                left, comparator = comparator, left
            if isinstance(comparator, ast.Constant) and comparator.value is None:
                values = _binding_values(left, bindings)
                if None not in values:
                    negated = isinstance(operator, ast.IsNot)
                    return any(((value == _Literal(None)) != negated) == when_true for value in values)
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


def _can_iterate(node: ast.For | ast.AsyncFor | ast.While, *, direct: bool,
                 bindings: _Bindings | None) -> bool:
    if isinstance(node, ast.While):
        return _can_take_branch(node.test, direct=direct, when_true=True, bindings=bindings)
    if isinstance(node, ast.For):
        iterable = node.iter
        if isinstance(iterable, (ast.List, ast.Tuple)):
            return bool(iterable.elts)
        if isinstance(iterable, ast.Dict):
            return bool(iterable.keys)
        if isinstance(iterable, ast.Constant) and isinstance(iterable.value, (str, bytes)):
            return bool(iterable.value)
    return True


def _module_blocks(node: ast.stmt, *, direct: bool) -> Iterator[list[ast.stmt]]:
    bindings: _Bindings = {}
    if isinstance(node, ast.If):
        if _can_take_branch(node.test, direct=direct, when_true=True, bindings=bindings):
            yield node.body
        if _can_take_branch(node.test, direct=direct, when_true=False, bindings=bindings):
            yield node.orelse
    elif isinstance(node, (ast.Try, ast.TryStar)):
        yield node.body
        for handler in node.handlers:
            yield handler.body
        yield node.orelse
        yield node.finalbody
    elif isinstance(node, (ast.With, ast.AsyncWith)):
        yield node.body
    elif isinstance(node, ast.While):
        if _can_iterate(node, direct=direct, bindings=bindings):
            yield node.body
        if _can_take_branch(node.test, direct=direct, when_true=False, bindings=bindings):
            yield node.orelse
    elif isinstance(node, (ast.For, ast.AsyncFor)):
        if _can_iterate(node, direct=direct, bindings=bindings):
            yield node.body
        yield node.orelse
    elif isinstance(node, ast.Match):
        for case in node.cases:
            yield case.body


def _module_statements(body: list[ast.stmt], *, direct: bool = False) -> Iterator[ast.stmt]:
    """Statements visible in the selected entry mode, without entering scopes."""
    for node in body:
        yield node
        for block in _module_blocks(node, direct=direct):
            yield from _module_statements(block, direct=direct)


_CaseReference = ast.ClassDef | tuple[int, str]
_CaseBindings = dict[str, frozenset[_CaseReference]]


@dataclass
class _CaseModule:
    path: Path | None
    references: _CaseBindings
    bases: dict[ast.ClassDef, frozenset[_CaseReference]]
    inactive: set[ast.ClassDef]


def _case_references(value: ast.expr | None, references: _CaseBindings,
                     values: _Bindings) -> frozenset[_CaseReference]:
    if isinstance(value, ast.Name):
        return references.get(value.id, frozenset())
    if isinstance(value, ast.Attribute):
        return frozenset((owner[0], f"{owner[1]}.{value.attr}")
                         for owner in _case_references(value.value, references, values) if isinstance(owner, tuple))
    if isinstance(value, ast.IfExp):
        return frozenset().union(*(_case_references(arm, references, values)
                                   for arm in _selected_expressions(value, values)))
    return frozenset()


def _case_module(tree: ast.Module, path: Path | None, *, direct: bool = False) -> _CaseModule:
    references: _CaseBindings = {}
    bases: dict[ast.ClassDef, frozenset[_CaseReference]] = {}
    inactive_cases: set[ast.ClassDef] = set()

    def visit(body: list[ast.stmt], refs: _CaseBindings, values: _Bindings, inactive: bool = False) -> None:
        for node in body:
            if isinstance(node, (ast.If, ast.While)):
                live = []
                for truth, arm in ((True, node.body), (False, node.orelse)):
                    reachable = _can_take_branch(node.test, direct=direct, when_true=truth, bindings=values)
                    if not reachable and (direct or not _can_take_branch(node.test, direct=False, when_true=truth)):
                        continue
                    arm_refs = refs.copy()
                    arm_values = values.copy()
                    # Keep discovery candidates for the real loader's zero-test
                    # check, but never merge writes from a dead branch.
                    visit(arm, arm_refs, arm_values, inactive or not reachable)
                    if reachable:
                        live.append((arm_refs, arm_values))
                refs.clear()
                for arm_refs, _ in live:
                    for name, candidates in arm_refs.items():
                        refs[name] = refs.get(name, frozenset()) | candidates
                _merge_bindings(values, [arm_values for _, arm_values in live])
                continue
            if isinstance(node, ast.ClassDef):
                # Freeze bases at class creation, before aliases can be rewritten.
                bases[node] = frozenset(reference for base in node.bases
                                        for reference in _case_references(base, refs, values))
                refs[node.name] = frozenset({node})
                if inactive:
                    inactive_cases.add(node)
            else:
                _update_case_references(node, refs, values)
            _update_bindings(node, values)
            for block in _module_blocks(node, direct=direct):
                visit(block, refs, values, inactive)

    module_name = "__main__" if direct else _IMPORTED_NAME
    visit(tree.body, references, {"__name__": frozenset({_Literal(module_name)})})
    return _CaseModule(path, references, bases, inactive_cases)


def _update_case_references(node: ast.stmt, references: _CaseBindings, values: _Bindings) -> None:
    if isinstance(node, ast.Import):
        for item in node.names:
            name = item.asname or item.name.split(".", 1)[0]
            references[name] = frozenset({(0, item.name if item.asname else name)})
    elif isinstance(node, ast.ImportFrom):
        prefix = (node.module + ".") if node.module else ""
        for item in node.names:
            if item.name != "*":
                references[item.asname or item.name] = frozenset({(node.level, prefix + item.name)})
            elif node.level == 0 and node.module in _UNITTEST_CASE_MODULES:
                references.update((name, frozenset({(0, prefix + name)})) for name in _UNITTEST_CASE_TYPES)
    elif isinstance(node, ast.Assign) or isinstance(node, ast.AnnAssign) and node.value is not None:
        candidates = _case_references(node.value, references, values)
        targets = node.targets if isinstance(node, ast.Assign) else [node.target]
        for target in targets:
            if isinstance(target, ast.Name):
                if candidates:
                    references[target.id] = candidates
                else:
                    references.pop(target.id, None)
    elif isinstance(node, (ast.FunctionDef, ast.AsyncFunctionDef)):
        references.pop(node.name, None)


def _case_module_path(root: Path, source: Path, level: int, module: str) -> Path | None:
    if level:
        parent = source.parent
        for _ in range(level - 1):
            parent = parent.parent
        search = (parent,)
    else:
        search = (root, source.parent, root / "scripts")
    for parent in search:
        stem = parent.joinpath(*module.split(".")) if module else parent
        candidates = (stem.with_suffix(".py"), stem / "__init__.py") if module else (stem / "__init__.py",)
        for candidate in candidates:
            path = candidate.resolve()
            if path.is_relative_to(root) and path.is_file():
                return path
    return None


def _test_case_classes(tree: ast.Module, path: Path | None = None,
                       root: Path = ROOT, *, direct: bool = False) -> Iterator[tuple[ast.ClassDef, int]]:
    """Count methods on module-level TestCases, including through local imports.

    Inspect imports without executing support modules or optional toolchain
    setup. The real loader still rejects candidates that collect zero cases.
    """
    root = root.resolve()
    own = _case_module(tree, path.resolve() if path is not None else None, direct=direct)
    modules = {own.path: own}

    def base_methods(scope: _CaseModule, candidates: frozenset[_CaseReference],
                     seen: frozenset[tuple[Path | None, _CaseReference]]) -> set[str] | None:
        result = None
        for reference in candidates:
            inherited = case_methods(scope, reference, seen)
            if inherited is not None:
                if result is None:
                    result = set()
                result.update(inherited)
        return result

    def case_methods(scope: _CaseModule, reference: _CaseReference,
                     seen: frozenset[tuple[Path | None, _CaseReference]]) -> set[str] | None:
        key = (scope.path, reference)
        if key in seen:
            return None
        if isinstance(reference, ast.ClassDef):
            methods = base_methods(scope, scope.bases[reference], seen | {key})
            if methods is not None:
                methods.update(item.name for item in reference.body
                               if isinstance(item, (ast.FunctionDef, ast.AsyncFunctionDef))
                               and item.name.startswith("test"))
            return methods
        level, target = reference
        module, _, member = target.rpartition(".")
        if level == 0 and module in _UNITTEST_CASE_MODULES:
            return set() if member in _UNITTEST_CASE_TYPES else None
        if scope.path is None or (not level and not module):
            return None
        module_path = _case_module_path(root, scope.path, level, module)
        if module_path is None:
            return None
        if module_path not in modules:
            parsed = ast.parse(module_path.read_text(encoding="utf-8"), filename=str(module_path))
            modules[module_path] = _case_module(parsed, module_path)
        foreign = modules[module_path]
        return base_methods(foreign, foreign.references.get(member, frozenset()), seen | {key})

    nodes = {value for choices in own.references.values() for value in choices if isinstance(value, ast.ClassDef)}
    for node in sorted(nodes | own.inactive, key=lambda node: (node.lineno, node.col_offset)):
        methods = case_methods(own, node, frozenset())
        if methods:
            yield node, len(methods)


def declared_tests(tree: ast.Module, path: Path | None = None, root: Path = ROOT) -> int:
    return sum(count for _, count in _test_case_classes(tree, path, root))


def gate_text(root: Path = ROOT) -> str:
    return "\n".join((root / name).read_text(encoding="utf-8")
                     for name in GATE_SOURCES if (root / name).is_file())


def is_invoked(name: str, text: str) -> bool:
    """Match a script invocation, not a comment or another filename."""
    return re.search(r'(?m)^\s*(?:run_driver|"\$\{python_cmd\}"|python(?:3(?:\.\d+)?)?)\s+scripts/' +
                     re.escape(name) + r'\.py(?:\s|$)', text) is not None


def _has_driver_entry(tree: ast.Module) -> bool:
    imported = set(_module_statements(tree.body))
    return any(isinstance(statement, (ast.Expr, ast.Raise, ast.Assert)) and statement not in imported
               and any(isinstance(item, (ast.Call, ast.Assert)) for item in ast.walk(statement))
               for statement in _module_statements(tree.body, direct=True))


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


class _CollectionObserved(BaseException):
    """Stop before execution once the complete discovered suite was submitted."""


def _cases(test: unittest.BaseTestSuite | unittest.TestCase) -> Iterator[unittest.TestCase]:
    if isinstance(test, unittest.BaseTestSuite):
        for item in test:
            yield from _cases(item)
    else:
        yield test


_UNITTEST_INTERNAL_STATE = frozenset({
    "_testMethodName", "_outcome", "_testMethodDoc", "_cleanups", "_subtest",
    "_type_equality_funcs", "_description", "_message", "_setUpFunc", "_tearDownFunc",
    "_testFunc", "_asyncioRunner", "_asyncioTestContext",
})


def _function_data(value: FunctionType, active: set[int]):
    # A factory can create different checks at the same source position.
    code = value.__code__
    cells = []
    for cell in value.__closure__ or ():
        try:
            cells.append(cell.cell_contents)
        except ValueError:  # Unbound closure cell.
            cells.append(None)
    return (os.path.realpath(code.co_filename), code.co_firstlineno, code.co_qualname,
            _fixture_data((value.__defaults__, value.__kwdefaults__, cells), active))


# Each collection probe runs in its own process. Do not normalize arbitrary
# paths under TMPDIR: a fixed fixture there can still distinguish two tests.
_TEMP_PATHS: dict[str, str] = {}
_TEMP_COUNTS: Counter[str] = Counter()


def _temp_path(value: str) -> str:
    # A temporary directory can contain another one. Match the child first.
    for path in reversed(_TEMP_PATHS):
        if value == path or value.startswith(path + os.sep):
            return _TEMP_PATHS[path] + value[len(path):]
    return value


def _observe_temp_path(event, args) -> None:
    if event not in ("tempfile.mkdtemp", "tempfile.mkstemp"):
        return
    frame = sys._getframe(1)
    if frame.f_globals is not vars(tempfile):
        return
    # The event supplies the proposed path, not its random component. Only
    # substitute when the creating frame confirms the exact decomposition.
    fields = frame.f_locals
    prefix = fields.get("prefix", fields.get("pre"))
    suffix = fields.get("suffix", fields.get("suf"))
    name = fields.get("name")
    if not all(isinstance(part, (str, bytes)) for part in (prefix, suffix, name)):
        return
    path = os.fsdecode(args[0])
    if not name or os.path.basename(path) != os.fsdecode(prefix + name + suffix):
        return
    for spelling in dict.fromkeys((path, os.path.realpath(path))):
        base = os.path.join(_temp_path(os.path.dirname(spelling)), os.fsdecode(prefix) + "\0" + os.fsdecode(suffix))
        _TEMP_COUNTS[base] += 1
        _TEMP_PATHS[spelling] = f"{base}\0{event}:{_TEMP_COUNTS[base]}"


def _fixture_data(value, active: set[int]):
    """Capture fixture data without calling user serializers or hashing addresses."""
    if value is None or isinstance(value, (bool, int, float)):
        return value
    if isinstance(value, str):
        return _temp_path(value)
    if isinstance(value, ModuleType):
        return ModuleType.__getattribute__(value, "__name__")
    kind = type(value).__qualname__
    if isinstance(value, (bytes, bytearray)):
        return kind, value.hex()
    if isinstance(value, Path):
        return kind, _temp_path(str(value))
    if isinstance(value, type):
        # The same case class is imported under its package name or __main__.
        return kind, type.__getattribute__(value, "__qualname__")
    if id(value) in active:
        return kind, "cycle"
    active.add(id(value))
    try:
        if isinstance(value, FunctionType):
            return kind, _function_data(value, active)
        if isinstance(value, MethodType):
            return kind, _fixture_data((value.__func__, value.__self__), active)
        if isinstance(value, partial):
            return kind, _fixture_data((value.func, value.args, value.keywords, object.__getstate__(value)), active)
        if isinstance(value, (BuiltinFunctionType, MethodDescriptorType, WrapperDescriptorType,
                              ClassMethodDescriptorType, MethodWrapperType)):
            return kind, value.__qualname__, _fixture_data(getattr(value, "__self__", None), active)
        if isinstance(value, (staticmethod, classmethod)):
            return kind, _fixture_data(value.__func__, active)
        if isinstance(value, (list, tuple, set, frozenset)):
            items = [_fixture_data(item, active) for item in value]
            if isinstance(value, (set, frozenset)):
                items.sort(key=json.dumps)
            return kind, items
        if isinstance(value, dict):
            return kind, [(_fixture_data(k, active), _fixture_data(v, active)) for k, v in value.items()]
        # Normalize only attribute and slot order. A fixture dictionary's
        # iteration order can itself be the input to a test.
        state = object.__getstate__(value)
        fields = state if isinstance(state, tuple) else (state,)
        # Keep user-supplied case attributes and slots, not runner bookkeeping.
        ignored = _UNITTEST_INTERNAL_STATE if isinstance(value, unittest.TestCase) else ()
        return kind, [sorted(((_fixture_data(k, active), _fixture_data(v, active))
                              for k, v in group.items() if k not in ignored), key=json.dumps)
                      for group in fields if group]
    finally:
        active.remove(id(value))


def _case_key(case: unittest.TestCase, module: str) -> str:
    # Direct runners can select the file by its importable name or as __main__.
    name = case.id().removeprefix("__main__.").removeprefix(f"{module}.")
    if isinstance(case, unittest.FunctionTestCase):
        # runTest is shared even when a late assignment replaces the callback.
        callbacks = (case._testFunc, case._setUpFunc, case._tearDownFunc)
    else:
        method = getattr(case, case._testMethodName)
        callbacks = method.__func__ if isinstance(method, MethodType) and method.__self__ is case else method
    encoded = json.dumps(_fixture_data((callbacks, case), set()))
    return name + "\0" + sha256(encoded.encode()).hexdigest()


def _custom_dispatch(test: unittest.BaseTestSuite | unittest.TestCase) -> bool:
    if not isinstance(test, unittest.BaseTestSuite):
        return False
    # A custom suite may delegate to a different collection than it lists.
    return type(test) not in (unittest.TestSuite, unittest.BaseTestSuite) or any(
        _custom_dispatch(child) for child in test)


def _observe_collection(mode: str, filename: str) -> list[str] | None:
    sys.addaudithook(_observe_temp_path)
    # Keep the registered spelling: resolving only the file expands Windows
    # short names and symlinks, losing its relationship to the discovery root.
    root = Path.cwd()
    path = root / filename
    showcase = root / "tests/showcase_contract"
    module = (".".join(path.relative_to(showcase).with_suffix("").parts)
              if path.is_relative_to(showcase) else f"scripts.{path.stem}")
    sys.argv[:] = [str(path)]
    observed = None

    remaining = Counter(json.load(sys.stdin)) if mode == "direct" else Counter()
    in_batch = False

    def observe(run):
        def dispatch(test, *args, **kwargs):
            nonlocal observed, in_batch
            if mode == "discovery":
                raise _CollectionObserved
            if in_batch:
                return run(test, *args, **kwargs)
            if observed is None:
                observed = []
            if _custom_dispatch(test):
                # Observe the suites and cases the custom runner actually invokes.
                return run(test, *args, **kwargs)
            for case in _cases(test):
                name = _case_key(case, module)
                observed.append(name)
                if remaining[name] == 1:
                    del remaining[name]
                elif remaining[name] > 1:
                    remaining[name] -= 1
            if not remaining:
                raise _CollectionObserved
            # Only a partial dispatch can affect whether more cases follow.
            # Its real result (including fixture and body skips) controls
            # that decision. Nested suites belong to this same dispatch.
            in_batch = True
            try:
                return run(test, *args, **kwargs)
            finally:
                in_batch = False
        return dispatch

    for runner in (unittest.BaseTestSuite, unittest.TestSuite, unittest.TestCase):
        runner.run = observe(runner.run)
    if mode == "discovery":
        sys.path[:0] = [str(root), str(root / "scripts")]
        if path.is_relative_to(showcase):
            sys.path.insert(0, str(showcase))
        loader = unittest.TestLoader()
        try:
            # Discovery forwards its pattern to load_tests; named loading does not.
            if path.is_relative_to(showcase):
                tests = loader.loadTestsFromModule(import_module(module), pattern=SHOWCASE_PATTERN)
            else:
                tests = loader.loadTestsFromName(module)
        except unittest.SkipTest:
            return []
        except _CollectionObserved as error:
            raise ValueError(f"{filename}: unittest starts during discovery import") from error
        if loader.errors:
            raise ValueError(f"{filename}: unittest discovery could not load {module}: {loader.errors[0]}")
        return [_case_key(case, module) for case in _cases(tests)]

    # A bare run may build an empty suite before the first class and
    # conditionally skip the runner. Distinguish that from loader setup or
    # a discovery-only module with no collection of its own.
    load_module = unittest.TestLoader.loadTestsFromModule
    load_case = unittest.TestLoader.loadTestsFromTestCase
    collected_main = False

    def collect(loader, module, *args, **kwargs):
        nonlocal collected_main
        if module is sys.modules["__main__"]:
            collected_main = True
        return load_module(loader, module, *args, **kwargs)

    def collect_case(loader, testCaseClass):
        nonlocal collected_main
        # Named selectors delegate to this method as well. A loader that
        # inspects a different module is not this file's direct entry.
        if testCaseClass.__module__ == "__main__":
            collected_main = True
        return load_case(loader, testCaseClass)

    unittest.TestLoader.loadTestsFromTestCase = collect_case
    unittest.TestLoader.loadTestsFromModule = collect
    # Replace the probe launcher's scripts/ entry, just as python <file> does.
    if not sys.flags.safe_path:
        sys.path[0] = str(path.parent)
    try:
        run_path(str(path), run_name="__main__")
    except SystemExit as error:
        # A successful early exit silently omits every discovered case.
        # A CLI driver rejecting missing arguments did not report success.
        if observed is None and error.code in (None, 0):
            return []
    except ImportError:
        if filename in DIRECT_COLLECTION_FILES:
            raise
    except (_CollectionObserved, unittest.SkipTest):
        pass
    else:
        if observed is None and collected_main:
            return []
    return observed


def _collection_environment() -> dict[str, str]:
    environment = dict(os.environ, PYTHONDONTWRITEBYTECODE="1")
    environment.pop("PYTHONPATH", None)
    return environment


def _probe_missing_cases(root: Path, relative: str) -> list[str]:
    def observed(mode: str, expected: list[str] | None = None) -> list[str] | None:
        result = subprocess.run(
            [sys.executable, str(Path(__file__).resolve()), "--_collection-probe", mode, relative],
            input=json.dumps(expected) if expected is not None else None,
            cwd=root, env=dict(_collection_environment(), PYTHONUTF8="1"),
            capture_output=True, encoding="utf-8", errors="replace", timeout=15)
        if result.returncode != 0:
            raise ValueError(f"{relative}: {mode} collection probe exited {result.returncode}: {result.stderr.strip()}")
        return json.loads(result.stdout)

    discovered = observed("discovery")
    if not discovered:
        return []
    direct = observed("direct", discovered)
    if direct is None:
        return []
    missing = Counter(discovered) - Counter(direct)
    if missing:
        names = sorted(key.partition("\0")[0] for key in missing)
        return [f"{relative}: direct unittest collection omitted {', '.join(names)}"]
    return []


def audit(root: Path = ROOT, *, probe: bool = False) -> list[str]:
    """Report layouts that may omit cases during direct execution."""
    problems: list[str] = []
    for path in test_files(root):
        relative = path.relative_to(root).as_posix()
        tree = ast.parse(path.read_text(encoding="utf-8"), filename=relative)
        trailing = trailing_definitions(tree, path, root)
        if trailing:
            problems.append(f"{relative}: unittest runner can collect before: "
                            f"{', '.join(trailing)}; direct execution can omit those definitions")
        elif probe:
            # Assignments, imports and load_tests can contribute cases after
            # the last class. Only the discovery loader knows the final suite.
            problems.extend(_probe_missing_cases(root, relative))
    return problems


class _ScriptTestLoader(unittest.TestLoader):
    """Observe standard cases before a module's load_tests hook sees them."""

    has_cases = False

    def loadTestsFromTestCase(self, testCaseClass: type[unittest.TestCase]) -> unittest.TestSuite:
        tests = super().loadTestsFromTestCase(testCaseClass)
        self.has_cases = self.has_cases or tests.countTestCases() > 0
        return tests


def _script_suites(root: Path, *, refuse_empty: bool) -> Iterator[tuple[str, unittest.TestSuite]]:
    root = root.resolve()
    sys.path[:0] = [str(root), str(root / "scripts")]
    stage_commands = gate_text(root) if refuse_empty else ""
    loader = _ScriptTestLoader()
    for path in sorted((root / "scripts").glob("test_*.py")):
        if path.name in PREFLIGHT_MODULES:
            continue
        name = f"scripts.{path.stem}"
        loader.has_cases = False
        try:
            tests = loader.loadTestsFromName(name)
        except unittest.SkipTest as error:
            raise SystemExit(f"{name}: skipped before test collection: {error}") from error
        if loader.errors:
            raise SystemExit("\n".join(loader.errors))
        if tests.countTestCases():
            yield name, tests
        elif refuse_empty:
            # A helper exemption applies only after unittest has looked for
            # real tests. A declared suite that loads empty is still a failure.
            tree = ast.parse(path.read_text(encoding="utf-8"))
            driver = is_invoked(path.stem, stage_commands)
            support = _has_driver_entry(tree) if driver else is_shared_helper(path.stem, root)
            if loader.has_cases or not support or declared_tests(tree, path, root):
                raise SystemExit(f"{name}: unittest collected no tests")


_SUBMIT = ThreadPoolExecutor.submit.__code__
_GET_RESULT = Future._Future__get_result.__code__
_WORK_ITEM = _WorkItem.run.__code__
_ASSERTIONS = frozenset(value for name, value in vars(unittest.TestCase).items()
                        if name.startswith("assert") or name == "fail")
_CONTEXT_ARGS = {
    unittest.TestCase.assertRaises: 1, unittest.TestCase.assertRaisesRegex: 2,
    unittest.TestCase.assertWarns: 1, unittest.TestCase.assertWarnsRegex: 2,
}
_VALUE_ASSERTIONS = {
    function.__code__: Signature.from_callable(function) for function in _ASSERTIONS
    if function is not unittest.TestCase.fail and "msg" in function.__code__.co_varnames[:function.__code__.co_argcount]
}


def _literal_stores(caller: CodeType, module_literals: _Bindings | None = None) -> _Bindings:
    """Only a single, direct constant store proves a name is not an input."""
    literals: _Bindings = {}
    assigned = set(caller.co_varnames[:caller.co_argcount + caller.co_kwonlyargcount])
    previous = None
    for op in get_instructions(caller):
        if op.opname == "LOAD_GLOBAL" and module_literals and op.argval in module_literals:
            literals[op.argval] = module_literals[op.argval]
        elif op.opname in ("STORE_FAST", "STORE_FAST_LOAD_FAST", "STORE_NAME"):
            name = op.argval[0] if op.opname == "STORE_FAST_LOAD_FAST" else op.argval
            if (name not in assigned and not op.is_jump_target and previous is not None
                    and previous.opname in ("LOAD_CONST", "LOAD_SMALL_INT")):
                literals[name] = frozenset({_Literal(previous.argval)})
            else:
                literals.pop(name, None)
            assigned.add(name)
        elif op.opname == "STORE_FAST_STORE_FAST":
            assigned.update(op.argval)
            for name in op.argval:
                literals.pop(name, None)
        elif op.opname == "DELETE_NAME":
            literals.pop(op.argval, None)
        elif op.opname == "CALL_INTRINSIC_1" and "IMPORT_STAR" in op.argrepr:
            return {}  # An unknown set of module names can be rebound.
        previous = op
    return literals


@cache
def _module_literals(filename: str) -> _Bindings:
    # Inspect module stores without importing again. STORE_GLOBAL is not
    # proof of a constant: a nested function may also write that name.
    try:
        module = compile("".join(linecache.getlines(filename)), filename, "exec", dont_inherit=True)
    except SyntaxError:
        return {}
    return _literal_stores(module)


@cache
def _literal_locals(caller: CodeType, filename: str) -> _Bindings:
    return _literal_stores(caller, _module_literals(filename))


def _may_evaluate(test: ast.expr, truth: bool, literals: _Bindings) -> bool:
    return any(v is None or bool(v) == truth for v in _binding_values(test, literals))


@cache
def _call_guards(filename: str) -> dict[tuple[int, int], list[tuple[ast.expr, bool]]]:
    """An assertion can itself be nested in a short-circuited operand."""
    guards: dict[tuple[int, int], list[tuple[ast.expr, bool]]] = {}

    def guard(arm: ast.expr, test: ast.expr, truth: bool) -> None:
        for child in ast.walk(arm):
            if isinstance(child, ast.Call):
                guards.setdefault((child.lineno, child.col_offset), []).append((test, truth))

    try:
        tree = ast.parse("".join(linecache.getlines(filename)))
    except SyntaxError:
        return guards
    for node in ast.walk(tree):
        if isinstance(node, ast.IfExp):
            guard(node.body, node.test, True)
            guard(node.orelse, node.test, False)
        elif isinstance(node, ast.BoolOp):
            for i, arm in enumerate(node.values):
                for test in node.values[:i]:
                    guard(arm, test, isinstance(node.op, ast.And))
    return guards


def _has_check_input(node: ast.AST, literals: _Bindings, caller: CodeType) -> bool:
    if isinstance(node, ast.Name):
        origin = _local_origins(caller, caller.co_filename).get(node.id, node.id)
        if isinstance(origin, ast.expr):
            return _has_check_input(origin, literals, caller)
        return origin is not None and origin not in literals
    if isinstance(node, ast.Call):
        # A conversion cannot introduce an input. A shadowed builtin can.
        if not isinstance(node.func, ast.Name) or not _fixed_builtin(node.func.id, caller):
            return True
        return (any(_has_check_input(value, literals, caller) for value in node.args)
                or any(_has_check_input(kw.value, literals, caller) for kw in node.keywords))
    if isinstance(node, ast.Compare) and len(node.ops) == 1:
        if isinstance(node.ops[0], (ast.Eq, ast.Is, ast.IsNot)) and _same_input(
                node.left, node.comparators[0], caller):
            return False
        if isinstance(node.ops[0], (ast.In, ast.NotIn)) and _contains_input(
                node.left, node.comparators[0], caller):
            return False
    if isinstance(node, ast.BoolOp):
        for operand in node.values:
            if _has_check_input(operand, literals, caller):
                return True
            if not _may_evaluate(operand, isinstance(node.op, ast.And), literals):
                break
        return False
    if isinstance(node, ast.IfExp):
        return _has_check_input(node.test, literals, caller) or any(
            _has_check_input(arm, literals, caller) for arm in _selected_expressions(node, literals))
    return any(_has_check_input(child, literals, caller) for child in ast.iter_child_nodes(node))


_FIXED_BUILTINS = frozenset({
    "abs", "all", "any", "bool", "bytes", "chr", "dict", "float", "frozenset", "int", "len",
    "list", "max", "min", "ord", "range", "round", "set", "sorted", "str", "sum", "tuple",
})


@cache
def _module_stores(filename: str) -> frozenset[str]:
    # Includes names declared global inside functions, even without a top-level store.
    table = symtable.symtable("".join(linecache.getlines(filename)), filename, "exec")
    return frozenset(s.get_name() for s in table.get_symbols()
                     if s.is_assigned() or s.is_imported() or s.is_declared_global())


def _fixed_builtin(name: str, caller: CodeType) -> bool:
    return (name in _FIXED_BUILTINS and name not in caller.co_varnames and name not in caller.co_freevars
            and name not in caller.co_cellvars and name not in _module_stores(caller.co_filename))


@cache
def _direct_assignments(filename: str) -> dict[int, list[ast.Assign | ast.AnnAssign]]:
    tree = ast.parse("".join(linecache.getlines(filename)), filename)
    return {(node.decorator_list[0] if node.decorator_list else node).lineno:
            [s for s in _module_statements(node.body) if isinstance(s, (ast.Assign, ast.AnnAssign))]
            for node in ast.walk(tree) if isinstance(node, (ast.FunctionDef, ast.AsyncFunctionDef))}


def _stored_locals(op) -> tuple[str, ...]:
    if op.opname == "STORE_FAST_STORE_FAST":
        return op.argval
    if op.opname == "STORE_FAST_LOAD_FAST":
        return (op.argval[0],)
    if op.opname in ("STORE_FAST", "DELETE_FAST"):
        return (op.argval,)
    return ()


def _loaded_locals(op) -> tuple[str, ...]:
    if op.opname == "STORE_FAST_LOAD_FAST":
        return (op.argval[1],)
    if op.opname.startswith("LOAD_FAST"):
        return op.argval if isinstance(op.argval, tuple) else (op.argval,)
    return ()


@cache
def _local_origins(caller: CodeType, filename: str) -> dict[str, str | ast.expr | None]:
    # A direct copy preserves its origin only if neither side can be rebound.
    # Count stores in the actual function, including fused instructions on 3.14.
    stores = Counter(caller.co_varnames[:caller.co_argcount + caller.co_kwonlyargcount])
    loads: Counter[str] = Counter()
    for op in get_instructions(caller):
        for name in _stored_locals(op):
            stores[name] += 1
        for name in _loaded_locals(op):
            loads[name] += 1
    origins: dict[str, str | ast.expr | None] = {}
    for statement in _direct_assignments(filename).get(caller.co_firstlineno, ()):
        targets = statement.targets if isinstance(statement, ast.Assign) else [statement.target]
        names = [t.id for t in targets if isinstance(t, ast.Name) and stores[t.id] == 1]
        if not names or statement.value is None:
            continue
        value = statement.value
        origin: str | ast.expr | None = names[0]
        if isinstance(value, ast.Name) and stores[value.id] == 1:
            source = origins.get(value.id, value.id)
            if (not isinstance(source, ast.expr) or (len(targets) == 1 and loads[names[0]] == 1)
                    or value.id in _literal_locals(caller, filename)):
                origin = source
        elif (isinstance(value, (ast.Tuple, ast.List, ast.Dict, ast.Set)) and len(targets) == 1
              and loads[names[0]] == 1 and not any(isinstance(n, ast.Name) and n.id == names[0]
                                                  for n in ast.walk(value))):
            # A single use cannot have mutated or shared this literal before the assertion.
            origin = value
        elif (isinstance(value, ast.Call) and isinstance(value.func, ast.Name)
              and value.func.id in ("bool", "bytes", "float", "int", "str", "len", "sum", "ord", "chr")
              and all((not isinstance(n, ast.Name) or _fixed_builtin(n.id, caller))
                      and (not isinstance(n, ast.Call) or isinstance(n.func, ast.Name)) for n in ast.walk(value))):
            # Only immutable results: a list or dict may have changed by assertion time.
            origin = None
        for name in names:
            origins[name] = origin
    return origins


def _same_input(left: ast.expr, right: ast.expr, caller: CodeType) -> bool:
    if isinstance(left, ast.Name) and isinstance(right, ast.Name):
        origins = _local_origins(caller, caller.co_filename)
        return origins.get(left.id, left.id) == origins.get(right.id, right.id)
    if (isinstance(left, ast.Call) and isinstance(right, ast.Call)
            and isinstance(left.func, ast.Name) and isinstance(right.func, ast.Name)
            and left.func.id == right.func.id == "len" and _fixed_builtin("len", caller)
            and len(left.args) == len(right.args) == 1 and not left.keywords and not right.keywords):
        # The streams on a completed process are snapshots, unlike a user-defined __len__.
        return (isinstance(left.args[0], ast.Attribute) and left.args[0].attr in ("stdout", "stderr")
                and _same_input(left.args[0], right.args[0], caller))
    if (isinstance(left, ast.Attribute) and isinstance(right, ast.Attribute)
            and left.attr == right.attr and isinstance(left.value, ast.Name)
            and _same_input(left.value, right.value, caller)):
        # Repeated property reads can be independent. CompletedProcess stores
        # the observed status and streams as plain fields, not descriptors.
        name = _local_origins(caller, caller.co_filename).get(left.value.id)
        return isinstance(name, str) and any(
            isinstance(s, ast.Assign) and any(isinstance(t, ast.Name) and t.id == name for t in s.targets)
            and isinstance(s.value, ast.Call) and ast.unparse(s.value.func) in (
                "subprocess.run", "subprocess.CompletedProcess")
            for s in _direct_assignments(caller.co_filename).get(caller.co_firstlineno, ()))
    if (isinstance(left, ast.Subscript) and isinstance(right, ast.Subscript)
            and isinstance(left.value, ast.Name) and isinstance(right.value, ast.Name)
            and left.value.id == right.value.id and isinstance(left.slice, ast.Constant)
            and isinstance(right.slice, ast.Constant) and left.slice.value == right.slice.value):
        # User-defined subscriptions may consume data. Only an ordinary literal
        # container with a single binding guarantees the same slot on both sides.
        name = left.value.id
        if name in _local_origins(caller, caller.co_filename):
            return any(isinstance(s, ast.Assign) and isinstance(s.value, (ast.Dict, ast.List, ast.Tuple))
                       and any(isinstance(t, ast.Name) and t.id == name for t in s.targets)
                       for s in _direct_assignments(caller.co_filename).get(caller.co_firstlineno, ()))
    return False


def _literal_source(value: ast.expr, caller: CodeType) -> ast.expr:
    if isinstance(value, ast.Name):
        source = _local_origins(caller, caller.co_filename).get(value.id)
        if isinstance(source, ast.expr):
            return source
    return value


def _writes_cell(op, name: str) -> bool:
    return op.opname in ("STORE_DEREF", "DELETE_DEREF") and op.argval == name


def _nested_cell_write(caller: CodeType, name: str) -> bool:
    for child in caller.co_consts:
        if isinstance(child, CodeType) and name in child.co_freevars:
            if any(_writes_cell(op, name) for op in get_instructions(child)) or _nested_cell_write(child, name):
                return True
    return False


def _keeps_member(caller: CodeType, name: str, source: ast.expr, container: str) -> bool:
    if name in caller.co_cellvars:
        if _nested_cell_write(caller, name):
            return False
    elif name not in caller.co_varnames:
        return False
    captured = False
    use = None
    last_write = -1
    for op in get_instructions(caller):
        if name in _stored_locals(op) or _writes_cell(op, name):
            if captured and use is None:
                return False
            last_write = op.offset
        if (op.positions.lineno, op.positions.col_offset) == (source.lineno, source.col_offset):
            captured = True
        if not captured:
            continue
        if container in _loaded_locals(op):
            use = op.offset
        # A back edge can revisit either the capture or the assertion.
        # A store after the assertion matters only if the assertion can run again.
        if (op.opname.startswith("JUMP_BACKWARD") and op.argval <= last_write
                and (use is None or op.argval <= use)):
            return False
    return use is not None


def _contains_input(member: ast.expr, container: ast.expr, caller: CodeType) -> bool:
    if isinstance(container, ast.Name):
        source = _literal_source(container, caller)
        if (isinstance(source, ast.Name) or not isinstance(member, ast.Name)
                or not _keeps_member(caller, member.id, source, container.id)):
            return False
        container = source
    if isinstance(container, ast.Dict):
        return any(key is not None and _same_input(member, key, caller) for key in container.keys)
    if isinstance(container, (ast.Tuple, ast.List, ast.Set)):
        return any(item is not None and _same_input(member, item, caller)
                   for item in _literal_positionals(container.elts))
    return False


def _assertion_arguments(call: ast.Call, caller: CodeType) -> tuple[list[ast.expr], dict[str, ast.expr]] | None:
    positional = []
    for arg in call.args:
        if not isinstance(arg, ast.Starred):
            positional.append(arg)
            continue
        source = _literal_source(arg.value, caller)
        if isinstance(source, ast.Name):
            # A constant tuple can be loaded directly from the module's code
            # object. Do not import the module again or freeze mutable globals.
            values = _literal_locals(caller, caller.co_filename).get(source.id, ())
            if len(values) == 1:
                value = next(iter(values))
                if isinstance(value, _Literal) and isinstance(value.value, tuple):
                    positional.extend(ast.Constant(item) for item in value.value)
                    continue
        if not isinstance(source, (ast.List, ast.Tuple)):
            return None
        for value in _literal_positionals(source.elts):
            if value is None:
                return None
            positional.append(value)
    keywords = {}
    for item in call.keywords:
        if item.arg is not None:
            keywords[item.arg] = item.value
        else:
            for key, value in _literal_keywords(_literal_source(item.value, caller)).items():
                if key is None:
                    return None
                keywords[key] = value
    return positional, keywords


def _boolean_pair(left: ast.expr, right: ast.expr) -> tuple[ast.expr, bool] | None:
    if isinstance(right, ast.Constant) and right.value in (True, False):
        return left, bool(right.value)
    if isinstance(left, ast.Constant) and left.value in (True, False):
        return right, bool(left.value)
    return None


def _positive_self_order(test: ast.expr, expected: bool, caller: CodeType) -> bool:
    # Only discard a comparison known to be asserted true. A false result
    # can be the behavior under test, notably for NaN.
    while True:
        if isinstance(test, ast.UnaryOp) and isinstance(test.op, ast.Not):
            test, expected = test.operand, not expected
        elif (isinstance(test, ast.Call) and isinstance(test.func, ast.Name)
              and test.func.id in ("bool", "int", "float") and _fixed_builtin(test.func.id, caller)
              and len(test.args) == 1 and not test.keywords):
            test = test.args[0]
        elif (isinstance(test, ast.Compare) and len(test.ops) == 1
              and isinstance(test.ops[0], (ast.Eq, ast.NotEq, ast.Is, ast.IsNot))
              and (pair := _boolean_pair(test.left, test.comparators[0])) is not None):
            equal = isinstance(test.ops[0], (ast.Eq, ast.Is))
            test, expected = pair[0], pair[1] if expected == equal else not pair[1]
        else:
            break
    return (expected and isinstance(test, ast.Compare) and len(test.ops) == 1
            and isinstance(test.ops[0], (ast.LtE, ast.GtE))
            and _same_input(test.left, test.comparators[0], caller))


def _literal_assertion(code: CodeType | None, caller: CodeType, positions: tuple) -> bool:
    """Reject input-free operands, without evaluating them or counting a message."""
    # Equal code objects can come from different files with different globals.
    return _literal_operands(code, caller, positions, caller.co_filename)


@cache
def _literal_operands(code: CodeType | None, caller: CodeType, positions: tuple, filename: str) -> bool:
    first, last, start, end = positions
    if None in positions or last > len(lines := linecache.getlines(filename)):
        return False
    # Instruction columns are UTF-8 byte offsets, including on multi-call lines.
    prefix = "".join(lines[first - 1:last - 1]).encode()
    source = (prefix + lines[last - 1].encode()[:end])[start:]
    try:
        statement = ast.parse(source).body[0]
    except (SyntaxError, IndexError):
        return False
    if code is None:
        if isinstance(statement, ast.Assert):
            operands = (statement.test,)
        elif isinstance(statement, ast.Expr):
            operands = (statement.value,)
        else:
            return False
    else:
        if not isinstance(statement, ast.Expr) or not isinstance(call := statement.value, ast.Call):
            return False
        arguments = _assertion_arguments(call, caller)
        if arguments is None:
            return False
        positional, keywords = arguments
        try:
            args = _VALUE_ASSERTIONS[code].bind(None, *positional, **keywords)
        except TypeError:  # A partial may already have bound some operands.
            return False
        operands = tuple(value for name, value in args.arguments.items() if name not in ("self", "msg"))
        if code in (unittest.TestCase.assertEqual.__code__, unittest.TestCase.assertIs.__code__,
                    unittest.TestCase.assertIsNot.__code__, unittest.TestCase.assertLessEqual.__code__,
                    unittest.TestCase.assertGreaterEqual.__code__):
            if _same_input(*operands, caller):
                return True
        if code in (unittest.TestCase.assertIn.__code__, unittest.TestCase.assertNotIn.__code__):
            if _contains_input(*operands, caller):
                return True
    literals = _literal_locals(caller, filename)
    if code in (None, unittest.TestCase.assertTrue.__code__, unittest.TestCase.assertFalse.__code__):
        test = operands[0]
        if isinstance(test, (ast.BoolOp, ast.IfExp, ast.UnaryOp)) and not all(
                _can_take_branch(test, direct=None, when_true=truth, bindings=literals) for truth in (True, False)):
            return True
        if _positive_self_order(test, code is not unittest.TestCase.assertFalse.__code__, caller):
            return True
    if code in (unittest.TestCase.assertEqual.__code__, unittest.TestCase.assertIs.__code__):
        if (pair := _boolean_pair(*operands)) and _positive_self_order(*pair, caller):
            return True
    return not any(_has_check_input(value, literals, caller) for value in operands)


@cache
def _mock_assertions() -> frozenset[CodeType]:
    # AsyncMock also inherits the call assertions shared by Mock and MagicMock.
    from unittest.mock import AsyncMock

    return frozenset(getattr(AsyncMock, name).__code__ for name in dir(AsyncMock) if name.startswith("assert_"))


def _fresh_mock_check(instructions, index: int, namespace: dict, bindings: dict) -> bool:
    """A negative assertion on a just-constructed, unused mock observes only its default."""
    if index < 3 or instructions[index - 1].argval not in ("assert_not_called", "assert_not_awaited"):
        return False
    index -= 2
    receiver = instructions[index]
    if receiver.opname == "STORE_FAST_LOAD_FAST" and receiver.argval[0] == receiver.argval[1]:
        index -= 1
    elif receiver.opname.startswith("LOAD_FAST"):
        store = instructions[index - 1]
        if store.opname != "STORE_FAST" or store.argval != receiver.argval:
            return False
        index -= 2
    if index <= 0 or instructions[index].opname != "CALL" or instructions[index].arg:
        return False
    # CPython 3.13+ puts PUSH_NULL after the callable rather than before it.
    index -= 2 if instructions[index - 1].opname == "PUSH_NULL" else 1
    attributes = []
    while index > 0 and instructions[index].opname == "LOAD_ATTR":
        attributes.append(instructions[index].argval)
        index -= 1
    load = instructions[index]
    if load.opname == "LOAD_GLOBAL":
        factory = namespace.get(load.argval)
    elif load.opname.startswith("LOAD_FAST"):
        factory = bindings.get(load.argval)
    else:
        return False
    for name in reversed(attributes):
        factory = getattr_static(factory, name, None)
    return any(factory is cls for cls in (unittest.mock.Mock, unittest.mock.MagicMock, unittest.mock.AsyncMock))


def _check_branches(
    instructions, caller: CodeType, failures: dict[int, bool] | None = None,
) -> dict[tuple[int, int], str | None]:
    """Success edges and, when requested, which failure instructions test an input."""
    jumps = []
    edges = {}
    guarded_assert = False

    def fallthrough(jump_index: int) -> int:
        # 3.14 inserts a NOT_TAKEN marker before the fall-through arm.
        return jump_index + (2 if instructions[jump_index + 1].opname == "NOT_TAKEN" else 1)

    for index, op in enumerate(instructions):
        if op.opname.startswith("POP_JUMP_IF"):
            jumps.append(index)
        elif op.opname == "LOAD_ASSERTION_ERROR" or (
                op.opname == "LOAD_COMMON_CONSTANT" and "AssertionError" in op.argrepr):
            if _literal_assertion(None, caller, op.positions):
                continue
            # Only conditions *inside* the assert, not an enclosing if on the same line.
            for start in reversed(jumps):
                jump = instructions[start]
                if (jump.positions.lineno or 0, jump.positions.col_offset or 0) < (
                        op.positions.lineno or 0, op.positions.col_offset or 0):
                    break
                if jump.argval > op.offset:
                    edges[jump.offset, jump.argval] = None
                    guarded_assert = True
        elif op.opname == "RAISE_VARARGS" and guarded_assert:
            # The assert's message may itself contain calls or branches.
            if failures is not None:
                failures[index] = True
            guarded_assert = False
        elif op.opname == "RAISE_VARARGS" and op.arg and jumps:
            jump = instructions[jumps[-1]]
            first = instructions[fallthrough(jumps[-1])]
            # The failure arm must start with this raise, not some earlier operation.
            if (jump.argval > op.offset and first.opname == "LOAD_GLOBAL"
                    and first.positions.lineno == op.positions.lineno
                    and (first.positions.col_offset or 0) > (op.positions.col_offset or 0)
                    and not _literal_assertion(None, caller, jump.positions)):
                edges[jump.offset, jump.argval] = None
                if failures is not None:
                    failures[index] = True
        elif (jumps and op.opname in {"CALL", "CALL_KW", "CALL_FUNCTION_EX"}
              and instructions[index + 1].opname == "POP_TOP"):
            jump = instructions[jumps[-1]]
            start = fallthrough(jumps[-1])
            first, member = instructions[start], instructions[start + 1]
            # The arm must start with the fail call itself, not a print or outer guard.
            if (jump.argval > op.offset and (first.opname.startswith("LOAD_FAST") or first.opname == "LOAD_DEREF")
                    and member.opname in {"LOAD_ATTR", "LOAD_METHOD"} and member.argval == "fail"
                    and first.positions.lineno == op.positions.lineno
                    and first.positions.col_offset == op.positions.col_offset):
                guarded = not _literal_assertion(None, caller, jump.positions)
                if guarded:
                    edges[jump.offset, jump.argval] = first.argval
                if failures is not None:
                    failures[index] = guarded
    return edges


def _helper_arguments(instructions, index, loads):
    """Recover direct arguments without evaluating expressions in the test."""
    call = instructions[index]
    if not call.arg or call.opname == "CALL_FUNCTION_EX":
        return (), {}
    keywords = ()
    cursor = index - 1
    if instructions[cursor].opname == "KW_NAMES" or call.opname == "CALL_KW":
        keywords = instructions[cursor].argval
        cursor -= 1
    arguments = [None] * call.arg
    for slot in reversed(range(call.arg)):
        if cursor < 0:
            break
        # Skip a computed argument as a unit, e.g. check(self, answer()).
        top = instructions[cursor]
        needed = 1
        while cursor >= 0 and needed > 0:
            op = instructions[cursor]
            needed -= stack_effect(op.opcode, op.arg, jump=False)
            cursor -= 1
        if needed != 0:
            break
        if top.opname.startswith("LOAD_"):
            arguments[slot] = loads.get((top.positions.lineno, top.positions.col_offset))
    positional = len(arguments) - len(keywords)
    return arguments[:positional], dict(zip(keywords, arguments[positional:]))


def _declares_check(case: unittest.TestCase) -> bool:
    """Inventory only: a branch may declare a check without ever reaching it."""
    if (doctest := sys.modules.get("doctest")) and isinstance(case, doctest.DocTestCase):
        skipped = case._dt_optionflags & doctest.SKIP
        return any(example.want and not example.options.get(doctest.SKIP, skipped)
                   for example in case._dt_test.examples)

    method = case._testFunc if isinstance(case, unittest.FunctionTestCase) else getattr(case, case._testMethodName)
    expecting_failure = (getattr(case, "__unittest_expecting_failure__", False)
                         or getattr(method, "__unittest_expecting_failure__", False))
    seen: set[CodeType] = set()

    def checks(target, awaited: bool, namespace: dict, bindings: dict, arguments=None) -> bool:
        while isinstance(target, partial):
            target = target.func
        receiver = target.__self__ if isinstance(target, MethodType) else None
        if isinstance(target, (MethodType, staticmethod, classmethod)):
            target = target.__func__
        if isinstance(target, FunctionType):
            if target is unittest.TestCase.fail and expecting_failure:
                return False  # Only a guarded call below can supply an expected failure.
            if target in _ASSERTIONS or (target.__module__ == "unittest.mock" and target.__code__ in _mock_assertions()):
                return True
            # Don't credit implementation details of utilities such as logging.
            if (target.__module__ or "").partition(".")[0] in sys.stdlib_module_names:
                return False
            namespace = target.__globals__
            code = target.__code__
            bindings = {}
            for name, cell in zip(code.co_freevars, target.__closure__ or ()):
                try:
                    bindings[name] = cell.cell_contents
                except ValueError:  # Unbound closure cell.
                    continue
        elif isinstance(target, CodeType):
            code = target
            outer = bindings
            bindings = {name: outer.get(name) for name in code.co_freevars}
        else:
            return False
        if code in seen or code.co_flags & (CO_GENERATOR | CO_ASYNC_GENERATOR):
            return False
        if code.co_flags & CO_COROUTINE and not awaited:
            return False
        seen.add(code)
        if receiver is not None and code.co_argcount:
            bindings[code.co_varnames[0]] = receiver
        if arguments:
            positional, keywords = _helper_arguments(*arguments)
            offset = int(receiver is not None)
            bindings.update(zip(code.co_varnames[offset:code.co_argcount], positional))
            bindings.update(keywords)
        # A call and its callee start at the same source position; arguments
        # (including other calls or references to assertions) start elsewhere.
        loads = {}
        instructions = list(get_instructions(code))
        failures = {}
        if None in _check_branches(instructions, code, failures).values():
            return True
        for index, op in enumerate(instructions):
            key = op.positions.lineno, op.positions.col_offset
            if op.opname == "LOAD_GLOBAL":
                loads[key] = namespace.get(op.argval)
            elif op.opname == "IMPORT_NAME":
                # A dotted import without a from-list binds the top-level package.
                imported = None
                if op.argval in ("unittest", "unittest.mock"):
                    names = instructions[index - 1].argval
                    if op.argval == "unittest.mock" or (names and "mock" in names):
                        import_module("unittest.mock")
                    imported = sys.modules[op.argval] if names else unittest
                loads[key] = imported
            elif op.opname == "IMPORT_FROM":
                loads[key] = getattr_static(imported, op.argval, None)
            elif op.opname == "LOAD_DEREF" or op.opname.startswith("LOAD_FAST"):
                loads[key] = bindings.get(op.argval)
            elif op.opname == "LOAD_CONST" and isinstance(op.argval, CodeType):
                # MAKE_FUNCTION keeps this position; STORE supplies the
                # actual local name, which can differ from co_name for a lambda.
                loads[key] = op.argval
            elif op.opname in {"STORE_FAST", "STORE_DEREF", "STORE_FAST_LOAD_FAST"}:
                previous = instructions[index - 1].positions
                name = op.argval[0] if op.opname == "STORE_FAST_LOAD_FAST" else op.argval
                bindings[name] = loads.get((previous.lineno, previous.col_offset))
                if op.opname == "STORE_FAST_LOAD_FAST":
                    # The fused instruction carries the store's position, not the receiver's.
                    use = instructions[index + 1].positions
                    loads[use.lineno, use.col_offset] = bindings.get(op.argval[1])
                # A called local function can replace a captured callback.
                if isinstance(target, CodeType) and name in code.co_freevars:
                    outer[name] = bindings[name]
            elif op.opname in {"LOAD_ATTR", "LOAD_METHOD"}:
                owner = loads.get(key)
                member = getattr_static(owner, op.argval, None)
                if isinstance(owner, unittest.TestCase) and isinstance(member, FunctionType):
                    member = MethodType(member, owner)
                loads[key] = member
            elif op.opname in {"CALL", "CALL_KW", "CALL_FUNCTION_EX"}:
                called = loads.pop(key, None)
                if called is not None and any(
                        not _may_evaluate(test, truth, _literal_locals(code, code.co_filename))
                        for test, truth in _call_guards(code.co_filename).get(key, ())):
                    continue
                if called is unittest.TestCase or (isinstance(called, type) and called.__module__ == "unittest.mock"
                                                   and issubclass(called, unittest.mock.Mock)):
                    loads[key] = called
                elif called is not None:
                    after = instructions[index + 1].opname
                    function = called.__func__ if isinstance(called, MethodType) else called
                    if (isinstance(function, FunctionType) and function.__module__ == "unittest.mock"
                            and _fresh_mock_check(instructions, index, namespace, bindings)):
                        continue
                    if function is unittest.TestCase.fail:
                        if failures.get(index, not expecting_failure):
                            return True
                    elif function in (unittest.TestCase.addCleanup, unittest.IsolatedAsyncioTestCase.addAsyncCleanup):
                        callbacks, _ = _helper_arguments(instructions, index, loads)
                        if callbacks and checks(callbacks[0], function is not unittest.TestCase.addCleanup,
                                                namespace, bindings):
                            return True
                    elif (isinstance(function, FunctionType) and after == "POP_TOP"
                          and function in _CONTEXT_ARGS and op.arg == _CONTEXT_ARGS[function]):
                        continue
                    elif (isinstance(function, FunctionType) and function.__code__ in _VALUE_ASSERTIONS
                          and _literal_assertion(function.__code__, code, op.positions)):
                        continue
                    elif checks(called, after == "GET_AWAITABLE", namespace, bindings, (instructions, index, loads)):
                        return True
        return False

    return checks(method, isinstance(case, unittest.IsolatedAsyncioTestCase), {}, {})


def collectable_modules(root: Path = ROOT) -> list[str]:
    """List script modules with more than empty placeholder methods."""
    return [name for name, tests in _script_suites(root, refuse_empty=False)
            if any(_declares_check(case) for case in _cases(tests))]


class _CheckMonitor:
    """Observe successful checks during a single unittest run, including cleanups."""

    def __init__(self, root: Path) -> None:
        self.root = str(root) + os.sep
        self.checked = False
        self.case: unittest.TestCase | None = None
        self.checked_subtest: unittest.TestCase | None = None
        self.thread = get_ident()
        self.submitted: WeakSet[Future] = WeakSet()
        self.worker_checks: WeakSet[Future] = WeakSet()
        # Monitoring is per code object, even for equal code in separate imports.
        self.branches: dict[int, tuple[CodeType, dict[tuple[int, int], str | None]]] = {}

    def _start(self, code, offset):
        # Tests can import mock inside the body. Arm its return event on first use.
        if code.co_name.startswith("assert_") and "unittest.mock" in sys.modules and code in _mock_assertions():
            self.returns.add(code)
            sys.monitoring.set_local_events(self.tool, code, sys.monitoring.events.PY_RETURN)
        elif (code.co_filename.startswith(self.root)
                and ("fail" in code.co_names or opmap["RAISE_VARARGS"] in code.co_code)
                and (edges := _check_branches(list(get_instructions(code)), code))):
            self.branches[id(code)] = code, edges
            sys.monitoring.set_local_events(self.tool, code, sys.monitoring.events.BRANCH)
        return sys.monitoring.DISABLE

    def _in_fixture(self) -> bool:
        # unittest starts the result before setUp and records success after
        # tearDown. Neither a precondition nor a teardown guard tests the body.
        frame = sys._getframe(1)
        while frame:
            if frame.f_code in self.fixtures:
                return True
            frame = frame.f_back
        return False

    def _already_checked(self):
        return self.checked and self.checked_subtest is getattr(self.case, "_subtest", None)

    def _check(self):
        if get_ident() == self.thread:
            if not self._in_fixture():
                self.checked = True
                self.checked_subtest = getattr(self.case, "_subtest", None)
            return
        # Work can finish before submit returns. Match by future, not by pool thread.
        frame = sys._getframe(2)
        while frame:
            if frame.f_code is _WORK_ITEM:
                future = frame.f_locals["self"].future
                if future.running():  # Exclude completion callbacks.
                    self.worker_checks.add(future)
                return
            frame = frame.f_back

    def _branch(self, code, offset, target):
        edges = self.branches[id(code)][1]
        if (offset, target) not in edges or self._already_checked():
            return
        if (name := edges[offset, target]) is not None:
            receiver = sys._getframe(1).f_locals.get(name)
            if (not isinstance(receiver, unittest.TestCase)
                    or getattr_static(receiver, "fail", None) is not unittest.TestCase.fail):
                return
        self._check()

    @staticmethod
    def _checks_value(code, caller, offset):
        # assertEqual can delegate to further assertions, e.g. for strings.
        if caller in _VALUE_ASSERTIONS:
            return False
        positions = next(islice(caller.co_positions(), offset // 2, None))
        return not _literal_assertion(code, caller, positions)

    def failed_check(self, tb):
        """Follow the escaping exception, not other checks declared in the same body."""
        while tb.tb_next:
            called = tb.tb_next.tb_frame.f_code
            if called is unittest.TestCase.fail.__code__:
                break
            if called in _VALUE_ASSERTIONS:
                return self._checks_value(called, tb.tb_frame.f_code, tb.tb_lasti)
            if called in self.returns and (called.co_name == "__exit__" or called.co_name.startswith("assert_")):
                return True
            tb = tb.tb_next

        code = tb.tb_frame.f_code
        if not code.co_filename.startswith(self.root):
            return False
        instructions = list(get_instructions(code))
        failures = {}
        _check_branches(instructions, code, failures)
        # The caller's traceback offset can point into the CALL's inline cache.
        index = next(i for i in reversed(range(len(instructions))) if instructions[i].offset <= tb.tb_lasti)
        return failures.get(index, False)

    def _returned(self, code, offset, value):
        if self._already_checked():
            return
        if code is _SUBMIT:
            if get_ident() == self.thread and not self._in_fixture():
                self.submitted.add(value)
        elif code is _GET_RESULT:
            # Future.result clears self in finally; its successful getter still has it.
            if get_ident() == self.thread:
                future = sys._getframe(1).f_locals["self"]
                if future in self.submitted and future in self.worker_checks:
                    self._check()
        elif code is self.doctest_success:
            # A setup statement can succeed with no expectation. Only count an
            # example the runner actually evaluated and matched.
            frame = sys._getframe(1)
            if frame.f_back.f_code is self.doctest_run and frame.f_locals["example"].want:
                self._check()
        elif value is None or value is True:
            # A context factory returns an object; the check happens on successful exit.
            if code in _VALUE_ASSERTIONS:
                caller = sys._getframe(2)
                if not self._checks_value(code, caller.f_code, caller.f_lasti):
                    return
            elif code.co_name in ("assert_not_called", "assert_not_awaited"):
                caller = sys._getframe(2)
                ops = list(get_instructions(caller.f_code))
                index = next(i for i in reversed(range(len(ops))) if ops[i].offset <= caller.f_lasti)
                if _fresh_mock_check(ops, index, caller.f_globals, caller.f_locals):
                    return
            self._check()

    def __enter__(self):
        monitor = sys.monitoring
        self.tool = next((i for i in (3, 4, 5, 2, 1, 0) if monitor.get_tool(i) is None), None)
        if self.tool is None:
            raise SystemExit("no free Python monitoring tool for unittest checks")
        monitor.use_tool_id(self.tool, "unittest checks")
        self.fixtures = {method.__code__ for cls in (unittest.TestCase, unittest.IsolatedAsyncioTestCase)
                         for method in (cls._callSetUp, cls._callTearDown)}
        self.returns = {function.__code__ for function in _ASSERTIONS}
        self.doctest_success = None
        if doctest := sys.modules.get("doctest"):
            self.doctest_success = doctest.DocTestRunner.report_success.__code__
            self.doctest_run = doctest.DocTestRunner._DocTestRunner__run.__code__
            self.returns.add(self.doctest_success)
        self.returns.update((_SUBMIT, _GET_RESULT))
        self.returns.update(cls.__exit__.__code__ for cls in (
            _AssertRaisesContext, _AssertWarnsContext, _AssertLogsContext))
        monitor.register_callback(self.tool, monitor.events.PY_RETURN, self._returned)
        monitor.register_callback(self.tool, monitor.events.BRANCH, self._branch)
        monitor.register_callback(self.tool, monitor.events.PY_START, self._start)
        for code in self.returns:
            monitor.set_local_events(self.tool, code, monitor.events.PY_RETURN)
        monitor.set_events(self.tool, monitor.events.PY_START)
        return self

    def __exit__(self, *exc):
        monitor = sys.monitoring
        monitor.set_events(self.tool, 0)
        for code in self.returns:
            monitor.set_local_events(self.tool, code, 0)
        for code, _ in self.branches.values():
            monitor.set_local_events(self.tool, code, 0)
        for event in (monitor.events.PY_RETURN, monitor.events.BRANCH, monitor.events.PY_START):
            monitor.register_callback(self.tool, event, None)
        monitor.free_tool_id(self.tool)


class _RegisteredResult(unittest.TextTestResult):
    # testsRun also counts decorated skips, which never enter a test body.
    def __init__(self, *args, monitor: _CheckMonitor, **kwargs) -> None:
        super().__init__(*args, **kwargs)
        self.monitor = monitor
        self.contributors: Counter[str] = Counter()
        self.registrations: list[_ModuleSuite] = []

    def startTest(self, test: unittest.TestCase) -> None:
        super().startTest(test)
        self.monitor.case = test
        self.monitor.checked = False
        self.monitor.checked_subtest = None
        self.credited = False
        self.monitor.submitted.clear()
        self.monitor.worker_checks.clear()

    def _credit(self, test: unittest.TestCase) -> None:
        if self.credited or not self.monitor.checked:
            return
        self.credited = True
        # A hook may delegate to another test module. Both registrations
        # contributed the case, but an incidental import did not.
        owner = type(test).__module__
        if not self.registrations:
            self.contributors[owner] += 1
        for module in self.registrations:
            if module.name == owner or id(test) in module.explicit:
                self.contributors[module.name] += 1

    def addSuccess(self, test: unittest.TestCase) -> None:
        super().addSuccess(test)
        self._credit(test)

    def addSubTest(self, test, subtest, err):
        super().addSubTest(test, subtest, err)
        # A skipped sibling prevents unittest from reporting parent success.
        if err is None and self.monitor.checked_subtest is subtest:
            self._credit(test)

    def addExpectedFailure(self, test: unittest.TestCase, err) -> None:
        # unittest trims assertion frames when formatting the expected failure.
        if not self.monitor.checked and isinstance(err[1], test.failureException):
            self.monitor.checked = self.monitor.failed_check(err[2])
        super().addExpectedFailure(test, err)
        self._credit(test)


def _deferred_stage(name: str) -> str | None:
    # Ordinary checkouts have no installed highlight.js; highlight_ci.py
    # runs this same module after provisioning the pinned dependency.
    if name == "scripts.test_highlight_adapter" and not sys.modules[name].adapter_dependencies_installed():
        return "the provisioned highlight worker stage"
    if name in ("scripts.test_html_navigation", "scripts.test_html_search") and not shutil.which("node"):
        return "the Node.js browser-script gate"
    if os.name == "nt" and name == "scripts.test_chir_compiler_options":
        return "the POSIX compiler argv gate"
    if name in ("scripts.test_provider_stage_cleanup", "scripts.test_sts_compile_phases"):
        if not sys.modules[name].usable_shell():
            return "the POSIX shell gate"
    return None


class _ModuleSuite(unittest.TestSuite):
    """Measure the contribution of a loaded module, including custom load_tests."""

    def __init__(self, name: str, tests: unittest.TestSuite, empty: set[str],
                 explicit: dict[int, unittest.TestCase]) -> None:
        super().__init__([tests])
        self.name = name
        self.empty = empty
        self.explicit = explicit

    def run(self, result: _RegisteredResult, debug: bool = False) -> _RegisteredResult:
        # Imported cases can pass while every case owned by this module skips.
        before = result.contributors[self.name]
        started = result.testsRun
        result.registrations.append(self)
        try:
            super().run(result, debug)
        finally:
            result.registrations.pop()
        if result.contributors[self.name] == before and result.wasSuccessful():
            stage = _deferred_stage(self.name) if result.testsRun > started else None
            if stage:
                print(f"{self.name}: deferred to {stage}", file=sys.stderr)
            else:
                self.empty.add(self.name)
        return result


class NonEmptyTestLoader(unittest.TestLoader):
    def __init__(self, empty: set[str]) -> None:
        super().__init__()
        self.empty = empty

    def _get_module_from_name(self, name: str) -> ModuleType:
        # discover() converts import-time SkipTest to a synthetic passing
        # suite before loadTestsFromModule can check for real cases.
        try:
            return super()._get_module_from_name(name)
        except unittest.SkipTest as error:
            raise ImportError(f"{name}: skipped before test collection: {error}") from error

    def load_registered(self, root: Path, group: str) -> unittest.TestSuite:
        # Package hooks may load children with a different TestLoader. Bind
        # registrations at the module boundary on every loader during discovery.
        original = unittest.TestLoader.loadTestsFromModule

        def load(loader, module, *args, **kwargs):
            path = getattr(module, "__file__", None)
            if not path or not Path(path).match(SHOWCASE_PATTERN):
                return original(loader, module, *args, **kwargs)
            hook = getattr(module, "load_tests", None)
            explicit: dict[int, unittest.TestCase] = {}

            def register(loader, defaults, pattern):
                # Keep unittest.mock and asyncio out of the collection-only subprocesses.
                from unittest.mock import patch

                # Keep cases alive: clearing defaults and constructing a new
                # case in the hook must not recycle an implicit case's id.
                implicit = {id(case): case for case in _cases(defaults)}
                original_children = {id(child): child for child in defaults}
                added = {}
                add_test = defaults.addTest

                def register_child(test):
                    # unittest's addTests also dispatches each item through addTest.
                    key = id(test)
                    if key in original_children and not any(child is test for child in defaults):
                        del original_children[key]
                    result = add_test(test)
                    added[key] = test
                    return result

                with patch.object(defaults, "addTest", register_child):
                    selected = hook(loader, defaults, pattern)

                def record(test):
                    if test is defaults:
                        # Only credit additions still present at this level. A
                        # removed case may also survive in an implicit child suite.
                        for child in defaults:
                            key = id(child)
                            if key in added and key not in original_children:
                                record(child)
                            else:
                                # A second occurrence of this child is an addition.
                                original_children.pop(key, None)
                                explicit.update((id(case), case) for case in _cases(child)
                                                if id(case) not in implicit)
                    elif isinstance(test, unittest.BaseTestSuite):
                        for child in test:
                            record(child)
                    else:
                        explicit[id(test)] = test

                record(selected)
                return selected

            if hook is None:
                tests = original(loader, module, *args, **kwargs)
            else:
                module.load_tests = register
                try:
                    tests = original(loader, module, *args, **kwargs)
                finally:
                    module.load_tests = hook
            if group == "showcase" and not tests.countTestCases():
                raise SystemExit(f"{module.__name__}: unittest collected no tests")
            return _ModuleSuite(module.__name__, tests, self.empty, explicit)

        unittest.TestLoader.loadTestsFromModule = load
        try:
            if group == "scripts":
                return unittest.TestSuite(tests for _, tests in _script_suites(root, refuse_empty=True))
            sys.path[:0] = [str(root), str(root / "scripts")]
            return self.discover(str(root / "tests/showcase_contract"), pattern=SHOWCASE_PATTERN)
        finally:
            unittest.TestLoader.loadTestsFromModule = original


def run_registered(root: Path, group: str) -> int:
    """Load and run a suite once, refusing an empty contributing module."""
    root = root.resolve()
    empty: set[str] = set()
    tests = NonEmptyTestLoader(empty).load_registered(root, group)
    if tests.countTestCases() == 0:
        raise SystemExit("no script unittest modules found" if group == "scripts" else "no showcase unittest tests found")
    with _CheckMonitor(root) as monitor:
        result = unittest.TextTestRunner(resultclass=partial(_RegisteredResult, monitor=monitor)).run(tests)
    if result.testsRun == 0:
        print(f"{group}: unittest ran no tests", file=sys.stderr)
        return 1
    if group == "showcase" and result.wasSuccessful():
        # Package load_tests hooks can bypass discovery of entire subtrees.
        # Include manually assembled suites, not just loader-wrapped modules.
        showcase = root / "tests/showcase_contract"
        for path in test_files(root):
            if path.is_relative_to(showcase):
                name = ".".join(path.relative_to(showcase).with_suffix("").parts)
                if name not in result.contributors:
                    empty.add(name)
    # A skipped module setup produces one skip record but no test calls.
    # The CLI stage checks completed runs, not command text in shell scripts.
    for skipped, reason in result.skipped:
        setup = re.fullmatch(r"setUpModule \(([^)]+)\)", skipped.id())
        if not setup:
            continue
        name = setup[1]
        if group == "scripts" and name.replace(".", "/") + ".py" in CLI_SUITES:
            print(f"{name}: deferred to the CLI stage: {reason}", file=sys.stderr)
            empty.discard(name)
            continue
        print(f"{name}: module setup skipped all tests: {reason}", file=sys.stderr)
        return 1
    if empty:
        for name in sorted(empty):
            print(f"{name}: unittest ran no tests", file=sys.stderr)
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
    environment = _collection_environment()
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


def _run_driver(arguments: list[str]) -> int:
    # Keep the driver's original argv (including its --repo), cwd and sibling imports.
    sys.argv[:] = arguments
    if not sys.flags.safe_path:
        sys.path[0] = str(Path(arguments[0]).resolve().parent)
    try:
        run_path(arguments[0], run_name="__main__")
    except SystemExit as error:
        # unittest.main() and raise SystemExit(main()) must still reach the audit.
        if error.code is not None and (not isinstance(error.code, int) or error.code != 0):
            raise
    if not sys.flags.safe_path:
        sys.path[0] = str(ROOT / "scripts")
    return 0


def _run_cli_suite(root: Path, arguments: list[str]) -> int:
    """A deferred unittest.main() must actually run a check in the driver."""
    from unittest.mock import patch

    result = None

    def record(*args, **kwargs):
        nonlocal result
        result = _RegisteredResult(*args, monitor=monitor, **kwargs)
        return result

    with _CheckMonitor(root.resolve()) as monitor, patch.object(
            unittest.TextTestRunner, "resultclass", staticmethod(record)):
        _run_driver(arguments)
    if result is None or not result.wasSuccessful() or not result.contributors["__main__"]:
        print(f"{arguments[0]}: CLI suite ran no successful checks", file=sys.stderr)
        return 1
    return 0


def _windows_argv(command: str) -> list[str]:
    # Windows audits the CreateProcess command line, not the original list.
    import ctypes

    count = ctypes.c_int()
    split = ctypes.windll.shell32["CommandLineToArgvW"]
    split.restype = ctypes.POINTER(ctypes.c_wchar_p)
    argv = split(command, ctypes.byref(count))
    if not argv:
        raise ctypes.WinError()
    try:
        return argv[:count.value]
    finally:
        ctypes.windll.kernel32.LocalFree(argv)


def _monitor_document_probes(root: Path, record: Callable, run: Callable[[], int]) -> int:
    # Python has no stat audit event. Watch calls from gate code only, without
    # replacing filesystem functions or changing the child process environment.
    import ci_changes

    probes = {id(method): name for owner in (Path, os, os.path) for name in ci_changes._METADATA
              if (method := getattr(owner, name, None)) is not None}
    monitor = sys.monitoring
    tool = next((i for i in (3, 4, 5, 2, 1, 0) if monitor.get_tool(i) is None), None)
    if tool is None:
        raise SystemExit("no free Python monitoring tool for document checks")
    watched: dict[int, CodeType] = {}
    directories = tuple(str(root / directory) + os.sep for directory in (*MODULE_DIRS, "tools"))
    cwd = os.getcwd()

    @cache
    def gate_source(filename: str) -> bool:
        if filename.startswith("<"):
            return False
        source = os.path.realpath(os.path.join(cwd, filename))
        return source.startswith(directories) and source != __file__

    def start(code, offset):
        if gate_source(code.co_filename):
            # The identity walk stats every tracked file, not just gate inputs.
            if code.co_name == "verify_working_files":
                identity = sys.modules.get("worktree_identity")
                if identity and code is identity.verify_working_files.__code__:
                    return monitor.DISABLE
            watched[id(code)] = code
            monitor.set_local_events(tool, code, monitor.events.CALL)
        return monitor.DISABLE

    def called(code, offset, function, first):
        if type(function) is MethodType:
            first, function = function.__self__, function.__func__
        if (name := probes.get(id(function))) and isinstance(first, (str, bytes, Path)):
            if name == "lstat" and code.co_name == "verify_directory_chain":
                # The safety walk checks every ancestor, but only its requested
                # directory is an input. Verifying docs/schema does not read docs/.
                frame = sys._getframe(1)
                if (frame.f_globals.get("__name__") in ("safe_output_root", "scripts.safe_output_root")
                        and frame.f_globals["verify_directory_chain"].__code__ is code):
                    if first == frame.f_locals["path"]:
                        record(os.fsdecode(first), subtree=True)
                    return
            record(os.fsdecode(first), directory=name in ci_changes._DIRECTORY_PROBES,
                   subtree=name in ("is_dir", "isdir"), presence=name in ci_changes._PRESENCE)

    monitor.use_tool_id(tool, "document metadata checks")
    try:
        monitor.register_callback(tool, monitor.events.PY_START, start)
        monitor.register_callback(tool, monitor.events.CALL, called)
        monitor.set_events(tool, monitor.events.PY_START)
        return run()
    finally:
        monitor.set_events(tool, 0)
        for code in watched.values():
            monitor.set_local_events(tool, code, 0)
        monitor.register_callback(tool, monitor.events.CALL, None)
        monitor.register_callback(tool, monitor.events.PY_START, None)
        monitor.free_tool_id(tool)


@contextmanager
def _document_opens(docs: Path) -> Iterator[Counter[Path]]:
    """Observe files opened in the isolated Linux checkout, including by descendants."""
    counts: Counter[Path] = Counter()
    if not sys.platform.startswith("linux") or not docs.is_dir():
        yield counts
        return

    import ctypes
    import struct

    libc = ctypes.CDLL(None, use_errno=True)
    fd = libc.inotify_init1(os.O_NONBLOCK | os.O_CLOEXEC)
    if fd < 0:
        raise OSError(ctypes.get_errno(), "cannot monitor documentation inputs")
    try:
        opened, closed_read, directory = 0x20, 0x10, 0x40000000
        watches = {}
        def failed(error: OSError) -> None:
            raise error

        for folder, _, _ in docs.walk(on_error=failed):
            # IN_OPEN separates consecutive IN_CLOSE_NOWRITE events on the same file.
            wd = libc.inotify_add_watch(fd, os.fsencode(folder), opened | closed_read)
            if wd < 0:
                raise OSError(ctypes.get_errno(), "cannot watch documentation directory", folder)
            watches[wd] = folder
        yield counts
        event = struct.Struct("iIII")
        while True:
            try:
                data = os.read(fd, 65536)
            except BlockingIOError:
                break
            offset = 0
            while offset < len(data):
                wd, mask, _, size = event.unpack_from(data, offset)
                offset += event.size
                if wd not in watches or mask & (0x4000 | 0x8000):  # queue overflow or removed watch
                    raise ValueError("incomplete documentation input observation")
                if mask & closed_read and not mask & directory and size:
                    name = os.fsdecode(data[offset:offset + size].split(b"\0", 1)[0])
                    counts[watches[wd] / name] += 1
                offset += size
    finally:
        os.close(fd)


def _run_with_document_checks(root: Path, run: Callable[[], int]) -> int:
    """Check runtime reads and child file operands the classifier cannot infer."""
    import ci_changes

    root = root.resolve()
    docs = root / "docs"
    reads: set[str] = set()
    presence_checks: set[str] = set()
    initial_environment = os.environ.copy()
    changed_environment: dict[str, str] = {}

    def record_document(raw: str, *, directory: bool = False, subtree: bool = False, presence: bool = False) -> None:
        # An alias can point directly at a guide or its directory, with no
        # literal docs component. Keep both the Git spelling and its referent.
        absolute = os.path.abspath(raw)
        resolved = os.path.realpath(raw)
        for candidate in (absolute, resolved) if resolved != absolute else (absolute,):
            normalized = os.path.normcase(candidate)
            if f"{os.sep}docs{os.sep}" not in normalized and not (
                    (directory or subtree) and normalized.endswith(os.sep + "docs")):
                continue
            path = Path(candidate)
            if path.is_relative_to(docs):
                is_dir = subtree or path.is_dir()
                if directory or subtree or not is_dir:
                    observed = presence_checks if presence and not is_dir else reads
                    observed.add(path.relative_to(root).as_posix() + ("/" if is_dir else ""))

    def operands(argv, base: str) -> Iterator[tuple[str, str]]:
        arguments = iter(map(os.fsdecode, _windows_argv(argv) if isinstance(argv, str) else argv))
        initial_base = base
        first = next(arguments, "")
        executable = Path(first).stem.lower()
        if executable == "env":
            skip_next = options_ended = False
            for token in arguments:
                if skip_next:
                    skip_next = False
                    continue
                if not options_ended and token == "--":
                    options_ended = True
                    continue
                if not options_ended and token in ("-u", "--unset", "-C", "--chdir", "-P", "-S", "--split-string"):
                    if token in ("-C", "--chdir"):
                        target = next(arguments, "")
                        if target:
                            base = os.path.join(base, target)
                        continue
                    skip_next = True
                    continue
                if not options_ended and token.startswith("-"):
                    if token.startswith(("--chdir=", "-C")):
                        target = token.partition("=")[2] if "=" in token else token[2:]
                        if target:
                            base = os.path.join(base, target)
                    continue
                if "=" in token:
                    yield base, token.partition("=")[2]
                    continue
                first = token
                executable = Path(first).stem.lower()
                break
            if base and base != initial_base:
                record_document(base, subtree=True)
        if executable == "cmd" and isinstance(argv, str):
            # Popen wraps the entire /c payload in quotes, including any inner
            # filename quotes. Recover it before splitting the command itself.
            command = re.split(r"(?i)\s+/c\s+", argv, maxsplit=1)
            if len(command) == 2:
                payload = command[1].strip()
                if payload.startswith('"') and payload.endswith('"'):
                    payload = payload[1:-1]
                for item in ci_changes._shell_words(payload, cmd=True):
                    yield base, item
                return
        if executable in ci_changes._SHELLS:
            # File tests in a helper do not open the selected file. The
            # launcher must expose configured paths as arguments instead.
            shell_skip = saw_c = False
            for option in arguments:
                if shell_skip:
                    shell_skip = False
                    yield base, option
                    continue
                if option in ("-o", "+o"):
                    shell_skip = True
                    yield base, option
                    continue
                if option == "--":
                    yield base, option
                    target = next(arguments, "")
                    if saw_c:
                        ci_changes._check_shell_probes(target)
                        for item in ci_changes._shell_words(target):
                            yield base, item
                    elif target:
                        yield base, target
                        script = Path(base or os.getcwd(), target).resolve()
                        if script.is_relative_to(root) and script.is_file():
                            ci_changes._check_shell_probes(script.read_text(encoding="utf-8"))
                    break
                if ci_changes._COMMAND_OPTION.fullmatch(option):
                    saw_c = True
                    yield base, option
                    continue
                if not option.startswith(("-", "+")) or option == "-":
                    if saw_c:
                        ci_changes._check_shell_probes(option)
                        for item in ci_changes._shell_words(option):
                            yield base, item
                    else:
                        yield base, option
                        script = Path(base or os.getcwd(), option).resolve()
                        if script.is_relative_to(root) and script.is_file():
                            ci_changes._check_shell_probes(script.read_text(encoding="utf-8"))
                    break
                yield base, option
            for item in arguments:
                yield base, item
            return
        script = Path(base or os.getcwd(), first).resolve()
        if script.is_relative_to(root) and script.is_file():
            with script.open("rb") as stream:
                header = stream.read(128).splitlines()[0] if script.stat().st_size else b""
            if script.suffix == ".sh" or re.match(
                    rb"^#!\s*(?:/usr/bin/env(?:\s+-[^\s]+)*\s+|\S*/)(?:sh|bash|dash|zsh)\b", header):
                ci_changes._check_shell_probes(script.read_text(encoding="utf-8"))
        for item in ci_changes._command_arguments(executable, arguments):
            yield base, item

    def child_environment(env) -> Iterator[str]:
        # A supplied environment replaces (rather than extends) the inherited one.
        if env is None:
            yield from tuple(changed_environment.values())
            return
        for key, value in env.items():
            key, value = os.fsdecode(key), os.fsdecode(value)
            if key in changed_environment or value != os.environ.get(key):
                yield value

    def observe(event, args):
        if event in ("os.putenv", "os.unsetenv"):
            # patch.dict restores every ambient key. Don't resolve all those
            # values as file operands on every subsequent child launch.
            key = os.fsdecode(args[0])
            if os.name == "nt":
                key = key.upper()
            if event == "os.putenv" and (value := os.fsdecode(args[1])) != initial_environment.get(key):
                changed_environment[key] = value
            else:
                changed_environment.pop(key, None)
            return
        if event in ("os.chdir", "os.listdir", "os.scandir", "pathlib.Path.glob", "pathlib.Path.rglob"):
            path = args[0]
            if path is None or isinstance(path, int):
                return
            # 3.12 doesn't call scandir for an absent glob root. For existing
            # roots, observe the actual directory after any fixed path prefix.
            if event.startswith("pathlib.") and os.path.isdir(path):
                return
            if event != "os.chdir":
                # The same identity walk that hashes all blobs enumerates their parents.
                identity = sys.modules.get("worktree_identity")
                if identity and hasattr(identity, "verify_working_files"):
                    frame = sys._getframe(1)
                    while frame:
                        if frame.f_code is identity.verify_working_files.__code__:
                            return
                        frame = frame.f_back
            record_document(os.fsdecode(path), subtree=True)
            return
        if event == "subprocess.Popen":
            _, argv, cwd, env = args
            base = os.fsdecode(cwd) if cwd is not None else ""
            if base:
                record_document(base, subtree=True)
            # A child may check an optional input before the file is added.
            for work_base, argument in operands(argv, base):
                if argument.startswith("-") and "=" in argument:
                    argument = argument.partition("=")[2]
                record_document(os.path.join(work_base, argument), directory=True)
            for value in child_environment(env):
                if value:
                    # As for argv, resolve links and .. before testing checkout containment.
                    record_document(os.path.join(base, value), directory=True)
            return
        if event != "open":
            return
        path, _, flags = args
        if isinstance(path, int) or flags & os.O_WRONLY:
            return
        # Whole-worktree verification hashes every tracked blob, including
        # unrelated prose. Don't exempt any subsequent read of that file.
        caller = sys._getframe(1)
        if caller.f_code.co_name == "hash_regular_blob":
            identity = sys.modules.get("worktree_identity")
            if (identity and caller.f_code is identity.hash_regular_blob.__code__
                    and caller.f_back.f_code is identity.verify_working_files.__code__):
                # Exempt this one descriptor only, not another read by a child.
                file = Path(os.fsdecode(path))
                if file.is_relative_to(docs):
                    observed[file] -= 1
                return
        record_document(os.fsdecode(path))

    # Audit hooks live for the process lifetime. Install only in this one-shot
    # CLI, before the suite or driver imports any modules, not in library callers.
    with _document_opens(docs) as observed:
        sys.addaudithook(observe)
        status = _monitor_document_probes(root, record_document, run)
    if status:
        return status
    reads.update(path.relative_to(root).as_posix() for path, count in observed.items() if count > 0)
    if not (reads or presence_checks):
        return 0

    for path in ci_changes.unrouted_test_documents(reads, root, presence_checks):
        print(f"{path}: missing Linux acceptance for a test input; declare it in DOC_INPUTS", file=sys.stderr)
        status = 1
    return status


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--print-modules", action="store_true",
                        help="print the `scripts.test_*` modules a stage should collect")
    parser.add_argument("--run-registered", choices=("scripts", "showcase"),
                        help="run the actual script and showcase suites, refusing empty modules")
    parser.add_argument("--run-driver", nargs=argparse.REMAINDER,
                        help="run a Python acceptance script and check its documentation inputs")
    parser.add_argument("--run-command", nargs=argparse.REMAINDER,
                        help="check documentation inputs of a non-Python acceptance command")
    parser.add_argument("--verify-cli-suites", nargs="*",
                        help="check the CLI stage's completed drivers against the deferred suites")
    parser.add_argument("--verify-direct-collection", action="store_true",
                        help="compare positive test counts from direct and unittest runs of the repaired files")
    parser.add_argument("--_collection-probe", nargs=2, help=argparse.SUPPRESS)
    parser.add_argument("--repo", type=Path, default=ROOT)
    args = parser.parse_args(argv)
    if args._collection_probe:
        with redirect_stdout(sys.stderr):
            observed = _observe_collection(*args._collection_probe)
        print(json.dumps(observed, ensure_ascii=True))
        return 0
    if args.verify_direct_collection:
        try:
            verify_direct_collection(args.repo)
        except (OSError, ValueError) as error:
            parser.exit(1, f"test suite: {error}\n")
        return 0
    if args.verify_cli_suites is not None:
        missing = CLI_SUITES.difference(args.verify_cli_suites)
        if missing:
            parser.exit(1, f"CLI stage did not run: {', '.join(sorted(missing))}\n")
        return 0
    if args.run_command is not None:
        if not args.run_command:
            parser.error("--run-command requires a command")
        return _run_with_document_checks(args.repo, partial(subprocess.call, args.run_command))
    if args.run_driver is not None:
        if not args.run_driver:
            parser.error("--run-driver requires a script")
        if args.run_driver[0] in CLI_SUITES:
            return _run_with_document_checks(args.repo, partial(_run_cli_suite, args.repo, args.run_driver))
        return _run_with_document_checks(args.repo, partial(_run_driver, args.run_driver))
    if args.run_registered:
        return _run_with_document_checks(args.repo, partial(run_registered, args.repo, args.run_registered))
    if args.print_modules:
        print(" ".join(collectable_modules(args.repo)))
        return 0
    try:
        problems = audit(args.repo, probe=True)
    except (OSError, ValueError, subprocess.TimeoutExpired) as error:
        parser.exit(1, f"test suite: {error}\n")
    for problem in problems:
        print(f"test suite: {problem}", file=sys.stderr)
    return 1 if problems else 0


if __name__ == "__main__":
    raise SystemExit(main())
