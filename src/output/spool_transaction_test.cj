protected package cjdoc.output

import cjdoc.digest.Sha256Digest
import std.collection.*
import std.fs.*
import std.unittest.*
import std.unittest.testmacro.*

@When[os != "Windows"]
import std.posix.*

// White-box regressions for the disk spool -> sealed inventory -> transaction
// chain. They exercise the real spool and the real commit path; only the
// failure injection and the manual inventory tampering are synthetic.
private func withSpoolTestLock(output: Path, action: (OutputLockHandle) -> Unit): Unit {
    let handle = acquireOutputLock(output)
    var actionError: ?Exception = None
    try {
        action(handle)
        ensureOutputLockCurrent(handle)
    } catch (error: Exception) { actionError = Some(error) }
    finishOutputLock(handle, actionError)
}

private func spoolPayloadFiles(spoolDirectory: Path): Array<Path> {
    let files = ArrayList<Path>()
    for (entry in Directory.readFrom(spoolDirectory)) {
        files.add(entry.path)
    }
    files.toArray()
}

private func expectNoTransactionState(parent: Path): Unit {
    @Expect(!exists(fixedBootstrapDirectory(parent)))
    @Expect(!exists(fixedPreparingDirectory(parent)))
    @Expect(!exists(fixedTransactionDirectory(parent)))
    @Expect(!exists(fixedRetiredDirectory(parent)))
}

private func spoolCreationRejected(lock: OutputLockHandle): Bool {
    try {
        let _ = OutputArtifactSpool(lock)
        false
    } catch (_: IllegalStateException) { true }
}

private func commitWithRejectedContract(output: Path, spool: OutputArtifactSpool,
    lock: OutputLockHandle): Unit {
    writeOwnedSpoolLocked(output.toString(), spool, false, None<Int64>, None<Int64>,
        None<String>, lock, { => throw IllegalStateException("contract gate rejected the site") })
}

@Test
class OutputSpoolTransactionTest {
    @TestCase
    func discardedHalfRenderPublishesNothingAndPreservesTheOwnedSite(): Unit {
        let parent = createOutputTestTempDirectory()
        let output = parent.join("site")
        try {
            writeOwnedArtifacts(output.toString(), [outputArtifact("docs.json", "first"),
                outputArtifact("html/index.html", "html")])
            File.writeTo(output.join("CNAME"), "docs.example.test\n".toArray())
            let manifest = File.readFrom(output.join(".cjdoc-output.json"))
            withSpoolTestLock(output, { lock =>
                let spool = OutputArtifactSpool(lock)
                spool.appendArtifacts([outputArtifact("docs.json", "second"),
                    outputArtifact("html/index.html", "half rendered")])
                @Expect(spoolPayloadFiles(spool.path).size, 2)
                // The renderer aborts before it ever asks for a transaction.
                spool.discard()
                @Expect(!exists(spool.path))
                @Expect(String.fromUtf8(File.readFrom(output.join("docs.json"))), "first")
                @Expect(String.fromUtf8(File.readFrom(output.join("html/index.html"))), "html")
                @Expect(String.fromUtf8(File.readFrom(output.join("CNAME"))), "docs.example.test\n")
                @Expect(File.readFrom(output.join(".cjdoc-output.json")), manifest)
                expectNoTransactionState(parent)
            })
            @Expect(String.fromUtf8(File.readFrom(output.join("docs.json"))), "first")
            @Expect(File.readFrom(output.join(".cjdoc-output.json")), manifest)
            @Expect(!exists(parent.join(OUTPUT_LOCK_NAME)))
        } finally { let _ = removeIfExists(parent, recursive: true) }
    }

