#!/usr/bin/env python3
"""Prove selected diagnostics and an offline Markdown replay contract.

Checks independently observable behaviors with the installed executable and guides:

* #228: the trivial placeholder rules (CJDOC3047/3048/3049) follow `[lint]`
  `severity`, per-rule overrides and profile selection, and unknown rule keys
  still fail.
* #232: localized ordinal tags count as documentation for their payload, and
  replay renders unlinked ordinal payloads and quoted captured type spellings.
* #233: the four numeric options reject every non-decimal spelling with a
  message that names the option, while the existing range messages stay.
* #235: CJDOC1019 distinguishes a missing built-in value from an undefined
  condition and from malformed syntax, explicit `--cfg` still selects, and a
  non-host `os` value cannot be combined with `--check-examples` when an
  example needs compilation. Both input-selection and troubleshooting guides
  explain the diagnostic and remedy.
* #246: each rejected external link identifies its record when safe to do so.
* #311: foreign blocks preserve surrounding public API and respect audience selection.

No repository checkout is modified; every fixture lives under --workdir.
"""
from __future__ import annotations

import argparse
import json
import os
import platform
import re
import subprocess
from pathlib import Path
from shutil import copytree

if __package__:
    from .guide_table import read_table
else:
    from guide_table import read_table

# Consumed by ci_changes.py without importing this acceptance script.
DOC_INPUTS = ("docs/how-to/select-inputs.md", "docs/how-to/troubleshoot.md", "docs/reference/configuration.md")
*CFG_GUIDES, LINT_REFERENCE = DOC_INPUTS
CFG_GUIDE_CLAIMS = (
    ("用 `--cfg os=Windows` 可以为其它平台生成文档。", "不传非宿主条件值，或在对应平台上运行"),
    ("`--cfg os=Windows` 只改变文档的条件选择，不会切换编译目标。",
     "把两项操作分开：先按目标平台生成文档，再不带非宿主条件值地检查示例"),
)
NON_PROSE = re.compile(
    r"^ {0,3}(?P<fence>(?P<marker>[`~])(?P=marker){2,})[^\n]*\n"
    r".*?^ {0,3}(?P=fence)(?P=marker)*[ \t]*$|<!--.*?-->", re.MULTILINE | re.DOTALL
)

DIAGNOSTIC = re.compile(r"^(warning|error)\[(CJDOC\d+)\]: (.*)$", re.MULTILINE)
TRIVIAL_RULES = {
    "trivial-summary": "CJDOC3047",
    "trivial-param-description": "CJDOC3048",
    "trivial-return-description": "CJDOC3049",
}
NUMERIC_OPTIONS = ("--jobs", "--max-doc-ir-mib", "--min-symbol-coverage",
                   "--min-parameter-coverage")
INVALID_INTEGERS = ("abc", "1.5", "", "0x10")

MANIFEST = '''[package]
cjc-version = "1.2.0"
name = "cli_diagnostics"
version = "0.1.0"
output-type = "static"
'''

QUALITY_SOURCE = '''package cli_diagnostics

/**
 * A marker with no state.
 *
 * Use it when an API needs to carry only the presence of a value.
 *
 * @example Create a marker.
 * ```cangjie
 * let _ = Marker()
 * println("created")
 * ```
 * ```output
 * created
 * ```
 */
public struct Marker {}

/**
 * API: echo.
 *
 * Preserves the marker supplied by the caller.
 *
 * @param value parameter value.
 * @return return Marker.
 * @example Pass through a marker.
 * ```cangjie
 * let _ = echo(Marker())
 * println("echoed")
 * ```
 * ```output
 * echoed
 * ```
 */
public func echo(value: Marker): Marker { value }
'''

CFG_SOURCE = '''package cli_diagnostics

/** Common API. */
public func common(): Int64 { 1 }

/** Linux API. */
@When[os == "Linux"]
public func linuxOnly(): Int64 { 2 }

/** Host architecture API. */
@When[arch == "__ARCH__"]
public func archHost(): Int64 { 3 }

/** Debug API. */
@When[debug]
public func debugOnly(): Int64 { 4 }

/** Feature API. */
@When[feature == "extra"]
public func featureOnly(): Int64 { 5 }

/** Undefined condition API. */
@When[missing]
public func missingCondition(): Int64 { 6 }
'''


def non_host_os() -> str:
    system = platform.system()
    if system == "Windows":
        return "Linux"
    if system == "Darwin":
        return "Windows"
    return "Windows"


def host_arch() -> str:
    machine = platform.machine().lower()
    if machine in ("x86_64", "amd64"):
        return "x86_64"
    if machine in ("aarch64", "arm64"):
        return "aarch64"
    return "arm"


class Runner:
    def __init__(self, binary: Path, root: Path):
        self.binary = binary
        self.root = root
        self.calls = 0

    def run(self, *args: str, expected: int | None = 0) -> subprocess.CompletedProcess[str]:
        self.calls += 1
        result = subprocess.run([str(self.binary), *args], capture_output=True,
                                text=True, encoding="utf-8", timeout=300)
        (self.root / f"command-{self.calls}.log").write_text(
            result.stdout + result.stderr, encoding="utf-8")
        if expected is not None and result.returncode != expected:
            raise AssertionError(
                f"{args} exited {result.returncode}, expected {expected}:\n{result.stderr}")
        return result

    def project(self, label: str, source: str, config: str | None = None) -> Path:
        root = self.root / label
        (root / "src").mkdir(parents=True)
        (root / "cjpm.toml").write_text(MANIFEST, encoding="utf-8")
        (root / "src" / "api.cj").write_text(source, encoding="utf-8")
        if config is not None:
            (root / "cjdoc.toml").write_text(config, encoding="utf-8")
        elif (root / "cjdoc.toml").exists():
            (root / "cjdoc.toml").unlink()
        return root

    def check(self, project: Path, *extra: str, expected: int = 0, semantic: str = "source"):
        worker = os.environ.get("CJDOC_CHIR_WORKER") if semantic == "chir" else None
        backend_options = ("--chir-worker", worker) if worker else ()
        return self.run("check", "--project", str(project), "--semantic", semantic,
                        "--no-cache", *backend_options, *extra, expected=expected)

    def generate(self, project: Path, *extra: str) -> dict:
        result = self.run("generate", "--project", str(project), "--semantic", "source",
                          "--format", "json", "--stdout", "--no-cache",
                          "--lint-profile", "off", *extra)
        return json.loads(result.stdout)


def diagnostics(result: subprocess.CompletedProcess[str]) -> list[tuple[str, str, str]]:
    return DIAGNOSTIC.findall(result.stderr)


def check_lint_reference(repo: Path) -> None:
    text = NON_PROSE.sub("\n", (repo / LINT_REFERENCE).read_text(encoding="utf-8"))
    sections = re.split(r"^## ", text, flags=re.M)
    lint = next((section for section in sections if section.startswith("`[lint]`")), "")
    rows, _ = read_table(lint, ("规则", "检查内容"), source=LINT_REFERENCE)
    criteria = {
        "trivial-summary": ("摘要只重复声明名", "声明名前加", "API"),
        "trivial-param-description": ("@param", "只重复参数名", "参数名前加", "parameter"),
        "trivial-return-description": ("@return", "只重复返回类型", "类型前加", "返回"),
    }
    for rule, code in TRIVIAL_RULES.items():
        descriptions = [row[1] for row in rows if len(row) == 2 and row[0] == rule]
        if len(descriptions) != 1 or not all(part in descriptions[0] for part in (code, *criteria[rule])):
            raise ValueError(f"{LINT_REFERENCE}: expected one [lint] row explaining {rule} ({code})")


