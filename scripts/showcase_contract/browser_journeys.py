"""Executable user journeys over the generated PocketKit showcase."""
from __future__ import annotations

import hashlib

from urllib.parse import unquote, urljoin, urlsplit

from .browser_support import (
    Journey, assert_native_id, assert_native_symbol, copy_code, directory_navigation, member_action,
    require_text, same_declaration_url,
)
from .site import load_json, load_navigation_index


def selected_member(journey: Journey):
    from playwright.sync_api import expect
    page, target = journey.page, journey.target
    anchor = unquote(urlsplit(target["resolved"]["href"]).fragment)
    matches = [item for item in page.locator("details[data-cjdoc-member]").all()
               if item.get_attribute("id") == anchor]
    if len(matches) != 1:
        raise AssertionError("deep link must identify exactly one native inline member")
    current = matches[0]
    expect(current).to_have_attribute("open", "")
    expect(current).to_be_visible()
    require_text(current, target["resolved"]["signature"])
    return current


def members(journey: Journey):
    from playwright.sync_api import expect
    page, current = journey.page, selected_member(journey)
    name = journey.target["resolved"]["memberName"]
    siblings = page.locator("details[data-cjdoc-member]").filter(
        has=page.locator("summary", has_text="add("))
    # The controlled sample promises a real overload group, not just any member.
    candidates = [item for item in siblings.all()
                  if item.get_attribute("data-member-name") == name
                  and item.get_attribute("id") != current.get_attribute("id")]
    if not candidates:
        raise AssertionError("overload demonstration needs two native overloads")
    second = candidates[0]
    if second.get_attribute("open") is None:
        journey.expand(second)
    expect(current).to_have_attribute("open", "")
    expect(second).to_have_attribute("open", "")
    require_text(current, "String", "增加一" if journey.target["locale"] == "zh-CN" else "size increases by one")
    require_text(second, "Int64", "radix", "IllegalArgumentException")
    field = page.locator("[data-cjdoc-member-filter]")
    if not field.is_visible():
        journey.click(page.locator("[data-cjdoc-member-filter-toggle]"))
        expect(field).to_be_visible()
    field.fill("cjdoc_no_such_member_58b0e6")
    expect(current).not_to_be_visible()
    def filter_match():
        field.fill(name)
        expect(current).to_be_visible()
        expect(second).to_be_visible()
    journey.measured("queryMs", filter_match, field)
    field.fill("")
    copy_code(journey, current.locator(".cj-code__copy").first)
    # Follow an ordinary link and use real Back/Forward, preserving both contracts.
    origin = page.url
    journey.click(member_action(current, "a.cj-member-actions__item--standalone"))
    destination = page.url
    require_text(page.locator("main"), "add", "String")
    journey.back(origin)
    expect(current).to_have_attribute("open", "")
    journey.activations += 1
    page.go_forward(wait_until="load")
    if page.url != destination:
        raise AssertionError("Forward did not restore the standalone overload route")
    journey.back(origin)
    directory_navigation(journey)
    journey.assertions += ["the exact deep-linked overload opened with its complete source contract",
                           "two distinct overloads stay expanded together through filtering; browser history restores the selected route"]


def types(journey: Journey):
    from playwright.sync_api import expect
    page, origin = journey.page, journey.page.url
    link = page.locator(".cj-page-header .cj-summary a").filter(has_text="pocketkit.io.TextReader").first
    expect(link).to_be_visible()
    journey.click(link)
    reader = page.url
    assert_native_symbol(journey, "pocketkit.io.TextReader")
    require_text(page.locator("main"), "TextReader", "Readable", "调用方")
    link = page.locator(".cj-relations").get_by_role("link", name="Readable", exact=True)
    journey.click(link)
    assert_native_symbol(journey, "pocketkit.io.Readable")
    require_text(page.locator("main"), "Readable", "read", "close")
    interface = page.url
    group = page.locator("main .cj-reverse-types")
    require_text(group, "已知实现者" if journey.target["locale"] == "zh-CN" else "Implementors")
    journey.click(group.get_by_role("link", name="pocketkit.io.TextReader", exact=True))
    assert_native_symbol(journey, "pocketkit.io.TextReader")
    journey.back(interface)
    journey.back(reader)
    journey.back(origin)
    journey.assertions.append("the return type leads to TextReader, then Readable and back via its implementors")