    @TestCase
    func unchangedFilesStayInPlaceAcrossCommitRollbackAndRecovery(): Unit {
        let parent = createOutputTestTempDirectory()
        let output = parent.join("site")
        try {
            writeOwnedArtifacts(output.toString(), [
                outputArtifact("docs.json", "v1"),
                outputArtifact("html/keep.html", "same-bytes"),
                outputArtifact("html/old.html", "remove-me")
            ])
            let manifestV1 = File.readFrom(output.join(".cjdoc-output.json"))
            // Fault during incremental update must roll back changed/removed files while preserving unchanged file.
            for (fault in 1..4) {
                @ExpectThrows(writeOwnedArtifacts(output.toString(), [
                    outputArtifact("docs.json", "v2"),
                    outputArtifact("html/keep.html", "same-bytes"),
                    outputArtifact("html/new.html", "added")
                ], faultAfterOperation: Some(fault)))
                @Expect(String.fromUtf8(File.readFrom(output.join("docs.json"))), "v1")
                @Expect(String.fromUtf8(File.readFrom(output.join("html/keep.html"))), "same-bytes")
                @Expect(String.fromUtf8(File.readFrom(output.join("html/old.html"))), "remove-me")
                @Expect(!exists(output.join("html/new.html")))
                @Expect(File.readFrom(output.join(".cjdoc-output.json")), manifestV1)
            }
            // Normal incremental commit with parallel verification succeeds and preserves unchanged bytes.
            withSpoolTestLock(output, { lock =>
                let spool = OutputArtifactSpool(lock)
                spool.appendArtifacts([
                    outputArtifact("docs.json", "v2"),
                    outputArtifact("html/keep.html", "same-bytes"),
                    outputArtifact("html/new.html", "added")
                ])
                writeOwnedSpoolWithLockHeld(output.toString(), spool, lock, jobs: 4)
            })
            @Expect(String.fromUtf8(File.readFrom(output.join("docs.json"))), "v2")
            @Expect(String.fromUtf8(File.readFrom(output.join("html/keep.html"))), "same-bytes")
            @Expect(String.fromUtf8(File.readFrom(output.join("html/new.html"))), "added")
            @Expect(!exists(output.join("html/old.html")))
            expectNoTransactionState(parent)
        } finally { let _ = removeIfExists(parent, recursive: true) }
    }

    @TestCase
    func abortBeforeCommitLeavesTheOldSiteAndARecoverableTransaction(): Unit {
        let parent = createOutputTestTempDirectory()
        let output = parent.join("site")
        try {
            writeOwnedArtifacts(output.toString(), [outputArtifact("docs.json", "first")])
            let manifest = File.readFrom(output.join(".cjdoc-output.json"))
            withSpoolTestLock(output, { lock =>
                let spool = OutputArtifactSpool(lock)
                spool.appendArtifacts([outputArtifact("docs.json", "second"),
                    outputArtifact("markdown/index.md", "markdown")])
                @ExpectThrows(commitWithRejectedContract(output, spool, lock))
                @Expect(String.fromUtf8(File.readFrom(output.join("docs.json"))), "first")
                @Expect(File.readFrom(output.join(".cjdoc-output.json")), manifest)
                @Expect(exists(fixedTransactionDirectory(parent)))
            })

            writeOwnedArtifacts(output.toString(), [outputArtifact("docs.json", "third")])
            @Expect(String.fromUtf8(File.readFrom(output.join("docs.json"))), "third")
            @Expect(!exists(output.join("markdown")))
            @Expect(!exists(fixedTransactionDirectory(parent)))
        } finally { let _ = removeIfExists(parent, recursive: true) }
    }

    @TestCase
    func unregisteredSpoolInventoryEntryBlocksPublication(): Unit {
        let parent = createOutputTestTempDirectory()
        let output = parent.join("site")
        try {
            writeOwnedArtifacts(output.toString(), [outputArtifact("docs.json", "first")])
            let manifest = File.readFrom(output.join(".cjdoc-output.json"))
            withSpoolTestLock(output, { lock =>
                let spool = OutputArtifactSpool(lock)
                spool.appendArtifacts([outputArtifact("docs.json", "second")])
                let _ = spool.seal()
                File.writeTo(spool.path.join("stray.payload"), "stray".toArray())
                @ExpectThrows(writeOwnedSpoolWithLockHeld(output.toString(), spool, lock))
                @Expect(String.fromUtf8(File.readFrom(output.join("docs.json"))), "first")
                @Expect(File.readFrom(output.join(".cjdoc-output.json")), manifest)
                expectNoTransactionState(parent)
            })
        } finally { let _ = removeIfExists(parent, recursive: true) }
    }

    @TestCase
    func sealedPayloadDigestTamperingBlocksPublication(): Unit {
        let parent = createOutputTestTempDirectory()
        let output = parent.join("site")
        try {
            writeOwnedArtifacts(output.toString(), [outputArtifact("docs.json", "first")])
            let manifest = File.readFrom(output.join(".cjdoc-output.json"))
            withSpoolTestLock(output, { lock =>
                let spool = OutputArtifactSpool(lock)
                spool.appendArtifacts([outputArtifact("docs.json", "second"),
                    outputArtifact("html/index.html", "html")])
                let _ = spool.seal()
                let payloads = spoolPayloadFiles(spool.path)
                @Expect(payloads.size, 2)
                // Same size, different bytes: only the recorded digest can tell.
                for (payload in payloads) {
                    File.writeTo(payload, Array<Byte>(FileInfo(payload).size, repeat: UInt8(0x7A)))
                }
                @ExpectThrows(writeOwnedSpoolWithLockHeld(output.toString(), spool, lock))
                @Expect(String.fromUtf8(File.readFrom(output.join("docs.json"))), "first")
                @Expect(!exists(output.join("html")))
                @Expect(File.readFrom(output.join(".cjdoc-output.json")), manifest)
                expectNoTransactionState(parent)
            })
        } finally { let _ = removeIfExists(parent, recursive: true) }
    }