def lint_matrix(runner: Runner) -> None:
    project = runner.project("lint-matrix", QUALITY_SOURCE)
    for profile in ("standard", "strict"):
        for rule, code in TRIVIAL_RULES.items():
            for level in ("off", "warning", "error"):
                config = f'[lint]\n{rule} = "{level}"\n'
                (project / "cjdoc.toml").write_text(config, encoding="utf-8")
                result = runner.check(project, "--lint-profile", profile,
                                      expected=1 if level == "error" else 0)
                found = [(severity, found_code) for severity, found_code, _ in diagnostics(result)
                         if found_code == code]
                if level == "off":
                    assert not found, (profile, rule, found)
                else:
                    assert found == [(level, code)], (profile, rule, level, found)
                if level == "warning":
                    denied = runner.check(project, "--lint-profile", profile,
                                          "--deny-warnings", expected=1)
                    assert ("warning", code) in [(s, c) for s, c, _ in diagnostics(denied)], (
                        profile, rule, denied.stderr)
                    # With an inherited warning, an ignored override looks
                    # correct. Disable the other rules and re-enable just one.
                    (project / "cjdoc.toml").write_text(
                        f'[lint]\nseverity = "off"\n{rule} = "warning"\n', encoding="utf-8")
                    restored = runner.check(project, "--lint-profile", profile, "--deny-warnings", expected=1)
                    assert [(s, c) for s, c, _ in diagnostics(restored)] == [("warning", code)], (
                        profile, rule, restored.stderr)

    # Inherit the global level for all three rules, without per-rule overrides
    # or --deny-warnings. Merely emitting warnings must not pass this check.
    (project / "cjdoc.toml").write_text('[lint]\nseverity = "error"\n', encoding="utf-8")
    for profile in ("standard", "strict"):
        result = runner.check(project, "--lint-profile", profile, expected=1)
        found = sorted((severity, code) for severity, code, _ in diagnostics(result)
                       if code in TRIVIAL_RULES.values())
        assert found == sorted(("error", code) for code in TRIVIAL_RULES.values()), (profile, found)

    enable_trivial = '[lint]\nseverity = "error"\n' + ''.join(f'{rule} = "error"\n' for rule in TRIVIAL_RULES)
    (project / "cjdoc.toml").write_text(enable_trivial, encoding="utf-8")
    disabled_profile = runner.check(project, "--lint-profile", "off", "--deny-warnings")
    assert not [code for _, code, _ in diagnostics(disabled_profile) if code in TRIVIAL_RULES.values()], (
        disabled_profile.stderr)

    (project / "cjdoc.toml").write_text('[lint]\nseverity = "off"\n', encoding="utf-8")
    for profile in ("standard", "strict"):
        global_off = runner.check(project, "--lint-profile", profile, "--deny-warnings", expected=0)
        assert not [code for _, code, _ in diagnostics(global_off) if code in TRIVIAL_RULES.values()], (
            profile, global_off.stderr)

    def coverage(label: str) -> dict:
        output = runner.root / label
        runner.run("generate", "--project", str(project), "--semantic", "source",
                   "--format", "coverage", "--lint-profile", "standard",
                   "--no-cache", "--output", str(output))
        return json.loads((output / "coverage/quality.json").read_text(encoding="utf-8"))

    disabled = coverage("quality-disabled")
    assert disabled["findings"] == [], disabled
    (project / "cjdoc.toml").write_text(
        '[lint]\nseverity = "off"\ntrivial-summary = "warning"\n', encoding="utf-8")
    enabled = coverage("quality-one-enabled")
    assert [item["code"] for item in enabled["findings"]] == ["CJDOC3047"], enabled
    # Disabling diagnostics is not a claim that placeholder prose became meaningful.
    assert enabled["symbols"] == disabled["symbols"], (enabled, disabled)

    (project / "cjdoc.toml").write_text(
        '[lint]\nseverity = "off"\ntrivial-summary = "error"\n', encoding="utf-8")
    override = runner.check(project, "--lint-profile", "strict", expected=1)
    codes = [code for _, code, _ in diagnostics(override)]
    assert ("error", "CJDOC3047") in [(s, c) for s, c, _ in diagnostics(override)], override.stderr
    assert "CJDOC3048" not in codes and "CJDOC3049" not in codes, codes

    (project / "cjdoc.toml").write_text(
        '[lint]\ntrivial-param-description = "off"\n', encoding="utf-8")
    per_rule_off = runner.check(project, "--lint-profile", "standard", expected=0)
    codes = [code for _, code, _ in diagnostics(per_rule_off)]
    assert "CJDOC3048" not in codes and "CJDOC3047" in codes and "CJDOC3049" in codes, codes
    for rule, disabled_code in TRIVIAL_RULES.items():
        (project / "cjdoc.toml").write_text(f'[lint]\n{rule} = "off"\n', encoding="utf-8")
        report = coverage(f"quality-without-{rule}")
        assert sorted(item["code"] for item in report["findings"]) == sorted(
            code for code in TRIVIAL_RULES.values() if code != disabled_code), (rule, report)
        assert report["symbols"] == disabled["symbols"], rule

    # Enable all the usual warnings except the three named rules. This
    # project must pass even if the caller does not turn off the lint profile.
    config = '[lint]\n' + ''.join(f'{rule} = "off"\n' for rule in TRIVIAL_RULES)
    original = runner.project("lint-deny-warnings", QUALITY_SOURCE)
    only_trivial = runner.check(original, "--lint-profile", "standard", "--deny-warnings",
                                expected=1, semantic="chir")
    warnings = sorted(("warning", code) for code in TRIVIAL_RULES.values())
    assert sorted((level, code) for level, code, _ in diagnostics(only_trivial)) == warnings, only_trivial.stderr
    missing = runner.project("lint-missing-return", QUALITY_SOURCE + """
/** Carries a marker.
 *
 * The original value is preserved.
 *
 * @param value The input marker.
 */
public func keep(value: Marker): Marker { value }
""")
    default = runner.check(missing)
    baseline = [(level, code) for level, code, _ in diagnostics(default)]
    assert baseline.count(("warning", "CJDOC3037")) == 1 and all(row in baseline for row in warnings), default.stderr
    (missing / "cjdoc.toml").write_text('[lint]\nmissing-return = "off"\n', encoding="utf-8")
    isolated = runner.check(missing)
    baseline.remove(("warning", "CJDOC3037"))
    assert [(level, code) for level, code, _ in diagnostics(isolated)] == baseline, isolated.stderr
    (original / "cjdoc.toml").write_text(config, encoding="utf-8")
    allowed = runner.check(original, "--lint-profile", "standard", "--deny-warnings", semantic="chir")
    assert not diagnostics(allowed), allowed.stderr

    incomplete = QUALITY_SOURCE.replace(" * Preserves the marker supplied by the caller.\n *\n", "")
    other_warning = runner.project("lint-deny-other", incomplete, config)
    denied = runner.check(other_warning, "--lint-profile", "standard", "--deny-warnings",
                          expected=1, semantic="chir")
    assert {code for _, code, _ in diagnostics(denied)} == {"CJDOC3036"}, denied.stderr
    (other_warning / "cjdoc.toml").write_text('[lint]\nseverity = "off"\n', encoding="utf-8")
    disabled = runner.check(other_warning, "--lint-profile", "standard", "--deny-warnings", semantic="chir")
    assert not diagnostics(disabled), disabled.stderr
    (other_warning / "cjdoc.toml").write_text(
        '[lint]\nseverity = "off"\nempty-description = "warning"\n', encoding="utf-8")
    restored = runner.check(other_warning, "--lint-profile", "standard", "--deny-warnings",
                            expected=1, semantic="chir")
    assert [(s, c) for s, c, _ in diagnostics(restored)] == [("warning", "CJDOC3036")], restored.stderr

    (project / "cjdoc.toml").write_text('[lint]\ntrivial-summaries = "off"\n',
                                        encoding="utf-8")
    unknown = runner.check(project, "--lint-profile", "standard", expected=2)
    assert "unknown [lint] setting 'trivial-summaries'" in unknown.stderr, unknown.stderr


def semantic_link_lint(runner: Runner) -> None:
    source = QUALITY_SOURCE.replace("A marker with no state.",
                                    "See {@link Marker}, {@link MissingType} and {@link overloaded}.")
    source += "\npublic func overloaded(x: Int64): Unit {}\npublic func overloaded(x: String): Unit {}\n"
    project = runner.project("semantic-link-lint", source,
                             '[lint]\nseverity = "error"\n' +
                             ''.join(f'{rule} = "error"\n' for rule in TRIVIAL_RULES) +
                             'ambiguous-link = "error"\nunresolved-type-link = "error"\n')
    runner.check(project, "--lint-profile", "off", "--deny-warnings")
    captured = runner.generate(project, "--deny-warnings")
    assert not captured["diagnostics"], captured["diagnostics"]
    marker = next(row for row in captured["declarations"] if row["name"] == "Marker")

    def links(node: dict):
        if node["kind"] == "semantic_link":
            meta = node["metadata"]
            yield meta["target"], meta["state"], meta["targetSymbolId"]
        for child in node["children"]:
            yield from links(child)

    assert list(links(marker["documentation"]["markdown"])) == [
        ("Marker", "resolved", marker["id"]), ("MissingType", "unresolved", None),
        ("overloaded", "ambiguous", None),
    ]
    for profile in ("standard", "strict"):
        result = runner.check(project, "--lint-profile", profile, expected=1)
        assert {(level, code) for level, code, _ in diagnostics(result)} >= {
            ("error", "CJDOC2030"), ("error", "CJDOC2032")}, result.stderr


def markdown_link_audience(runner: Runner) -> None:
    project = runner.project("link-audience", """package cli_diagnostics
/** A private link to {@link Missing}. */
private class Hidden {}
/** A link to {@link Hidden}. */
public class Current {}
""", '[lint]\nseverity = "off"\nunresolved-type-link = "error"\n')
    catalog = project / "sources.json"
    catalog.write_text('{"schemaVersion":"cjdoc.doc-sources/1","documents":[]}', encoding="utf-8")
    for extra in ((), ("--doc-source", str(catalog))):
        quiet = runner.check(project, "--audience", "external", *extra, "--deny-warnings")
        assert not diagnostics(quiet), quiet.stderr

    with (project / "src/api.cj").open("a", encoding="utf-8") as source:
        source.write("""
extend Current {
    /** A published link to {@link Unknown}. */
    public func visible() {}
    /** Another private link to {@link Unavailable}. */
    private func hidden() {}
}
""")
    for extra, code in (((), "CJDOC2032"), (("--doc-source", str(catalog)), "CJDOC2311")):
        for audience in ("external", "package", "all"):
            result = runner.run("generate", "--project", str(project), "--semantic", "source", "--no-cache",
                                "--format", "json", "--stdout", "--lint-profile", "standard",
                                "--audience", audience, *extra, expected=1)
            payload = json.loads(result.stdout)
            expected = {"visible"} if audience != "all" else {"visible", "Hidden", "hidden"}
            owners = [row["id"] for row in payload["declarations"] if row["name"] in expected]
            assert len(owners) == len(expected), owners
            found = sorted((d["severity"], d["code"], d["symbolId"]) for d in payload["diagnostics"])
            assert found == sorted(("error", code, owner) for owner in owners), found


def missing_see_lint(runner: Runner) -> None:
    project = runner.project("missing-see", """package cli_diagnostics
/** See also.
 * @see Missing
 * @see Current
 * @see many
 * @see T
 */
public class Owner<T> {}
public class Current {}
public func many(i: Int64): Unit {}
public func many(i: String): Unit {}
""")
    catalog = project / "sources.json"
    catalog.write_text('{"schemaVersion":"cjdoc.doc-sources/1","documents":[]}', encoding="utf-8")
    for profile, settings, level, target in (
        ("standard", 'broken-link = "error"', "error", "Missing"),
        ("strict", 'broken-link = "warning"', "warning", "Missing"),
        ("standard", 'unresolved-type-link = "error"\nbroken-link = "off"', "error", "T"),
        ("strict", 'unresolved-type-link = "off"\nbroken-link = "error"', "error", "Missing"),
        ("strict", 'ambiguous-link = "error"', "error", "many"),
        ("off", 'broken-link = "error"', None, None),
    ):
        (project / "cjdoc.toml").write_text(f'[lint]\nseverity = "off"\n{settings}\n', encoding="utf-8")
        for extra in ((), ("--doc-source", str(catalog))):
            result = runner.check(project, *extra, "--lint-profile", profile, expected=int(level == "error"))
            found = diagnostics(result)
            assert [(s, c) for s, c, _ in found] == ([(level, "CJDOC3008")] if level else []), found
            if level:
                assert f"'{target}'" in found[0][2], found

    source = project / "src/api.cj"
    source.write_text("package cli_diagnostics\n/** See also.\n * @see Missing\n */\npublic class Owner {}\n",
                      encoding="utf-8")
    for level in ("off", "warning", "error"):
        (project / "cjdoc.toml").write_text(
            f'[lint]\nseverity = "off"\nunresolved-type-link = "error"\nbroken-link = "{level}"\n', encoding="utf-8")
        result = runner.check(project, "--doc-source", str(catalog), expected=int(level == "error"))
        assert [(s, c) for s, c, _ in diagnostics(result)] == (
            [] if level == "off" else [(level, "CJDOC3008")]), result.stderr

    (project / "cjdoc.toml").unlink()
    for profile, level in (("standard", "warning"), ("strict", "error")):
        result = runner.check(project, "--doc-source", str(catalog), "--lint-profile", profile,
                              expected=int(level == "error"))
        found = [(s, c) for s, c, _ in diagnostics(result) if c in ("CJDOC2311", "CJDOC3008")]
        assert found == [(level, "CJDOC3008")], result.stderr

    source.write_text("package cli_diagnostics\n/** See also.\n * @see Missing\n"
                      " * @see[lang=en] Missing Note.\n * @see[lang=en] Other Note.\n */\npublic class Owner {}\n",
                      encoding="utf-8")
    (project / "cjdoc.toml").write_text(
        '[i18n]\ndefault-language = "zh-CN"\nlanguages = ["zh-CN", "en"]\n'
        '[lint]\nseverity = "off"\nbroken-link = "error"\n', encoding="utf-8")
    localized = runner.check(project, "--doc-source", str(catalog), expected=1)
    references = [(s, c, m) for s, c, m in diagnostics(localized) if c in ("CJDOC2311", "CJDOC3008")]
    assert [(s, c) for s, c, _ in references] == [("error", "CJDOC3008")] * 2, localized.stderr
    assert all(sum(f"'{name}'" in m for _, _, m in references) == 1 for name in ("Missing", "Other")), references


