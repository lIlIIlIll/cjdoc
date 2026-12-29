package cjdoc.render

import cjdoc.filesystem.testRepositoryRoot
import std.unittest.*
import std.unittest.testmacro.*

@Test
class DocumentationStoreTest {
    @TestCase
    func authorLookupsAreDetachedAndRemainValidAfterClose(): Unit {
        let path = testRepositoryRoot().join("tests/fixtures/golden-v23/basic")
        let store = DocumentationStore(path.toString())
        let moduleId = store.modules()[0].id
        let pkg = store.packages(moduleId)[0]
        let symbols = store.declarations(moduleId, pkg.name)
        @Expect(store.manifest().declarationCount, symbols.size)
        @Expect(store.verificationScope(), "whole_bundle")
        @Expect(store.declarations("other", pkg.name).isEmpty())
        @Expect(store.declaration("absent").isNone())
        let prefix = "cjdoc:v2:cjdoc%3Amodule%3Av1%3Aroot::basic::"
        let parser = prefix + "class:Parser#g1()"
        let (types, links) = store.relations(parser).getOrThrow()
        @Expect(!types.isEmpty() && !links.isEmpty())
        let parse = prefix + "function:parse#g0(String)"
        let diagnostics = store.diagnostics(Some(parse))
        @Assert(diagnostics.size >= 3)
        diagnostics[0] = diagnostics[1]
        @Expect(store.diagnostics(Some(parse))[0].code, "CJDOC3038")
        let comment = store.documentation(parser, "en").getOrThrow()
        store.close()
        store.close()
        @ExpectThrows[IllegalStateException](store.declaration(parser))
        @Expect(!comment.rawText.isEmpty())
    }

    @TestCase
    func touchedShardsScopeSupportsSymbolKeyedLookupsAndFailsClosedOnEnumeration(): Unit {
        let path = testRepositoryRoot().join("tests/fixtures/golden-v23/basic")
        let whole = DocumentationStore(path.toString())
        let touched = DocumentationStore(path.toString(), verificationScope: "touched_shards")
        @Expect(touched.verificationScope(), "touched_shards")
        @Expect(touched.manifest().bundleDigest, whole.manifest().bundleDigest)
        @Expect(touched.manifest().declarationCount, whole.manifest().declarationCount)
        @Expect(touched.manifest().diagnosticCount, whole.manifest().diagnosticCount)
        @Expect(touched.declaration("absent").isNone())
        let prefix = "cjdoc:v2:cjdoc%3Amodule%3Av1%3Aroot::basic::"
        let parser = prefix + "class:Parser#g1()"
        @Expect(touched.declaration(parser).getOrThrow().id, parser)
        let (types, links) = touched.relations(parser).getOrThrow()
        @Expect(!types.isEmpty() && !links.isEmpty())
        let parse = prefix + "function:parse#g0(String)"
        @Expect(touched.diagnostics(Some(parse))[0].code, "CJDOC3038")
        @Expect(!touched.documentation(parser, "en").getOrThrow().rawText.isEmpty())
        @ExpectThrows[IllegalStateException](touched.modules())
        @ExpectThrows[IllegalStateException](touched.diagnostics(None))
        touched.close()
        @ExpectThrows[IllegalStateException](touched.declaration(parser))
        @ExpectThrows[IllegalArgumentException](DocumentationStore(path.toString(), verificationScope: "invalid"))
    }
}
