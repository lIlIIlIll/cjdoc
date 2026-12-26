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
from collections.abc import Iterator
from functools import lru_cache
from importlib.util import resolve_name
import json
from pathlib import Path, PurePosixPath
import posixpath
import re
import shlex
from string import Formatter
import subprocess
import sys

sys.dont_write_bytecode = True

CHANGES_SCHEMA = "cjdoc.ci-changes/1"
# Every gated job name. `required` and `docs-only` are gates, not build work.
ALL_JOBS = (
    "candidate-linux",
    "linux-acceptance",
    "linux-native",
    "linux-python",
    "linux-cli",
    "candidate-macos",
    "macos-native",
    "macos-python",
    "macos-cli",
    "candidate-windows",
    "windows-native",
    "windows-python",
    "windows-cli",
)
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


_Strings = frozenset[str]
_UNKNOWN = frozenset({_DYNAMIC})

# A child cwd rebases relative arguments, never paths rooted in the checkout.
_CHECKOUT = "/__cjdoc_checkout__"
# Current working directory of a statically scanned consumer, rooted at the
# checkout unless a literal chdir moved it elsewhere.
_CWD_KEY = "\0cwd"
_CHECKOUT_CWD = frozenset({_CHECKOUT})


def _absolute_paths(paths: _Strings) -> _Strings:
    return frozenset(path if path.startswith((_DYNAMIC, "<temporary>")) else posixpath.join(_CHECKOUT, path)
                     for path in paths)


def _with_cwd(paths: _Strings, names: dict[str, _Strings]) -> _Strings:
    cwd = names.get(_CWD_KEY, _CHECKOUT_CWD)
    if cwd == _CHECKOUT_CWD:
        return paths
    fixed = frozenset(path for path in paths if path.startswith((_DYNAMIC, "<temporary>", "/")))
    return fixed | _combine(cwd, paths - fixed, "/")


def _combine(left: _Strings, right: _Strings, separator: str = "") -> _Strings:
    # One unknown path already represents any number of unknown components.
    if left == right == _UNKNOWN and separator == "/":
        return _UNKNOWN
    # Do not enumerate an unbounded product of independent branch choices.
    if len(left) * len(right) > 128:
        raise ValueError("too many alternative documentation paths")
    if separator == "/":
        return frozenset(posixpath.join(a, b) for a in left for b in right)
    return frozenset(a + separator + b for a in left for b in right)


def _joined_parts(parts: list[ast.expr], names: dict[str, _Strings], separator: str = "/") -> _Strings:
    values = _path_literals(parts[0], names)
    for part in parts[1:]:
        values = _combine(values, _path_literals(part, names), separator)
    return values


def _expanded_parts(node: ast.expr, names: dict[str, _Strings]) -> _Strings:
    if isinstance(node, (ast.Tuple, ast.List)) and node.elts:
        return _joined_parts(node.elts, names)
    if isinstance(node, ast.IfExp):
        return _expanded_parts(node.body, names) | _expanded_parts(node.orelse, names)
    if isinstance(node, ast.Name):
        return names.get("*" + node.id, _UNKNOWN)
    return _UNKNOWN


def _interpolate(parts: Iterator[_Strings]) -> _Strings:
    values = frozenset({""})
    for part in parts:
        values = _combine(values, part)
    return values


def _template_fields(template: str, percent: bool) -> Iterator[tuple[str, str | None]]:
    # Parse only: never invoke field access, conversions or format specifications.
    if not percent:
        for literal, field, spec, conversion in Formatter().parse(template):
            yield literal, field if not spec and conversion in (None, "s") else _DYNAMIC
        return
    start = 0
    for match in re.finditer(r"%%|%(?:\(([^()]+)\))?s|%", template):
        literal = template[start:match.start()]
        if match[0] == "%":
            yield literal, _DYNAMIC
            return
        if match[0] == "%%":
            yield literal + "%", None
        else:
            yield literal, match[1] or ""
        start = match.end()
    yield template[start:], None


def _formatted_paths(templates: _Strings, node: ast.Call | ast.BinOp, names: dict[str, _Strings]) -> _Strings:
    mapping = None
    fields = {}
    if isinstance(node, ast.BinOp):
        args = node.right.elts if isinstance(node.right, ast.Tuple) else [node.right]
        mapping = node.right
    elif isinstance(node.func, ast.Attribute) and node.func.attr == "format_map":
        args = []
        mapping = node.args[0] if node.args else None
    else:
        args = node.args
        fields = {kw.arg: kw.value for kw in node.keywords if kw.arg is not None}
    if isinstance(mapping, ast.Dict):
        for key, value in zip(mapping.keys, mapping.values):
            if isinstance(key, ast.Constant) and isinstance(key.value, str):
                fields[key.value] = value
            elif not isinstance(key, ast.Constant):
                # A computed key or ** expansion can replace any earlier value.
                fields.clear()

    resolved: dict[ast.expr, _Strings] = {}

    def parts(template: str) -> Iterator[_Strings]:
        index = 0
        for literal, field in _template_fields(template, isinstance(node, ast.BinOp)):
            if literal:
                yield frozenset({literal})
            if field is None:
                continue
            if not field:
                value = args[index] if index < len(args) else None
                index += 1
            elif field.isdecimal():
                position = int(field)
                value = args[position] if position < len(args) else None
            else:
                value = fields.get(field) if field.isidentifier() else None
            if value is None:
                yield _UNKNOWN
            else:
                if value not in resolved:
                    resolved[value] = _path_literals(value, names)
                yield resolved[value]

    paths = set()
    for template in templates:
        paths.update(_interpolate(parts(template)))
        if len(paths) > 128:
            raise ValueError("too many alternative documentation paths")
    return frozenset(paths)


def _changed_leaf(paths: _Strings, method: str, replacements: _Strings) -> _Strings:
    if len(paths) * len(replacements) > 128:
        raise ValueError("too many alternative documentation paths")
    result = set()
    for value in paths:
        path = PurePosixPath(value)
        for replacement in replacements:
            # An unknown leaf may contain more than one directory component.
            if _DYNAMIC in path.name or _DYNAMIC in replacement:
                result.add(str(path.parent / _DYNAMIC))
            else:
                result.add(str(getattr(path, method)(replacement)))
    return frozenset(result)


def _call_name(node: ast.Call, names: dict[str, _Strings]) -> str | None:
    if isinstance(node.func, ast.Name):
        aliases = names.get("import:" + node.func.id, ())
        return "open" if "open" in aliases else next(iter(aliases), node.func.id)
    if isinstance(node.func, ast.Attribute) and isinstance(node.func.value, ast.Name):
        local = node.func.value.id
        module = next(iter(names.get("module:" + local, ())), local)
        if module == "ast" and node.func.attr == "walk":
            return "ast.walk"
        qualified = module + "." + node.func.attr
        if qualified in _ENUMERATIONS or qualified in _COPIES or qualified in _PROCESSES or qualified in _CHDIRS:
            return qualified
    return getattr(node.func, "attr", None)


_ENUMERATIONS = ("glob", "rglob", "iterdir", "walk", "os.walk", "os.scandir", "os.listdir",
                 "glob.glob", "glob.iglob")
_PRESENCE = ("is_file", "exists", "isfile", "lexists")
_DIRECTORY_PROBES = ("is_dir", "isdir", "exists", "lexists", "stat", "lstat")
_FILE_METADATA = ("is_file", "isfile", "is_symlink", "islink", "getsize", "getmtime", "getctime")
_METADATA = (*_FILE_METADATA, *_DIRECTORY_PROBES)
_COPIES = ("shutil.copyfile", "shutil.copy", "shutil.copy2", "shutil.copytree")
_PROCESSES = ("subprocess.run", "subprocess.Popen", "subprocess.call",
              "subprocess.check_call", "subprocess.check_output")
_CHDIRS = ("os.chdir", "contextlib.chdir")


_SHELLS = ("sh", "bash", "dash", "zsh")
_COMMAND_OPTION = re.compile(r"-[a-zA-Z]*c[a-zA-Z]*")
_PYTHON = re.compile(r"python(?:\d+(?:\.\d+)?)?(?:\.exe)?", re.I)


def _shell_commands(command: str) -> Iterator[str]:
    # Join continuations before shlex drops quoting, but never in a comment
    # or a single-quoted argument (which may itself be another shell's code).
    quote = ""
    word_start = True
    start = i = 0
    parts: list[str] = []
    while i < len(command):
        char = command[i]
        if char == "\\" and quote != "'":
            if command.startswith("\\\n", i):
                parts.append(command[start:i])
                start = i + 2
            else:
                word_start = False
            i += 2
            continue
        if quote:
            if char == quote:
                quote = ""
        elif char in "'\"":
            quote = char
            word_start = False
        elif char in "();&|\n" or (char == "#" and word_start):
            parts.append(command[start:i])
            yield "".join(parts)
            parts.clear()
            if char == "#":
                i = command.find("\n", i)
                if i < 0:
                    return
            start = i + 1
            word_start = True
        else:
            word_start = char in " \t<>"
        i += 1
    parts.append(command[start:])
    yield "".join(parts)


def _shell_words(command: str, *, cmd: bool = False) -> Iterator[str]:
    if cmd:
        words = shlex.shlex(command, posix=True, punctuation_chars=True)
        words.whitespace_split = True
        words.quotes = '"'
        words.escape = "^"
        words.commenters = ""
        yield from words
        return
    # Only a shell's command string is another program. Keep positional
    # arguments, quoted filenames and other tools' arguments intact.
    for part in _shell_commands(command):
        yield from _shell_command_words(part)


def _shell_command_words(part: str) -> Iterator[str]:
    words = shlex.shlex(part, posix=True, punctuation_chars=True)
    words.whitespace_split = True
    words.commenters = ""
    for word in words:
        yield word
        if "=" in word or word in ("!", "if", "then", "elif", "else", "do", "command", "exec", "env", "/usr/bin/env"):
            continue
        yield from _command_arguments(posixpath.basename(word), words)
        break


