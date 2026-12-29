protected package cjdoc.storage

import cjdoc.storage.wire.{putStrings}
import std.collection.*
import std.unittest.*
import std.unittest.testmacro.*
import yjson.*

private func makeRange(path: String, sl: Int64, sc: Int64, sb: Int64, el: Int64, ec: Int64, eb: Int64): JsonObject {
    let start = JsonObject()
    start.put("line", JsonNode.int64(sl))
    start.put("column", JsonNode.int64(sc))
    start.put("byteOffset", JsonNode.int64(sb))
    let end = JsonObject()
    end.put("line", JsonNode.int64(el))
    end.put("column", JsonNode.int64(ec))
    end.put("byteOffset", JsonNode.int64(eb))
    let obj = JsonObject()
    obj.put("path", JsonNode.string(path))
    obj.put("start", start)
    obj.put("end", end)
    obj
}

internal func makeTypeRef(kind: String, spelling: String, args: Array<JsonNode>): JsonObject {
    let arr = JsonArray()
    for (arg in args) { arr.add(arg) }
    let obj = JsonObject()
    obj.put("kind", JsonNode.string(kind))
    obj.put("spelling", JsonNode.string(spelling))
    obj.put("nullable", JsonNode.boolean(false))
    obj.put("arguments", arr)
    obj.put("semanticState", JsonNode.string("unavailable"))
    obj.put("semanticCanonical", JsonNode.nullValue)
    obj.put("semanticProvider", JsonNode.nullValue)
    obj.put("navigation", JsonNode.nullValue)
    obj
}

private func makeIndexedType(kind: String, spelling: String, argIds: Array<Int64>): JsonObject {
    let arr = JsonArray()
    for (aid in argIds) { arr.add(JsonNode.int64(aid)) }
    let obj = JsonObject()
    obj.put("kind", JsonNode.string(kind))
    obj.put("spelling", JsonNode.string(spelling))
    obj.put("nullable", JsonNode.boolean(false))
    obj.put("argumentIds", arr)
    obj.put("semanticState", JsonNode.string("unavailable"))
    obj.put("semanticCanonical", JsonNode.nullValue)
    obj.put("semanticProvider", JsonNode.nullValue)
    obj.put("navigation", JsonNode.nullValue)
    obj
}

private func expectInvalid(label: String, action: () -> Unit): Unit {
    var threw = false
    try {
        action()
    } catch (_: IllegalArgumentException) {
        threw = true
    }
    if (!threw) {
        @Fail(label)
    }
}

@Test
class StoragePrimitivesTest {
    @TestCase
    func signatureVocabAndUnicodeRoundTrip() {
        let vocab = signatureVocabulary()
        @Assert(vocab.get("schemaVersion").getOrThrow().asString(), "cjdoc.doc-ir-sig-vocab/23")
        @Assert(vocab.get("policy").getOrThrow().asString(), "static-core-v1")
        @Assert(vocab.get("tokens").getOrThrow().asArray().size(), 84)

        let raw = JsonObject()
        raw.put("state", JsonNode.string("available"))
        let tokens = JsonArray()
        tokens.add(JsonNode.string("PUBLIC:6:public"))
        tokens.add(JsonNode.string("FUNC:4:func"))
        tokens.add(JsonNode.string("IDENTIFIER:6:计算"))
        tokens.add(JsonNode.string("IDENTIFIER:4:𠀀"))
        tokens.add(JsonNode.string("LPAREN:1:("))
        tokens.add(JsonNode.string("RPAREN:1:)"))
        raw.put("tokens", tokens)

        let encoded = encodeSignature(raw)
        @Assert(encoded.get("state").getOrThrow().asString(), "available")
        @Assert(encoded.get("encoded").getOrThrow().asString(), "@27 @41 =19:IDENTIFIER:6:计算 =17:IDENTIFIER:4:𠀀 @1 @2")

        let decoded = decodeSignature(encoded)
        let outTokens = decoded.get("tokens").getOrThrow().asArray()
        @Assert(outTokens.size(), 6)
        @Assert(outTokens.get(2).getOrThrow().asString(), "IDENTIFIER:6:计算")
        @Assert(outTokens.get(3).getOrThrow().asString(), "IDENTIFIER:4:𠀀")

        let unavailable = JsonObject()
        unavailable.put("state", JsonNode.string("unavailable"))
        unavailable.put("tokens", JsonArray())
        let encUnavail = encodeSignature(unavailable)
        @Assert(encUnavail.get("encoded").getOrThrow().asString(), "")
        let decUnavail = decodeSignature(encUnavail)
        @Assert(decUnavail.get("state").getOrThrow().asString(), "unavailable")
        @Assert(decUnavail.get("tokens").getOrThrow().asArray().size(), 0)
    }