def ordinary_tags_with_notes(runner: Runner) -> None:
    project = runner.project("ordinary-tags", """package cli_diagnostics
/** A use.
 * @note Keep ordinary tags.
 * @see
 * @see run
 * @throws A First.
 * @throws A Second.
 */
public class Owner {}
public class A {
    public func run(i: Int64) {}
    public func run(i: String) {}
}
""")
    catalog = project / "sources.json"
    catalog.write_text('{"schemaVersion":"cjdoc.doc-sources/1","documents":[]}', encoding="utf-8")
    for rule, code in (("broken-link", "CJDOC3005"), ("ambiguous-link", "CJDOC3008"),
                       ("duplicate-throws", "CJDOC3022")):
        (project / "cjdoc.toml").write_text(f'[lint]\nseverity = "off"\n{rule} = "error"\n', encoding="utf-8")
        for extra in ((), ("--doc-source", str(catalog))):
            result = runner.check(project, *extra, expected=1)
            assert [(s, c) for s, c, _ in diagnostics(result)] == [("error", code)], result.stderr
            if rule == "ambiguous-link":
                assert "ambiguous semantic reference 'run'" in result.stderr, result.stderr


def localized_reference_lint(runner: Runner) -> None:
    project = runner.project("localized-reference", "package cli_diagnostics\n")
    catalog = project / "sources.json"
    catalog.write_text('{"schemaVersion":"cjdoc.doc-sources/1","documents":[]}', encoding="utf-8")
    config = '[i18n]\ndefault-language = "en"\nlanguages = ["en"]\n[lint]\nseverity = "off"\n'
    for tag, rule in (("see", "broken-link"), ("throws", "unresolved-type-link")):
        (project / "src/api.cj").write_text(
            f"package cli_diagnostics\n/** A use.\n * @{tag}[lang=en] Missing Note.\n */\npublic class Owner {{}}\n",
            encoding="utf-8")
        for profile in ("standard", "strict"):
            for extra in ((), ("--doc-source", str(catalog))):
                (project / "cjdoc.toml").write_text(config, encoding="utf-8")
                quiet = runner.check(project, *extra, "--lint-profile", profile, "--deny-warnings")
                assert not diagnostics(quiet), quiet.stderr
                (project / "cjdoc.toml").write_text(config + f'{rule} = "error"\n', encoding="utf-8")
                restored = runner.check(project, *extra, "--lint-profile", profile, expected=1)
                code = "CJDOC3008" if tag == "see" else ("CJDOC2311" if extra else "CJDOC3109")
                assert [(s, c) for s, c, _ in diagnostics(restored)] == [("error", code)], restored.stderr

    # A malformed field is a language validation error, not optional link lint.
    (project / "src/api.cj").write_text(
        "package cli_diagnostics\n/** A use.\n * @param[lang=en] absent Wrong.\n */\npublic class Owner {}\n",
        encoding="utf-8")
    (project / "cjdoc.toml").write_text(config, encoding="utf-8")
    invalid = runner.check(project, expected=1)
    assert ("error", "CJDOC3109") in [(s, c) for s, c, _ in diagnostics(invalid)], invalid.stderr


def workspace_see_lint(runner: Runner) -> None:
    # A globally unique declaration is not necessarily a dependency of its caller.
    root = runner.root / "workspace-see"
    for name, source in (("alpha", "/** See also.\n * @see beta.Widget\n */\npublic class Owner {}"),
                         ("beta", "public class Widget {}")):
        member = root / name
        (member / "src").mkdir(parents=True)
        (member / "cjpm.toml").write_text(MANIFEST.replace("cli_diagnostics", name), encoding="utf-8")
        (member / "src/api.cj").write_text(f"package {name}\n{source}\n", encoding="utf-8")
    (root / "cjpm.toml").write_text('[workspace]\nmembers = ["alpha", "beta"]\n', encoding="utf-8")
    (root / "cjdoc.toml").write_text(
        '[lint]\nseverity = "off"\nunresolved-type-link = "error"\nbroken-link = "off"\n', encoding="utf-8")
    catalog = root / "sources.json"
    catalog.write_text('{"schemaVersion":"cjdoc.doc-sources/1","documents":[]}', encoding="utf-8")
    assert not diagnostics(runner.check(root))
    result = runner.check(root, "--doc-source", str(catalog), expected=1)
    assert [(s, c) for s, c, _ in diagnostics(result)] == [("error", "CJDOC2311")], result.stderr
    with (root / "cjdoc.toml").open("a", encoding="utf-8") as config:
        config.write('[i18n]\ndefault-language = "zh-CN"\nlanguages = ["zh-CN", "en"]\n')
    (root / "alpha/src/api.cj").write_text(
        "package alpha\n/** See also.\n * @see beta.Widget 说明。\n * @see[lang=en] beta.Widget Note.\n"
        " */\npublic class Owner {}\n", encoding="utf-8")
    result = runner.check(root, "--doc-source", str(catalog), expected=1)
    assert [(s, c) for s, c, _ in diagnostics(result) if c in ("CJDOC2311", "CJDOC3008")] == [
        ("error", "CJDOC2311")], result.stderr


def imported_link_lint(runner: Runner) -> None:
    project = runner.project("imported-link-lint", """package cli_diagnostics
import cli_diagnostics.types.Token as Alias
/** See {@link Alias}.
 * @see Alias
 */
public class Use {}
""", '[lint]\nseverity = "off"\nunresolved-type-link = "error"\n')
    types = project / "src/types"
    types.mkdir()
    source = types / "token.cj"
    source.write_text("package cli_diagnostics.types\npublic class Token {}\n", encoding="utf-8")
    flags = ("generate", "--project", str(project), "--semantic", "source", "--no-cache", "--format", "json",
             "--stdout", "--lint-profile", "standard")
    payload = json.loads(runner.run(*flags).stdout)
    assert payload["status"] == "complete" and not payload["diagnostics"], payload["diagnostics"]
    token, = [row for row in payload["declarations"] if row["name"] == "Token"]
    use, = [row for row in payload["declarations"] if row["name"] == "Use"]
    nodes = [use["documentation"]["markdown"]]
    targets = []
    while nodes:
        node = nodes.pop()
        if node["kind"] == "semantic_link":
            targets.append(node["metadata"]["targetSymbolId"])
        nodes.extend(node["children"])
    assert targets == [token["id"]], targets
    see, = [tag for tag in use["documentation"]["tags"] if tag["name"] == "see"]
    assert see["referenceState"] == "resolved" and see["targetSymbolId"] == token["id"], see
    assert see["navigation"]["symbolKey"] == token["id"], see
    source.write_text("package cli_diagnostics.types\npublic class Other {}\n", encoding="utf-8")
    missing = json.loads(runner.run(*flags, expected=1).stdout)
    assert sorted((d["code"], d["severity"]) for d in missing["diagnostics"]) == [
        ("CJDOC2032", "error"), ("CJDOC3008", "error")]

    source.write_text("package cli_diagnostics.types\npublic func run(x: Int64): Unit {}\n"
                      "public func run(x: String): Unit {}\n", encoding="utf-8")
    (project / "src/api.cj").write_text(
        "package cli_diagnostics\nimport cli_diagnostics.types.run as Alias\n"
        "/** Example.\n * @see Alias\n */\npublic class Use {}\n", encoding="utf-8")
    for rule, expected in (("ambiguous-link", 1), ("unresolved-type-link", 0)):
        (project / "cjdoc.toml").write_text(f'[lint]\nseverity = "off"\n{rule} = "error"\n', encoding="utf-8")
        overloaded = json.loads(runner.run(*flags, expected=expected).stdout)
        use, = [row for row in overloaded["declarations"] if row["name"] == "Use"]
        see, = [tag for tag in use["documentation"]["tags"] if tag["name"] == "see"]
        assert see["referenceState"] == "ambiguous" and see["targetSymbolId"] is None, see
        assert [(d["code"], d["severity"]) for d in overloaded["diagnostics"]] == [("CJDOC3008", "error")] * expected

    # The local declaration ID stays absent even when the catalog resolves
    # the reference. Only the final navigation decision selects the rule.
    (project / "src/api.cj").write_text(
        "package cli_diagnostics\n/** Example.\n * @see outside.run\n */\npublic class Use {}\n", encoding="utf-8")
    catalog = project / "catalog.json"
    catalog.write_text(json.dumps({"schemaVersion": "cjdoc.doc-sources/1", "documents": [
        {"index": "outside.json", "baseUrl": "https://docs.example.test/api"}
    ]}), encoding="utf-8")
    for hrefs, state, errors in (
        ((), "unresolved", {"broken-link": "CJDOC3008", "unresolved-type-link": "CJDOC3008"}),
        (("one.html",), "resolved", {}),
        (("one.html", "two.html"), "ambiguous", {"ambiguous-link": "CJDOC2311"}),
    ):
        (project / "outside.json").write_text(json.dumps({"schemaVersion": "cjdoc.symbol-index/1", "symbols": [
            {"name": "outside.run", "href": href} for href in hrefs
        ]}), encoding="utf-8")
        for rule in ("unresolved-type-link", "ambiguous-link", "broken-link"):
            (project / "cjdoc.toml").write_text(f'[lint]\nseverity = "off"\n{rule} = "error"\n', encoding="utf-8")
            result = runner.run(*flags, "--doc-source", str(catalog), "--deny-warnings", expected=int(rule in errors))
            payload = json.loads(result.stdout)
            assert payload["status"] == ("partial" if rule in errors else "complete"), result.stderr
            expected = [(errors[rule], "error")] if rule in errors else []
            assert [(d["code"], d["severity"]) for d in payload["diagnostics"]] == expected, result.stderr
            use, = [row for row in payload["declarations"] if row["name"] == "Use"]
            see, = [tag for tag in use["documentation"]["tags"] if tag["name"] == "see"]
            assert see["targetSymbolId"] is None, see
            navigation = see["navigation"]
            if state == "resolved":
                assert navigation["state"] == state and navigation["url"] == "https://docs.example.test/api/one.html"
            else:
                assert navigation[0] == state, see