def contracts(journey: Journey):
    from playwright.sync_api import expect
    page, current = journey.page, selected_member(journey)
    require_text(current, "start", "limit", "20", "Array<?String>", "IllegalArgumentException")
    for name, expected in (("chunks", "Array<Array<String>>"), ("at", "index")):
        member = page.locator(f'details[data-cjdoc-member][data-member-name="{name}"]').first
        journey.expand(member)
        expect(member).to_have_attribute("open", "")
        require_text(member, expected, "IllegalArgumentException")
    if journey.target["locale"] == "zh-CN":
        require_text(current, "参数", "返回值")
    journey.assertions.append("named parameters, defaults, optional/nested generic returns and exception boundaries are rendered")


def resources(journey: Journey):
    current = selected_member(journey)
    require_text(current, "IllegalStateException", "关闭", "None", "position")
    require_text(journey.page.locator("main"), "调用方", "没有文件描述符", "同步")
    close = journey.page.locator('details[data-member-name="close"]').first
    journey.expand(close)
    require_text(close, "再次", "closed", "操作系统资源")
    journey.assertions.append("read and close expose the source-authored in-memory ownership and closed-session exception contract")


def guides(journey: Journey):
    from playwright.sync_api import expect
    page, guide = journey.page, journey.page.url
    links = page.locator(".cj-binding a").filter(has_text="add(String)")
    if not links.count():
        raise AssertionError("guide has no bound overload link")
    if journey.target["version"] == "demo-v2":
        section = page.locator('[data-semantic-section="store-read"]')
        expect(section).to_have_count(1)
        # The explicit section identity is emitted from the captured page mapping.
        anchor = section.get_attribute("id")
    else:
        # Historical v1 predates explicit task IDs; retain its actual bound chapter.
        anchor = links.first.evaluate("""node => {
          const headings = [...document.querySelectorAll('.cj-guide h2[id]')];
          return headings.filter(heading =>
            heading.compareDocumentPosition(node) & Node.DOCUMENT_POSITION_FOLLOWING).at(-1)?.id;
        }""")
    if not anchor:
        raise AssertionError("bound overload has no exact task section")
    expected_guide = guide.split("#", 1)[0] + "#" + anchor
    journey.click(links.first)
    require_text(page.locator("main"), "public func add(value: String): Unit")
    assert_native_symbol(journey, "pocketkit.TextCatalog.add", "public func add(value: String): Unit")
    backlinks = [link for link in page.locator(".cj-usages a").all()
                 if unquote(urljoin(page.url, link.get_attribute("href"))) == unquote(expected_guide)]
    if len(backlinks) != 1:
        raise AssertionError("selected member needs one exact task-section backlink")
    journey.click(backlinks[0])
    if unquote(page.url) != unquote(expected_guide):
        raise AssertionError("related guide did not return to the exact bound task section")
    section = next(heading for heading in page.locator(".cj-guide h2[id]").all()
                   if heading.get_attribute("id") == anchor)
    expect(section).to_be_visible()
    copy_code(journey, section.locator("xpath=following-sibling::*").locator(".cj-code__copy").first)
    journey.assertions.append("the guide selects the String overload and its API backlink returns to the exact captured task section")


def search(journey: Journey):
    from playwright.sync_api import expect
    page = journey.page
    field, results = page.locator("[data-cjdoc-search]"), page.locator("[data-cjdoc-results] a")
    page.keyboard.press("Control+k")
    expect(field).to_be_focused()
    for query, expected in (("name:TextCatalog", "TextCatalog"), ("param:String", "String"),
                            ("return:TextReader", "TextReader"), ("package:pocketkit.io name:Token", "pocketkit.io"),
                            ("package:pocketkit.parsing name:Token", "pocketkit.parsing")):
        def query_result():
            field.fill(query)
            expect(results.first).to_be_visible()
            require_text(results.first, expected)
        journey.measured("queryMs", query_result, field)
    field.fill("unrecognized:TextCatalog")
    expect(results).to_have_count(0)
    expect(page.locator("[data-cjdoc-search-status]")).to_be_visible()
    expect(page.locator("[data-cjdoc-search-status]")).to_contain_text("unknown_filter_field")
    field.fill("cjdoc_no_such_symbol_58b0e6")
    expect(results).to_have_count(0)
    expect(page.locator("[data-cjdoc-search-status]")).to_be_visible()
    expect(page.locator("[data-cjdoc-search-status]")).not_to_contain_text("unknown_filter_field")
    field.fill("name:openText")
    origin = page.url
    page.keyboard.press("ArrowDown")
    expect(field).to_have_attribute("aria-activedescendant", "cjdoc-search-result-0")
    destination = urljoin(page.url, results.first.get_attribute("href"))
    journey.activations += 1
    page.keyboard.press("Enter")
    expect(page).to_have_url(destination)
    page.wait_for_load_state("load")
    assert_native_symbol(journey, "pocketkit.io.openText")
    journey.back(origin)
    journey.assertions.append("keyboard search exercises native name, parameter, return and package scopes plus explicit invalid/no-match states")


