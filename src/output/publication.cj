protected package cjdoc.output

import cjdoc.render.foundation.RenderArtifactStore

// The draft opens only after generation. The lock already covers generation,
// and a rejected rebuild discards the draft without touching the publication.
protected class OutputPublication {
    private let lock: OutputLockHandle
    private var spool: ?OutputArtifactSpool = None

    internal init(lock: OutputLockHandle) { this.lock = lock }

    protected func begin(readerOnly!: Bool = false): RenderArtifactStore {
        let draft = if (readerOnly) {
            OutputArtifactSpool(lock, artifactLimit: OUTPUT_READER_ARTIFACT_LIMIT,
                totalLimit: OUTPUT_READER_ARTIFACT_TOTAL_LIMIT, readerOnly: true)
        } else {
            OutputArtifactSpool(lock)
        }
        spool = Some(draft)
        draft
    }

    protected func restart(): Unit { spool.getOrThrow().reset() }

    internal func finish(output: String, publish: Bool, forceOwned: Bool, jobs!: Int64 = 1): Unit {
        if (let Some(draft) <- spool) {
            if (publish) { writeOwnedSpoolWithLockHeld(output, draft, lock, forceOwned: forceOwned, jobs: jobs) }
            else { draft.discard() }
        }
    }
}

protected func withOutputPublication(output: String, forceOwned: Bool,
    action: (OutputPublication) -> Int64, writeOnFailure!: Bool = true,
    afterRelease!: () -> Unit = { => },
    aroundCommit!: (() -> Unit) -> Unit = { commit => commit() },
    jobs!: Int64 = 1): Int64 {
    let result = withOutputLockResultGuard(output, { lock =>
        let publication = OutputPublication(lock)
        let exitCode = action(publication)
        let shouldPublish = writeOnFailure || exitCode == 0
        if (shouldPublish) {
            aroundCommit({ => publication.finish(output, true, forceOwned, jobs: jobs) })
        } else {
            publication.finish(output, false, forceOwned, jobs: jobs)
        }
        exitCode
    })
    afterRelease()
    result
}