    @TestCase
    func unsealedSpoolCannotBeStaged(): Unit {
        let parent = createOutputTestTempDirectory()
        let output = parent.join("site")
        try {
            writeOwnedArtifacts(output.toString(), [outputArtifact("docs.json", "first")])
            let manifest = File.readFrom(output.join(".cjdoc-output.json"))
            withSpoolTestLock(output, { lock =>
                let spool = OutputArtifactSpool(lock)
                spool.appendArtifacts([outputArtifact("docs.json", "second")])
                let strayStage = parent.join("stray-stage")
                Directory.create(strayStage)
                @ExpectThrows(spool.stageInto(strayStage))
                @Expect(!exists(strayStage.join("docs.json")))
                @Expect(String.fromUtf8(File.readFrom(output.join("docs.json"))), "first")
                @Expect(File.readFrom(output.join(".cjdoc-output.json")), manifest)
                expectNoTransactionState(parent)
            })
        } finally { let _ = removeIfExists(parent, recursive: true) }
    }

    @TestCase
    func textPartsCommitAsOneBudgetedUtf8Payload(): Unit {
        let parent = createOutputTestTempDirectory()
        let output = parent.join("site")
        try {
            withSpoolTestLock(output, { lock =>
                let spool = OutputArtifactSpool(lock, artifactLimit: 5, totalLimit: 5, entryLimit: 1)
                @ExpectThrows(spool.addTextParts("a.txt", "text/plain", ["字", "abc"]))
                let entry = spool.addTextParts("a.txt", "text/plain", ["a", "", "字", "b"])
                @Expect(spool.readText(entry, 5), "a字b")
                writeOwnedSpoolWithLockHeld(output.toString(), spool, lock)
            })
            @Expect(String.fromUtf8(File.readFrom(output.join("a.txt"))), "a字b")
            let manifest = String.fromUtf8(File.readFrom(output.join(".cjdoc-output.json")))
            @Expect(manifest.contains(Sha256Digest.digest("a字b")))
        } finally { let _ = removeIfExists(parent, recursive: true) }
    }

    @TestCase
    func replacementChargesOnlyThePayloadDeltaAgainstTheLoweredBudget(): Unit {
        let parent = createOutputTestTempDirectory()
        let output = parent.join("site")
        try {
            withSpoolTestLock(output, { lock =>
                let spool = OutputArtifactSpool(lock, artifactLimit: 22, totalLimit: 22, entryLimit: 4)
                let first = spool.addText("a.txt", "text/plain", "0123456789")
                let _ = spool.addText("b.txt", "text/plain", "0123456789")
                // 20 of 22 bytes are stored. The replacement final total is
                // 12 + 10 = 22, so exactly 22 proves only the delta was charged;
                // charging the replaced 10 bytes again would need 32 and fail.
                spool.replaceText(first, "0123456789ab")
                @Expect(spool.readText(first, 64), "0123456789ab")
                // 13 + 10 = 23 genuinely exceeds the lowered budget.
                @ExpectThrows(spool.replaceText(first, "0123456789abc"))
                @Expect(spool.readText(first, 64), "0123456789ab")
                writeOwnedSpoolWithLockHeld(output.toString(), spool, lock)
            })
            @Expect(String.fromUtf8(File.readFrom(output.join("a.txt"))), "0123456789ab")
            @Expect(String.fromUtf8(File.readFrom(output.join("b.txt"))), "0123456789")
            let manifest = String.fromUtf8(File.readFrom(output.join(".cjdoc-output.json")))
            @Expect(manifest.contains(Sha256Digest.digest("0123456789ab")))
            @Expect(manifest.contains(Sha256Digest.digest("0123456789")))
        } finally { let _ = removeIfExists(parent, recursive: true) }
    }