def versions(journey: Journey):
    from playwright.sync_api import expect
    from .site import load_json
    page, origin = journey.page, journey.page.url
    version = journey.target["version"]
    other = "demo-v1" if version == "demo-v2" else "demo-v2"
    missing_label = "此版本没有该符号" if journey.target["locale"] == "zh-CN" else "symbol unavailable"
    current_index_url = urljoin(origin, page.locator('[data-machine-format="symbols"]').get_attribute("href"))
    current_index = load_json(journey.local_path(current_index_url))
    source_matches = [entry for entry in current_index["entries"] if entry["id"] == journey.target["resolved"]["symbolId"]]
    if len(source_matches) != 1:
        raise AssertionError("version source index must identify the selected native symbol exactly once")
    link = page.locator(".cj-version-select a").filter(has_text=other).first
    label = link.inner_text()
    expected = urljoin(origin, link.get_attribute("href"))
    journey.click(link)
    if not same_declaration_url(page.url, expected):
        raise AssertionError("version switch did not follow its native identity-mapped route")
    expect(page.locator("body")).to_have_attribute("data-cjdoc-doc-version", other)
    index_url = urljoin(page.url, page.locator('[data-machine-format="symbols"]').get_attribute("href"))
    index = load_json(journey.local_path(index_url))
    matches = [entry for entry in index["entries"] if entry["id"] == journey.target["resolved"]["symbolId"]]
    if not matches:
        owner = source_matches[0].get("ownerId")
        owners = [entry for entry in index["entries"] if entry["id"] == owner]
        if len(owners) > 1:
            raise AssertionError("fallback owner identity is ambiguous in the target version")
        reached_fallback = (journey.matches_native_api(index_url, owners[0]["href"], owner) if owners
                            else same_declaration_url(page.url, urljoin(index_url, "index.html")))
        if missing_label not in label or not reached_fallback:
            raise AssertionError("removed native identity must be explicitly unavailable and reach its surviving owner or version overview")
    elif len(matches) == 1:
        if missing_label in label or not journey.matches_native_api(
                index_url, matches[0]["href"], matches[0]["id"]):
            raise AssertionError("version switch must preserve the exact common native identity")
        require_text(page.locator("main"), journey.target["signature"])
    else:
        raise AssertionError("version index has an ambiguous native symbol identity")
    journey.back(origin)
    expect(page.locator("body")).to_have_attribute("data-cjdoc-doc-version", version)
    journey.assertions.append("native version identity mapping preserves the common member or explicitly labels its absence")


