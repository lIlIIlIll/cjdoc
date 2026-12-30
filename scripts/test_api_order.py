"""Configurable API reading order through the installed CLI.

The fixture declares a deliberately unordered class: static and instance
members, three constructor families the language can express here, a property
and an operator function, declared in an order that is neither alphabetical nor
the historical section order. Every expectation below is about what a reader
sees in generated HTML and Markdown, or about the process result of a CLI call;
nothing reads product source.
"""
from __future__ import annotations

import html
import os
import re
import subprocess
import sys
import tempfile
import unittest
from html.parser import HTMLParser
from pathlib import Path

REPO = Path(__file__).resolve().parent.parent
SUFFIX = ".exe" if os.name == "nt" else ""

SOURCE = '''package orderdemo

/**
 * Combine three values.
 * @param zulu third
 * @param alpha first
 * @param mike second
 * @return the sum
 * @example Summing
 *     combine(1, 2, 3)
 */
public func combine(alpha: Int64, zulu: Int64, mike: Int64): Int64 { alpha + zulu + mike }

public func zetaTop(): Unit {}

public class Widget {
    public static func zetaStatic(): Unit {}
    public var value: Int64 = 0
    public init(start: Int64) { value = start }
    public operator func +(other: Widget): Widget { this }
    public prop weight: Int64 { get() { value } }
    public func betaMethod(): Unit {}
    public func alphaMethod(): Unit {}
    public static let shared: Int64 = 1
}

public class Boom <: Exception {
    public init() {}
}

public class Earlier {}

public class InlineFields {
    public InlineFields(public let captured: Int64, public var counted: Int64) {}
    public func touch(): Unit {}
}

public type Callback = (Int64) -> Int64

public func alphaTop(): Unit {}

public let zetaValue: Int64 = 26

public var counter: Int64 = 0

public struct Point { public var x: Int64 = 0 }

public interface Shape { func area(): Int64 }

public enum Color { | Red | Green }

public enum Payload {
    | Red
    | Green(Int64)
    | Blue(String)
}

extend Widget {
    public func extendedOnly(): Unit {}
    public prop extraValue: Int64 { get() { 0 } }
}

extend Widget <: Shape {
    public func area(): Int64 { 0 }
}
'''


class PageScan(HTMLParser):
    """Headings, and per-section member order, from one generated page."""

    def __init__(self, text: str):
        super().__init__(convert_charrefs=True)
        self.headings: list[tuple[str, dict, str]] = []
        self.members: list[tuple[str, str]] = []
        self.parameter_names: list[str] = []
        self._heading: tuple[str, dict, list[str]] | None = None
        self._parameter: list[str] | None = None
        self._section = ''
        self.feed(text)

    def handle_starttag(self, tag, attrs):
        attributes = dict(attrs)
        if tag in {'h1', 'h2', 'h3', 'h4', 'h5', 'h6'}:
            self._heading = (tag, attributes, [])
        elif tag == 'details' and 'data-cjdoc-member' in attributes:
            self.members.append((self._section, attributes.get('data-member-name', '')))
        elif tag == 'span' and 'cj-params__name' in attributes.get('class', '').split():
            self._parameter = []

    def handle_endtag(self, tag):
        if self._heading is not None and tag == self._heading[0]:
            _, attributes, parts = self._heading
            text = self._plain(''.join(parts).strip())
            self.headings.append((tag, attributes, text))
            if attributes.get('data-cjdoc-toc-role') == 'group':
                self._section = text
            self._heading = None
        elif tag == 'span' and self._parameter is not None:
            self.parameter_names.append(''.join(self._parameter).strip())
            self._parameter = None

    def handle_data(self, data):
        if self._heading is not None:
            self._heading[2].append(data)
        if self._parameter is not None:
            self._parameter.append(data)

    @staticmethod
    def _plain(text: str) -> str:
        # Section headings append a localized "(N)" count inside the heading
        # element; the reader-visible title is the part before it.
        for separator in (' (', '（'):
            index = text.find(separator)
            if index > 0:
                return text[:index].strip()
        return text

    def section_titles(self) -> list[str]:
        """Member sections in reading order, from the members themselves."""
        ordered: list[str] = []
        for section, _ in self.members:
            if section and section not in ordered:
                ordered.append(section)
        return ordered

    def heading_texts(self) -> list[str]:
        return [text for _, _, text in self.headings]

    def section_members(self, title: str) -> list[str]:
        return [name for section, name in self.members if section == title]