def _python_arguments(args: Iterator[str]) -> Iterator[tuple[str, bool]]:
    # A script name ends interpreter options. A later -c belongs to the script.
    for option in args:
        yield option, False
        if not option.startswith("-") or option in ("-", "--", "-m"):
            break
        if option in ("-c", "-X", "-W", "--check-hash-based-pycs"):
            value = next(args, None)
            if value is None:
                return
            yield value, option == "-c"
            if option == "-c":
                break
    for arg in args:
        yield arg, False


def _command_arguments(program: str, args: Iterator[str]) -> Iterator[str]:
    if _PYTHON.fullmatch(program):
        for arg, command in _python_arguments(args):
            if command:
                yield from _inline_python_inputs(arg)
            else:
                yield arg
        return
    if program in _SHELLS:
        shell_skip = saw_c = False
        for option in args:
            if shell_skip:
                shell_skip = False
                yield option
                continue
            if option in ("-o", "+o"):
                shell_skip = True
                yield option
                continue
            if option == "--":
                yield option
                if saw_c:
                    yield from _shell_words(next(args, ""))
                break
            if _COMMAND_OPTION.fullmatch(option):
                saw_c = True
                yield option
                continue
            if not option.startswith(("-", "+")) or option == "-":
                if saw_c:
                    yield from _shell_words(option)
                else:
                    yield option
                break
            yield option
    yield from args


def _process_paths(argv: ast.expr, names: dict[str, _Strings], shell: bool) -> _Strings:
    arguments = _path_literals(argv, names)
    # Only a shell interprets whitespace, quotes and redirections. Never
    # execute an argument or split ordinary file names containing spaces.
    shell = shell or (any(posixpath.basename(arg) in _SHELLS for arg in arguments)
                      and any(_COMMAND_OPTION.fullmatch(arg) for arg in arguments))
    def operand(word: str) -> str:
        # --input=path and KEY=path are single tokens; only their value is relative to cwd.
        if "=" in word and (word.startswith("-") or word.partition("=")[0].isidentifier()):
            return word.partition("=")[2]
        return word

    paths = set()
    env_bases: set[str] = set()
    if isinstance(argv, (ast.List, ast.Tuple)) and argv.elts:
        program, *args = argv.elts
        if not shell and "-c" in arguments and (
                ast.unparse(program) == "sys.executable" or
                any(_PYTHON.fullmatch(posixpath.basename(p)) for p in _path_literals(program, names))):
            # Only the command operand is code. Treat subsequent arguments
            # as ordinary files even if they happen to look like Python.
            options = (arg.value if isinstance(arg, ast.Constant) and isinstance(arg.value, str) else ""
                       for arg in args)
            for arg, (_, command) in zip(args, _python_arguments(options)):
                if command:
                    for body in _path_literals(arg, names):
                        paths.update(_inline_python_inputs(body))
                    break
        if any(posixpath.basename(p) == "env" for p in _path_literals(program, names)):
            pending_chdir = False
            for arg in args:
                literals = _path_literals(arg, names)
                if pending_chdir:
                    env_bases.update(literals)
                    pending_chdir = False
                    continue
                if literals <= {"-C", "--chdir"}:
                    pending_chdir = True
                    continue
                for literal in literals:
                    if literal.startswith(("--chdir=", "-C")):
                        env_bases.add(literal.partition("=")[2] if "=" in literal else literal[2:])
    for argument in arguments:
        value = operand(argument)
        # sh -c also accepts positional file arguments. They are already
        # separate argv elements, even when a file name contains spaces.
        if not shell or "docs" not in argument or value.startswith((_CHECKOUT + "/docs/", "docs/", "./docs/", "../docs/")):
            paths.add(value)
            continue
        for word in _shell_words(argument):
            path = operand(word)
            if "docs/" in path and any(char in path for char in "$`*?["):
                raise ValueError("dynamic documentation read in shell command")
            paths.add(path)
    if env_bases:
        paths.update(env_bases)
        paths.update(_combine(frozenset(env_bases), frozenset(paths), "/"))
    return frozenset(paths)


def _path_literals(node: ast.expr, names: dict[str, _Strings], *, enumeration: bool = False) -> _Strings:
    """Possible literal paths at this point; never execute a tool to find them."""
    if isinstance(node, ast.Constant) and isinstance(node.value, str):
        return frozenset({node.value})
    if isinstance(node, ast.Name):
        return names.get(node.id, _UNKNOWN)
    if isinstance(node, ast.Starred):
        return _expanded_parts(node.value, names)
    if isinstance(node, ast.Attribute):
        if node.attr == "parent":
            return frozenset(str(path.parent) if _DYNAMIC not in path.name else str(path)
                             for path in map(PurePosixPath, _path_literals(node.value, names)))
        key = ast.unparse(node)
        # The interpreter path is absolute even when argv was built before
        # the subprocess call. Do not rebase it against the child's cwd.
        if key == "sys.executable" and key not in names:
            return frozenset({"/" + _DYNAMIC})
        return names.get(key, _UNKNOWN)
    if isinstance(node, (ast.Tuple, ast.List, ast.Set)):
        # A spread inside argv supplies separate arguments, not path components.
        return frozenset().union(*(_path_literals(item.value if isinstance(item, ast.Starred) else item, names)
                                   for item in node.elts))
    if isinstance(node, ast.Dict):
        # A mapping can be iterated by key or indexed for a value. Keep
        # both sets of possible inputs, including unpacked dictionaries.
        return frozenset().union(*(_path_literals(item, names)
                                   for item in (*node.keys, *node.values) if item is not None))
    if isinstance(node, ast.Subscript):
        if ("__file__" in names and isinstance(node.value, ast.Attribute) and node.value.attr == "parents"
                and isinstance(node.slice, ast.Constant) and isinstance(node.slice.value, int)):
            index = node.slice.value
            return frozenset(str(path.parents[index]) if _DYNAMIC not in path.parts and 0 <= index < len(path.parents)
                             else _DYNAMIC for path in map(PurePosixPath, _path_literals(node.value.value, names)))
        return _path_literals(node.value, names)
    if isinstance(node, ast.IfExp):
        return _path_literals(node.body, names) | _path_literals(node.orelse, names)
    if isinstance(node, ast.FormattedValue):
        if node.conversion not in (-1, ord("s")) or node.format_spec is not None:
            return _UNKNOWN
        return _path_literals(node.value, names)
    if isinstance(node, ast.JoinedStr):
        return _interpolate(_path_literals(item, names) for item in node.values)
    if isinstance(node, ast.BinOp):
        if isinstance(node.op, (ast.Div, ast.Add)):
            return _combine(_path_literals(node.left, names), _path_literals(node.right, names),
                            "/" if isinstance(node.op, ast.Div) else "")
        if isinstance(node.op, ast.Mod):
            return _formatted_paths(_path_literals(node.left, names), node, names)
    if isinstance(node, ast.Call):
        name = _call_name(node, names)
        # check.sh starts both registered suites in the checkout root.
        if not node.args and name in ("cwd", "getcwd"):
            return names.get(_CWD_KEY, _CHECKOUT_CWD)
        if not node.args and name in ("Path", "PurePath", "PurePosixPath"):
            return frozenset({"."})
        if (name in ("mkdtemp", "gettempdir") and isinstance(node.func, ast.Attribute)
                and isinstance(node.func.value, ast.Name) and node.func.value.id == "tempfile"
                and not node.args and not node.keywords):
            return frozenset({"<temporary>"})
        if isinstance(node.func, ast.Attribute) and name in ("get", "keys", "values", "items"):
            values = _path_literals(node.func.value, names)
            if name == "get" and len(node.args) > 1:
                values |= _path_literals(node.args[1], names)
            return values
        if isinstance(node.func, ast.Attribute) and name in ("resolve", "absolute"):
            return _absolute_paths(_with_cwd(_path_literals(node.func.value, names), names))
        if (isinstance(node.func, ast.Attribute) and not node.args and not node.keywords
                and name in ("expanduser", "as_posix", "__fspath__", "__str__", "encode", "decode")):
            return _path_literals(node.func.value, names)
        if (isinstance(node.func, ast.Attribute) and name == "relative_to" and len(node.args) == 1
                and _path_literals(node.args[0], names) in ({"."}, {_CHECKOUT})):
            return frozenset(path.removeprefix(_CHECKOUT + "/") for path in _path_literals(node.func.value, names))
        if isinstance(node.func, ast.Attribute) and name in ("with_name", "with_suffix", "with_stem"):
            argument = node.args[0] if node.args else next(
                (kw.value for kw in node.keywords if kw.arg == name.removeprefix("with_")), None)
            paths = _path_literals(node.func.value, names)
            return _changed_leaf(paths, name, _path_literals(argument, names) if argument else _UNKNOWN)
        if isinstance(node.func, ast.Attribute) and name in ("format", "format_map"):
            return _formatted_paths(_path_literals(node.func.value, names), node, names)
        if name in _ENUMERATIONS and (isinstance(node.func, ast.Attribute) or "." in name):
            # Never expand a checkout glob: the diff can include deleted files.
            keywords = {kw.arg: kw.value for kw in node.keywords}
            if name.startswith("os."):
                root = node.args[0] if node.args else keywords.get("top" if name == "os.walk" else "path")
            elif name.startswith("glob."):
                # glob searches root_dir but yields paths relative to it.
                root = keywords.get("root_dir") if enumeration else None
            else:
                root = node.func.value
            roots = _path_literals(root, names) if root else frozenset({"."})
            if name in ("glob", "rglob", "glob.glob", "glob.iglob"):
                pattern = node.args[0] if node.args else keywords.get(
                    "pathname" if name.startswith("glob.") else "pattern")
                patterns = _path_literals(pattern, names) if pattern else _UNKNOWN
                # A recursive search anchored at docs can match a schema
                # directory anywhere, not only the always-native docs/schema.
                # Keep the last component of directory-only patterns: normpath
                # would erase the slash in schema/ before we split off the leaf.
                directories = frozenset(posixpath.normpath(p.rpartition("/")[0]).removeprefix("**/")
                                        for p in patterns)
                paths = _combine(roots, directories, "/")
                if name == "rglob" or any(posixpath.normpath(p).startswith("**/") for p in patterns):
                    paths |= roots
                    if any(p.startswith("docs/") for p in directories):
                        paths |= _combine(roots, frozenset({"docs"}), "/")
                roots = paths
            return _combine(roots, _UNKNOWN, "/")
        if name in ("abspath", "realpath", "normpath", "fspath", "fsencode", "fsdecode", "expanduser"):
            # Keep checkout-relative provenance; resolving against the classifier's
            # own cwd would also lose deleted inputs.
            path = node.args[0] if node.args else next(
                (kw.value for kw in node.keywords if kw.arg in ("path", "filename")), None)
            if path is not None:
                paths = _path_literals(path, names)
                if name in ("abspath", "realpath"):
                    return _absolute_paths(_with_cwd(paths, names))
                return paths
        if isinstance(node.func, ast.Name) and name in ("str", "sorted", "list", "tuple", "set") and node.args:
            return _path_literals(node.args[0], names)
        # At the call site record the input path. Its contents or returned
        # stream are not that path when used in a later expression.
        if not enumeration and name in ("read_text", "read_bytes", "open"):
            return _UNKNOWN
        if isinstance(node.func, ast.Attribute) and name in ("read_text", "read_bytes", "open"):
            receiver = _path_literals(node.func.value, names)
            if receiver != _UNKNOWN or name != "open":
                return receiver
        if name == "open":
            if node.args:
                return _path_literals(node.args[0], names)
            for keyword in node.keywords:
                if keyword.arg == "file":
                    return _path_literals(keyword.value, names)
        if (key := f"{name}:{node.lineno}:{node.col_offset}") in names:
            return names[key]
        if name == "join" and isinstance(node.func, ast.Attribute) and len(node.args) == 1:
            # str.join takes one sequence, unlike os.path.join's positional parts.
            separators = _path_literals(node.func.value, names)
            if separators == {"/"}:
                return _expanded_parts(node.args[0], names)
            parts = node.args[0]
            if (separators != _UNKNOWN and len(separators) == 1
                    and isinstance(parts, (ast.Tuple, ast.List)) and parts.elts):
                return _joined_parts(parts.elts, names, next(iter(separators)))
        if name in ("Path", "PurePath", "PurePosixPath", "joinpath", "join"):
            args = node.args
            if isinstance(node.func, ast.Attribute) and name == "joinpath":
                args = [node.func.value, *args]
            if args:
                return _joined_parts(args, names)
    return _UNKNOWN