def external(journey: Journey):
    from playwright.sync_api import expect
    page = journey.page
    # This showcase pins its documentation target; accepting any std link lets
    # primitive Int64 hide missing String and nested Array<String> navigation.
    standard_page = "https://cj-docs.gitcode.com/zh/1.2.0/libs/std/core/core_package_api/core_package_structs.html"
    for name, signature, expected_types in (
        ("add", "public func add(value: String): Unit", (("String", "struct-string"),)),
        ("addAll", "public func addAll(entries: Array<String>): Unit",
         (("Array", "struct-arrayt"), ("String", "struct-string"))),
    ):
        candidates = page.locator(f'details[data-cjdoc-member][data-member-name="{name}"]')
        matching = [member for member in candidates.all()
                    if member.locator("summary .cj-signature-inline").inner_text().strip() == signature]
        if len(matching) != 1:
            raise AssertionError("expected one native member signature: " + signature)
        member = matching[0]
        summary = member.locator("summary .cj-signature-inline")
        expect(member).not_to_have_attribute("open", "")
        for type_name, fragment in expected_types:
            link = summary.get_by_role("link", name=type_name, exact=True)
            expect(link).to_have_count(1)
            expect(link).to_have_attribute("href", standard_page + "#" + fragment)
            expect(link).to_be_visible()
            link.focus()
            expect(link).to_be_focused()
        journey.expand(member)
        for type_name, fragment in expected_types:
            link = member.locator(".cj-params__type").get_by_role("link", name=type_name, exact=True)
            expect(link).to_have_count(1)
            expect(link).to_have_attribute("href", standard_page + "#" + fragment)
        journey.click(member.locator(":scope > summary"), position={"x": 6, "y": 12})
        expect(member).not_to_have_attribute("open", "")
    journey.assertions.append("String and nested Array<String> have versioned signature and parameter links; signature links are keyboard-focusable and disclosure controls still work")
    local = page.locator("main a").filter(has_text="Stamp")
    local = next((item for item in local.all() if item.inner_text().strip() == "Stamp"), None)
    if local is None:
        raise AssertionError("local-first Stamp reference is missing")
    original = page.url
    journey.click(local)
    assert_native_symbol(journey, "pocketkit.Stamp")
    journey.back(original)
    for name in ("pocket_support.SourceLabel", "pocket_support.SourceLabel.text"):
        link = page.locator("main a").filter(has_text=name)
        exact = next((item for item in link.all() if item.inner_text().strip() == name), None)
        if exact is None:
            raise AssertionError("independent dependency reference is missing: " + name)
        journey.click(exact)
        assert_native_symbol(journey, name)
        expect(page.locator("body")).to_have_attribute("data-cjdoc-doc-version", "support-v1")
        journey.back(original)
    journey.assertions.append("local Stamp and independent support-v1 SourceLabel/type-member links retain their scopes and versions")


def downloads(journey: Journey):
    from playwright.sync_api import expect
    journey.download("[data-source-download]")
    if journey.mode == "http":
        journey.download("[data-offline-download]")
    else:
        expect(journey.page.locator("[data-offline-download]")).to_have_attribute("aria-disabled", "true")
    copy_code(journey, journey.page.locator("[data-showcase-copy]"))
    journey.assertions.append("source archive download bytes match the published ZIP; HTTP also downloads the exact offline ZIP")


def extension(journey: Journey):
    page = journey.page
    require_text(page.locator("main"), "byteLength")
    ir = load_json(journey.site.file(journey.target["docIr"]))
    source = next(item for item in ir["declarations"] if item["id"] == journey.target["resolved"]["symbolId"])
    if not source.get("ownerId"):
        raise AssertionError("extension member lacks native owner provenance")
    contexts = [item for item in page.locator("[data-cjdoc-owner-context-source]").all()
                if item.get_attribute("data-cjdoc-owner-context-source") == source["ownerId"]]
    if len(contexts) != 1:
        raise AssertionError("extension member must expose exactly one context for its native owner")
    link = contexts[0].locator(":scope > h3 > a")
    if link.count() != 1:
        raise AssertionError("extension owner context lacks its precise provenance link")
    old = page.url
    journey.click(link)
    assert_native_id(journey, source["ownerId"])
    require_text(page.locator("main"), "String", "extend")
    journey.back(old)
    journey.assertions.append("extension provenance leads to the explicit source String constraint without inferred applicability")


def authoring(journey: Journey):
    page = journey.page
    require_text(page.locator("main"), "cjdoc serve --project . --port 8080", "/__cjdoc/status.json", "Static GitHub Pages")
    code = page.locator("pre").filter(has_text="cjdoc serve").locator(".cj-code__copy")
    copy_code(journey, code)
    evidence = journey.raw('[data-authoring-evidence]', "cjdoc.showcase-authoring/1")
    if evidence.get("status") != "passed":
        raise AssertionError("local authoring report does not record a successful native serve/rebuild")
    from .site import load_json
    manifest = load_json(journey.site.file("showcase-features.json"))
    feature = next(item for item in manifest["features"] if item["id"] == "local-authoring")
    if evidence.get("input") not in feature["inputs"]:
        raise AssertionError("authoring report input does not match the revision-bound managed source")
    before, after = evidence.get("before", {}), evidence.get("after", {})
    for status in (before, after):
        if status.get("schemaVersion") != "cjdoc.serve-status/1" or status.get("status") != "ok":
            raise AssertionError("authoring report is missing a successful native serve status")
    if after.get("successfulBuilds", 0) <= before.get("successfulBuilds", 0):
        raise AssertionError("native serve evidence does not show a successful rebuild after modification")
    journey.assertions.append("the local authoring guide exposes and copies its exact command and explains the static/runtime boundary")