    @TestCase
    func existingUnknownSpoolIsRejectedAndPreserved(): Unit {
        let parent = createOutputTestTempDirectory()
        let output = parent.join("site")
        try {
            writeOwnedArtifacts(output.toString(), [outputArtifact("docs.json", "first")])
            let manifest = File.readFrom(output.join(".cjdoc-output.json"))
            withSpoolTestLock(output, { lock =>
                let spoolDirectory = lock.path.join("spool")
                Directory.create(spoolDirectory)
                File.writeTo(spoolDirectory.join("unknown.payload"), "unknown".toArray())
                @Expect(spoolCreationRejected(lock), true)
                @Expect(exists(spoolDirectory.join("unknown.payload")))
                @Expect(String.fromUtf8(File.readFrom(spoolDirectory.join("unknown.payload"))),
                    "unknown")
            })
            @Expect(String.fromUtf8(File.readFrom(output.join("docs.json"))), "first")
            @Expect(File.readFrom(output.join(".cjdoc-output.json")), manifest)
            @Expect(!exists(fixedTransactionDirectory(parent)))
        } finally { let _ = removeIfExists(parent, recursive: true) }
    }
}

@When[os != "Windows"]
@Test
class OutputSpoolSymlinkTamperTest {
    @TestCase
    func symbolicLinkPayloadIsRejectedBeforePublication(): Unit {
        let parent = createOutputTestTempDirectory()
        let output = parent.join("site")
        try {
            writeOwnedArtifacts(output.toString(), [outputArtifact("docs.json", "first")])
            let manifest = File.readFrom(output.join(".cjdoc-output.json"))
            withSpoolTestLock(output, { lock =>
                let spool = OutputArtifactSpool(lock)
                spool.appendArtifacts([outputArtifact("docs.json", "second")])
                let _ = spool.seal()
                let payloads = spoolPayloadFiles(spool.path)
                @Expect(payloads.size, 1)
                let decoy = parent.join("decoy.txt")
                File.writeTo(decoy, "second".toArray())
                let _ = removeIfExists(payloads[0])
                @Expect(symlink(decoy.toString(), payloads[0].toString()), 0)
                @ExpectThrows(writeOwnedSpoolWithLockHeld(output.toString(), spool, lock))
                @Expect(String.fromUtf8(File.readFrom(output.join("docs.json"))), "first")
                @Expect(File.readFrom(output.join(".cjdoc-output.json")), manifest)
                expectNoTransactionState(parent)
            })
        } finally { let _ = removeIfExists(parent, recursive: true) }
    }
}

@Test
class OutputReaderProfileBudgetTest {
    @TestCase
    func readerProfileBudgetsKeepOrdinaryDefaultsUnchanged(): Unit {
        let ordinaryBudget = outputHashBudget(false)
        ordinaryBudget.reserve(OUTPUT_ARTIFACT_LIMIT, "ordinary")
        @ExpectThrows(ordinaryBudget.reserve(OUTPUT_ARTIFACT_LIMIT + 1, "ordinary-over"))
        let ordinaryTotal = outputHashBudget(false)
        for (_ in 0..8) {
            ordinaryTotal.reserve(OUTPUT_ARTIFACT_LIMIT, "chunk")
        }
        @ExpectThrows(ordinaryTotal.reserve(1, "ordinary-total-over"))

        let readerBudget = outputHashBudget(true)
        readerBudget.reserve(OUTPUT_READER_ARTIFACT_LIMIT, "reader")
        @ExpectThrows(readerBudget.reserve(OUTPUT_READER_ARTIFACT_LIMIT + 1, "reader-over"))
        let readerTotal = outputHashBudget(true)
        for (_ in 0..16) {
            readerTotal.reserve(OUTPUT_READER_ARTIFACT_LIMIT, "chunk")
        }
        @ExpectThrows(readerTotal.reserve(1, "reader-total-over"))
    }

