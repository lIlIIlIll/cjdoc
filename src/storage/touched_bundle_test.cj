protected package cjdoc.storage

import cjdoc.digest.Sha256Digest
import cjdoc.model.*
import cjdoc.render.foundation.{RenderArtifactCollector, renderabilityIndex}
import cjdoc.storage.wire.canonical
import std.collection.*
import cjdoc.filesystem.testRepositoryRoot
import std.env.getTempDirectory
import std.fs.*
import std.unittest.*
import std.unittest.testmacro.*
import yjson.*

private func expectTouchedError(label: String, action: () -> Unit): Unit {
    var threw = false
    try {
        action()
    } catch (_: IllegalArgumentException) {
        threw = true
    } catch (_: Exception) {
        threw = true
    }
    if (!threw) {
        @Fail(label)
    }
}

private func copyTree(src: Path, dst: Path): Unit {
    if (!exists(dst)) {
        Directory.create(dst, recursive: true)
    }
    for (item in Directory.readFrom(src)) {
        let from = src.join(item.name)
        let to = dst.join(item.name)
        if (FileInfo(from).isDirectory()) {
            copyTree(from, to)
        } else {
            copy(from, to: to, overwrite: true)
        }
    }
}



private func goldenBasicRoot(): Path {
    testRepositoryRoot().join("tests/fixtures/golden-v23/basic")
}

private func updateManifestShard(root: Path, shardPath: String, content: Array<Byte>): String {
    let mPath = root.join("manifest.json")
    let manifest = JsonNode.parse(String.fromUtf8(File.readFrom(mPath))).asObject()
    let shards = manifest.get("shards").getOrThrow().asArray()
    var total: Int64 = 0
    for (i in 0..shards.size()) {
        let row = shards.get(i).getOrThrow().asObject()
        if (row.get("path").getOrThrow().asString() == shardPath) {
            row.put("bytes", JsonNode.int64(content.size))
            row.put("sha256", JsonNode.string("sha256:" + Sha256Digest.digestBytes(content)))
        }
        total += row.get("bytes").getOrThrow().asInt64()
    }
    manifest.get("summary").getOrThrow().asObject().put("totalShardBytes", JsonNode.int64(total))
    let encoded = canonical(manifest, newline: true)
    File.writeTo(mPath, encoded.toArray())
    encoded
}

@Test
class TouchedBundleTest {
    @TestCase
    func lookupMemberPreservesOwnerAndOmitsUnrelated() {
        let root = goldenBasicRoot()
        let bundle = TouchedBundle(root)
        @Assert(bundle.digest.startsWith("sha256:"))

        let targetId = "cjdoc:v2:cjdoc%3Amodule%3Av1%3Aroot::basic::Parser::function:read#g0()"
        let ownerId = "cjdoc:v2:cjdoc%3Amodule%3Av1%3Aroot::basic::class:Parser#g1()"
        let doc = bundle.lookup(targetId)

        let ids = HashSet<String>()
        for (decl in doc.declarations) {
            let _ = ids.add(decl.id)
        }
        @Assert(ids.contains(targetId))
        @Assert(ids.contains(ownerId))
        @Assert(!ids.contains("cjdoc:v2:cjdoc%3Amodule%3Av1%3Aroot::basic::function:parse#g0(String)"))
        @Assert(doc.assets.isEmpty())
        @Assert(doc.pages.isEmpty())
        @Assert(doc.modules.size, 1)
        @Assert(doc.packages.size, 1)
    }

    @TestCase
    func lookupMissingSymbolReturnsEmptyValidInventory() {
        let bundle = TouchedBundle(goldenBasicRoot())
        let summaryDoc = bundle.summary()
        @Assert(summaryDoc.declarations.isEmpty())
        @Assert(summaryDoc.diagnostics.isEmpty())
        @Assert(bundle.declarationCount, 25)
        @Assert(bundle.diagnosticCount, 58)

        let doc = bundle.lookup("cjdoc:v2:missing::pkg::function:nope#g0()")
        @Assert(doc.declarations.isEmpty())
        @Assert(doc.diagnostics.isEmpty())
        @Assert(doc.modules.isEmpty())
        @Assert(doc.packages.isEmpty())
        @Assert(doc.files.isEmpty())
        @Assert(doc.assets.isEmpty())
    }