def legacy_see_lint(runner: Runner) -> None:
    project = runner.project("legacy-see", """package cli_diagnostics
/** Related type.
 * @see outside.Type
 */
public class Use {}
""")
    catalog = project / "sources.json"
    catalog.write_text('{"schemaVersion":"cjdoc.doc-sources/1","documents":[]}', encoding="utf-8")
    indexes = "".join(f'[external-docs.{name}]\nindex = "{name}.json"\n'
                      'base-url = "https://docs.example.test/api"\n' for name in ("left", "right"))

    def index(name: str, href: str) -> None:
        (project / f"{name}.json").write_text(json.dumps({"schemaVersion": "cjdoc.symbol-index/1",
            "symbols": [{"name": "outside.Type", "href": href}]}), encoding="utf-8")

    index("left", "one.html")
    index("right", "two.html")
    for level in ("off", "warning", "error"):
        (project / "cjdoc.toml").write_text(
            indexes + '[lint]\nseverity = "off"\nunresolved-type-link = "error"\n'
            f'ambiguous-link = "{level}"\n', encoding="utf-8")
        for extra, code in (((), "CJDOC3008"), (("--doc-source", str(catalog)), "CJDOC2311")):
            result = runner.check(project, *extra, expected=int(level == "error"))
            expected = [] if level == "off" else [(level, code)]
            assert [(s, c) for s, c, _ in diagnostics(result)] == expected, result.stderr

    index("right", "one.html")
    assert not diagnostics(runner.check(project, "--deny-warnings"))


def legacy_inline_lint(runner: Runner) -> None:
    project = runner.project("legacy-inline", """package cli_diagnostics
/** See {@link Token}. */
public class Use {}
""")
    catalog = project / "sources.json"
    catalog.write_text('{"schemaVersion":"cjdoc.doc-sources/1","documents":[]}', encoding="utf-8")
    config = ('[external-docs.partner]\nindex = "index.json"\nbase-url = "https://docs.example.test/api"\n'
              '[lint]\nseverity = "off"\n')
    # Raw lookup finds one URL. Binding also considers the package-qualified name.
    for href in ("one.html", "two.html"):
        (project / "index.json").write_text(json.dumps({"schemaVersion": "cjdoc.symbol-index/1", "symbols": [
            {"name": "Token", "href": "one.html"}, {"name": "cli_diagnostics.Token", "href": href},
        ]}), encoding="utf-8")
        for rule in ("ambiguous-link", "unresolved-type-link"):
            (project / "cjdoc.toml").write_text(config + f'{rule} = "error"\n', encoding="utf-8")
            conflict = href == "two.html" and rule == "ambiguous-link"
            for extra, code in (((), "CJDOC2030"), (("--doc-source", str(catalog)), "CJDOC2311")):
                result = runner.check(project, *extra, "--deny-warnings", expected=int(conflict))
                assert [(s, c) for s, c, _ in diagnostics(result)] == [("error", code)] * conflict, result.stderr


def deprecation_link_lint(runner: Runner) -> None:
    project = runner.project("deprecation-link-lint", """package cli_diagnostics
/** Old API.
 * @deprecated Use {@link Current} instead of {@link Retired} or {@link many}.
 * @note See {@link Related}.
 */
public class Legacy {}
public class Current {}
public func many(x: Int64): Unit {}
public func many(x: String): Unit {}
""")
    catalog = project / "sources.json"
    catalog.write_text('{"schemaVersion":"cjdoc.doc-sources/1","documents":[]}', encoding="utf-8")
    for override in ("off", "warning", "error"):
        (project / "cjdoc.toml").write_text(
            f'[lint]\nseverity = "off"\nunresolved-type-link = "{override}"\nambiguous-link = "{override}"\n',
            encoding="utf-8")
        for flags, codes in (((), ["CJDOC2030", "CJDOC2032", "CJDOC2032"]),
                             (("--doc-source", str(catalog)), ["CJDOC2311"] * 3)):
            result = runner.check(project, *flags, "--lint-profile", "standard", expected=int(override == "error"))
            found = diagnostics(result)
            expected = [] if override == "off" else [(override, code) for code in codes]
            assert sorted((level, key) for level, key, _ in found) == expected, result.stderr
            if not flags and expected:
                assert all(sum(f"'{name}'" in message for _, _, message in found) == 1
                           for name in ("Retired", "Related", "many")), result.stderr


def catalog_link_lint(runner: Runner) -> None:
    project = runner.project("catalog-link-lint", """package cli_diagnostics
/** Link {@link Missing} and {@link many}. */
public func use(item: Unknown): Unit {}
public func many(i: Int64): Unit {}
public func many(i: String): Unit {}
""")
    catalog = project / "sources.json"
    catalog.write_text('{"schemaVersion":"cjdoc.doc-sources/1","documents":[]}', encoding="utf-8")
    flags = ("--doc-source", str(catalog))
    for profile, settings, unresolved, ambiguous in (
        ("standard", "", "warning", "warning"),
        ("strict", "", "error", "error"),
        ("strict", 'severity = "warning"', "warning", "warning"),
        ("standard", 'severity = "error"', "error", "error"),
        ("standard", 'severity = "off"', None, None),
        ("strict", 'severity = "off"', None, None),
        ("off", 'severity = "error"', None, None),
        ("standard", 'severity = "off"\nunresolved-type-link = "warning"', "warning", None),
        ("strict", 'severity = "off"\nambiguous-link = "error"', None, "error"),
    ):
        (project / "cjdoc.toml").write_text("[lint]\n" + settings + "\n", encoding="utf-8")
        denied = ("--deny-warnings",) if not unresolved and not ambiguous else ()
        result = runner.check(project, *flags, "--lint-profile", profile, *denied,
                              expected=int("error" in (unresolved, ambiguous)))
        found = [(code, level) for level, code, _ in diagnostics(result)
                 if code in ("CJDOC2030", "CJDOC2031", "CJDOC2032", "CJDOC2310", "CJDOC2311")]
        expected = [(code, level) for code, level in (
            ("CJDOC2310", unresolved), ("CJDOC2311", unresolved), ("CJDOC2311", ambiguous)) if level]
        assert sorted(found) == sorted(expected), (profile, settings, result.stderr)
    captured = runner.generate(project, *flags, "--deny-warnings")
    use = next(row for row in captured["declarations"] if row["name"] == "use")
    assert use["parameters"][0]["type"]["navigation"][0] == "unresolved", use["parameters"]


def tag_lint_severity(runner: Runner) -> None:
    project = runner.project("tag-lint-severity", """package cli_diagnostics

/**
 * Starts the operation.
 *
 * @param missing a selector not declared as a parameter
 * @return mentions a result despite a Unit declaration
 * @requires
 */
public func startOperation(): Unit {}
""")
    rules = {"unknown-param": "CJDOC3001", "unexpected-return": "CJDOC3023", "incomplete-contract": "CJDOC3043"}
    default = runner.check(project, "--lint-profile", "standard", "--deny-warnings", expected=1)
    assert {code for severity, code, _ in diagnostics(default) if severity == "warning"} >= set(
        rules.values()), default.stderr

    config = project / "cjdoc.toml"
    global_off = '[lint]\nseverity = "off"\n'
    for profile in ("standard", "strict"):
        config.write_text(global_off, encoding="utf-8")
        suppressed = runner.check(project, "--lint-profile", profile, "--deny-warnings")
        assert not diagnostics(suppressed), suppressed.stderr
        for rule, code in rules.items():
            for level in ("warning", "error"):
                config.write_text(global_off + f'{rule} = "{level}"\n', encoding="utf-8")
                flags = ("--deny-warnings",) if level == "warning" else ()
                restored = runner.check(project, "--lint-profile", profile, *flags, expected=1)
                assert [(s, c) for s, c, _ in diagnostics(restored)] == [(level, code)], restored.stderr


def ordinal_markdown_replay(runner: Runner) -> None:
    project = runner.project("ordinal-markdown", """package cli_diagnostics

public enum Maybe<T> {
    | None
    | Some(T)
}
""")
    captured = runner.generate(project)
    case = next(row for row in captured["declarations"]
                if row["kind"] == "enumCase" and row["name"] == "Some")
    parameter_type = case["parameters"][0]["type"]
    assert parameter_type["spelling"] == "T", parameter_type
    spelling = "T`<em>literal type</em>"
    parameter_type["spelling"] = spelling
    from doc_ir_v23_fixture import encode_v23_bundle
    input_file = project / "captured-doc-ir"
    encode_v23_bundle(captured, input_file)

    output = runner.root / "ordinal-markdown-replay"
    runner.run("render", "--input", str(input_file), "--format", "markdown",
               "--locale", "en", "--output", str(output))
    row = f"- Parameter `#0`: ``{spelling}``"
    artifacts = (output / "markdown/symbols").glob("*.md")
    assert any(row in artifact.read_text(encoding="utf-8").splitlines() for artifact in artifacts), row


def ordinal_translation_coverage(runner: Runner) -> None:
    project = runner.project("ordinal-translations", """package cli_diagnostics

/**
 * 形状。
 * @summary[lang=en] A shape.
 */
public enum Shape {
    /**
     * 圆。
     * @summary[lang=en] A circle.
     * @param #0 半径
     * @param[lang=en] #0 radius
     * @param _1 高度
     * @param[lang=en] #1 height
     * @param[lang=en] #2 depth
     */
    | Circle(Float64, Float64, Float64)
}
""", '[i18n]\ndefault-language = "zh-CN"\nlanguages = ["zh-CN", "en"]\n')
    english = runner.check(project, "--require-language", "en")
    assert [(code, message) for _, code, message in diagnostics(english) if code == "CJDOC3108"] == [
        ("CJDOC3108", "language zh-CN: param '#2' has missing documentation"),
    ], english.stderr
    chinese = runner.check(project, "--require-language", "zh-CN", expected=1)
    coverage_error = ("error", "CJDOC3111", "language zh-CN translation coverage 80% is below 100%")
    assert coverage_error in diagnostics(chinese), chinese.stderr


