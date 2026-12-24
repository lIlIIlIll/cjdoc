package cjdoc.render

import cjdoc.render.html.{HtmlWriter, appendDocumentationContractsHtml}
import cjdoc.model.*
import std.unittest.*
import std.unittest.testmacro.*

private func renderedBehaviorContractTags(tags: Array<DocTag>, locale: String): String {
    let comment = DocComment("raw", "summary", "", MarkdownNode("document"), tags: tags)
    let writer = HtmlWriter()
    appendDocumentationContractsHtml(writer, comment, locale, "contract-fixture")
    writer.toString()
}

@Test
class HtmlContractHeadingTest {
    @TestCase
    func soleGuaranteeUsesSpecificHeadingAndOriginalAnchor(): Unit {
        let tags = [DocTag("guarantees", "", "New item equals value.toString().")]
        let zh = renderedBehaviorContractTags(tags, "zh-CN")
        let en = renderedBehaviorContractTags(tags, "en")
        @Expect(zh.contains("id=\"contract-fixture--behavior-contracts-heading\">行为保证</h3>"), true)
        @Expect(en.contains("id=\"contract-fixture--behavior-contracts-heading\">Guarantees</h3>"), true)
        @Expect(zh.contains("cj-contracts--single"), true)
        @Expect(zh.contains("value.toString()"), true)
        @Expect(!zh.contains("行为说明"), true)
        @Expect(!zh.contains("<dt>"), true)
        @Expect(zh.contains("cj-contracts"), true)
    }

    @TestCase
    func soleRequirementKeepsSubjectAndMissingDescriptionStatus(): Unit {
        let present = renderedBehaviorContractTags([
            DocTag("requires", "index", "index is within bounds")], "zh-CN")
        @Expect(present.contains("使用要求</h3>"), true)
        @Expect(present.contains("cj-contracts__subject"), true)
        @Expect(present.contains("<code>index</code>"), true)
        @Expect(present.contains("index is within bounds"), true)

        let incomplete = renderedBehaviorContractTags([
            DocTag("requires", "", "")], "en")
        @Expect(incomplete.contains("Requirements</h3>"), true)
        @Expect(incomplete.contains("data-state=\"incomplete\""), true)
        @Expect(incomplete.contains("incomplete"), true)
    }

    @TestCase
    func multipleContractsRetainTypeLabelsSubjectsAndDescriptions(): Unit {
        let tags = [
            DocTag("requires", "index", "index >= 0"),
            DocTag("guarantees", "", "the result is stable"),
            DocTag("concurrency", "", "callers synchronize externally")
        ]
        let zh = renderedBehaviorContractTags(tags, "zh-CN")
        let en = renderedBehaviorContractTags(tags, "en")
        @Expect(zh.contains("行为说明</h3><dl>"), true)
        @Expect(en.contains("Behavior</h3><dl>"), true)
        @Expect(zh.contains("<code>使用要求</code>"), true)
        @Expect(zh.contains("<code>行为保证</code>"), true)
        @Expect(zh.contains("<code>并发</code>"), true)
        // Sibling labels stay readable prose, never raw lowercase tag names.
        @Expect(en.contains("<code>Requirements</code>"), true)
        @Expect(en.contains("<code>Guarantees</code>"), true)
        @Expect(en.contains("<code>Concurrency</code>"), true)
        @Expect(!en.contains("<code>requires</code>"), true)
        @Expect(en.contains("<code>index</code>"), true)
        @Expect(en.contains("the result is stable"), true)
        @Expect(en.contains("callers synchronize externally"), true)
        @Expect(!en.contains("Behavior contracts"), true)
    }

    @TestCase
    func noContractTagsProduceNoSection(): Unit {
        let html = renderedBehaviorContractTags([
            DocTag("return", "", "unrelated documentation")], "zh-CN")
        @Expect(html.isEmpty(), true)
    }
}