    @TestCase
    func lookupPathDependenciesAndWorkspacePreserveConsistentInventory() {
        let pathDeps = TouchedBundle(testRepositoryRoot().join("tests/fixtures/golden-v23/path-dependencies"))
        let rootApi = "cjdoc:v2:cjdoc%3Amodule%3Av1%3Aroot::path_dependencies_fixture::function:rootApi#g0()"
        let doc = pathDeps.lookup(rootApi)
        var found = false
        for (d in doc.declarations) {
            if (d.id == rootApi) { found = true }
        }
        @Assert(found)
        let missing = pathDeps.lookup("cjdoc:v2:missing::path_dependencies_fixture::function:none#g0()")
        @Assert(missing.declarations.isEmpty())
        @Assert(missing.modules.isEmpty())
        @Assert(pathDeps.declarationCount, 3)

        let wsBundle = TouchedBundle(testRepositoryRoot().join("tests/fixtures/golden-v23/workspace"))
        let wsSummary = wsBundle.summary()
        @Assert(wsSummary.declarations.isEmpty())
        let wsMissing = wsBundle.lookup("cjdoc:v2:missing::ws::function:none#g0()")
        @Assert(wsMissing.declarations.isEmpty())
    }

    @TestCase
    func untouchedCorruptShardDoesNotAffectLookup() {
        let dir = Directory.createTemp(canonicalize(getTempDirectory()))
        try {
            copyTree(goldenBasicRoot(), dir)
            // Corrupt files that single-symbol lookup must not read.
            File.writeTo(dir.join("assets/index.json"), "corrupt!".toArray())
            File.writeTo(dir.join("diagnostics/diagnostics.json"), "corrupt!".toArray())
            let revDir = dir.join("relations/reverse")
            if (exists(revDir)) {
                for (item in Directory.readFrom(revDir)) {
                    File.writeTo(revDir.join(item.name), "corrupt!".toArray())
                }
            }
            let bundle = TouchedBundle(dir)
            let targetId = "cjdoc:v2:cjdoc%3Amodule%3Av1%3Aroot::basic::function:parse#g0(String)"
            let doc = bundle.lookup(targetId)
            var found = false
            for (d in doc.declarations) {
                if (d.id == targetId) { found = true }
            }
            @Assert(found)
        } finally {
            remove(dir, recursive: true)
        }
    }

    @TestCase
    func corruptTouchedShardFailsClosed() {
        let dir = Directory.createTemp(canonicalize(getTempDirectory()))
        try {
            copyTree(goldenBasicRoot(), dir)
            let bundle = TouchedBundle(dir)
            File.writeTo(dir.join("declarations/9279bdfc7ded06b6.json"), "tampered".toArray())
            expectTouchedError("tampered declaration shard must fail") {
                let _ = bundle.lookup("cjdoc:v2:cjdoc%3Amodule%3Av1%3Aroot::basic::function:parse#g0(String)")
            }
        } finally {
            remove(dir, recursive: true)
        }
    }

    @TestCase
    func conflictingSymbolIndexKindFailsClosed() {
        let dir = Directory.createTemp(canonicalize(getTempDirectory()))
        try {
            copyTree(goldenBasicRoot(), dir)
            let symPath = dir.join("indexes/symbols.json")
            let symObj = JsonNode.parse(String.fromUtf8(File.readFrom(symPath))).asObject()
            let entries = symObj.get("entries").getOrThrow().asArray()
            let targetId = "cjdoc:v2:cjdoc%3Amodule%3Av1%3Aroot::basic::function:parse#g0(String)"
            for (i in 0..entries.size()) {
                let row = entries.get(i).getOrThrow().asObject()
                if (row.get("symbolId").getOrThrow().asString() == targetId) {
                    row.put("kind", JsonNode.string("class"))
                }
            }
            let updated = canonical(symObj, newline: true).toArray()
            File.writeTo(symPath, updated)
            let _ = updateManifestShard(dir, "indexes/symbols.json", updated)

            let bundle = TouchedBundle(dir)
            expectTouchedError("conflicting index kind must fail") {
                let _ = bundle.lookup(targetId)
            }
        } finally {
            remove(dir, recursive: true)
        }
    }