def ordinal_translation_conflicts(runner: Runner) -> None:
    project = runner.project("ordinal-conflicts", """package cli_diagnostics

/**
 * 形状。
 * @summary[lang=en] A shape.
 */
public enum Shape {
    /**
     * 圆。
     * @summary[lang=en] A circle.
     * @param #0 原文半径
     * @param[lang=en] _0 disputed radius one
     * @param[lang=en] #0 disputed radius two
     */
    | Circle(Float64)
    /**
     * 矩形。
     * @summary[lang=en] A rectangle.
     * @param _0 原文宽度
     * @param[lang=en] #0 disputed width one
     * @param[lang=en] _0 disputed width two
     */
    | Rectangle(Float64)
    /**
     * 原文冲突。
     * @summary[lang=en] A conflicting original.
     * @param _0 disputed original one
     * @param #0 disputed original two
     */
    | AmbiguousOriginal(Float64)
    /**
     * 原文冲突但有译文。
     * @summary[lang=en] A usable translation.
     * @param #0 disputed original three
     * @param _0 disputed original four
     * @param[lang=en] #0 usable payload translation
     */
    | TranslatedOriginal(Float64)
}
""", '[i18n]\ndefault-language = "zh-CN"\nlanguages = ["zh-CN", "en"]\n')
    result = runner.run("generate", "--project", str(project), "--semantic", "source",
                        "--format", "json", "--stdout", "--no-cache", expected=1)
    captured = json.loads(result.stdout)
    cases = {row["name"]: row for row in captured["declarations"] if row["kind"] == "enumCase"}
    conflicted_languages = {"Circle": "en", "Rectangle": "en",
                            "AmbiguousOriginal": "zh-CN", "TranslatedOriginal": "zh-CN"}
    assert cases.keys() == conflicted_languages.keys(), cases.keys()
    case_ids = {row["id"] for row in cases.values()}
    duplicates = [d for d in captured["diagnostics"] if d["code"] == "CJDOC3106"]
    assert len(duplicates) == len(case_ids) and {d["symbolId"] for d in duplicates} == case_ids, result.stderr
    for name, row in cases.items():
        texts = [text for text in row["documentation"]["localizedTexts"]
                 if text["kind"] == "param" and text["language"] == conflicted_languages[name]]
        assert sorted((text["subject"], text["state"]) for text in texts) == [
            ("#0", "conflict"), ("_0", "conflict"),
        ], texts

    for label in ("captured", "legacy", "legacy-mixed"):
        if label != "captured":
            # Earlier captures could accept both spellings as independent
            # records. An empty record does not make the other one unique.
            captured["diagnostics"] = [
                d for d in captured["diagnostics"] if d["code"] not in {"CJDOC3106", "CJDOC3108"}
            ]
            for name, row in cases.items():
                for text in row["documentation"]["localizedTexts"]:
                    if text["kind"] != "param" or text["language"] != conflicted_languages[name]:
                        continue
                    if label == "legacy-mixed" and (text["subject"] == "#0" or name == "AmbiguousOriginal"):
                        text.update(state="empty", text="")
                        text["markdown"]["children"].clear()
                    else:
                        text["state"] = "valid"
        from doc_ir_v23_fixture import encode_v23_bundle
        input_file = project / f"{label}-doc-ir"
        encode_v23_bundle(captured, input_file)
        output = runner.root / f"ordinal-conflicts-{label}"
        runner.run("render", "--input", str(input_file), "--format", "markdown",
                   "--format", "coverage", "--locale", "en", "--output", str(output),
                   expected=1 if label == "captured" else 0)
        report = json.loads((output / "coverage/translations.json").read_text(encoding="utf-8"))
        english = next(language for language in report["languages"] if language["language"] == "en")
        parameters = [entry for entry in english["entries"] if entry["kind"] == "param"]
        assert len(parameters) == len(cases) and {
            (entry["symbolId"], entry["subject"], entry["state"], entry["actualLanguage"])
            for entry in parameters
        } == {
            (cases["Circle"]["id"], "#0", "conflict", "zh-CN"),
            (cases["Rectangle"]["id"], "#0", "conflict", "zh-CN"),
            (cases["AmbiguousOriginal"]["id"], "#0", "conflict", None),
            (cases["TranslatedOriginal"]["id"], "#0", "complete", "en"),
        }, parameters
        content = "\n".join(path.read_text(encoding="utf-8")
                            for path in (output / "markdown/symbols").glob("*.md"))
        assert "原文半径" in content and "原文宽度" in content and "disputed" not in content, label
        assert "usable payload translation" in content, label
        assert content.count("Translation conflict") == 3, label
        assert content.count("Translation conflict; original text") == 2, label


def numeric_messages(runner: Runner) -> None:
    project = runner.project("numeric", QUALITY_SOURCE)
    flags = ("--project", str(project), "--semantic", "source", "--no-cache")

    def reject(command: tuple[str, ...], option: str, value: str, message: str) -> None:
        result = runner.run(*command, option, value, expected=2)
        first = result.stderr.partition("\n")[0]
        assert first == f"error: {message}", (command[0], option, value, first)
        for output in (result.stdout, result.stderr):
            assert "convert failed" not in output, (command[0], option, value, output)

    for command in (("check", *flags), ("generate", *flags, "--format", "json", "--stdout")):
        for option in NUMERIC_OPTIONS:
            for value in INVALID_INTEGERS:
                reject(command, option, value, f"{option} must be an integer")
        for option, values, message in (
                ("--jobs", ("0", "65"), "--jobs must be in 1..64"),
                ("--max-doc-ir-mib", ("0", "65"), "max-doc-ir-mib must be in 1..64"),
                ("--min-symbol-coverage", ("-1", "101"), "coverage thresholds must be in 0..100"),
                ("--min-parameter-coverage", ("-1", "101"), "coverage thresholds must be in 0..100")):
            for value in values:
                reject(command, option, value, message)


def declarations(payload: dict) -> set[str]:
    return {entry["name"] for entry in payload.get("declarations", [])}


def foreign_block_visibility(runner: Runner) -> None:
    project = runner.project("foreign-block", """package cli_diagnostics
/** Marks the start of a range. */
public struct Offset {}
@FastNative
foreign {
    func memmove(destination: CPointer<Byte>, source: CPointer<Byte>, count: UIntNative): CPointer<Byte>
    /** Compares two byte ranges. */
    @Deprecated
    func memcmp(left: CPointer<Byte>, right: CPointer<Byte>, count: UIntNative): Int32
}
/** 只读字节范围。 */
public struct ByteView {}
foreign func strlen(text: CString): UIntNative
""")
    runner.check(project, "--audience", "external", "--lint-profile", "strict")
    # The raw Doc IR includes internal declarations even for the external audience.
    output = runner.root / "foreign-output"
    runner.run("generate", "--project", str(project), "--semantic", "source", "--no-cache",
               "--audience", "external", "--format", "html", "--output", str(output))
    external = json.loads((output / "html/agent/docs.json").read_text(encoding="utf-8"))
    assert declarations(external) == {"Offset", "ByteView"}, declarations(external)
    view, = [item for item in external["declarations"] if item["name"] == "ByteView"]
    assert view["qualifiedName"] == "cli_diagnostics.ByteView"
    assert view["kind"] == "struct" and view["documentation"]["summary"] == "只读字节范围。"
    complete = runner.generate(project, "--audience", "all")
    for document in (external, complete):
        assert document["status"] == "complete", document["diagnostics"]
        assert document["apiCollectionState"] == "resolved", document["diagnostics"]

    assert declarations(complete) == {"Offset", "ByteView", "memmove", "memcmp", "strlen"}, declarations(complete)
    functions = [item for item in complete["declarations"] if item["kind"] == "function"]
    assert sorted(item["name"] for item in functions) == ["memcmp", "memmove", "strlen"]
    assert all(item["visibility"] == "internal" for item in functions)
    compare, = [item for item in functions if item["name"] == "memcmp"]
    assert compare["headerSpelling"].startswith("@Deprecated\n    func memcmp(")
    assert {a["spelling"] for a in compare["annotations"]} == {"@FastNative", "@Deprecated"}
    assert "Compares two byte ranges." in compare["documentation"]["rawText"]
    assert [param["name"] for param in compare["parameters"]] == ["left", "right", "count"]


def cfg_diagnostics(payload: dict) -> list[str]:
    return [entry["message"] for entry in payload.get("diagnostics", [])
            if entry["code"] == "CJDOC1019"]


def check_cfg_guides(repo: Path) -> None:
    # Require the concrete mismatch and its remedy together in prose on each
    # page. Mentions elsewhere (such as the diagnostics table) do not suffice.
    for path, (generation, remedy) in zip(CFG_GUIDES, CFG_GUIDE_CLAIMS, strict=True):
        text = (repo / path).read_text(encoding="utf-8")
        paragraphs = re.split(r"\n[ \t]*\n", NON_PROSE.sub("\n", text))
        required = (generation, "`--check-examples`", "示例需要编译", "`CJDOC3031`",
                    "cfg 'os=Windows' does not match compiler target 'os=Linux'", remedy)
        if not any(all(fragment in paragraph for fragment in required)
                   for paragraph in (" ".join(block.split()) for block in paragraphs)):
            raise ValueError(f"{path}: missing non-host --cfg / --check-examples "
                             "CJDOC3031 paragraph with remedy")