    @TestCase
    func readerManifestFitsFiftyThousandCanonicalHtmlPathsAndRejectsBadProfiles(): Unit {
        let budget = OutputArtifactPathBudget(readerOnly: true)
        let digest = Sha256Digest.digest("")
        let files = ArrayList<OwnedOutputFile>()
        for (index in 0..50000) {
            let bulk = index / 1000
            let path = "html/reader_scale/bulk${bulk}/lookup${index}/index.html"
            budget.commit(path, budget.check(path))
            files.add(OwnedOutputFile(path, digest))
        }
        // Ordinary profile still enforces the 65,536 staged tree entry cap on deep directory layouts.
        let ordinaryBudget = OutputArtifactPathBudget(readerOnly: false)
        @ExpectThrows({ =>
            for (index in 0..50000) {
                let bulk = index / 1000
                let path = "html/reader_scale/bulk${bulk}/lookup${index}/index.html"
                ordinaryBudget.commit(path, ordinaryBudget.check(path))
            }
        }())
        let parts = outputManifest(files.toArray(), readerOnly: true)
        let text = String.join(parts, delimiter: "")
        @Expect(text.size < OUTPUT_MANIFEST_LIMIT)
        let parsed = parseOwnedManifest(text)
        @Expect(parsed.readerOnly)
        @Expect(parsed.files.size, 50000)

        let ordinaryText = String.join(outputManifest([OwnedOutputFile("index.html", digest)]), delimiter: "")
        @Expect(!parseOwnedManifest(ordinaryText).readerOnly)
        @Expect(!ordinaryText.contains("\"profile\""))

        let badProfile = "{\"schemaVersion\":\"${OUTPUT_MANIFEST_SCHEMA}\",\"digestAlgorithm\":\"sha256\",\"profile\":\"unknown\",\"files\":{}}\n"
        @ExpectThrows(parseOwnedManifest(badProfile))
        let nonStringProfile = "{\"schemaVersion\":\"${OUTPUT_MANIFEST_SCHEMA}\",\"digestAlgorithm\":\"sha256\",\"profile\":1,\"files\":{}}\n"
        @ExpectThrows(parseOwnedManifest(nonStringProfile))
        let extraField = "{\"schemaVersion\":\"${OUTPUT_MANIFEST_SCHEMA}\",\"digestAlgorithm\":\"sha256\",\"profile\":\"reader\",\"extra\":true,\"files\":{}}\n"
        @ExpectThrows(parseOwnedManifest(extraField))
    }

    @TestCase
    func readerPublicationSupportsLargeArtifactReplacementAndOrdinaryDowngrade(): Unit {
        let parent = createOutputTestTempDirectory()
        let output = parent.join("site")
        let overOrdinary = OUTPUT_ARTIFACT_LIMIT + 1
        try {
            let largePayload = Array<Byte>(overOrdinary, repeat: b'a')
            // Ordinary publication must still reject > 64 MiB.
            @ExpectThrows(withOutputPublication(output.toString(), false, { pub =>
                let store = pub.begin()
                let _ = store.addOwnedBytes("search-index.json", "application/json", largePayload)
                0
            }))
            @Expect(!exists(output))

            // Reader publication accepts > 64 MiB (<= 96 MiB) and records profile.
            let _ = withOutputPublication(output.toString(), false, { pub =>
                let store = pub.begin(readerOnly: true)
                let _ = store.addOwnedBytes("search-index.json", "application/json", largePayload)
                0
            })
            let manifest1 = parseOwnedManifest(String.fromUtf8(File.readFrom(output.join(".cjdoc-output.json"))))
            @Expect(manifest1.readerOnly)
            @Expect(FileInfo(output.join("search-index.json")).size, overOrdinary)

            // Re-publishing Reader over Reader works with > 64 MiB previous & next.
            let _ = withOutputPublication(output.toString(), false, { pub =>
                let store = pub.begin(readerOnly: true)
                let _ = store.addOwnedBytes("search-index.json", "application/json", largePayload)
                let _ = store.addText("index.html", "text/html", "<html>ok</html>")
                0
            })
            let manifest2 = parseOwnedManifest(String.fromUtf8(File.readFrom(output.join(".cjdoc-output.json"))))
            @Expect(manifest2.readerOnly)
            @Expect(manifest2.files.size, 2)

            // Ordinary publication replacing a Reader publication rejects > 64 MiB next...
            @ExpectThrows(withOutputPublication(output.toString(), false, { pub =>
                let store = pub.begin(readerOnly: false)
                let _ = store.addOwnedBytes("search-index.json", "application/json", largePayload)
                0
            }))
            @Expect(parseOwnedManifest(String.fromUtf8(File.readFrom(output.join(".cjdoc-output.json")))).readerOnly)

            // ...but succeeds when next fits ordinary limits, clearing the Reader profile.
            let _ = withOutputPublication(output.toString(), false, { pub =>
                let store = pub.begin(readerOnly: false)
                let _ = store.addText("index.html", "text/html", "<html>small</html>")
                0
            })
            let manifest3 = parseOwnedManifest(String.fromUtf8(File.readFrom(output.join(".cjdoc-output.json"))))
            @Expect(!manifest3.readerOnly)
            @Expect(manifest3.files.size, 1)
            @Expect(!exists(output.join("search-index.json")))
        } finally { let _ = removeIfExists(parent, recursive: true) }
    }
}
