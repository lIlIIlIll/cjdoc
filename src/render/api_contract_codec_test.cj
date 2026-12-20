package cjdoc.render

import cjdoc.model.*
import std.unittest.*
import std.unittest.testmacro.*
import yjson.JsonNode

private let CODEC_TEST_MODULE = "cjdoc:module:v1:codec-test"
private func codecTestDeclaration(documentationFingerprint!: String = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"): ApiContractDeclaration {
    ApiContractDeclaration("cjdoc:v2:codec-test", CODEC_TEST_MODULE, "fixture", "function", "api",
        "fixture.api", "public", "resolved", sourceApiSignature: ["public", "func", "api"],
        parameters: [ApiContractParameter("value", typeState: "resolved", `type`: Some("Int64"))],
        documentationLanguages: [ApiDocumentationFingerprint(Some("en"), contractFingerprint("English"))],
        returnState: "resolved", returnType: Some("String"),
        documentationFingerprint: documentationFingerprint,
        sourceFingerprint: contractFingerprint("source"),
        metadataFingerprint: contractFingerprint("metadata"))
}

private func codecTestSnapshot(declarations!: Array<ApiContractDeclaration> = [],
    exposures!: Array<ApiContractExposure> = []): ApiContractSnapshot {
    ApiContractSnapshot("codec-test", "external", "default", declarations: declarations,
        exposures: exposures)
}

@Test
class ApiContractCodecTest {
    @TestCase
    func hostileStringsRoundTripThroughRendererCodec(): Unit {
        let hostileName = "quote\\slash\ncontrol\t文字"
        let snapshot = codecTestSnapshot(
            declarations: [codecTestDeclaration()],
            exposures: [ApiContractExposure("exp", CODEC_TEST_MODULE, "fixture", hostileName,
                ["cjdoc:v2:codec-test\"target"], state: "resolved")])
        let encoded = encodeApiContractSnapshot(snapshot)
        let exposures = JsonNode.parse(encoded).asObject().get("exposures").getOrThrow().asArray()
        @Assert(exposures.size(), 1)
        @Expect(exposures[0].asObject().size(), 6)
        let decoded = decodeApiContractSnapshot(encoded)
        @Expect(decoded.exposures.size, 1)
        @Expect(decoded.exposures[0].exposedName, hostileName)
        @Expect(decoded.exposures[0].targetIds[0], "cjdoc:v2:codec-test\"target")
        @Assert(decoded.declarations.size, 1)
        for (declaration in decoded.declarations) {
            @Assert(declaration.id, "cjdoc:v2:codec-test")
            @Expect(declaration.returnType, Some("String"))
        }
    }

    @TestCase
    func rejectsInvalidFingerprintValues(): Unit {
        let encoded = encodeApiContractSnapshot(codecTestSnapshot(
            declarations: [codecTestDeclaration()]))
        let empty = encoded.replace(
            "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa", "")
        @ExpectThrows[IllegalArgumentException](decodeApiContractSnapshot(empty))
        let nonHex = encoded.replace(
            "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",
            "gggggggggggggggggggggggggggggggggggggggggggggggggggggggggggggggg")
        @ExpectThrows[IllegalArgumentException](decodeApiContractSnapshot(nonHex))
    }
    @TestCase
    func rejectsLegacyApiSurfaceVersions(): Unit {
        let current = encodeApiContractSnapshot(codecTestSnapshot(
            declarations: [codecTestDeclaration()]))
        // Check the wire before the decoder can hide a matching encoder omission.
        let root = JsonNode.parse(current).asObject()
        @Expect(root.size(), 7)
        let rows = root.get("declarations").getOrThrow().asArray()
        @Assert(rows.size(), 1)
        let row = rows[0].asObject()
        @Assert(row.get("id").getOrThrow().asString(), "cjdoc:v2:codec-test")
        @Expect(row.size(), 19)
        @Expect(row.get("sourceApiSignature").getOrThrow().asObject().size(), 2)
        @Expect(row.get("return").getOrThrow().asObject().size(), 2)
        let parameters = row.get("parameters").getOrThrow().asArray()
        @Assert(parameters.size(), 1)
        let parameter = parameters[0].asObject()
        @Expect(parameter.size(), 3)
        @Expect(parameter.get("type").getOrThrow().asObject().size(), 2)
        @Expect(parameter.get("default").getOrThrow().asObject().size(), 2)
        let languages = row.get("documentationLanguages").getOrThrow().asArray()
        @Assert(languages.size(), 1)
        @Expect(languages[0].asObject().size(), 2)
        @Expect(decodeApiContractSnapshot(current).declarations.size, 1)
        for (version in ["cjdoc.api-surface/1", "cjdoc.api-surface/2"]) {
            let legacy = current.replace("cjdoc.api-surface/3", version)
            let rejected = try {
                let _ = decodeApiContractSnapshot(legacy)
                ""
            } catch (error: IllegalArgumentException) {
                error.message
            }
            @Expect(rejected, "unsupported API surface schema '${version}'")
        }
    }

    @TestCase
    func strictCodecRejectsUnknownDuplicateAndDeepInputs(): Unit {
        let unknown = """
{"schemaVersion":"cjdoc.api-surface/3","project":"codec-test","audience":"external","cfgProfile":"default","collectionState":"resolved","declarations":[],"exposures":[],"extra":true}
"""
        @ExpectThrows[IllegalArgumentException](decodeApiContractSnapshot(unknown))
        let duplicate = """
{"schemaVersion":"cjdoc.api-surface/3","schemaVersion":"cjdoc.api-surface/3","project":"codec-test","audience":"external","cfgProfile":"default","collectionState":"resolved","declarations":[],"exposures":[]}
"""
        @ExpectThrows[IllegalArgumentException](decodeApiContractSnapshot(duplicate))
        let invalidAudience = unknown.replace("external", "team").replace(",\"extra\":true", "")
        @ExpectThrows[IllegalArgumentException](decodeApiContractSnapshot(invalidAudience))

        let deep = StringBuilder()
        deep.append("{\"schemaVersion\":\"cjdoc.api-surface/3\",\"project\":\"codec-test\",\"audience\":\"external\",\"cfgProfile\":\"default\",\"collectionState\":\"resolved\",\"declarations\":")
        var depth: Int64 = 0
        while (depth < 40) { deep.append("["); depth++ }
        deep.append("null")
        depth = 0
        while (depth < 40) { deep.append("]"); depth++ }
        deep.append(",\"exposures\":[]}")
        @ExpectThrows[IllegalArgumentException](decodeApiContractSnapshot(deep.toString()))
    }
}