def cfg_selection(runner: Runner) -> None:
    project = runner.project("cfg", CFG_SOURCE.replace("__ARCH__", host_arch()))
    default = runner.generate(project)
    names = declarations(default)
    assert {"linuxOnly", "archHost", "debugOnly"} & names == set(), names
    messages = cfg_diagnostics(default)
    for name, options in (("os", "Linux, Windows, macOS, iOS"),
                          ("arch", "x86_64, aarch64, arm"), ("debug", "true, false")):
        hint = f"no {name} condition value was provided; available values: {options}"
        assert any(hint in message for message in messages), messages
    assert any("undefined condition 'missing'" in message for message in messages), messages
    assert default["status"] == "partial", default["status"]

    linux = runner.generate(project, "--cfg", "os=Linux")
    assert "linuxOnly" in declarations(linux) and "archHost" not in declarations(linux)
    assert "no arch condition value was provided" in "\n".join(cfg_diagnostics(linux))

    arch = runner.generate(project, "--cfg", f"arch={host_arch()}")
    assert "archHost" in declarations(arch) and "linuxOnly" not in declarations(arch)
    other_arch = "aarch64" if host_arch() == "x86_64" else "x86_64"
    incompatible = runner.generate(project, "--cfg", f"arch={other_arch}")
    assert "archHost" not in declarations(incompatible)
    assert not any("arch condition value" in message for message in cfg_diagnostics(incompatible))

    enabled = runner.generate(project, "--cfg", "debug=true")
    assert "debugOnly" in declarations(enabled)
    disabled = runner.generate(project, "--cfg", "debug=false")
    assert "debugOnly" not in declarations(disabled)

    windows = runner.generate(project, "--cfg", "os=Windows")
    assert "linuxOnly" not in declarations(windows)

    # This fixture has exactly one undecided declaration. Resolving its
    # selector must restore complete, not just add the missing declaration.
    status_project = runner.project("cfg-status-recovery", """package cli_diagnostics

public func common(): Int64 { 0 }

@When[os == "Linux"]
public func linuxOnly(): Int64 { 1 }
""")
    undecided = runner.generate(status_project)
    assert declarations(undecided) == {"common"} and undecided["status"] == "partial", undecided
    messages = cfg_diagnostics(undecided)
    assert len(messages) == 1 and "no os condition value was provided" in messages[0], messages
    decided = runner.generate(status_project, "--cfg", "os=Linux")
    assert declarations(decided) == {"common", "linuxOnly"} and decided["status"] == "complete", decided
    assert not cfg_diagnostics(decided)

    # In both forms the branch containing `os` is already known, so only the
    # remaining undefined condition can affect selection.
    for debug, inner, outer in (("false", "&&", "||"), ("true", "||", "&&")):
        short_circuit = runner.project(f"cfg-short-circuit-{debug}", f"""package cli_diagnostics

@When[(os == "Linux" {inner} debug) {outer} feature == "extra"]
public func available(): Int64 {{ 1 }}
""")
        unresolved = runner.generate(short_circuit, "--cfg", f"debug={debug}")
        messages = cfg_diagnostics(unresolved)
        assert len(messages) == 1 and "undefined condition 'feature'" in messages[0], messages
        assert "available" not in declarations(unresolved)
        assert unresolved["status"] == "partial", unresolved["status"]
        selected = runner.generate(short_circuit, "--cfg", f"debug={debug}",
                                   "--cfg", "feature=extra")
        assert "available" in declarations(selected)
        assert not cfg_diagnostics(selected)
        assert selected["status"] == "complete", selected["status"]

    feature = runner.generate(project, "--cfg", "feature=extra")
    assert "featureOnly" in declarations(feature)
    undefined_selected = runner.generate(project, "--cfg", "missing=true")
    assert "missingCondition" in declarations(undefined_selected)

    conflict = runner.run("generate", "--project", str(project), "--semantic", "source",
                          "--format", "json", "--stdout", "--no-cache",
                          "--cfg", "os=Linux", "--cfg", "os=Windows", expected=2)
    assert "conflicting cfg values for 'os'" in conflict.stderr, conflict.stderr

    example = runner.project("cfg-examples", CFG_SOURCE.replace("__ARCH__", host_arch()).replace(
        "/** Common API. */\npublic func common",
        "/**\n * Common API.\n * @example Basic\n * ```cangjie\n"
        " * let result = common()\n * ```\n */\npublic func common"))
    mismatch = runner.check(example, "--check-examples", "--cfg",
                            f"os={non_host_os()}", expected=1)
    assert "does not match compiler target" in mismatch.stderr, mismatch.stderr
    assert ("error", "CJDOC3031") in [(s, c) for s, c, _ in diagnostics(mismatch)], mismatch.stderr

    source = example / "src/api.cj"
    source.write_text(source.read_text(encoding="utf-8").replace(
        " * @example Basic", " * @note Host compilation only.\n * @example Basic"), encoding="utf-8")
    noted = runner.check(example, "--check-examples", "--cfg", f"os={non_host_os()}", expected=1)
    assert "does not match compiler target" in noted.stderr and "error[CJDOC3031]" in noted.stderr, noted.stderr

    no_examples = runner.project("cfg-no-examples",
                                 "package cli_diagnostics\npublic func common(): Int64 { 1 }\n")
    unchecked = runner.check(no_examples, "--check-examples", "--cfg", f"os={non_host_os()}")
    assert not any(code == "CJDOC3031" for _, code, _ in diagnostics(unchecked)), unchecked.stderr


def external_index_diagnostics(runner: Runner) -> None:
    project = runner.project("external-index", QUALITY_SOURCE)
    index = project / "docs" / "partner symbols.json"
    index.parent.mkdir()
    invalid = {"BadType": 42, "Null": None, "BadPath": "entry.html\n#bad"}
    invalid.update({f"BadWhitespace{index}": "bad path.html" for index in range(10)})
    index.write_text(json.dumps({
        "schemaVersion": "cjdoc.symbol-index/1",
        "symbols": [
            {"qualifiedName": "cli_diagnostics.echo", "href": "echo.html"},
            *({"qualifiedName": f"cli_diagnostics.{name}", "href": href}
              for name, href in invalid.items()),
            {"qualifiedName": "cli_diagnostics.Missing"},
            {"name": "Misspelled", "herf": "mistyped.html"},
            {"canonicalId": "legacy-identifier", "href": "invalid path.html"},
            {"canonicalId": "private/record.cj", "href": "invalid path.html"},
            {"qualifiedName": "Q" * 512, "href": None},
            {"qualifiedName": "Q" * 513, "href": None},
            {"qualifiedName": "Q" * 512 + "Z", "href": None},
            {"qualifiedName": "A" + "名" * 171, "href": None},
            {"qualifiedName": "Q" * 513, "name": "Short", "href": None},
        ],
    }), encoding="utf-8")
    unsafe_label = "partner\u2028symbols.json"
    (index.parent / unsafe_label).write_bytes(index.read_bytes())
    sibling_index = runner.root / index.name
    sibling_index.write_bytes(index.read_bytes())
    expected = [f"cli_diagnostics.{name}" for name in invalid]
    expected.extend(("cli_diagnostics.Missing", "Misspelled", "legacy-identifier"))
    position = len(expected) + 2  # One valid entry precedes the rejected records.
    expected.extend((f"(record #{position})", "Q" * 512, "Q" * 480 + f"... (record #{position + 2})",
                     "Q" * 480 + f"... (record #{position + 3})",
                     "A" + "名" * 159 + f"... (record #{position + 4})", "Short"))
    labels = [
        (index.as_posix(), index.name),
        ("docs/partner symbols.json", "docs/partner symbols.json"),
        ("./docs/partner symbols.json", "docs/partner symbols.json"),
        (f"../{sibling_index.name}", sibling_index.name),
        (f"docs/{unsafe_label}", "configured index"),
    ]
    if os.name != "nt":
        # A literal backslash is part of the leaf on POSIX, not a separator.
        backslash_name = r"partner\symbols.json"
        (index.parent / backslash_name).write_bytes(index.read_bytes())
        labels.append((f"docs/{backslash_name}", backslash_name))
        labels.append(("docs/partner:v2.json", "partner:v2.json"))
        for name, label in (("partner:v2.json", "partner:v2.json"),
                            (r"D:\Users\example-user\symbols.json", "configured index")):
            unusual = index.parent / name
            unusual.write_bytes(index.read_bytes())
            labels.append((unusual.as_posix(), label))
    for configured_path, display_name in labels:
        (project / "cjdoc.toml").write_text(
            '[external-docs.partner]\n'
            f'index = {json.dumps(configured_path, ensure_ascii=False)}\n'
            'base-url = "https://docs.example.test/api"\n', encoding="utf-8")
        payload = runner.generate(project)
        warnings = [(entry["severity"], entry["message"]) for entry in payload["diagnostics"]
                    if entry["code"] == "CJDOC2313"]
        label = f"external documentation index '{display_name}': invalid href for record"
        assert sorted(warnings) == sorted(("warning", f"{label} '{name}'") for name in expected), warnings
        reference, = payload["externalDocumentation"]
        assert reference["state"] == "available" and reference["url"].endswith("/echo.html"), reference
        assert reference["index"].removeprefix("./") == display_name, reference

    incomplete = runner.project("external-index-incomplete", QUALITY_SOURCE)
    broken = incomplete / "docs" / "mixed.json"
    broken.parent.mkdir()
    entries = [{"qualifiedName": "cli_diagnostics.echo", "href": "echo.html"},
               {"qualifiedName": "cli_diagnostics.BadHref", "href": "invalid\npath.html"}, 0]
    (incomplete / "cjdoc.toml").write_text(
        '[external-docs.partner]\nindex = "docs/mixed.json"\n'
        'base-url = "https://docs.example.test/api"\n', encoding="utf-8")
    for rows in (entries, entries[::-1]):
        broken.write_text(json.dumps({"schemaVersion": "cjdoc.symbol-index/1", "symbols": rows}), encoding="utf-8")
        payload = runner.generate(incomplete)
        warnings = [entry["message"] for entry in payload["diagnostics"] if entry["code"] == "CJDOC2313"]
        assert warnings == ["external documentation index 'docs/mixed.json': "
                            "invalid href for record 'cli_diagnostics.BadHref'"], warnings
        echo, = [decl["id"] for decl in payload["declarations"] if decl["qualifiedName"] == "cli_diagnostics.echo"]
        reference, = [ref for ref in payload["externalDocumentation"] if ref["symbolId"] == echo]
        assert reference["state"] == "unavailable" and not reference["url"], reference


def check_structured_hrefs(runner: Runner) -> None:
    project = runner.project("structured-hrefs", QUALITY_SOURCE + "\npublic class Another {}\n")
    site = runner.root / "structured-site"
    runner.run("generate", "--project", str(project), "--semantic", "source", "--format", "html",
               "--output", str(site), "--no-cache")
    inventory = json.loads((site / "html/symbol-index.json").read_bytes())
    assert inventory["schemaVersion"] == "cjdoc.symbol-index/2"
    catalog = project / "catalog.json"
    base = "https://docs.example.test/api"
    catalog.write_text(json.dumps({"schemaVersion": "cjdoc.doc-sources/1", "documents": [
        {"index": "structured.json", "baseUrl": base}
    ]}), encoding="utf-8")

    def load() -> dict:
        (project / "structured.json").write_text(json.dumps(inventory), encoding="utf-8")
        return runner.generate(project, "--doc-source", str(catalog))

    valid = load()
    assert [item["baseUrl"] for item in valid["documentSets"]] == [base]
    assert not any(d["code"] in ("CJDOC2312", "CJDOC2313") for d in valid["diagnostics"])
    # A valid entry between two rejected ones cannot make part of a v2 index usable.
    first, _, last = inventory["entries"]
    first["href"] = "bad path.html"
    last["href"] = None
    entries = inventory["entries"]
    prefix = "external documentation index 'structured.json': invalid href for record"
    expected = sorted(("warning", f"{prefix} '{row['qualifiedName']}'") for row in (first, last))
    hidden = dict(entries[1], visibility="private", href="bad\npath.html")
    missing_arrays = [{k: v for k, v in first.items() if k != "references"}, hidden,
                      {k: v for k, v in last.items() if k != "typeNavigations"}]
    wrong_identity = [dict(first, identity="wrong"), hidden, dict(last, documentSetId="wrong")]
    for rows in (entries, [None, *entries], [dict(entries[1], identity="wrong"), *entries],
                 missing_arrays, wrong_identity):
        inventory["entries"] = rows
        rejected = load()
        assert not rejected["documentSets"]
        assert any(d["code"] == "CJDOC2312" for d in rejected["diagnostics"])
        warnings = [(d["severity"], d["message"]) for d in rejected["diagnostics"] if d["code"] == "CJDOC2313"]
        assert sorted(warnings) == expected, warnings