    @TestCase
    func unknownRequiredExtensionAndBadExpectedManifestFailClosed() {
        let dir = Directory.createTemp(canonicalize(getTempDirectory()))
        try {
            copyTree(goldenBasicRoot(), dir)
            expectTouchedError("mismatched expectedManifest must fail") {
                let _ = TouchedBundle(dir, expectedManifest: Some("{}"))
            }
            let mPath = dir.join("manifest.json")
            let manifest = JsonNode.parse(String.fromUtf8(File.readFrom(mPath))).asObject()
            let ext = JsonObject()
            ext.put("id", JsonNode.string("example.required"))
            ext.put("version", JsonNode.string("1.0"))
            ext.put("required", JsonNode.boolean(true))
            let exts = JsonArray()
            exts.add(ext)
            manifest.put("extensions", exts)
            File.writeTo(mPath, canonical(manifest, newline: true).toArray())
            expectTouchedError("required unknown extension must fail") {
                let _ = TouchedBundle(dir)
            }
        } finally {
            remove(dir, recursive: true)
        }
    }

    @TestCase
    func tightExpansionBudgetFailsClosed() {
        let dir = Directory.createTemp(canonicalize(getTempDirectory()))
        try {
            copyTree(goldenBasicRoot(), dir)
            let mPath = dir.join("manifest.json")
            let manifest = JsonNode.parse(String.fromUtf8(File.readFrom(mPath))).asObject()
            manifest.get("budgets").getOrThrow().asObject()
                .put("maxExpansionStepsPerShard", JsonNode.int64(1))
            File.writeTo(mPath, canonical(manifest, newline: true).toArray())

            expectTouchedError("below-minimum manifest expansion budget must fail") {
                let _ = TouchedBundle(dir)
            }

            // Shared expansionSteps across two StoredTypes instances enforces one combined ceiling.
            let types = LocalTypes()
            let leaf = makeTypeRef("primitive", "Int64", [])
            let pair = types.intern(makeTypeRef("generic", "Array<Int64>", [leaf, leaf]))
            let shard = JsonObject()
            shard.put("localTypes", types.nodes)
            let shared: Array<Int64> = [0]
            let first = StoredTypes(shard, stepLimit: 10, querySteps: shared, queryStepLimit: 5)
            let second = StoredTypes(shard, stepLimit: 10, querySteps: shared, queryStepLimit: 5)
            let _ = first.expand(pair) // consumes 3 steps
            expectTouchedError("shared per-query step budget across shards must fail") {
                let _ = second.expand(pair) // would reach 6 > 5
            }
        } finally {
            remove(dir, recursive: true)
        }
    }