class _DocumentPaths(ast.NodeVisitor):
    """Follow directory constants and local aliases without executing a tool."""

    def __init__(self, sources: dict[str, str], module: str, exports: dict[str, dict[str, _Strings]],
                 modules: dict[str, _DocumentPaths] | None = None, *,
                 checkout: dict[str, Path] | None = None) -> None:
        self.sources = sources
        self.exports = exports
        self.modules = modules if modules is not None else {}
        self.module = module
        self.imports: dict[str, set[str]] = {}
        self.path_calls: set[ast.Call] = set()
        # A branch or loop that never changes cwd still reads from the checkout.
        self.names: dict[str, _Strings] = {_CWD_KEY: _CHECKOUT_CWD}
        self.checkout = checkout
        if checkout is not None:
            self.names["__file__"] = frozenset({_CHECKOUT + "/" + checkout[module].as_posix()})
        self.paths: set[str] = set()
        self.file_targets: tuple[str, ...] = ()
        self.module_scope = True
        self.functions: dict[str, ast.FunctionDef | ast.AsyncFunctionDef] = {}
        self.calls: dict[tuple[ast.AST, tuple, int], _Strings] = {}
        self.returned: _Strings = frozenset()
        self.global_revision = 0
        self.active_functions: set[ast.AST] = set()
        self.starred: set[str] = set()
        self.row_targets: dict[str, set[tuple[ast.expr, str]]] = {}
        self.rows_visited = 0

    def _prepare(self, node: ast.Module) -> None:
        # Functions resolve globals when called, not when defined.
        assignments: dict[str, list[ast.expr]] = {}
        pending = []
        for item in ast.walk(node):
            if isinstance(item, ast.Starred) and isinstance(item.value, ast.Name):
                self.starred.add(item.value.id)
            if isinstance(item, (ast.For, ast.comprehension)) and isinstance(item.target, (ast.Tuple, ast.List)):
                pending.append((item.target, item.iter, ""))
            if isinstance(item, (ast.Assign, ast.AnnAssign)) and item.value is not None:
                for target in item.targets if isinstance(item, ast.Assign) else [item.target]:
                    if isinstance(target, ast.Name):
                        assignments.setdefault(target.id, []).append(item.value)
        # Carry the consumer's unpacking pattern through aliases and **mapping.
        while pending:
            target, source, view = pending.pop()
            rows, view = self._row_source(source, view)
            if isinstance(rows, ast.Name):
                targets = self.row_targets.setdefault(rows.id, set())
                if (target, view) not in targets:
                    targets.add((target, view))
                    pending.extend((target, value, view) for value in assignments.get(rows.id, ()))
            elif isinstance(rows, ast.Dict):
                pending.extend((target, value, view) for key, value in zip(rows.keys, rows.values) if key is None)
        self.functions = {statement.name: statement for statement in node.body
                          if isinstance(statement, (ast.FunctionDef, ast.AsyncFunctionDef))}
        self.module_functions = self.functions
        root = "scripts" if self.checkout is None else "tests.showcase_contract"
        package = ".".join((root, *self.module.split(".")[:-1]))
        if self.module + ".__init__" in self.sources:
            package += "." + self.module.rpartition(".")[2]
        # A helper resolves globals in its defining module, not in the caller.
        if self.checkout is not None:
            self.file_targets = _declared_paths(node, "DOC_FILE_TARGETS")
        self.names.update(_imported_paths(node, package, self.exports))
        for local, source in _imports(node, package):
            if source in ("os", "glob", "ast", "io", "builtins", "shutil", "subprocess", "contextlib"):
                self.names["module:" + local] = frozenset({source})
            elif source.startswith("os.") and source.rpartition(".")[2] in _METADATA:
                self.names["import:" + local] = frozenset({source.rpartition(".")[2]})
            elif source in _CHDIRS or source in _COPIES or source in _PROCESSES or source in _ENUMERATIONS and "." in source:
                self.names["import:" + local] = frozenset({source})
            if source in self.sources or source.rpartition(".")[0] in self.sources:
                self.imports.setdefault(local, set()).add(source)
        for statement in node.body:
            if isinstance(statement, (ast.Assign, ast.AnnAssign, ast.ImportFrom)) or (
                    isinstance(statement, ast.If) and self.module not in self.modules):
                self.visit(statement)

    def visit_Module(self, node: ast.Module) -> None:
        self._prepare(node)
        if self.checkout is None:
            self.generic_visit(node)
            return
        # A bound reader captures the current path. Tests themselves run only
        # after the module has finished assigning its globals.
        definitions = (ast.FunctionDef, ast.AsyncFunctionDef, ast.ClassDef)
        for statement in node.body:
            if not isinstance(statement, definitions):
                self.visit(statement)
        for statement in node.body:
            if isinstance(statement, definitions):
                self.visit(statement)

    def _helpers(self, name: str, seen: set[tuple[str, str]]) -> Iterator[
            tuple[_DocumentPaths, ast.FunctionDef | ast.AsyncFunctionDef]]:
        if (self.module, name) in seen:
            return
        seen.add((self.module, name))
        if name in self.functions:
            yield self, self.functions[name]
        local, _, attr = name.rpartition(".")
        for source in self.imports.get(local or name, ()):
            module, _, key = (source + "." + attr if local else source).rpartition(".")
            if module not in self.sources:
                continue
            if module not in self.modules:
                tree = _script_tree(self.sources[module], module)
                if any(isinstance(item, ast.ClassDef) and item.name == key for item in tree.body):
                    continue
                helper = self.modules[module] = _DocumentPaths(
                    self.sources, module, self.exports, self.modules, checkout=self.checkout)
                helper._prepare(tree)
            yield from self.modules[module]._helpers(key, seen)

    @staticmethod
    def _merge(target: dict[str, _Strings], alternative: dict[str, _Strings]) -> None:
        for key in target.keys() | alternative.keys():
            target[key] = target.get(key, _UNKNOWN) | alternative.get(key, _UNKNOWN)

    def _branches(self, arms: list[list[ast.AST]]) -> None:
        incoming = self.names.copy()
        for statement in arms[0]:
            self.visit(statement)
        merged = self.names
        for arm in arms[1:]:
            self.names = incoming.copy()
            for statement in arm:
                self.visit(statement)
            self._merge(merged, self.names)
        self.names = merged

    def visit_If(self, node: ast.If) -> None:
        self.visit(node.test)
        self._branches([node.body, node.orelse])

    def visit_Match(self, node: ast.Match) -> None:
        self.visit(node.subject)
        incoming = self.names
        merged = incoming.copy()
        for case in node.cases:
            self.names = incoming.copy()
            self.names.update(self._bindings(case.pattern, node.subject))
            if self.module_scope:
                self.global_revision += 1
            self.visit(case)
            self._merge(merged, self.names)
        # A non-exhaustive match can also retain the incoming bindings.
        self.names = merged

    def _bindings(self, target: ast.AST, value: ast.expr) -> dict[str, _Strings]:
        """Keep unpacked positions separate: a sibling may only be a label."""
        updates: dict[str, _Strings] = {}

        def bind(pattern: ast.AST, item: ast.expr) -> None:
            if isinstance(item, ast.IfExp):
                bind(pattern, item.body)
                bind(pattern, item.orelse)
                return
            if isinstance(pattern, ast.Attribute):
                key = ast.unparse(pattern)
                updates[key] = updates.get(key, frozenset()) | _path_literals(item, self.names)
                return
            if isinstance(pattern, (ast.Name, ast.MatchAs, ast.MatchStar)):
                name = pattern.id if isinstance(pattern, ast.Name) else pattern.name
                if name:
                    updates[name] = updates.get(name, frozenset()) | _path_literals(item, self.names)
                    # A bound method captures its receiver now, but only a call reads it.
                    for prefix, methods in (("bound-read:", ("read_text", "read_bytes", *_FILE_METADATA)),
                                            ("bound-dir:", _DIRECTORY_PROBES),
                                            ("bound-open:", ("open",))):
                        key = prefix + name
                        if key in self.names:
                            updates.setdefault(key, frozenset())
                        if isinstance(item, ast.Attribute) and item.attr in methods:
                            paths = _path_literals(item.value, self.names)
                        elif isinstance(item, ast.Name) and prefix + item.id in self.names:
                            paths = self.names[prefix + item.id]
                        else:
                            continue
                        updates[key] = updates.get(key, frozenset()) | paths
                    if (isinstance(item, ast.Name) and (
                            item.id == "open" or "open" in self.names.get("import:" + item.id, ()))
                            or isinstance(item, ast.Attribute) and item.attr == "open"
                            and isinstance(item.value, ast.Name)
                            and self.names.get("module:" + item.value.id, frozenset()) & {"io", "builtins"}):
                        updates["import:" + name] = frozenset({"open"})
                    if name in self.starred or any("docs" in part.split("/") for part in updates[name]):
                        updates["*" + name] = updates.get("*" + name, frozenset()) | _expanded_parts(item, self.names)
                if isinstance(pattern, ast.MatchAs) and pattern.pattern:
                    bind(pattern.pattern, item)
            elif isinstance(pattern, ast.Starred):
                bind(pattern.value, item)
            elif isinstance(pattern, ast.MatchOr):
                for arm in pattern.patterns:
                    bind(arm, item)
            elif isinstance(pattern, ast.MatchMapping) and isinstance(item, ast.Dict):
                for key, child in zip(pattern.keys, pattern.patterns):
                    for field, val in zip(item.keys, item.values):
                        if field is None or not isinstance(field, ast.Constant) or (
                                isinstance(key, ast.Constant) and field.value == key.value):
                            bind(child, val)
                if pattern.rest:
                    updates[pattern.rest] = _path_literals(item, self.names)
            elif isinstance(pattern, (ast.Tuple, ast.List, ast.MatchSequence)) and isinstance(
                    item, (ast.Tuple, ast.List)):
                parts = pattern.patterns if isinstance(pattern, ast.MatchSequence) else pattern.elts
                index = 0
                for part in parts:
                    if isinstance(part, (ast.Starred, ast.MatchStar)):
                        end = index + len(item.elts) - len(parts) + 1
                        bind(part, ast.List(elts=item.elts[index:end]))
                        index = end
                    elif index < len(item.elts):
                        bind(part, item.elts[index])
                        index += 1
            elif isinstance(pattern, ast.pattern):
                for child in ast.iter_child_nodes(pattern):
                    if isinstance(child, ast.pattern):
                        bind(child, item)

        bind(target, value)
        return updates

    @staticmethod
    def _row_source(iterable: ast.expr, view: str) -> tuple[ast.expr, str]:
        while (isinstance(iterable, ast.Call) and isinstance(iterable.func, ast.Name)
               and iterable.func.id in ("sorted", "list", "tuple") and iterable.args):
            iterable = iterable.args[0]
        if (isinstance(iterable, ast.Call) and isinstance(iterable.func, ast.Attribute)
                and iterable.func.attr in ("items", "keys", "values")):
            return iterable.func.value, iterable.func.attr
        return iterable, view

    def _iteration(self, target: ast.expr, iterable: ast.expr, view: str = "") -> list[dict[str, _Strings]]:
        if isinstance(target, ast.Name):
            return [{target.id: _path_literals(iterable, self.names)}]
        iterable, view = self._row_source(iterable, view)
        if (isinstance(iterable, ast.Call) and _call_name(iterable, self.names) in ("walk", "os.walk")
                and isinstance(target, (ast.Tuple, ast.List)) and target.elts):
            # Only the first column of walk is a rooted path. The two lists
            # contain bare names, not paths relative to the repository.
            return [self._bindings(target.elts[0], iterable)]
        if isinstance(iterable, ast.Name):
            prefix = f"row:{iterable.id}:{view}:{target.lineno}:{target.col_offset}:"
            rows: dict[str, dict[str, _Strings]] = {}
            for key, values in self.names.items():
                if key.startswith(prefix):
                    index, _, name = key[len(prefix):].partition(":")
                    rows.setdefault(index, {})[name] = values
            return list(rows.values())
        if isinstance(iterable, ast.Dict):
            if not any("docs" in value.split("/") for value in _path_literals(iterable, self.names)):
                return []
            # Preserve dictionary order and last-write wins across ** expansions.
            # An empty name carries the literal key through named row tables;
            # ambiguous keys must not hide another possible input.
            entries = {}
            for key, value in zip(iterable.keys, iterable.values):
                if key is None:
                    rows = self._iteration(target, value, view)
                else:
                    row = value if view == "values" else key
                    if view == "items":
                        row = ast.Tuple(elts=[key, value])
                    bindings = self._bindings(target, row)
                    if isinstance(key, ast.Constant) and isinstance(key.value, str):
                        bindings[""] = frozenset({key.value})
                    rows = [bindings]
                for bindings in rows:
                    keys = bindings.get("", _UNKNOWN)
                    slot = next(iter(keys)) if len(keys) == 1 and _DYNAMIC not in keys else len(entries)
                    entries[slot] = bindings
            return list(entries.values())
        if isinstance(iterable, (ast.Tuple, ast.List, ast.Set)):
            # Keep all rows of a path table together, without inventing
            # paths by crossing the directory of one row with another leaf.
            if any("docs" in value.split("/") for value in _path_literals(iterable, self.names)):
                return [self._bindings(target, row) for row in iterable.elts]
        return []

    def visit_Try(self, node: ast.Try | ast.TryStar) -> None:
        # A handler may see any prefix of the try body, but never its else.
        exceptional = self.names.copy()
        for statement in node.body:
            self.visit(statement)
            self._merge(exceptional, self.names)
        for statement in node.orelse:
            self.visit(statement)
        if node.handlers:
            success, self.names = self.names, exceptional
            self._branches([[handler] for handler in node.handlers])
            self._merge(self.names, success)
        for statement in node.finalbody:
            self.visit(statement)

    visit_TryStar = visit_Try

    def visit_ClassDef(self, node: ast.ClassDef) -> None:
        # A method sees the finished class namespace, including constants
        # declared below it. Class locals must not leak into the next test.
        outer, functions = self.names, self.functions
        self.names = outer.copy()
        self.functions = functions.copy()
        for method in node.body:
            if isinstance(method, (ast.FunctionDef, ast.AsyncFunctionDef)):
                for prefix in ("self", "cls", node.name):
                    self.functions[f"{prefix}.{method.name}"] = method
        for statement in node.body:
            if isinstance(statement, (ast.Assign, ast.AnnAssign, ast.If)):
                self.visit(statement)
        for key, values in tuple(self.names.items()):
            if key.isidentifier() and values != outer.get(key):
                for prefix in ("self", "cls", node.name):
                    self.names[f"{prefix}.{key}"] = values
        # Test methods see completed setup, regardless of their order in the file.
        for method in ("setUpClass", "setUp", "asyncSetUp"):
            if setup := self.functions.get(f"{node.name}.{method}"):
                self._visit_function(setup, {}, setup_class=node.name)
        self.generic_visit(node)
        for key, values in self.names.items():
            if key.startswith(node.name + "."):
                outer[key] = values
        self.names, self.functions = outer, functions

    def visit_Return(self, node: ast.Return) -> None:
        if node.value is not None:
            self.visit(node.value)
            # Multi-line generated source is not a repository path.
            self.returned |= frozenset(_DYNAMIC if "\n" in value else value
                                       for value in _path_literals(node.value, self.names))

    def _visit_function(self, node: ast.FunctionDef | ast.AsyncFunctionDef,
                        passed: dict[str, _Strings], *, setup_class: str = "") -> _Strings:
        # A zero-argument helper can still read a different global on each
        # invocation, for example when called from a module-level loop.
        call = (node, tuple(sorted(passed.items())), self.global_revision)
        if node in self.active_functions:
            return _UNKNOWN
        if call in self.calls:
            return self.calls[call]
        if len(self.calls) >= 4096:
            raise ValueError("too many documentation call contexts")
        outer, module_scope = self.names, self.module_scope
        previous, self.returned = self.returned, frozenset()
        self.names = outer.copy()
        self.module_scope = False
        positional = (*node.args.posonlyargs, *node.args.args)
        first_default = len(positional) - len(node.args.defaults)
        for index, arg in enumerate(positional):
            default = (_path_literals(node.args.defaults[index - first_default], self.names)
                       if index >= first_default else _UNKNOWN)
            self.names[arg.arg] = passed.get(arg.arg, default)
        for arg, default in zip(node.args.kwonlyargs, node.args.kw_defaults):
            self.names[arg.arg] = passed.get(
                arg.arg, _UNKNOWN if default is None else _path_literals(default, self.names))
        if node.args.vararg:
            name = node.args.vararg.arg
            self.names[name] = _UNKNOWN
            self.names["*" + name] = passed.get("*" + name, _UNKNOWN)
        if node.args.kwarg:
            self.names[node.args.kwarg.arg] = _UNKNOWN
        functions = self.functions
        self.active_functions.add(node)
        for statement in node.body:
            if isinstance(statement, (ast.FunctionDef, ast.AsyncFunctionDef)):
                if self.functions is functions:
                    self.functions = functions.copy()
                self.functions[statement.name] = statement
            self.visit(statement)
        self.active_functions.remove(node)
        self.functions = functions
        if setup_class and positional:
            receiver = positional[0].arg + "."
            targets = ("self", "cls", setup_class) if node.name == "setUpClass" else ("self",)
            for key, values in self.names.items():
                if key.startswith(receiver):
                    for target in targets:
                        outer[target + "." + key[len(receiver):]] = values
        self.names, self.module_scope = outer, module_scope
        self.calls[call], self.returned = self.returned or _UNKNOWN, previous
        return self.calls[call]

    def visit_FunctionDef(self, node: ast.FunctionDef | ast.AsyncFunctionDef) -> None:
        # Defaults and decorators run in the defining scope, even when the
        # function is never called. Call-site analysis covers the body only.
        for child in ast.iter_child_nodes(node):
            if not isinstance(child, ast.stmt):
                self.visit(child)
        returned = self._visit_function(node, {})
        if self.module_scope and any("docs" in value.split("/") for value in returned):
            self.names[node.name + "()"] = returned

    visit_AsyncFunctionDef = visit_FunctionDef

    def visit_Assign(self, node: ast.Assign | ast.AnnAssign) -> None:
        if node.value is None:
            return
        self.generic_visit(node)
        targets = [node.target] if isinstance(node, ast.AnnAssign) else node.targets
        # Unpacking evaluates all right-hand sides before rebinding aliases.
        updates = {}
        for target in targets:
            updates.update(self._bindings(target, node.value))
            if isinstance(target, ast.Name):
                for row, view in self.row_targets.get(target.id, ()):
                    prefix = f"row:{target.id}:{view}:{row.lineno}:{row.col_offset}:"
                    for i, bindings in enumerate(self._iteration(row, node.value, view)):
                        updates.update((f"{prefix}{i}:{k}", v) for k, v in bindings.items())
        for key, values in updates.items():
            # A function can be invoked on either side of a global rebinding.
            if (self.module_scope and self.checkout is None and key in self.names
                    and not key.startswith(("bound-read:", "bound-open:"))):
                values |= self.names[key]
            if self.module_scope and self.names.get(key) != values:
                self.global_revision += 1
            self.names[key] = values

    visit_AnnAssign = visit_Assign

    def visit_AugAssign(self, node: ast.AugAssign) -> None:
        # Keep path updates, not unbounded accumulation of unrelated text
        # in report builders and loops.
        self.generic_visit(node)
        if not isinstance(node.target, ast.Name) or not isinstance(node.op, (ast.Div, ast.Add)):
            return
        left = _path_literals(node.target, self.names)
        right = _path_literals(node.value, self.names)
        if not any("docs" in value.split("/") for value in left | right):
            return
        if isinstance(node.value, (ast.List, ast.Tuple)):
            values = left | right
        else:
            values = _combine(left, right, "/" if isinstance(node.op, ast.Div) else "")
        self.names[node.target.id] = values
        if self.module_scope:
            self.global_revision += 1

    def visit_withitem(self, node: ast.withitem) -> None:
        self.generic_visit(node)
        # A temporary fixture tree is not the repository, even when it mirrors docs/.
        if (isinstance(node.optional_vars, ast.Name) and isinstance(node.context_expr, ast.Call)
                and _call_name(node.context_expr, self.names) == "TemporaryDirectory"):
            self.names[node.optional_vars.id] = frozenset({"<temporary>"})

    def visit_With(self, node: ast.With) -> None:
        previous = self.names[_CWD_KEY]
        self.generic_visit(node)
        if any(isinstance(item.context_expr, ast.Call)
               and _call_name(item.context_expr, self.names) == "contextlib.chdir"
               for item in node.items):
            self.names[_CWD_KEY] = previous

    visit_AsyncWith = visit_With

    def visit_ImportFrom(self, node: ast.ImportFrom) -> None:
        if node.module in ("pathlib", "os", "os.path", "builtins", "io", "contextlib"):
            for item in node.names:
                qualified = f"{node.module}.{item.name}"
                if qualified in _CHDIRS:
                    self.names["import:" + (item.asname or item.name)] = frozenset({qualified})
                elif item.asname and qualified not in _ENUMERATIONS:
                    self.names["import:" + item.asname] = frozenset({item.name})

    def _visit_loop(self, node: ast.For | ast.While) -> None:
        # Join back-edge values before revisiting reads. A loop may run
        # zero times, so its incoming bindings must also survive the loop.
        for _ in range(16):
            incoming = self.names.copy()
            if isinstance(node, ast.While):
                self.visit(node.test)
            for statement in node.body:
                self.visit(statement)
            for key, values in incoming.items():
                self.names[key] = self.names.get(key, _UNKNOWN) | values
            if self.names == incoming:
                break
        else:
            raise ValueError(f"loop bindings did not converge on line {node.lineno}")
        for statement in node.orelse:
            self.visit(statement)

    visit_While = _visit_loop

    def _visit_rows(self, target: ast.expr, iterable: ast.expr) -> list[dict[str, _Strings]]:
        rows = self._iteration(target, iterable)
        for row in rows:
            row.pop("", None)
        # Nested literal tables can multiply the work of a static scan.
        if len(rows) > 1:
            self.rows_visited += len(rows)
            if self.rows_visited > 4096:
                raise ValueError("too many documentation loop alternatives")
        return rows or [{}]

    def visit_For(self, node: ast.For) -> None:
        self.visit(node.iter)
        rows = self._visit_rows(node.target, node.iter)
        # A break can leave any row in scope for a read after the loop.
        # Keep those alternatives separate until the body has been checked.
        early_exit = len(rows) > 1 and any(isinstance(n, ast.Break) for n in ast.walk(node))
        incoming = self.names.copy()
        for bindings in rows:
            if self.module_scope and bindings:
                self.global_revision += 1
            self.names.update(bindings)
            self._visit_loop(node)
            if early_exit:
                if isinstance(node.body[0], ast.Break):
                    break
                for key, values in self.names.items():
                    incoming[key] = incoming.get(key, frozenset()) | values
        for key, values in incoming.items():
            self.names[key] = self.names.get(key, _UNKNOWN) | values

    def visit_ListComp(self, node: ast.ListComp | ast.SetComp | ast.GeneratorExp | ast.DictComp) -> None:
        def visit_generator(index: int) -> None:
            if index == len(node.generators):
                if isinstance(node, ast.DictComp):
                    self.visit(node.key)
                    self.visit(node.value)
                else:
                    self.visit(node.elt)
                return
            generator = node.generators[index]
            self.visit(generator.iter)
            outer = self.names
            for bindings in self._visit_rows(generator.target, generator.iter):
                self.names = outer | bindings
                for condition in generator.ifs:
                    self.visit(condition)
                visit_generator(index + 1)
            self.names = outer

        visit_generator(0)

    visit_SetComp = visit_GeneratorExp = visit_DictComp = visit_ListComp

    def _checkout_read(self, node: ast.Call | ast.BinOp) -> bool:
        if not isinstance(node, ast.Call):
            return False
        name = _call_name(node, self.names)
        if name != "open":
            return name in _ENUMERATIONS or name in ("read_text", "read_bytes")
        # Path.open takes mode first; open and io.open take the file first.
        method = isinstance(node.func, ast.Attribute) and _path_literals(node.func.value, self.names) != _UNKNOWN
        return self._open_reads(node, 0 if method else 1)

    def _open_reads(self, node: ast.Call, index: int) -> bool:
        mode = node.args[index] if len(node.args) > index else next(
            (kw.value for kw in node.keywords if kw.arg == "mode"), None)
        return mode is None or any(not value.startswith(("w", "a", "x")) or "+" in value
                                   for value in _path_literals(mode, self.names))

    def visit_Call(self, node: ast.Call | ast.BinOp) -> None:
        if (isinstance(node, ast.Call) and isinstance(node.func, ast.Attribute)
                and node.func.attr in ("write_bytes", "write_text") and isinstance(node.func.value, ast.BinOp)):
            # The destination of a fixture write is not an input. Still visit
            # its operands and the content, which can themselves read files.
            self.generic_visit(node.func.value)
            for arg in (*node.args, *node.keywords):
                self.visit(arg)
            return
        # Resolve nested helper calls before inspecting the enclosing read.
        if isinstance(node, ast.Call) and _call_name(node, self.names) in ("open", "read_text", "read_bytes"):
            self.path_calls.update(child for child in ast.walk(node) if isinstance(child, ast.Call))
        self.generic_visit(node)
        if isinstance(node, ast.Call):
            name = None
            if isinstance(node.func, ast.Name):
                name = node.func.id
            elif isinstance(node.func, ast.Attribute):
                receiver = node.func.value
                if isinstance(receiver, (ast.Name, ast.Attribute)):
                    local = receiver.id if isinstance(receiver, ast.Name) else ast.unparse(receiver)
                    qualified = local + "." + node.func.attr
                    if local in self.imports or qualified in self.functions:
                        name = qualified
            if name and name not in self.module_functions and (
                    name in self.functions or (name.rpartition(".")[0] or name) in self.imports):
                # Specialize nested, bound and imported helpers at document-bearing
                # calls and reads, not for arbitrary combinations of fixture text.
                args = (*node.args, *(keyword.value for keyword in node.keywords))
                if name + "()" not in self.names and node not in self.path_calls and not any(
                        ("docs" in value.split("/") or self.checkout is not None and value in (".", _CHECKOUT))
                        and "\n" not in value
                        for arg in args for value in _path_literals(arg, self.names)):
                    name = None
            if name and (name in self.functions or (name.rpartition(".")[0] or name) in self.imports):
                returned: _Strings = frozenset()
                for owner, function in self._helpers(name, set()):
                    positional = (*function.args.posonlyargs, *function.args.args)
                    if name in self.functions and "." in name:
                        decorators = {d.id for d in function.decorator_list if isinstance(d, ast.Name)}
                        if "classmethod" in decorators or (
                                name.startswith(("self.", "cls.")) and "staticmethod" not in decorators):
                            positional = positional[1:]
                    passed = {arg.arg: _path_literals(value, self.names)
                              for arg, value in zip(positional, node.args)}
                    if function.args.vararg and function.args.vararg.arg in owner.starred:
                        # Path(*parts) expands only the arguments after fixed parameters.
                        parts = node.args[len(positional):]
                        passed["*" + function.args.vararg.arg] = (
                            _joined_parts(parts, self.names) if parts else frozenset({"."}))
                    passed.update({keyword.arg: _path_literals(keyword.value, self.names)
                                   for keyword in node.keywords if keyword.arg is not None})
                    returned |= owner._visit_function(function, passed)
                    if owner is not self:
                        self.paths.update(owner.paths)
                if returned:
                    self.names[f"{_call_name(node, self.names)}:{node.lineno}:{node.col_offset}"] = returned
            if (mover := _call_name(node, self.names)) in _CHDIRS:
                operand = node.args[0] if node.args else next(
                    (kw.value for kw in node.keywords if kw.arg in ("path", "target")), None)
                if operand is not None:
                    targets = _path_literals(operand, self.names)
                    self._record_paths(node, targets, mover)
                    self.names[_CWD_KEY] = _absolute_paths(_with_cwd(targets, self.names))
                return
            if (process := _call_name(node, self.names)) in _PROCESSES:
                # A tool may read any file argument, even if it no longer exists.
                # Its environment and the strings printed by the test are not argv.
                keywords = {kw.arg: kw.value for kw in node.keywords}
                argv = node.args[0] if node.args else keywords.get("args")
                if argv is not None:
                    shell = keywords.get("shell")
                    paths = _process_paths(argv, self.names, shell is not None and not (
                        isinstance(shell, ast.Constant) and not shell.value))
                    if "cwd" in keywords:
                        base = _path_literals(keywords["cwd"], self.names)
                        # A child can enumerate its cwd or read relative names not present in argv.
                        self._record_paths(node, base, process)
                        paths = _combine(base, paths, "/")
                    self._record_paths(node, paths, process)
                return
            # A presence assertion may be the only consumer: stat calls don't
            # raise Python's open audit event, and the file may already be gone.
            if (probe := _call_name(node, self.names)) in _METADATA:
                operand = node.args[0] if node.args else next(
                    (kw.value for kw in node.keywords if kw.arg in ("path", "filename")), None)
                if operand is None and isinstance(node.func, ast.Attribute):
                    operand = node.func.value
                if operand is not None:
                    paths = _path_literals(operand, self.names)
                    self._record_paths(node, paths, probe)
                return
            if (copier := _call_name(node, self.names)) in _COPIES:
                source = node.args[0] if node.args else next(
                    (kw.value for kw in node.keywords if kw.arg == "src"), None)
                if source is not None:
                    self._record_paths(node, _path_literals(source, self.names), copier)
                return
            if isinstance(node.func, ast.Name):
                if paths := self.names.get("bound-read:" + node.func.id):
                    self._record_paths(node, paths, "read_text")
                if paths := self.names.get("bound-dir:" + node.func.id):
                    self._record_paths(node, paths, "is_dir")
                if paths := self.names.get("bound-open:" + node.func.id):
                    if self.checkout is None or self._open_reads(node, 0):
                        self._record_paths(node, paths, "open")
            # Like f-strings, formatting alone can just build a message.
            if isinstance(node.func, ast.Attribute) and node.func.attr in ("format", "format_map"):
                return
        # Showcase tests also construct fake publications and navigation links.
        # Only reads with a known checkout root are evidence of a gate input.
        if self.checkout is not None and not self._checkout_read(node):
            return
        self._record_paths(node, _path_literals(node, self.names, enumeration=True))

    def _record_paths(self, node: ast.Call | ast.BinOp, paths: _Strings, name: str | None = None) -> None:
        tree = name == "shutil.copytree"
        # Git reports the child, not the directory, when its last file is removed.
        subtree = name in _PROCESSES or name in _DIRECTORY_PROBES or name in _CHDIRS
        paths = _with_cwd(paths, self.names)
        for value in paths:
            if "docs/" not in value and not tree and not (subtree and "docs" in value.split("/")):
                continue
            if name in _METADATA and value.startswith((_DYNAMIC, "<temporary>")):
                continue
            if self.checkout is None:
                # For gate scripts the repository root itself need not be a constant.
                value = value.removeprefix(_DYNAMIC + "/")
            elif value.startswith((_DYNAMIC, "<temporary>")):
                continue
            path = posixpath.normpath(value).removeprefix(_CHECKOUT + "/")
            if path.startswith("docs/") or (tree or subtree) and path == "docs":
                # A declared navigation destination routes on removal only.
                # Reading its content or metadata still requires the full gate.
                if name in _PRESENCE and path in self.file_targets:
                    continue
                if _DYNAMIC not in path:
                    if not tree and path != "docs":
                        self.paths.add(path)
                    if tree or subtree:
                        self.paths.add(path + "/")
                elif isinstance(node, ast.Call):
                    # Even a nonempty DOC_INPUTS in this tool says nothing
                    # about the values substituted into an unrelated read.
                    name = name or _call_name(node, self.names)
                    # Installing the Linux read monitor enumerates directories,
                    # not the contents the monitored tests actually consume.
                    if (self.module == "check_test_suite" and self.functions.get("_document_opens") in self.active_functions
                            and name == "walk" and isinstance(node.func, ast.Attribute)
                            and isinstance(node.func.value, ast.Name) and node.func.value.id == "docs"):
                        continue
                    # Pages publishes all manuals and rewrites the staged copies.
                    # Those traversals are not python-tools inventory checks.
                    if self.checkout is None and self.module == "showcase_build.integration":
                        if (name == "os.walk" and self.functions.get("copy_tree") in self.active_functions
                                and node.args and isinstance(node.args[0], ast.Name) and node.args[0].id == "source"):
                            continue
                        if (name == "rglob" and self.functions.get("pin_documentation_links") in self.active_functions
                                and isinstance(node.func, ast.Attribute) and isinstance(node.func.value, ast.Name)
                                and node.func.value.id == "docs"):
                            continue
                    # A gate can compare a directory inventory without opening its entries.
                    if (name in _ENUMERATIONS or name in _COPIES or name in _PROCESSES or name in _METADATA or
                            name in ("open", "read_text", "read_bytes")) and not any(
                            path.startswith(prefix) and "native" in flags for prefix, flags in RULES):
                        raise ValueError(f"dynamic documentation read on line {node.lineno}: "
                                         "read the paths from DOC_INPUTS instead")

    def visit_BinOp(self, node: ast.BinOp) -> None:
        # Building a string for a fixture or message does not open it. Resolve
        # concatenations only in a path expression or an actual read above.
        if isinstance(node.op, ast.Div):
            self.visit_Call(node)
        else:
            self.generic_visit(node)