    @TestCase
    func signatureRejectsMalformedAndNonCanonical() {
        let cases: Array<String> = [
            "",
            "@01",
            "@-1",
            "@84",
            "@0 ",
            " @0",
            "=0:",
            "=01:a",
            "=5:abc",
            "=3:abcd",
            "=1:é",
            "x0",
            "@0@1"
        ]
        for (enc in cases) {
            let obj = JsonObject()
            obj.put("state", JsonNode.string("available"))
            obj.put("encoded", JsonNode.string(enc))
            expectInvalid("invalid sig '${enc}'") {
                let _ = decodeSignature(obj)
            }
        }
        let badUnavail = JsonObject()
        badUnavail.put("state", JsonNode.string("unavailable"))
        badUnavail.put("encoded", JsonNode.string("@0"))
        expectInvalid("unavailable with encoded") {
            let _ = decodeSignature(badUnavail)
        }
    }

    @TestCase
    func localFilesAndMarkdownUnicodeRoundTrip() {
        let files = LocalFiles()
        @Assert(files.encode(JsonNode.nullValue).isNull)
        let r1 = files.encode(makeRange("src/中文/a.cj", 1, 1, 0, 2, 5, 19))
        @Assert(r1.asString(), "0:1:1:0-2:5:19")
        let r2 = files.encode(makeRange("src/中文/a.cj", 3, 2, 20, 3, 8, 26))
        @Assert(r2.asString(), "0:3:2:20-3:8:26")

        let flatIn = JsonObject()
        flatIn.put("path", JsonNode.string("src/b.cj"))
        flatIn.put("startLine", JsonNode.int64(4))
        flatIn.put("startColumn", JsonNode.int64(1))
        flatIn.put("startByte", JsonNode.int64(30))
        flatIn.put("endLine", JsonNode.int64(4))
        flatIn.put("endColumn", JsonNode.int64(10))
        flatIn.put("endByte", JsonNode.int64(39))
        let rf = files.encodeFlat(flatIn)
        @Assert(rf.asString(), "1:4:1:30-4:10:39")

        let md = JsonObject()
        md.put("source", makeRange("src/中文/a.cj", 1, 1, 0, 1, 4, 3))
        let children = JsonArray()
        let leaf = JsonObject()
        leaf.put("source", JsonNode.nullValue)
        children.add(leaf)
        md.put("children", children)
        let _ = files.markdown(md)
        @Assert(md.get("source").getOrThrow().asString(), "0:1:1:0-1:4:3")

        let shard = JsonObject()
        shard.put("localFiles", putStrings(files.paths.toArray()))
        let stored = StoredFiles(shard)
        @Assert(stored.decode(JsonNode.nullValue).isNull)
        let decoded = stored.decode(r1).asObject()
        @Assert(decoded.get("path").getOrThrow().asString(), "src/中文/a.cj")
        @Assert(decoded.get("end").getOrThrow().asObject().get("byteOffset").getOrThrow().asInt64(), 19)

        let flatOut = JsonObject()
        stored.decodeFlat(flatOut, rf)
        @Assert(flatOut.get("path").getOrThrow().asString(), "src/b.cj")
        @Assert(flatOut.get("startLine").getOrThrow().asInt64(), 4)
        @Assert(flatOut.get("endByte").getOrThrow().asInt64(), 39)

        let _ = stored.markdown(md)
        @Assert(md.get("source").getOrThrow().asObject().get("path").getOrThrow().asString(), "src/中文/a.cj")
    }