def check_invalid_href_batches(runner: Runner) -> None:
    project = runner.project("href-batches", QUALITY_SOURCE,
                             '[external-docs.partner]\nindex = "partner.json"\n'
                             'base-url = "https://docs.example.test/api"\n')
    index = project / "partner.json"
    for count in (4095, 4096, 4097):
        names = [f"Bad{number}" for number in range(count)]
        index.write_text(json.dumps({"schemaVersion": "cjdoc.symbol-index/1", "symbols": [
            {"qualifiedName": "cli_diagnostics.echo", "href": "echo.html"},
            *({"name": name, "href": "bad path.html"} for name in names),
        ]}), encoding="utf-8")
        payload = runner.generate(project)
        warnings = [d for d in payload["diagnostics"] if d["code"] == "CJDOC2313"]
        assert 0 < len(warnings) <= 4096, len(warnings)
        reported = []
        for warning in warnings:
            assert warning["severity"] == "warning" and warning["message"].startswith(
                "external documentation index 'partner.json': invalid href for record"), warning
            reported.extend(re.findall(r"'(Bad[0-9]+)'", warning["message"]))
        assert sorted(reported) == sorted(names), (count, len(reported))
        reference, = payload["externalDocumentation"]
        assert reference["state"] == "available" and reference["url"].endswith("/echo.html"), reference


def check_bounded_lint_exit(runner: Runner, catalog: Path) -> None:
    # The oversized index forces the same bounded fallback for every severity.
    # Do not use --deny-warnings: CJDOC3027 alone must not decide the outcome.
    project = runner.project("bounded-lint", QUALITY_SOURCE)
    for level in ("off", "warning", "error"):
        (project / "cjdoc.toml").write_text(f'[lint]\nseverity = "{level}"\n', encoding="utf-8")
        for command in ("generate", "check"):
            output = ["--format", "json", "--stdout"] if command == "generate" else []
            result = runner.run(command, "--project", str(project), "--semantic", "source", "--no-cache",
                                "--doc-source", str(catalog), "--max-doc-ir-mib", "1",
                                "--lint-profile", "standard", *output, expected=int(level == "error"))
            found = [(s, c) for s, c, _ in diagnostics(result)]
            assert found.count(("warning", "CJDOC3027")) == 1
            trivial = sorted((s, c) for s, c in found if c in TRIVIAL_RULES.values())
            assert trivial == ([] if level == "off" else sorted((level, c) for c in TRIVIAL_RULES.values())), trivial
            if output:
                assert json.loads(result.stdout)["apiCollectionState"] == "unavailable"
            else:
                assert not result.stdout


def check_reserved_navigation_error(runner: Runner, catalog: Path) -> None:
    # 4095 href warnings leave one slot. Only an enabled error outranks
    # the invalid replacement on the first declaration.
    first = "package cli_diagnostics\n/** First.\n * @replacement Alternate\n */\npublic class Alpha {}\n"
    missing = "/** See {@link Missing}. */\npublic class Zed {}\n"
    overloaded = ("/** See {@link many}. */\npublic class Zed {}\n"
                  "public func many(i: Int64): Unit {}\npublic func many(i: String): Unit {}\n")
    for label, source, rule, expected in (
        ("off", missing, "", ("warning", "CJDOC3138")),
        ("missing", missing, "unresolved-type-link", ("error", "CJDOC2311")),
        ("type", "public func zz(value: Missing): Unit {}\n", "unresolved-type-link", ("error", "CJDOC2310")),
        ("ambiguous", overloaded, "ambiguous-link", ("error", "CJDOC2311")),
    ):
        settings = '[lint]\nseverity = "off"\n' + (f'{rule} = "error"\n' if rule else "")
        project = runner.project("reserved-" + label, first + source, settings)
        result = runner.check(project, "--doc-source", str(catalog), "--lint-profile", "standard", expected=int(bool(rule)))
        found = [(s, c) for s, c, _ in diagnostics(result)]
        assert found.count(("warning", "CJDOC2313")) == 4095
        assert [(s, c) for s, c in found if c != "CJDOC2313"] == [expected], label


def check_strict_navigation_limit(runner: Runner) -> None:
    project = runner.project("strict-hrefs", "package cli_diagnostics\npublic func use(value: Missing): Unit {}\n")
    catalog = project / "docs.json"
    catalog.write_text(json.dumps({"schemaVersion": "cjdoc.doc-sources/1", "documents": [
        {"index": f"{number}.json", "baseUrl": f"https://{number}.example.test/api"} for number in (1, 2)
    ]}), encoding="utf-8")
    # Each label fills its own warning. The second inventory is unavailable.
    (project / "1.json").write_text(json.dumps({
        "schemaVersion": "cjdoc.symbol-index/1",
        "symbols": [{"name": f"Bad{i:04}" + "a" * 250, "href": "bad url"} for i in range(4095)],
    }), encoding="utf-8")
    result = runner.run("generate", "--project", str(project), "--semantic", "source",
                        "--doc-source", str(catalog), "--lint-profile", "strict", "--format", "json",
                        "--stdout", "--no-cache", expected=1)
    diagnostics = [d for d in json.loads(result.stdout)["diagnostics"] if d["code"].startswith("CJDOC23")]
    assert len(diagnostics) <= 4096
    assert any(d["code"] == "CJDOC2310" and d["severity"] == "error" and "Missing" in d["message"]
               for d in diagnostics)
    warnings = [d["message"] for d in diagnostics if d["code"] == "CJDOC2313"]
    assert any("diagnostic limit reached" in message for message in warnings)
    assert all("external documentation index '1.json': invalid href for record" in message for message in warnings)
    assert sorted(re.findall(r"'(Bad[0-9]{4}a+)'", "\n".join(warnings))) == [
        f"Bad{i:04}" + "a" * 250 for i in range(4095)]
    assert any(d["code"] == "CJDOC2312" for d in diagnostics)

    # The names alone exceed 1 MiB. The bounded snapshot cannot carry them,
    # but generate and check must still identify the rejected records once.
    for command in ("generate", "check"):
        output = ["--format", "json", "--stdout"] if command == "generate" else []
        limited = runner.run(command, "--project", str(project), "--semantic", "source", "--no-cache",
                             "--doc-source", str(catalog), "--max-doc-ir-mib", "1", "--deny-warnings",
                             *output, expected=1)
        assert "warning[CJDOC3027]" in limited.stderr
        if output:
            assert len(limited.stdout.encode("utf-8")) <= 1024 * 1024
            assert json.loads(limited.stdout)["apiCollectionState"] == "unavailable"
        else:
            assert not limited.stdout
        report = [line for line in limited.stderr.splitlines() if line.startswith("warning[CJDOC2313]")]
        assert len(report) <= 4096 and all("index '1.json'" in line for line in report)
        assert sorted(re.findall(r"'(Bad[0-9]{4}a+)'", "\n".join(report))) == [
            f"Bad{i:04}" + "a" * 250 for i in range(4095)]

    # Crossing the warning limit must not replace safe names with ordinals.
    single = project / "single.json"
    single.write_text(json.dumps({"schemaVersion": "cjdoc.doc-sources/1", "documents": [
        {"index": "1.json", "baseUrl": "https://1.example.test/api"}
    ]}), encoding="utf-8")
    check_bounded_lint_exit(runner, single)
    check_reserved_navigation_error(runner, single)
    for count in (4095, 4096, 4097):
        names = [f"Bad{i:04}" + "a" * 250 for i in range(count)]
        (project / "1.json").write_text(json.dumps({
            "schemaVersion": "cjdoc.symbol-index/1",
            "symbols": [{"name": name, "href": "bad url"} for name in names],
        }), encoding="utf-8")
        payload = runner.generate(project, "--doc-source", str(single))
        warnings = [d["message"] for d in payload["diagnostics"] if d["code"] == "CJDOC2313"]
        assert len(warnings) <= 4096 and all("index '1.json'" in message for message in warnings)
        assert sorted(re.findall(r"'(Bad[0-9]{4}a+)'", "\n".join(warnings))) == names
        assert re.findall(r"record #(\d+)", "\n".join(warnings)) == (["4097"] if count == 4097 else [])

    # Once the first index fills the warning budget, the second still
    # reports its own safe names and the exact positions of its bad rows.
    (project / "2.json").write_text(json.dumps({
        "schemaVersion": "cjdoc.symbol-index/1", "symbols": [
            {"name": "BadStart", "href": "bad url"},
            {"name": "Valid", "href": "valid.html"},
            {"name": "BadEnd", "href": None}, {"name": "Missing"},
            {"name": "private/record", "href": None}, {}, {"name": "末尾", "href": None},
        ]
    }), encoding="utf-8")
    payload = runner.generate(project, "--doc-source", str(catalog))
    warnings = [d["message"] for d in payload["diagnostics"] if d["code"] == "CJDOC2313"]
    assert len(warnings) <= 4096
    second, = [message for message in warnings if "index '2.json'" in message]
    assert all(f"'{name}'" in second for name in ("BadStart", "BadEnd", "Missing", "末尾")), second
    assert "record #1, records #3-#7" in second and "diagnostic limit reached" in second, second
    assert "private/record" not in second and "Valid" not in second, second

    # Earlier dependency warnings must leave room for both index labels
    # and the strict unresolved-type error.
    (project / "cjpm.toml").write_text(MANIFEST + "\n[dependencies]\n" + "".join(
        f'dep{i} = {{path = "./absent{i}"}}\n' for i in range(4094)), encoding="utf-8")
    for number in (1, 2):
        (project / f"{number}.json").write_text(json.dumps({
            "schemaVersion": "cjdoc.symbol-index/1", "symbols": [{"name": f"Bad{number}", "href": None}],
        }), encoding="utf-8")
    result = runner.run("generate", "--project", str(project), "--semantic", "source",
                        "--doc-source", str(catalog), "--lint-profile", "strict", "--format", "json",
                        "--stdout", "--no-cache", expected=1)
    diagnostics = [d for d in json.loads(result.stdout)["diagnostics"] if d["code"].startswith("CJDOC23")]
    assert len(diagnostics) <= 4096 and any(d["code"] == "CJDOC2302" for d in diagnostics)
    assert any(d["code"] == "CJDOC2310" and d["severity"] == "error" and "Missing" in d["message"]
               for d in diagnostics)
    assert sorted(d["message"] for d in diagnostics if d["code"] == "CJDOC2313") == [
        f"external documentation index '{i}.json': invalid href for record 'Bad{i}'" for i in (1, 2)]