def machine(journey: Journey):
    target = journey.target
    ir = journey.raw('[data-machine-format="json"]', "cjdoc.doc-ir/22")
    selected = [item for item in ir["declarations"] if item["id"] == target["resolved"]["symbolId"]]
    if len(selected) != 1 or selected[0]["headerSpelling"] != target["signature"]:
        raise AssertionError("HTML and machine Doc IR disagree on the selected native declaration")
    # Read the raw part-0 artifact through the browser, then enumerate every
    # published continuation from the site so a multi-part index is followed to
    # completion instead of silently trusting the first file.
    first = journey.raw('[data-machine-format="navigation"]', "cjdoc.navigation-index/2")
    index_name = target["index"]
    def read_index(name):
        value = load_json(journey.site.file(name))
        if name == index_name and value != first:
            raise AssertionError("browser navigation payload differs from the published first part")
        return value
    navigation = load_navigation_index(read_index, index_name)
    if navigation["project"]["version"] != target["version"]:
        raise AssertionError("navigation index is for a different documentation version")
    rows = [item for item in navigation["pages"] if item.get("symbolId") == selected[0]["id"]]
    if len(rows) != 1 or not target["resolved"]["href"].endswith(rows[0]["href"]):
        raise AssertionError("HTML route and native navigation identity disagree")
    markdown = journey.raw('[data-machine-format="markdown"]')
    llms = journey.raw('[data-machine-format="llms-full"]')
    root = index_name.rsplit("/", 1)[0] + "/" if "/" in index_name else ""
    manifest = load_json(journey.site.file(root + "agent/manifest.json"))
    full = load_json(journey.site.file(root + "agent-full-index.json"))
    if (manifest["publicationRevision"] != target["version"]
            or full["snapshotId"] != manifest["snapshotId"]):
        raise AssertionError("full reference and native manifest identify different publications")
    representations = [item for item in manifest["representations"]
                       if item["kind"] == "symbol" and item["id"] == selected[0]["id"]]
    markdown_file = journey.local_path(urljoin(journey.page.url,
        journey.page.locator('[data-machine-format="markdown"]').first.get_attribute("href")))
    if (len(representations) != 1 or representations[0]["html"] != rows[0]["href"]
            or journey.site.file(root + representations[0]["markdown"]) != markdown_file):
        raise AssertionError("visible raw links do not match the selected native representation")
    texts = []
    offset = 0
    for index, part in enumerate(full["parts"]):
        content = journey.site.file(root + part["path"]).read_bytes()
        next_path = full["parts"][index + 1]["path"] if index + 1 < len(full["parts"]) else None
        if (len(content) != part["bytes"] or hashlib.sha256(content).hexdigest() != part["sha256"]
                or part["offset"] != offset or part["next"] != next_path):
            raise AssertionError("full-reference continuation identity, bytes or range differ")
        text = content.decode("utf-8")
        if index == 0 and text.strip() != llms.strip():
            raise AssertionError("browser full-reference entry differs from its published first part")
        texts.append(text)
        offset += part["returned"]
    if offset != full["unitCount"]:
        raise AssertionError("full-reference continuations do not enumerate every declared unit")
    complete_reference = "\n".join(texts)
    standalone = any(item["unitId"] == "symbol:" + selected[0]["id"]
                     and item["next"] == representations[0]["markdown"]
                     for part in full["parts"] for item in part["omittedSections"])
    if selected[0]["headerSpelling"] not in markdown:
        raise AssertionError("machine Markdown does not contain the exact selected source header")
    if selected[0]["qualifiedName"] not in markdown:
        raise AssertionError("machine Markdown lost the selected declaration's qualified name")
    # Machine identities belong in native indexes, not in the reader-facing API.
    assert_native_id(journey, selected[0]["id"])
    require_text(journey.page.locator("main .cj-signature"), selected[0]["headerSpelling"])
    if journey.page.locator("main .declaration-metadata").count():
        raise AssertionError("public API pages must not dump internal declaration diagnostics")
    if not standalone:
        for required in (selected[0]["qualifiedName"], selected[0]["headerSpelling"]):
            if required not in complete_reference:
                raise AssertionError("complete reference lost the exact selected declaration: " + required)
    journey.assertions.append("visible artifact links agree with the HTML native identity, signature, route and documentation version")


JOURNEYS = {"members": members, "types": types, "contracts": contracts, "resources": resources,
            "guides": guides, "search": search, "versions": versions, "external": external,
            "downloads": downloads, "extension": extension, "authoring": authoring, "machine": machine}