class _InlinePythonInputs(_DocumentPaths):
    def _record_paths(self, node: ast.Call | ast.BinOp, paths: _Strings, name: str | None = None) -> None:
        # Rebase against the child's cwd in the caller, not the parent checkout.
        if name or self._checkout_read(node):
            for value in _with_cwd(paths, self.names):
                if "docs" not in value:
                    continue
                value = value.removeprefix(_CHECKOUT + "/")
                self.paths.add(value)
                if name in _CHDIRS:
                    self.paths.add(posixpath.normpath(value) + "/")


def _inline_python_inputs(source: str) -> set[str]:
    if "docs" not in source:
        return set()
    visitor = _InlinePythonInputs({}, "__main__", {})
    visitor.visit(_script_tree(source, "<python -c>"))
    return visitor.paths


@lru_cache(maxsize=512)
def _script_tree(source: str, filename: str) -> ast.Module:
    return ast.parse(source, filename=filename)


def _declared_paths(tree: ast.Module, name: str) -> tuple[str, ...]:
    values = [node.value for node in tree.body
              if isinstance(node, (ast.Assign, ast.AnnAssign))
              and any(isinstance(target, ast.Name) and target.id == name
                      for target in ([node.target] if isinstance(node, ast.AnnAssign) else node.targets))]
    if not values:
        return ()
    value, = values
    if name == "SOURCES" and isinstance(value, ast.Dict):
        return tuple(_repository_input(path) for key in value.keys for path in _path_literals(key, {}))
    entries = ast.literal_eval(value)
    if name == "DOC_FILE_TARGETS" and isinstance(entries, dict):
        entries = tuple(entries)
    if not isinstance(entries, (tuple, list)) or not all(
            isinstance(entry, str) and entry for entry in entries):
        raise ValueError(f"expected literal paths in {name}")
    return tuple(entries)