def external_index_publication(runner: Runner) -> None:
    project = runner.project("external-index-publication", QUALITY_SOURCE)
    indexes = {
        "relative": ("docs/missing.json", "docs/missing.json"),
        "absolute": ((project / "private-folder" / "absent.json").as_posix(), "absent.json"),
    }
    if os.name != "nt":
        # A foreign path can be a single filename on POSIX. Neither the
        # snapshot nor its consumers should display it as an index label.
        indexes["drive"] = (r"C:\Users\example-user\symbols.json", "configured index")
        indexes["share"] = (r"\\files.example.test\private-folder\index.json", "configured index")
    config = "".join(
        f'[external-docs.{name}]\nindex = {json.dumps(path, ensure_ascii=False)}\n'
        'base-url = "https://docs.example.test/api"\n' for name, (path, _) in indexes.items())
    (project / "cjdoc.toml").write_text(config, encoding="utf-8")
    output = runner.root / "external-index-output"
    runner.run("generate", "--project", str(project), "--semantic", "source", "--no-cache",
               "--lint-profile", "off", "--format", "json", "--format", "html", "--format", "markdown",
               "--output", str(output))
    exported = runner.run("export", "--input", str(output / "doc-ir"), "--format", "json", "--stdout")
    references = json.loads(exported.stdout)["externalDocumentation"]
    assert {ref["name"] for ref in references} == indexes.keys()
    for ref in references:
        assert ref["state"] == "unavailable" and ref["index"] == indexes[ref["name"]][1], ref
    for directory, pattern in (("html", "*.html"), ("markdown", "*.md")):
        pages = "\n".join(path.read_text(encoding="utf-8") for path in (output / directory).rglob(pattern))
        for _, label in indexes.values():
            assert label in pages, (directory, label)
        assert "private-folder" not in pages and "example-user" not in pages, directory
    entries = json.loads((output / "html/search-index.json").read_bytes())["entries"]
    assert {(ref["name"], ref["index"]) for entry in entries for ref in entry.get("externalDocs", [])} == {
        (name, label) for name, (_, label) in indexes.items()}


def external_index_original_fixture(runner: Runner, repo: Path) -> None:
    fixture = copytree(repo / "tests/fixtures/projects/html_reference", runner.root / "external-index-original")
    payload = runner.generate(fixture)
    warnings = [(entry["severity"], entry["message"]) for entry in payload["diagnostics"]
                if entry["code"] == "CJDOC2313"]
    assert warnings == [("warning", "external documentation index 'docs/std-symbol-index.json': "
                        "invalid href for record 'html_reference_core.ReferenceState'")], warnings
    ids = {decl["qualifiedName"]: decl["id"] for decl in payload["declarations"]}
    references = payload["externalDocumentation"]
    rejected_id = ids["html_reference_core.ReferenceState"]
    available_id = ids["html_reference_core.ReferenceBox"]
    assert all(ref["symbolId"] != rejected_id for ref in references), references
    assert any(ref["symbolId"] == available_id and ref["state"] == "available"
               and ref["url"] == "https://docs.example.test/1.1.3/libs/std/core/reference-box.html#referencebox"
               for ref in references), references


def check_lint_snapshot(runner: Runner) -> None:
    # A run example gives us a deterministic edit between ordinary lint and
    # projection. macOS refuses to run examples without an address-space bound.
    if platform.system() == "Darwin":
        return
    for before, after in (("warning", "off"), ("off", "error")):
        label = f"lint-snapshot-{before}"
        path = runner.root / label / "cjdoc.toml"
        initial = f'[lint]\nseverity = "{before}"\n'
        updated = f'[lint]\nseverity = "{after}"\n'
        source = f"""package cli_diagnostics
import std.fs.*
public struct Marker {{}}
/**
 * API: echo.
 *
 * Preserves the marker supplied by the caller.
 * @param value parameter value.
 * @return return Marker.
 * @example Save policy {{run}}
 * ```cangjie
 * File.writeTo(Path({json.dumps(str(path), ensure_ascii=False)}), {json.dumps(updated)}.toArray())
 * ```
 */
public func echo(value: Marker): Marker {{ value }}
"""
        project = runner.project(label, source, config=initial)
        result = runner.check(project, "--check-examples", "--lint-profile", "standard",
                              "--deny-warnings", expected=int(before == "warning"))
        assert path.read_text(encoding="utf-8") == updated, result.stderr
        found = {(level, code) for level, code, _ in diagnostics(result)}
        expected = {("warning", code) for code in ("CJDOC3034", "CJDOC3041", *TRIVIAL_RULES.values())}
        assert found == (expected if before == "warning" else set()), result.stderr


def example_lint_severity(runner: Runner) -> None:
    source = """package cli_diagnostics

/**
 * Return the answer.
 * @return The answer.
 * @example Type failure
 * ```cangjie
 * let invalid: Int64 = "not an integer"
 * ```
 */
public func answer(): Int64 { 42 }
"""
    global_off = '[lint]\nseverity = "off"\n'
    for label, config, exit_code, severity in (
        ("default", None, 1, "error"),
        ("global-warning", '[lint]\nseverity = "warning"\n', 0, "warning"),
        ("rule-error", '[lint]\nseverity = "warning"\nexample-not-compiling = "error"\n', 1, "error"),
        ("global-off", global_off, 0, None),
        ("rule-off", '[lint]\nexample-not-compiling = "off"\n', 0, None),
        ("rule-warning", global_off + 'example-not-compiling = "warning"\n', 0, "warning"),
    ):
        project = runner.project(f"example-lint-{label}", source, config=config)
        result = runner.check(project, "--check-examples", expected=exit_code)
        assert [level for level, code, _ in diagnostics(result) if code == "CJDOC3030"] == (
            [] if severity is None else [severity]), result.stderr

    for label, directive, config, required in (
        ("pass", "must-pass", global_off, True),
        ("run", "run", '[lint]\nexample-not-compiling = "off"\n', True),
        ("pass-flags", 'must-pass flags="-O0"', '[lint]\nseverity = "warning"\n', True),
        ("options", 'flags="-O0"', global_off, False),
        ("failure", "must-fail", global_off, False),
    ):
        note = " * @note A note.\n" if label in ("run", "pass-flags") else ""
        pinned = source.replace(" * @example Type failure", f"{note} * @example Type failure {{{directive}}}")
        project = runner.project(f"example-pin-{label}", pinned, config=config)
        result = runner.check(project, "--check-examples", expected=int(required))
        assert [(s, c) for s, c, _ in diagnostics(result) if c in ("CJDOC3030", "CJDOC3070")] == [
            ("error", "CJDOC3030")] * required, result.stderr


def cfg_mixed_unresolved_causes(runner: Runner) -> None:
    unsupported = "its @When expression is unsupported or unresolved"
    missing_os = "no os condition value was provided"
    for label, expression in (
        ("unsupported-first", 'feature && os == "Linux"'),
        ("missing-first", 'os == "Linux" && feature'),
        ("resolved-or", '(feature || debug) && os == "Linux"'),
        ("resolved-and", '(feature && !debug) || os == "Linux"'),
    ):
        project = runner.project(f"cfg-mixed-{label}", f"""package cli_diagnostics

@When[{expression}]
public func available(): Int64 {{ 1 }}
""")
        if label.startswith("resolved-"):
            payload = runner.generate(project, "--cfg", "feature=extra", "--cfg", "debug=true")
            messages = cfg_diagnostics(payload)
            assert len(messages) == 1 and missing_os in messages[0], messages
            assert unsupported not in messages[0] and "available" not in declarations(payload), payload
            continue
        for feature, os_value, has_unsupported, has_missing in (
            ("extra", None, True, True), ("extra", "Linux", True, False),
            ("true", None, False, True), ("true", "Linux", False, False),
        ):
            args = ["--cfg", f"feature={feature}"]
            if os_value:
                args += ["--cfg", f"os={os_value}"]
            payload = runner.generate(project, *args)
            selected = not has_unsupported and not has_missing
            assert ("available" in declarations(payload)) == selected, payload
            messages = cfg_diagnostics(payload)
            assert len(messages) == int(not selected), messages
            message = " ".join(messages)
            assert (unsupported in message) == has_unsupported, messages
            assert (missing_os in message) == has_missing, messages


def cfg_platform_literal_types(runner: Runner) -> None:
    for label, selector, condition, value in (
        ("os-bool", "os", "os == true", "Linux"),
        ("arch-bool", "arch", "arch != false", "x86_64"),
        ("debug-string-equal", "debug", 'debug == "true"', "true"),
        ("debug-string-unequal", "debug", 'debug != "false"', "true"),
    ):
        project = runner.project(f"cfg-{label}", f"""package cli_diagnostics

@When[{condition}]
public func platformOnly(): Int64 {{ 1 }}
""")
        for arguments in ((), ("--cfg", f"{selector}={value}")):
            payload = runner.generate(project, *arguments)
            messages = cfg_diagnostics(payload)
            assert len(messages) == 1 and "its @When expression is unsupported or malformed" in messages[0], messages
            assert payload["status"] == "partial" and "platformOnly" not in declarations(payload), payload

    project = runner.project("cfg-identifier", """package cli_diagnostics

@When[_feature2 == "extra"]
public func available(): Int64 { 1 }
""")
    missing = runner.generate(project)
    assert any("undefined condition '_feature2'" in message for message in cfg_diagnostics(missing)), missing
    configured = runner.generate(project, "--cfg", "_feature2=extra")
    assert "available" in declarations(configured) and not cfg_diagnostics(configured), configured


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--binary", type=Path, required=True)
    parser.add_argument("--repo", type=Path, default=Path(__file__).resolve().parent.parent)
    parser.add_argument("--workdir", type=Path, required=True)
    args = parser.parse_args()
    try:
        check_cfg_guides(args.repo)
        check_lint_reference(args.repo)
    except (OSError, ValueError) as error:
        parser.error(str(error))
    binary = args.binary.resolve(strict=True)
    repo = args.repo.resolve(strict=True)
    args.workdir.mkdir(parents=True, exist_ok=False)
    runner = Runner(binary, args.workdir.resolve())
    lint_matrix(runner)
    semantic_link_lint(runner)
    markdown_link_audience(runner)
    missing_see_lint(runner)
    ordinary_tags_with_notes(runner)
    localized_reference_lint(runner)
    workspace_see_lint(runner)
    imported_link_lint(runner)
    legacy_see_lint(runner)
    legacy_inline_lint(runner)
    deprecation_link_lint(runner)
    catalog_link_lint(runner)
    check_lint_snapshot(runner)
    example_lint_severity(runner)
    tag_lint_severity(runner)
    ordinal_markdown_replay(runner)
    ordinal_translation_coverage(runner)
    ordinal_translation_conflicts(runner)
    numeric_messages(runner)
    foreign_block_visibility(runner)
    cfg_selection(runner)
    cfg_mixed_unresolved_causes(runner)
    cfg_platform_literal_types(runner)
    external_index_diagnostics(runner)
    check_structured_hrefs(runner)
    check_invalid_href_batches(runner)
    check_strict_navigation_limit(runner)
    external_index_publication(runner)
    external_index_original_fixture(runner, repo)
    print(f"CLI diagnostics: {runner.calls} checks passed")


if __name__ == "__main__":
    main()