    @TestCase
    func lookupRetainsReferencedAssetsAndIgnoresUntouchedAssets() {
        let dir = Directory.createTemp(canonicalize(getTempDirectory()))
        try {
            let modId = "cjdoc:module:v1:asset-probe"
            let symId = "cjdoc:v2:cjdoc%3Amodule%3Av1%3Aasset-probe::demo::function:draw#g0()"
            let pngId = "sha256-431ced6916a2a21a156e38701afe55bbd7f88969fbbfc56d7fe099d47f265460"
            let pngBase64 = "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII="
            let png = AssetDoc(pngId, "image/png", "images/pixel.png", pngBase64)
            let src = SourceRange("src/draw.cj", SourcePosition(1, 1, 0), SourcePosition(1, 20, 19))
            let imgMd = MarkdownNode("document", children: [
                MarkdownNode("paragraph", children: [
                    MarkdownNode("image", literal: pngId, children: [MarkdownNode("text", literal: "pixel")])
                ])
            ])
            let comment = DocComment("/** ![pixel](images/pixel.png) */",
                "pixel", "pixel", imgMd)
            let sym = SymbolDoc(symId, "function", "draw", "demo.draw", "demo", modId, "public",
                src, "public func draw(): Unit", SemanticInfo("partial", "ast"),
                documentation: Some(comment))
            let doc = DocumentationSet(GeneratorInfo("cjdoc", "test"), "complete",
                ProjectInfo("asset-probe"), ConfigurationSnapshot(audience: "external", lintProfile: "off"),
                providers: [ProviderInfo("ast", "1.0", modId, "partial",
                    SemanticCapabilities(false, false, false, false, false))],
                modules: [ModuleDoc(modId, "asset-probe", "root", "", packageNames: ["demo"])],
                packages: [PackageDoc("demo", modId, sourceFiles: ["src/draw.cj"], symbolIds: [symId])],
                files: [FileDoc("src/draw.cj", modId, "demo")],
                declarations: [sym],
                assets: [png])
            let collector = RenderArtifactCollector()
            appendDocIrBundle(collector, doc)
            for (artifact in collector.toArray()) {
                let rel = artifact.path.removePrefix("doc-ir/")
                let target = dir.join(rel)
                if (!exists(target.parent)) { Directory.create(target.parent, recursive: true) }
                if (artifact.isBinary) {
                    File.writeTo(target, artifact.bytes)
                } else {
                    File.writeTo(target, artifact.content.toArray())
                }
            }
            let bundle = TouchedBundle(dir)
            let lookedUp = bundle.lookup(symId)
            @Expect(lookedUp.declarations.size, 1)
            @Expect(lookedUp.assets.size, 1)
            @Expect(lookedUp.assets[0].id, pngId)

            // Corrupting the referenced blob must fail closed on lookup.
            let blobPath = dir.join("assets/blobs/431ced6916a2a21a156e38701afe55bbd7f88969fbbfc56d7fe099d47f265460")
            File.writeTo(blobPath, "corrupt".toArray())
            expectTouchedError("corrupt referenced asset blob must fail closed") {
                let _ = bundle.lookup(symId)
            }
        } finally {
            remove(dir, recursive: true)
        }
    }

    @TestCase
    func lookupRetainsMacroOriginTarget() {
        let dir = Directory.createTemp(canonicalize(getTempDirectory()))
        try {
            let modId = "cjdoc:module:v1:macro-origin-probe"
            let macroId = "cjdoc:v2:cjdoc%3Amodule%3Av1%3Amacro-origin-probe::macros::macro:Gen#g0()"
            let symId = "cjdoc:v2:cjdoc%3Amodule%3Av1%3Amacro-origin-probe::demo::function:generated#g0()"
            let otherId = "cjdoc:v2:cjdoc%3Amodule%3Av1%3Amacro-origin-probe::other::function:unrelated#g0()"
            let macroSym = SymbolDoc(macroId, "macro", "Gen", "macros.Gen", "macros", modId, "public",
                SourceRange("src/macros.cj", SourcePosition(1, 1, 0), SourcePosition(1, 15, 14)),
                "public macro Gen(input: Tokens): Tokens", SemanticInfo("partial", "ast"))
            let generatedSym = SymbolDoc(symId, "function", "generated", "demo.generated", "demo", modId, "public",
                SourceRange("src/demo.cj", SourcePosition(1, 1, 0), SourcePosition(1, 20, 19)),
                "public func generated(): Unit", SemanticInfo("partial", "ast"),
                origin: DeclarationOrigin(kind: "macro_expanded", macroSymbolId: Some(macroId)))
            let otherSym = SymbolDoc(otherId, "function", "unrelated", "other.unrelated", "other", modId, "public",
                SourceRange("src/other.cj", SourcePosition(1, 1, 0), SourcePosition(1, 20, 19)),
                "public func unrelated(): Unit", SemanticInfo("partial", "ast"))
            let doc = DocumentationSet(GeneratorInfo("cjdoc", "test"), "complete",
                ProjectInfo("macro-origin-probe"), ConfigurationSnapshot(audience: "external", lintProfile: "off"),
                providers: [ProviderInfo("ast", "1.0", modId, "partial",
                    SemanticCapabilities(false, false, false, false, false))],
                modules: [ModuleDoc(modId, "macro-origin-probe", "root", "", packageNames: ["demo", "macros", "other"])],
                packages: [
                    PackageDoc("demo", modId, sourceFiles: ["src/demo.cj"], symbolIds: [symId]),
                    PackageDoc("macros", modId, sourceFiles: ["src/macros.cj"], symbolIds: [macroId]),
                    PackageDoc("other", modId, sourceFiles: ["src/other.cj"], symbolIds: [otherId])
                ],
                files: [
                    FileDoc("src/demo.cj", modId, "demo"),
                    FileDoc("src/macros.cj", modId, "macros"),
                    FileDoc("src/other.cj", modId, "other")
                ],
                declarations: [generatedSym, macroSym, otherSym])
            let collector = RenderArtifactCollector()
            appendDocIrBundle(collector, doc)
            for (artifact in collector.toArray()) {
                let rel = artifact.path.removePrefix("doc-ir/")
                let target = dir.join(rel)
                if (!exists(target.parent)) { Directory.create(target.parent, recursive: true) }
                if (artifact.isBinary) {
                    File.writeTo(target, artifact.bytes)
                } else {
                    File.writeTo(target, artifact.content.toArray())
                }
            }
            let bundle = TouchedBundle(dir)
            let lookedUp = bundle.lookup(symId)
            let ids = HashSet<String>()
            for (d in lookedUp.declarations) { let _ = ids.add(d.id) }
            @Assert(ids.contains(symId))
            @Assert(ids.contains(macroId))
            @Assert(!ids.contains(otherId))
        } finally {
            remove(dir, recursive: true)
        }
    }