def _showcase_inventory(tree: ast.Module) -> list[str]:
    function, = (node for node in tree.body if isinstance(node, ast.FunctionDef) and node.name == "source_inputs")
    body = function.body[1:] if ast.get_docstring(function) is not None else function.body
    if function.decorator_list or len(body) != 1 or not isinstance(body[0], ast.Return):
        raise ValueError("expected a literal source_inputs inventory")
    entries = ast.literal_eval(body[0].value)
    if not isinstance(entries, list) or not entries or not all(isinstance(path, str) for path in entries):
        raise ValueError("expected a list of paths in source_inputs")
    return entries


def _script_inputs(source: str, filename: str, sources: dict[str, str], exports: dict[str, dict[str, _Strings]],
                   checkout: dict[str, Path] | None):
    """Also catch direct reads by tools that forgot to declare their inputs."""
    tree = _script_tree(source, filename)
    declared = _declared_paths(tree, "DOC_INPUTS")

    visitor = _DocumentPaths(sources, filename, exports, checkout=checkout)
    visitor.visit(tree)
    # A local fixture name alone is not a read. Module-level inventories
    # also cover tools that iterate a set of documentation paths.
    for node in tree.body if checkout is None else ():
        if isinstance(node, (ast.Assign, ast.AnnAssign)) and isinstance(
                node.value, (ast.Constant, ast.Tuple, ast.List, ast.Set, ast.Dict)):
            visitor.paths.update(item.value for item in ast.walk(node.value)
                                 if isinstance(item, ast.Constant) and isinstance(item.value, str)
                                 and item.value.removeprefix("./").startswith("docs/")
                                 and len(PurePosixPath(item.value).parts) > 1)
    exports = {name: values for name, values in visitor.names.items()
               if name.removesuffix("()").isidentifier() and (
                   checkout is not None and ("." in values or _CHECKOUT in values)
                   or any("docs" in value.split("/") for value in values))}
    return declared, frozenset(visitor.paths), exports