class ApiOrderCliTest(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.binary = Path(os.environ.get(
            "CJDOC_BINARY", REPO / ("target/release/bin/main" + SUFFIX))).resolve()
        if not cls.binary.is_file():
            raise AssertionError("API order contracts require the built cjdoc CLI")

    def setUp(self):
        temporary = tempfile.TemporaryDirectory(prefix="cjdoc-api-order-")
        self.addCleanup(temporary.cleanup)
        self.root = Path(temporary.name).resolve()
        self.project = self.root / "project"
        (self.project / "src").mkdir(parents=True)
        (self.project / "cjpm.toml").write_text(
            '[package]\nname = "orderdemo"\nversion = "0.1.0"\n'
            'cjc-version = "1.2.0"\noutput-type = "static"\n', encoding="utf-8")
        (self.project / "src/api.cj").write_text(SOURCE, encoding="utf-8")
        self.cwd = self.root / "cwd"
        self.cwd.mkdir()

    # -- harness ---------------------------------------------------------
    def configure(self, settings: str = ""):
        (self.project / "cjdoc.toml").write_text(
            settings + '\n[semantic]\nmode = "source"\n', encoding="utf-8")

    def invoke(self, *arguments):
        return subprocess.run([str(self.binary), *map(str, arguments)], check=False,
                              cwd=self.cwd, capture_output=True, text=True, timeout=180)

    def generate(self, output, *arguments, locale="en"):
        result = self.invoke("generate", "--project", self.project, "--locale", locale,
                             "--lint-profile", "off", "--no-cache",
                             "--format", "json", "--format", "html", "--format", "markdown",
                             "--output", output, *arguments)
        self.assertEqual(result.returncode, 0, result.stderr)
        return result

    def html_page(self, output: Path, kind: str, *markers: str) -> PageScan:
        # Canonical pages live under <package>/<type>/index.html; `symbols/` only
        # holds alias files. Scan the whole tree so the locator never depends on
        # one route layout.
        for page in sorted((output / "html").rglob("*.html")):
            text = page.read_text(encoding="utf-8")
            if all(marker in text for marker in markers):
                return PageScan(text)
        self.fail(f"no generated {kind} page contains {markers!r}")

    def html_page_text(self, output: Path, *markers: str) -> str:
        for page in sorted((output / "html").rglob("*.html")):
            text = page.read_text(encoding="utf-8")
            if all(marker in text for marker in markers):
                return text
        self.fail(f"no generated page contains {markers!r}")

    def markdown_page(self, output: Path, kind: str, *markers: str) -> str:
        # Package pages are <module>/<package>_package_api/... in the historical
        # authoring layout; per-declaration pages are under symbols/.
        for page in sorted((output / "markdown").rglob("*.md")):
            text = page.read_text(encoding="utf-8")
            if all(marker in text for marker in markers):
                return text
        self.fail(f"no generated Markdown {kind} page contains {markers!r}")

    def widget(self, output: Path) -> PageScan:
        return self.html_page(output, "symbols", 'data-member-name="zetaStatic"',
                              'data-member-name="alphaMethod"')

    def page_bytes(self, output: Path) -> dict[str, bytes]:
        """Reader-visible pages of one tree, so equality is never file-order luck.

        The output root is normalized out so two runs into different directories
        remain comparable; page content itself carries no volatile state.
        """
        root = str(output).encode()
        return {path.relative_to(output).as_posix(): path.read_bytes().replace(root, b"<out>")
                for path in sorted((output / "html").rglob("*.html"))}

    def package_page(self, output: Path) -> PageScan:
        # The package page is the only page whose heading set carries the package
        # section roles; declaration pages repeat the names in their own summary.
        for page in sorted((output / "html").rglob("*.html")):
            text = page.read_text(encoding="utf-8")
            if 'data-cjdoc-toc-role="group"' not in text:
                continue
            if "zetaTop" in text and "Callback" in text and "Combine three values" in text:
                return PageScan(text)
        self.fail("no generated package page lists the fixture declarations")

    def order(self, titles: list[str], expected: list[str]):
        positions = []
        for title in expected:
            self.assertIn(title, titles, f"missing section {title!r} in {titles}")
            positions.append(titles.index(title))
        self.assertEqual(positions, sorted(positions),
                         f"{expected} is not in reading order: {titles}")

    # -- default output stays put ---------------------------------------
    def test_unconfigured_output_keeps_historical_sections_and_member_order(self):
        self.configure()
        baseline = self.root / "baseline"
        self.generate(baseline)
        configured = self.root / "default"
        self.generate(configured, "--api-order", "default")
        self.assertEqual(self.page_bytes(configured), self.page_bytes(baseline))
        widget = self.widget(configured)
        self.assertEqual(widget.section_titles(),
                         ["Constructors", "Properties", "Variables", "Functions"])
        self.assertIn("+", widget.section_members("Functions"))
        self.order(self.package_page(configured).heading_texts(),
                   ["Classes", "Structs", "Interfaces", "Enums", "Type aliases", "Functions",
                    "Variables"])

    def test_explicit_default_ignores_a_stdlib_project_setting(self):
        self.configure('[api-order]\nbase = "stdlib"\n')
        output = self.root / "explicit-default"
        self.generate(output, "--api-order", "default")
        self.assertEqual(self.widget(output).section_titles(),
                         ["Constructors", "Properties", "Variables", "Functions"])
        project = self.root / "project-stdlib"
        self.generate(project)
        self.assertEqual(self.widget(project).section_titles()[0], "Member variables")

    # -- shipped stdlib base ---------------------------------------------
    def test_stdlib_preset_orders_package_and_class_sections(self):
        self.configure()
        output = self.root / "stdlib"
        self.generate(output, "--api-order", "stdlib")
        widget = self.widget(output)
        self.order(widget.section_titles(),
                   ["Member variables", "Properties", "Constructors", "Functions",
                    "Operator functions"])
        self.assertEqual(widget.section_members("Constructors"), ["init"])
        self.assertEqual(widget.section_members("Operator functions"), ["+"])
        self.assertEqual(widget.section_members("Member variables"), ["shared", "value"])
        # The preset keeps static and instance methods in one Functions section;
        # only an explicit custom section splits them.
        self.assertEqual(set(widget.section_members("Functions")),
                         {"alphaMethod", "betaMethod", "zetaStatic"})
        self.order(self.package_page(output).heading_texts(),
                   ["Constants and variables", "Functions", "Type aliases", "Interfaces",
                    "Classes", "Enums", "Structs", "Exceptions and errors"])

    def test_project_configuration_selects_the_same_stdlib_base(self):
        self.configure('[api-order]\nbase = "stdlib"\n')
        output = self.root / "configured-stdlib"
        self.generate(output)
        self.order(self.widget(output).section_titles(),
                   ["Member variables", "Properties", "Constructors", "Functions",
                    "Operator functions"])

    # -- inheritance and custom sections ---------------------------------
    def test_custom_order_changes_only_listed_sections_and_keeps_every_member(self):
        baseline = self.root / "baseline"
        self.generate(baseline, "--api-order", "stdlib")
        config = self.root / "api-order.toml"
        config.write_text(
            '[api-order]\nbase = "stdlib"\n'
            '[api-order.members.class]\n'
            'order = ["operator", "method"]\n'
            'within = "name"\n', encoding="utf-8")
        output = self.root / "custom"
        self.generate(output, "--api-order-config", config)
        widget = self.widget(output)
        expected = self.widget(baseline).section_titles()
        # Only the two listed sections lead now; every other section keeps its
        # inherited relative order after them.
        self.assertEqual(widget.section_titles()[:2], ["Operator functions", "Functions"])
        self.assertEqual(widget.section_titles()[2:],
                         [title for title in expected
                          if title not in {"Operator functions", "Functions"}])
        self.assertEqual({name for _, name in widget.members},
                         {name for _, name in self.widget(baseline).members})

    def test_custom_section_splits_static_members_and_title_is_rendered(self):
        config = self.root / "sections.toml"
        config.write_text(
            '[api-order]\nbase = "default"\n'
            '[api-order.members.class]\n'
            'order = ["statics"]\n'
            '[[api-order.members.class.sections]]\n'
            'id = "statics"\n'
            'title = "Statics"\n'
            'kinds = ["static-method", "static-field"]\n', encoding="utf-8")
        output = self.root / "sections"
        self.generate(output, "--api-order-config", config)
        widget = self.widget(output)
        self.assertEqual(widget.section_titles()[0], "Statics")
        self.assertEqual(set(widget.section_members("Statics")), {"shared", "zetaStatic"})
        remaining = {name for title, name in widget.members if title != "Statics"}
        # A custom order that does not name `extension` must not move
        # extension-contributed members out of their natural kind section.
        self.assertEqual(remaining, {"value", "init", "+", "weight", "betaMethod",
                                     "alphaMethod", "extendedOnly", "extraValue", "area"})

    def test_chinese_member_headings_resolve_once(self):
        default = self.root / "default-zh"
        self.generate(default, locale="zh-CN")
        self.assertIn("zetaStatic", self.widget(default).section_members("函数"))

        self.configure(
            '[api-order.members.class]\n'
            'order = ["static-method", "tools"]\n'
            '[[api-order.members.class.sections]]\n'
            'id = "tools"\ntitle = "工具与辅助"\nkinds = ["instance-method"]\n')
        output = self.root / "configured-zh"
        self.generate(output, locale="zh-CN")
        widget = self.widget(output)
        self.assertEqual(widget.section_members("静态函数"), ["zetaStatic"])
        self.assertEqual(set(widget.section_members("工具与辅助")),
                         {"alphaMethod", "betaMethod", "area", "extendedOnly"})
        markdown = self.markdown_page(output, "symbols", "zetaStatic", "alphaMethod")
        for title in ("静态函数", "工具与辅助"):
            self.assertIn(title, markdown)

    def test_within_source_orders_members_by_declaration_position(self):
        name_config = self.root / "name.toml"
        name_config.write_text(
            '[api-order]\nbase = "default"\n'
            '[api-order.members.class]\norder = ["method"]\nwithin = "name"\n',
            encoding="utf-8")
        source_config = self.root / "source.toml"
        source_config.write_text(
            '[api-order]\nbase = "default"\n'
            '[api-order.members.class]\norder = ["method"]\nwithin = "source"\n',
            encoding="utf-8")
        by_name = self.root / "by-name"
        by_source = self.root / "by-source"
        self.generate(by_name, "--api-order-config", name_config)
        self.generate(by_source, "--api-order-config", source_config)
        by_name_members = self.widget(by_name).section_members("Functions")
        by_source_members = self.widget(by_source).section_members("Functions")
        self.assertLess(by_name_members.index("alphaMethod"),
                        by_name_members.index("betaMethod"))
        self.assertLess(by_source_members.index("betaMethod"),
                        by_source_members.index("alphaMethod"))

    # -- offline replay ---------------------------------------------------
    def test_extension_contributed_members_read_under_extensions(self):
        self.generate(self.root / "ext", "--api-order", "stdlib")
        widget = self.widget(self.root / "ext")
        self.assertIn("Extensions", widget.section_titles())
        # Both extend blocks contribute here, in one Extensions section.
        self.assertEqual(widget.section_members("Extensions"),
                         ["area", "extendedOnly", "extraValue"])
        # Each member appears exactly once, and never under its natural kind.
        all_members = [name for _, name in widget.members]
        for member in ("extendedOnly", "extraValue", "area"):
            self.assertEqual(all_members.count(member), 1, member)
        self.assertNotIn("extendedOnly", widget.section_members("Functions"))
        self.assertNotIn("extraValue", widget.section_members("Properties"))

    def test_home_overview_follows_the_configured_package_order(self):
        self.generate(self.root / "home", "--api-order", "stdlib")
        index = (self.root / "home" / "html" / "index.html").read_text(encoding="utf-8")
        self.assertIn('id="api-overview"', index)
        self.order(
            [name for name in re.findall(r'data-cjdoc-reference-symbol="[^"]+"[^>]*><code>([^<]+)</code>', index)
             if name in {"counter", "alphaTop()", "Callback", "Shape", "Earlier", "Color", "Point", "Boom"}],
            ["counter", "alphaTop()", "Callback", "Shape", "Earlier", "Color", "Point", "Boom"],
        )

    def test_stdlib_declaration_block_lists_sorted_complete_enum_cases(self):
        self.generate(self.root / "enum-block", "--api-order", "stdlib")
        text = self.html_page_text(self.root / "enum-block", "public enum Payload")
        match = re.search(r"<pre class=\"cj-signature\".*?</pre>", text, re.S)
        self.assertIsNotNone(match, "enum declaration block missing")
        source = html.unescape(re.sub(r"<[^>]+>", "", match.group(0)))
        # Sorted by case name, payload types preserved, header retained.
        self.assertLess(source.index("| Blue(String)"), source.index("| Green(Int64)"))
        self.assertLess(source.index("| Green(Int64)"), source.index("| Red"))
        self.assertIn("public enum Payload", source)

    def test_stdlib_markdown_puts_parameters_in_declaration_order_and_examples_last(self):
        self.generate(self.root / "md-order", "--api-order", "stdlib")
        text = self.markdown_page(self.root / "md-order", "symbols", "combine")
        param_positions = [text.index(name) for name in ("alpha", "zulu", "mike")
                           if name in text]
        self.assertEqual(len(param_positions), 3)
        self.assertEqual(param_positions, sorted(param_positions),
                         "parameters are not in declaration order")
        example = text.find("Examples")
        self.assertTrue(example > 0, "example section missing")
        for block in ("Parameters", "Returns"):
            if block in text:
                self.assertLess(text.index(block), example,
                                f"{block} should read before Examples")

    def test_stdlib_class_declaration_block_lists_fields_properties_constructors(self):
        self.generate(self.root / "class-block", "--api-order", "stdlib")
        text = self.html_page_text(self.root / "class-block", "public class Widget")
        match = re.search(r"<pre class=\"cj-signature\".*?</pre>", text, re.S)
        self.assertIsNotNone(match, "class declaration block missing")
        source = html.unescape(re.sub(r"<[^>]+>", "", match.group(0)))
        # Member variable, property, constructor, method and operator all appear.
        for fragment in ("value", "weight", "init", "betaMethod", "+"):
            self.assertIn(fragment, source)
        # Category order: field before property before constructor before method.
        self.assertLess(source.index("var value"), source.index("prop weight"))
        self.assertLess(source.index("prop weight"), source.index("init(start"))
        self.assertLess(source.index("init(start"), source.index("func betaMethod"))
        self.assertLess(source.index("func betaMethod"), source.index("operator func +"))
        # No duplication of the header or a second closing brace.
        self.assertEqual(source.count("public class Widget"), 1)

    def test_stdlib_interface_declaration_block_lists_its_members(self):
        self.generate(self.root / "iface-block", "--api-order", "stdlib")
        text = self.html_page_text(self.root / "iface-block", "public interface Shape")
        match = re.search(r"<pre class=\"cj-signature\".*?</pre>", text, re.S)
        self.assertIsNotNone(match, "interface declaration block missing")
        source = html.unescape(re.sub(r"<[^>]+>", "", match.group(0)))
        self.assertIn("func area", source)
        self.assertEqual(source.count("public interface Shape"), 1)

    def test_primary_constructor_members_are_not_duplicated_in_the_block(self):
        self.generate(self.root / "inline-fields", "--api-order", "stdlib")
        text = self.html_page_text(self.root / "inline-fields", "public class InlineFields")
        match = re.search(r"<pre class=\"cj-signature\".*?</pre>", text, re.S)
        self.assertIsNotNone(match, "declaration block missing")
        source = html.unescape(re.sub(r"<[^>]+>", "", match.group(0)))
        # The primary constructor keeps the inline members in its own signature.
        self.assertIn("public let captured", source)
        self.assertIn("public var counted", source)
        # They are not re-listed as separate field lines, and the method is.
        self.assertEqual(source.count("public let captured"), 1)
        self.assertEqual(source.count("public var counted"), 1)
        self.assertIn("func touch", source)

    def test_custom_member_scope_does_not_expand_declaration_blocks(self):
        config = self.root / "custom-scope.toml"
        config.write_text(
            '[api-order]\nbase = "default"\n'
            '[api-order.members.class]\norder = ["method"]\n', encoding="utf-8")
        self.generate(self.root / "no-expand", "--api-order-config", config)
        text = self.html_page_text(self.root / "no-expand", "public class Widget")
        match = re.search(r"<pre class=\"cj-signature\".*?</pre>", text, re.S)
        self.assertIsNotNone(match, "declaration block missing")
        source = html.unescape(re.sub(r"<[^>]+>", "", match.group(0)))
        # Ordering changed, but the declaration block is still the captured header.
        self.assertEqual(source.strip(), "public class Widget")

    def test_stdlib_extension_declaration_block_lists_its_own_members(self):
        self.generate(self.root / "extend-block", "--api-order", "stdlib")
        # Extension pages live under <type>~<hash>/; scan every page and keep the
        # signature blocks whose header is an extend declaration.
        blocks = []
        for page in sorted((self.root / "extend-block" / "html").rglob("*.html")):
            text = page.read_text(encoding="utf-8")
            for block in re.findall(r"<pre class=\"cj-signature\".*?</pre>", text, re.S):
                source = html.unescape(re.sub(r"<[^>]+>", "", block))
                if source.lstrip().startswith("extend "):
                    blocks.append(source)
        self.assertGreaterEqual(len(blocks), 2, f"extension blocks missing: {blocks}")
        plain = [source for source in blocks if "extendedOnly" in source]
        conforming = [source for source in blocks if "func area" in source]
        self.assertTrue(plain, f"plain extension block not expanded: {blocks}")
        self.assertIn("prop extraValue", plain[0])
        self.assertIn("func extendedOnly", plain[0])
        self.assertTrue(plain[0].lstrip().startswith("extend Widget {"),
                        f"visible extension block header lost its opening brace: {plain[0]!r}")
        self.assertTrue(plain[0].rstrip().endswith("}"), "block must close the body")
        self.assertTrue(conforming, f"conforming extension block not expanded: {blocks}")
        # Each block lists only its own members, never the target type's.
        self.assertNotIn("func betaMethod", plain[0])
        self.assertNotIn("func extendedOnly", conforming[0])
        markdown_blocks = []
        for page in sorted((self.root / "extend-block" / "markdown").rglob("*.md")):
            text = page.read_text(encoding="utf-8")
            for source in re.findall(r"```cangjie\n(.*?)\n```", text, re.S):
                if source.lstrip().startswith("extend Widget"):
                    markdown_blocks.append(source)
        markdown_plain = [source for source in markdown_blocks if "extendedOnly" in source]
        self.assertTrue(markdown_plain,
                        f"Markdown extension block not expanded: {markdown_blocks}")
        self.assertIn("prop extraValue", markdown_plain[0])
        self.assertIn("func extendedOnly", markdown_plain[0])
        self.assertTrue(markdown_plain[0].lstrip().startswith("extend Widget {"))
        self.assertTrue(markdown_plain[0].rstrip().endswith("}"))

    def test_render_replays_the_same_order_from_the_same_snapshot(self):
        self.configure('[api-order]\nbase = "stdlib"\n')
        generated = self.root / "generated"
        self.generate(generated)
        config = self.root / "replay.toml"
        config.write_text('[api-order]\nbase = "stdlib"\n', encoding="utf-8")
        replay = self.root / "replay"
        result = self.invoke("render", "--input", generated / "doc-ir", "--locale", "en",
                             "--format", "html", "--format", "markdown",
                             "--output", replay, "--api-order-config", config)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(self.widget(replay).section_titles(),
                         self.widget(generated).section_titles())
        self.assertIn("Operator functions",
                      self.markdown_page(replay, "symbols", "# `orderdemo.Widget`", "zetaStatic"))
        unconfigured = self.root / "replay-default"
        result = self.invoke("render", "--input", generated / "doc-ir", "--locale", "en",
                             "--format", "html", "--output", unconfigured)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(self.widget(unconfigured).section_titles(),
                         ["Constructors", "Properties", "Variables", "Functions"],
                         "render must not read the project cjdoc.toml")

    # -- parameters are not part of ordering -----------------------------
    def test_api_order_does_not_change_parameter_order(self):
        config = self.root / "stdlib.toml"
        config.write_text('[api-order]\nbase = "stdlib"\n', encoding="utf-8")
        configured = self.root / "parameters-configured"
        unconfigured = self.root / "parameters-unconfigured"
        self.generate(configured, "--api-order-config", config)
        self.generate(unconfigured)
        page = self.html_page(configured, "symbols", "cj-params", "combine")
        # The declaration is (alpha, zulu, mike) while the tags are authored
        # zulu, alpha, mike: HTML keeps declaration order.
        self.assertEqual(page.parameter_names, ["alpha", "zulu", "mike"])
        self.assertEqual(self.html_page(unconfigured, "symbols", "cj-params", "combine")
                             .parameter_names,
                         page.parameter_names)
        markdown = self.markdown_page(configured, "symbols", "combine")
        # The stdlib profile puts the Markdown parameter list in declaration
        # order even though the tags are authored zulu, alpha, mike.
        declared = [markdown.index("- `alpha`"), markdown.index("- `zulu`"),
                    markdown.index("- `mike`")]
        self.assertEqual(declared, sorted(declared),
                         "stdlib Markdown parameters follow declaration order")

    # -- rejected configurations ----------------------------------------
    def test_invalid_configuration_exits_two_without_replacing_output(self):
        config = self.root / "stable.toml"
        config.write_text('[api-order]\nbase = "stdlib"\n', encoding="utf-8")
        output = self.root / "stable"
        self.generate(output, "--api-order-config", config)
        accepted = (output / "doc-ir/manifest.json").read_bytes()
        invalid = {
            "unknown base": '[api-order]\nbase = "house"\n',
            "unknown scope": '[api-order.members.trait]\norder = ["method"]\n',
            "invalid within": '[api-order.members.class]\nwithin = "random"\n',
            "unknown order entry": '[api-order.members.class]\norder = ["method", "bogus"]\n',
            "duplicate order entry": '[api-order.members.class]\norder = ["method", "method"]\n',
            "unknown kind": ('[api-order.members.class]\norder = ["extra"]\n'
                             '[[api-order.members.class.sections]]\nid = "extra"\n'
                             'title = "Extra"\nkinds = ["not-a-kind"]\n'),
            "overlapping kinds": ('[api-order.members.class]\norder = ["a", "b"]\n'
                                  '[[api-order.members.class.sections]]\nid = "a"\n'
                                  'title = "A"\nkinds = ["operator"]\n'
                                  '[[api-order.members.class.sections]]\nid = "b"\n'
                                  'title = "B"\nkinds = ["operator"]\n'),
            "reserved section id": ('[api-order.members.class]\norder = ["method"]\n'
                                    '[[api-order.members.class.sections]]\nid = "method"\n'
                                    'title = "Method"\nkinds = ["operator"]\n'),
            "missing title": ('[api-order.members.class]\norder = ["extra"]\n'
                              '[[api-order.members.class.sections]]\nid = "extra"\n'
                              'kinds = ["operator"]\n'),
            "foreign table": '[output]\nformats = ["json"]\n',
        }
        for name, settings in invalid.items():
            with self.subTest(configuration=name):
                bad = self.root / (name.replace(" ", "-") + ".toml")
                bad.write_text(settings, encoding="utf-8")
                result = self.invoke("generate", "--project", self.project, "--locale", "en",
                                     "--lint-profile", "off", "--no-cache", "--format", "json",
                                     "--format", "html", "--format", "markdown",
                                     "--output", output, "--api-order-config", bad)
                self.assertEqual(result.returncode, 2, result.stderr)
                self.assertEqual((output / "doc-ir/manifest.json").read_bytes(), accepted)

    def test_invalid_project_configuration_is_rejected_even_when_cli_overrides_it(self):
        # A duplicated key is a file-level error, so the whole-file validation
        # still rejects it although the CLI selects a different base.
        self.configure('[api-order]\nbase = "stdlib"\nbase = "default"\n')
        output = self.root / "override"
        result = self.invoke("generate", "--project", self.project, "--locale", "en",
                             "--lint-profile", "off", "--no-cache", "--format", "json",
                             "--output", output, "--api-order", "default")
        self.assertEqual(result.returncode, 2, result.stderr)
        self.assertFalse((output / "doc-ir").exists())

    def test_preset_and_config_file_are_mutually_exclusive(self):
        config = self.root / "mutual.toml"
        config.write_text('[api-order]\nbase = "default"\n', encoding="utf-8")
        result = self.invoke("generate", "--project", self.project,
                             "--api-order", "stdlib", "--api-order-config", config,
                             "--format", "json", "--stdout", "--lint-profile", "off",
                             "--no-cache")
        self.assertEqual(result.returncode, 2, result.stderr)


if __name__ == "__main__":
    if "--binary" in sys.argv:
        position = sys.argv.index("--binary")
        os.environ["CJDOC_BINARY"] = sys.argv[position + 1]
        del sys.argv[position:position + 2]
    unittest.main()