    @TestCase
    func lookupExtensionMemberRetainsOwnerTargetAndAudienceVisibility() {
        let extendRoot = testRepositoryRoot().join("tests/fixtures/golden-v23/extend")
        let bundle = TouchedBundle(extendRoot)
        let memberId = "cjdoc:v2:cjdoc%3Amodule%3Av1%3Aroot::extend_visibility_fixture::Box<String>::function:length#g0()"
        let ownerId = "cjdoc:v2:cjdoc%3Amodule%3Av1%3Aroot::extend_visibility_fixture::extend:Box<String>{function%3Alength%23g0%28%29}#g0()"
        let receiverId = "cjdoc:v2:cjdoc%3Amodule%3Av1%3Aroot::extend_visibility_fixture::class:Box#g1()"

        let doc = bundle.lookup(memberId)
        let byId = HashMap<String, SymbolDoc>()
        for (d in doc.declarations) {
            byId.add(d.id, d)
        }
        @Assert(byId.contains(memberId))
        @Assert(byId.contains(ownerId))
        @Assert(byId.contains(receiverId))

        var hasExtensionTarget = false
        for (rel in byId[ownerId].typeRelationships) {
            if (rel.kind == "extensionTarget") { hasExtensionTarget = true }
        }
        @Assert(hasExtensionTarget)

        let visible = renderabilityIndex(doc, byId, "external")
        @Assert(visible.get(memberId) == Some(true))
    }