@lru_cache(maxsize=512)
def _imports(tree: ast.Module, package: str) -> tuple[tuple[str, str], ...]:
    imports = []
    root = "tests.showcase_contract." if package.startswith("tests.") else "scripts."
    for node in ast.walk(tree):
        if not isinstance(node, (ast.Import, ast.ImportFrom)):
            continue
        prefix = ""
        if isinstance(node, ast.ImportFrom):
            module = resolve_name("." * node.level + (node.module or ""), package)
            prefix = module + "."
        for item in node.names:
            local = item.asname or item.name
            source = (prefix + item.name).removeprefix(root)
            imports.append((local, source))
    return tuple(imports)


def _imported_paths(tree: ast.Module, package: str,
                    exports: dict[str, dict[str, _Strings]]) -> dict[str, _Strings]:
    """Resolve static local directory constants without executing module initializers."""
    names: dict[str, _Strings] = {}
    for local, source in _imports(tree, package):
        # Either branch of a conditional import may supply this name.
        owner, _, key = source.rpartition(".")
        for suffix in ("", "()"):
            if values := exports.get(owner, {}).get(key + suffix):
                names[local + suffix] = names.get(local + suffix, frozenset()) | values
        for key, values in exports.get(source, {}).items():
            attr = f"{local}.{key}"
            names[attr] = names.get(attr, frozenset()) | values
    return names


