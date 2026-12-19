package cjdoc.render

import cjdoc.model.*
import std.unittest.*
import std.unittest.testmacro.*

private let CODEC_TEST_MODULE = "cjdoc:module:v1:codec-test"
private func codecTestDeclaration(documentationFingerprint!: String = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"): ApiContractDeclaration {
    ApiContractDeclaration("cjdoc:v2:codec-test", CODEC_TEST_MODULE, "fixture", "function", "api",
        "fixture.api", "public", "resolved", sourceApiSignature: ["public", "func", "api"],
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