    @TestCase
    func localFilesRejectsInvalidRangesAndPaths() {
        let shard = JsonObject()
        let lf = JsonArray()
        lf.add(JsonNode.string("src/a.cj"))
        shard.put("localFiles", lf)
        let stored = StoredFiles(shard)
        let badRanges: Array<String> = [
            "1:1:1:0-1:1:0",
            "00:1:1:0-1:1:0",
            "0:0:1:0-1:1:0",
            "0:1:1:5-1:1:4",
            "0:2:1:0-1:9:9",
            "0:1:1:0-1:1",
            "-0:1:1:0-1:1:0"
        ]
        for (bad in badRanges) {
            expectInvalid("invalid range '${bad}'") {
                let _ = stored.decode(JsonNode.string(bad))
            }
        }
        let dupShard = JsonObject()
        dupShard.put("localFiles", putStrings(["src/a.cj", "src/a.cj"]))
        expectInvalid("duplicate localFiles") {
            let _ = StoredFiles(dupShard)
        }
        let badPathShard = JsonObject()
        badPathShard.put("localFiles", putStrings(["../escape.cj"]))
        expectInvalid("traversal localFiles") {
            let _ = StoredFiles(badPathShard)
        }
    }

    @TestCase
    func localTypesRoundTripAndTopology() {
        let types = LocalTypes()
        let leaf = makeTypeRef("primitive", "Int64", [])
        let parent = makeTypeRef("generic", "Array<Int64>", [leaf, leaf])
        let id = types.intern(parent)
        @Assert(id.asInt64(), 1)
        @Assert(types.nodes.size(), 2)
        // Re-interning identical type returns the same id.
        @Assert(types.intern(parent).asInt64(), 1)

        let shard = JsonObject()
        shard.put("localTypes", types.nodes)
        let stored = StoredTypes(shard)
        let expanded = stored.expand(id).asObject()
        @Assert(expanded.get("spelling").getOrThrow().asString(), "Array<Int64>")
        @Assert(expanded.get("arguments").getOrThrow().asArray().size(), 2)

        // consumeSignature shares budget and decodes properly.
        let enc = JsonObject()
        enc.put("state", JsonNode.string("available"))
        enc.put("encoded", JsonNode.string("@0 @1"))
        let dec = stored.consumeSignature(enc)
        @Assert(dec.get("tokens").getOrThrow().asArray().size(), 2)

        let tight = StoredTypes(shard, stepLimit: 4)
        let _ = tight.expand(id)
        expectInvalid("combined type and signature budget exceeded") {
            let _ = tight.consumeSignature(enc)
        }

        // Self-reference or forward reference in unreferenced node must fail.
        let badNodes = JsonArray()
        badNodes.add(makeIndexedType("bad", "Self", [0]))
        let badShard = JsonObject()
        badShard.put("localTypes", badNodes)
        expectInvalid("self reference rejected") {
            let _ = StoredTypes(badShard)
        }

        let badForward = JsonArray()
        badForward.add(makeIndexedType("bad", "Forward", [1]))
        badForward.add(makeIndexedType("primitive", "Int64", []))
        let badForwardShard = JsonObject()
        badForwardShard.put("localTypes", badForward)
        expectInvalid("forward reference rejected") {
            let _ = StoredTypes(badForwardShard)
        }
    }

    @TestCase
    func depthLimitsAreEnforced() {
        // Markdown depth 65 rejected.
        var md = JsonObject()
        md.put("source", JsonNode.nullValue)
        for (_ in 0..65) {
            let parent = JsonObject()
            let children = JsonArray()
            children.add(md)
            parent.put("children", children)
            md = parent
        }
        let files = LocalFiles()
        let deepMarkdown = md
        expectInvalid("markdown depth > 64") {
            let _ = files.markdown(deepMarkdown)
        }

        // Type depth 65 rejected.
        var tr = makeTypeRef("primitive", "Int64", [])
        for (_ in 0..65) {
            tr = makeTypeRef("wrap", "W", [tr])
        }
        let types = LocalTypes()
        let deepType = tr
        expectInvalid("type depth > 64") {
            let _ = types.intern(deepType)
        }
    }
}