_SCAN_SKIP = frozenset({"node_modules", "target", "__pycache__", ".git", "build-script-cache"})


def _tool_files(root: Path, suffix: str) -> Iterator[Path]:
    for directory, children, files in root.walk():
        children[:] = sorted(name for name in children if name not in _SCAN_SKIP)
        for name in sorted(files):
            if name.endswith(suffix):
                yield directory / name


# A shell file predicate only stats its operand: the Linux open monitor
# cannot see it. Keep configuration selection in the audited launcher.
_SHELL_CONFIG = r"(?:\$\(|`)\s*(?:cat\b|<)"
_SHELL_SELECTION = re.compile(
    rf'''(?:\bread\b[^\n;]*?\s([A-Za-z_]\w*)\s*<(?!<)|\b([A-Za-z_]\w*)="?{_SHELL_CONFIG})'''
)
_SHELL_CLAUSE = re.compile(
    r"""(?:^|[;\n&|()]|\b(?:then|do|else|elif|if|while|until))\s*(?:\[\[\s*((?:[^\]$]|\$\([^)]*\)|\$)*)\s*\]\]|\[\s*((?:[^\]$]|\$\([^)]*\)|\$)*)\s*\]|test\s+((?:[^;&|\n()$]|\$\([^)]*\)|\$)+))""",
    re.DOTALL,
)
_SHELL_WORD = re.compile(r'''(?:"[^"\n]*"|\$\([^)\n]*\)|`[^`\n]*`|\S)+''')
_SHELL_FILE_FLAGS = frozenset({"-a", "-e", "-f", "-d", "-r", "-s", "-L"})
_UNARY_BEFORE_TEST = frozenset({"!", "(", "&&", "||", "-a", "-o"})
_SHELL_PROBE_REF = re.compile(rf'''{_SHELL_CONFIG}|\$\{{?\w+''')
_DOUBLE_QUOTED_EXPANSION = re.compile(
    r"""(`(?:\\.|[^`])*`|\$\((?:[^()\\]|\\.|\([^)]*\))*\)|\$\{[^}]*\}|\$[A-Za-z_]\w*)|(?:\\.|[^\\`$]+|\$)"""
)


def _shell_command_body(preceding: str) -> bool:
    words = re.split(r"[;\n&|()]+", preceding)[-1].strip().split()
    skip_operand = False
    for index, word in enumerate(words):
        if skip_operand:
            skip_operand = False
            continue
        if word in ("!", "command", "exec", "if", "then", "elif", "else",
                    "while", "until", "do") or posixpath.basename(word) == "env":
            continue
        if word in ("-u", "--unset", "-C", "--chdir", "-P", "-S", "--split-string"):
            skip_operand = True
            continue
        if word.startswith("-") or "=" in word:
            continue
        command_name = posixpath.basename(word)
        if command_name == "eval":
            return index == len(words) - 1
        if command_name not in _SHELLS:
            return False
        shell_skip = saw_c = False
        for option_index, option in enumerate(words[index + 1:], start=index + 1):
            if shell_skip:
                shell_skip = False
                continue
            if option in ("-o", "+o"):
                shell_skip = True
                continue
            if option == "--":
                return saw_c and option_index == len(words) - 1
            if _COMMAND_OPTION.fullmatch(option):
                saw_c = True
                continue
            if not option.startswith(("-", "+")) or option == "-":
                return False
        return saw_c and not shell_skip
    return False


def _neutralize_double_quoted_literal(text: str) -> str:
    # Keep $var, ${...}, $(...), and `...` probes intact while blanking literal text.
    return _DOUBLE_QUOTED_EXPANSION.sub(
        lambda match: match.group(1) if match.group(1) else " " * len(match.group(0)),
        text,
    )


def _shell_executable_text(source: str) -> str:
    # Strip comments, literal quotes, and continuations without splitting [[ ... && ... ]].
    quote = ""
    word_start = True
    cmd_word = False
    start = i = 0
    quoted: list[str] | None = None
    parts: list[str] = []
    while i < len(source):
        char = source[i]
        if char == "\\" and quote != "'":
            if source.startswith("\\\n", i):
                if quoted is not None:
                    quoted.append(source[start:i])
                else:
                    parts.append(source[start:i])
                start = i + 2
            else:
                word_start = False
            i += 2
            continue
        if quote:
            if char == quote:
                if quoted is not None:
                    inner = "".join(quoted) + source[start:i]
                    if cmd_word or _shell_command_body("".join(parts)):
                        unwrapped = inner.replace('\\"', '"') if quote == '"' else inner
                        prefix = "" if cmd_word else " ; "
                        parts.append(prefix + unwrapped)
                        cmd_word = True
                    elif quote == "'":
                        parts.append("''")
                    else:
                        parts.append('"' + _neutralize_double_quoted_literal(inner) + '"')
                    start = i + 1
                    quoted = None
                quote = ""
        elif char in "'\"":
            parts.append(source[start:i])
            start = i + 1
            quote = char
            quoted = []
            word_start = False
        elif char == "#" and word_start:
            if cmd_word:
                parts.append(source[start:i] + " ; ")
                cmd_word = False
            else:
                parts.append(source[start:i])
            i = source.find("\n", i)
            if i < 0:
                return "".join(parts)
            start = i
            word_start = True
        else:
            word_start = char in " \t<>;()&|\n"
            if cmd_word and word_start:
                parts.append(source[start:i] + " ; ")
                start = i
                cmd_word = False
        i += 1
    if quoted is not None:
        parts.append(quote + "".join(quoted))
    parts.append(source[start:])
    if cmd_word:
        parts.append(" ; ")
    return "".join(parts)


def _check_shell_probes(source: str) -> None:
    executable = _shell_executable_text(source)
    selected = {read or assigned for read, assigned in _SHELL_SELECTION.findall(executable)}
    for groups in _SHELL_CLAUSE.findall(executable):
        clause = next((part for part in groups if part), "")
        tokens = _SHELL_WORD.findall(clause)
        for index, token in enumerate(tokens[:-1]):
            if token in _SHELL_FILE_FLAGS and (
                    token != "-a" or index == 0 or tokens[index - 1] in _UNARY_BEFORE_TEST):
                for probe in _SHELL_PROBE_REF.findall(tokens[index + 1]):
                    if probe.startswith(("$(", "`")) or probe.lstrip("${") in selected:
                        raise ValueError("unobservable shell file test: pass the configured path as an audited argument")