    @TestCase
    func lookupRetainsReferencedExternalNavigationEvidenceOutsideTouchedModules() {
        let dir = Directory.createTemp(canonicalize(getTempDirectory()))
        try {
            let rootModId = "cjdoc:module:v1:ext-nav-root"
            let docSetModId = "cjdoc:module:v1:ext-nav-docset-owner"
            let unrenderedCompModId = "cjdoc:module:v1:ext-nav-unrendered-comp"
            let depInstanceId = "dep-ext-1"
            let docSetId = "docset-ext-1"
            let symId = "cjdoc:v2:cjdoc%3Amodule%3Av1%3Aext-nav-root::demo::function:useExt#g0()"
            let docSymId = "cjdoc:v2:cjdoc%3Amodule%3Av1%3Aext-nav-root::demo::function:linkExt#g0()"
            let nav = TypeNavigation(
                "resolved", "exact", "matched external document set",
                dependencyInstanceId: depInstanceId,
                documentSetId: docSetId,
                indexIdentity: "sha256:0000000000000000000000000000000000000000000000000000000000000001",
                symbolKey: "ext::Widget",
                url: "https://example.test/ext/Widget.html",
                apiIdentity: "sha256:0000000000000000000000000000000000000000000000000000000000000002",
                language: "en")
            let retType = TypeRef("named", "Widget", SemanticType("unavailable"), navigation: Some(nav))
            let sym = SymbolDoc(symId, "function", "useExt", "demo.useExt", "demo", rootModId, "public",
                SourceRange("src/demo.cj", SourcePosition(1, 1, 0), SourcePosition(1, 28, 27)),
                "public func useExt(): Widget", SemanticInfo("partial", "ast"),
                returnType: Some(retType))
            let linkNode = MarkdownNode("semantic_link",
                MarkdownNodeMetadata.forSemanticLink("ext::Widget", "resolved",
                    externalUrl: Some("https://example.test/ext/Widget.html"),
                    semanticNavigation: Some(nav)),
                literal: "Widget")
            let commentMd = MarkdownNode("document", children: [
                MarkdownNode("paragraph", children: [linkNode])
            ])
            let comment = DocComment("See `Widget`.", "See Widget.", "See Widget.", commentMd)
            let docSym = SymbolDoc(docSymId, "function", "linkExt", "demo.linkExt", "demo", rootModId, "public",
                SourceRange("src/demo.cj", SourcePosition(2, 1, 28), SourcePosition(2, 27, 54)),
                "public func linkExt(): Unit", SemanticInfo("partial", "ast"),
                documentation: Some(comment))
            let dep = DependencyInstance(
                rootModId, "ext", depInstanceId, "source",
                "sha256:0000000000000000000000000000000000000000000000000000000000000002",
                "verified", "lockfile",
                target: "x86_64-unknown-linux-gnu", cfg: "default",
                componentModuleId: unrenderedCompModId)
            let docSet = DocumentSetIdentity(
                docSetId, "ext",
                "sha256:0000000000000000000000000000000000000000000000000000000000000002",
                "declared", "external",
                target: "x86_64-unknown-linux-gnu", cfg: "default",
                audience: "external", language: "en",
                indexIdentity: "sha256:0000000000000000000000000000000000000000000000000000000000000001",
                baseUrl: "https://example.test/ext/",
                moduleId: docSetModId)
            let doc = DocumentationSet(GeneratorInfo("cjdoc", "test"), "complete",
                ProjectInfo("ext-nav-probe"), ConfigurationSnapshot(audience: "external", lintProfile: "off"),
                providers: [ProviderInfo("ast", "1.0", rootModId, "partial",
                    SemanticCapabilities(false, false, false, false, false))],
                modules: [ModuleDoc(rootModId, "ext-nav-probe", "root", "", packageNames: ["demo"])],
                packages: [PackageDoc("demo", rootModId, sourceFiles: ["src/demo.cj"], symbolIds: [docSymId, symId])],
                files: [FileDoc("src/demo.cj", rootModId, "demo")],
                declarations: [docSym, sym],
                dependencies: [dep],
                documentSets: [docSet])
            let collector = RenderArtifactCollector()
            appendDocIrBundle(collector, doc)
            for (artifact in collector.toArray()) {
                let rel = artifact.path.removePrefix("doc-ir/")
                let target = dir.join(rel)
                if (!exists(target.parent)) { Directory.create(target.parent, recursive: true) }
                if (artifact.isBinary) {
                    File.writeTo(target, artifact.bytes)
                } else {
                    File.writeTo(target, artifact.content.toArray())
                }
            }
            let bundle = TouchedBundle(dir)
            let lookedUp = bundle.lookup(symId)
            @Assert(lookedUp.declarations.size, 1)
            @Assert(lookedUp.dependencies.size, 1)
            @Assert(lookedUp.dependencies[0].instanceId, depInstanceId)
            @Assert(lookedUp.documentSets.size, 1)
            @Assert(lookedUp.documentSets[0].id, docSetId)

            let lookedUpDoc = bundle.lookup(docSymId)
            @Assert(lookedUpDoc.declarations.size, 1)
            @Assert(lookedUpDoc.dependencies.size, 1)
            @Assert(lookedUpDoc.dependencies[0].instanceId, depInstanceId)
            @Assert(lookedUpDoc.documentSets.size, 1)
            @Assert(lookedUpDoc.documentSets[0].id, docSetId)
        } finally {
            remove(dir, recursive: true)
        }
    }
}