def _shell_inputs(scripts: Path) -> Iterator[str]:
    # Shell stages run from the checkout. Read literal operands and assignments
    # without sourcing the scripts; an unknown file under docs/ must fail closed.
    for script in _tool_files(scripts, ".sh"):
        source = script.read_text(encoding="utf-8")
        if "docs" not in source and "\\\n" not in source:
            continue
        # Keep all possible directory bindings across branches. Do not expand
        # commands or read the checkout: the changed input may have been deleted.
        directories: dict[str, set[str]] = {}
        for line in _shell_commands(source):
            if "docs" not in line and not any(name in line for name in directories):
                continue
            try:
                directory_operand = False
                for word in _shell_command_words(line):
                    if word in ("cd", "pushd", "find"):
                        directory_operand = True
                        continue
                    if directory_operand and word.startswith("-"):
                        continue
                    assignment = re.match(r"^([\w-]+)=", word)
                    path = word[assignment.end():] if assignment else word
                    root, _, tail = path.partition("/")
                    name = root[1:].strip("{}") if root.startswith("$") else ""
                    if name in ("repo", "repo_root", "PWD", "GITHUB_WORKSPACE"):
                        paths = (tail,)
                    elif name in directories:
                        paths = tuple(posixpath.join(base, tail) for base in directories[name])
                    else:
                        paths = (path,)
                    for value in paths:
                        value = posixpath.normpath(value)
                        if value != "docs" and not value.startswith("docs/"):
                            continue
                        if any(char in value.replace("$$", "") for char in "$`*?[{"):
                            raise ValueError("dynamic documentation read")
                        if assignment:
                            directories.setdefault(assignment[1], set()).add(value)
                        elif directory_operand:
                            # A relative read can depend on a deleted descendant.
                            yield value + "/"
                        if value != "docs":
                            yield value
                    directory_operand = False
            except ValueError as error:
                raise LookupError(f"{script.name}: cannot read shell documentation inputs: {error}") from error


def declared_tool_inputs(scripts: Path | None = None, *, repo: Path | None = None) -> frozenset[str]:
    """Paths the checked-in tools declare as inputs, read from their own sources.

    Gate tools in `scripts/`, `tools/` and `tests/showcase_contract/` declare `DOC_INPUTS` collections of
    repository-relative POSIX paths. Parse declarations without importing the
    tools; classification runs before their dependencies are available. Direct
    path literals are a backstop. Iterate DOC_INPUTS for variable paths; an
    independent dynamic read cannot be proved covered by a literal inventory.
    """
    return _document_inventory(scripts, repo)[0]


def _document_inventory(scripts: Path | None, repo: Path | None) -> tuple[_Strings, _Strings]:
    root = scripts or (repo / "scripts" if repo is not None else Path(__file__).resolve().parent)
    repo = repo or root.parent
    try:
        snapshot = tuple((path.relative_to(root), path.read_text(encoding="utf-8"))
                         for path in sorted(root.rglob("*.py")))
        tools = tuple((path.relative_to(repo), path.read_text(encoding="utf-8"))
                      for path in _tool_files(repo / "tools", ".py"))
        showcase = tuple((path.relative_to(repo), path.read_text(encoding="utf-8"))
                         for path in sorted((repo / "tests/showcase_contract").rglob("*.py")))
        declared, literals, _ = _scan_inputs(snapshot + tools)
        registered, reads, targets = _scan_inputs(showcase, tools=snapshot)
        if not declared and not registered:
            raise LookupError("no gate documentation inputs declared")
        # File presence can change without any Python source changing.
        missing = (path for path in targets if not (repo / path).is_file())
        inputs = declared.union(literals, registered, reads, missing,
                                _shell_inputs(root), _shell_inputs(repo / "tools"))
        return inputs, targets
    except (OSError, UnicodeError) as error:
        raise LookupError(f"cannot read DOC_INPUTS: {error}") from error


def _may_use_docs(tree: ast.Module) -> bool:
    # Look at decoded literal components, including fragments such as 'do' + 'cs'.
    # Avoid tracing unrelated loops in tools that cannot spell the root.
    missing = set("docs")
    for node in ast.walk(tree):
        if isinstance(node, ast.Name) and node.id == "DOC_INPUTS":
            return True
        if isinstance(node, ast.Constant) and isinstance(node.value, str):
            # A shell may use the directory as an operand, not a file prefix.
            if "docs/" in node.value or ("docs" in node.value and re.search(
                    r"""(?:^|[\s/'"=])docs(?:$|[\s'"&;|)])""", node.value)):
                return True
            for part in node.value.split("/"):
                if part in "docs":
                    missing.difference_update(part)
                    if not missing:
                        return True
    return False


def _repository_input(raw: str) -> str:
    # Git reports repository-relative paths without dot segments.
    path = posixpath.normpath(raw)
    if path in (".", "..") or path.startswith(("/", "../")) or "\\" in raw or _DYNAMIC in raw:
        raise LookupError(f"not a repository-relative POSIX input: {raw!r}")
    # Preserve a copied tree as a prefix, including files removed by the diff.
    return path + "/" if raw.endswith("/") else path


@lru_cache(maxsize=2)
def _scan_inputs(snapshot: tuple[tuple[Path, str], ...], *,
                 tools: tuple[tuple[Path, str], ...] | None = None) -> tuple[_Strings, _Strings, _Strings]:
    showcase = tools is not None
    declared: set[str] = set()
    literals: set[str] = set()
    targets: set[str] = set()
    root = Path("tests/showcase_contract") if showcase else Path(".")
    modules = {path: ".".join(path.relative_to(root).with_suffix("").parts).removesuffix(".__init__")
               for path, _ in snapshot}
    checkout = {module: path for path, module in modules.items()} if showcase else None
    sources = {modules[path]: source for path, source in snapshot}
    if tools is not None:
        # The runner exposes scripts both as a package and on sys.path.
        # Only follow helpers actually called from a showcase test.
        for path, source in tools:
            module = ".".join(path.with_suffix("").parts).removesuffix(".__init__")
            for alias in (module, "scripts." + module):
                if alias not in sources:
                    sources[alias] = source
                    checkout[alias] = Path("scripts") / path
    for path, source in snapshot:
        if path.name == "__init__.py":
            alias = modules[path] + ".__init__"
            sources[alias] = source
            if checkout is not None:
                checkout[alias] = path
    exports = {}
    for path, source in snapshot:
        try:
            tree = _script_tree(source, modules[path])
            if showcase:
                targets.update(map(_repository_input, _declared_paths(tree, "DOC_FILE_TARGETS")))
            elif modules[path] == "sync_api_comment_skill":
                sources_for_skill = _declared_paths(tree, "SOURCES")
                if not sources_for_skill:
                    raise ValueError("missing skill SOURCES")
                declared.update(sources_for_skill)
            elif modules[path] == "showcase_inputs":
                declared.update(_showcase_inventory(tree))
            if not _may_use_docs(tree) and not (showcase and "__file__" in source):
                continue
            entries, direct, bindings = _script_inputs(source, modules[path], sources, exports, checkout)
            declared.update(entries)
            literals.update(direct)
            if bindings:
                exports[modules[path]] = bindings
        except (ImportError, SyntaxError, ValueError, TypeError, RecursionError) as error:
            raise LookupError(f"{path.name}: cannot read DOC_INPUTS: {error}") from error
    # Re-exports need not be in filename order. Revisit only consumers of
    # changed bindings, and fail closed if a cycle keeps growing a path.
    changed = {module.rpartition(".")[2] for module in exports}
    for _ in range(len(sources) + 1):
        if not changed:
            break
        pending = set()
        for path, source in snapshot:
            if "import" not in source or not any(name in source for name in changed):
                continue
            try:
                package = ".".join(("tests.showcase_contract" if showcase else "scripts",
                                    *path.parent.relative_to(root).parts))
                names = _imported_paths(_script_tree(source, modules[path]), package, exports)
                if not names:
                    continue
                module = modules[path]
                _, direct, bindings = _script_inputs(source, module, sources, exports, checkout)
                literals.update(direct)
                if bindings and bindings != exports.get(module):
                    exports[module] = bindings
                    pending.add(module.rpartition(".")[2])
            except (ImportError, SyntaxError, ValueError, TypeError, RecursionError) as error:
                raise LookupError(f"{path.name}: cannot read DOC_INPUTS: {error}") from error
        changed = pending
    else:
        raise LookupError("documentation imports did not converge")
    return frozenset(declared), frozenset(literals), frozenset(targets)


def tool_inputs(*, repo: Path | None = None) -> frozenset[str]:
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
    return frozenset(map(_repository_input, declared_tool_inputs(repo=repo)))


def unrouted_test_documents(reads: set[str], repo: Path, presence: set[str]) -> Iterator[str]:
    # Presence-only navigation targets already route on deletion. Opening the
    # same page or inspecting its size still makes edits to its content relevant.
    declared, targets = _document_inventory(None, repo)
    inputs = frozenset(map(_repository_input, declared))
    for path in sorted(reads | (presence - targets)):
        if not _classify_paths([path], inputs)["jobSet"]["linux-acceptance"]:
            yield path


def classify_paths(paths: list[str], *, repo: Path | None = None) -> dict[str, bool]:
    return _classify_paths(paths, tool_inputs(repo=repo))


def _classify_paths(paths: list[str], inputs: frozenset[str]) -> dict[str, bool]:
    native = site = docs = False
    trees = tuple(name for name in inputs if name.endswith("/"))
    for path in paths:
        rule = next((flags for prefix, flags in RULES if path == prefix or path.startswith(prefix)), None)
        if rule is None:
            if path.startswith(PREFIX_ONLY_NATIVE) or path in FILES_ONLY_NATIVE:
                rule = frozenset({"native"})
            else:
                raise LookupError(path)
        if path in inputs or path.startswith(trees) or path + "/" in inputs:
            rule = rule | {"native"}
        native = native or "native" in rule
        site = site or "site" in rule
        docs = docs or "docs" in rule
    jobs = {
        "candidate-linux": native or site,
        "linux-acceptance": native,
        "linux-native": native,
        "linux-python": native,
        "linux-cli": native,
        "candidate-macos": native,
        "macos-native": native,
        "macos-python": native,
        "macos-cli": native,
        "candidate-windows": native,
        "windows-native": native,
        "windows-python": native,
        "windows-cli": native,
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
        classified = classify_paths(paths, repo=repo)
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
