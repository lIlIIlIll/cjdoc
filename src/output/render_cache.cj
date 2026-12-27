protected package cjdoc.output

import cjdoc.digest.{Sha256Digest, isSha256}
import cjdoc.filesystem.{ensureNoSymbolicLinkAncestors, ensureRegularNonSymlink, readFileBounded}
import cjdoc.render.foundation.{RENDER_ARTIFACT_LIMIT, RenderPageCache}
import std.fs.*
import std.env.getProcessId
import std.sync.*

private let RENDER_PAGE_CACHE_DIR = "render-html-v1"
private let RENDER_PAGE_CACHE_HEADER_BYTES: Int64 = 65

/**
 * Bounded, content-addressed, fail-closed disk cache for rendered HTML pages.
 * Every cached payload stores `<64-hex-sha256>\n<html-bytes>` and is verified
 * on read; any missing, corrupt, symlinked or oversized entry falls back to a
 * cache miss without failing documentation generation.
 */
protected class DiskRenderPageCache <: RenderPageCache {
    private let root: Path
    private let mutex = Mutex()
    private var hitCount: Int64 = 0
    private var missCount: Int64 = 0
    private var tempCounter: Int64 = 0

    protected init(cacheDirectory: String) {
        this.root = Path(cacheDirectory).join(RENDER_PAGE_CACHE_DIR)
    }

    protected prop hits: Int64 {
        get() { synchronized(mutex) { hitCount } }
    }

    protected prop misses: Int64 {
        get() { synchronized(mutex) { missCount } }
    }

    private func entryPath(key: String): ?Path {
        if (!isSha256(key)) { return None }
        Some(root.join(key[0..2]).join(key + ".html"))
    }

    private func recordHit(): Unit { synchronized(mutex) { hitCount++ } }
    private func recordMiss(): Unit { synchronized(mutex) { missCount++ } }

    private func nextTempSuffix(): String {
        let serial = synchronized(mutex) {
            tempCounter++
            tempCounter
        }
        "${getProcessId()}-${serial}"
    }

    public func lookup(key: String): ?String {
        let path = match (entryPath(key)) {
            case Some(p) => p
            case None =>
                recordMiss()
                return None
        }
        if (!exists(path)) {
            recordMiss()
            return None
        }
        try {
            ensureNoSymbolicLinkAncestors(path, "render page cache entry")
            ensureRegularNonSymlink(path, "render page cache entry")
            let bytes = readFileBounded(path, RENDER_ARTIFACT_LIMIT + RENDER_PAGE_CACHE_HEADER_BYTES)
            if (bytes.size < RENDER_PAGE_CACHE_HEADER_BYTES || bytes[64] != b'\n') {
                recordMiss()
                return None
            }
            let expectedDigest = String.fromUtf8(bytes[0..64])
            if (!isSha256(expectedDigest)) {
                recordMiss()
                return None
            }
            let payloadBytes = bytes[65..]
            if (Sha256Digest.digestBytes(payloadBytes) != expectedDigest) {
                recordMiss()
                return None
            }
            let html = String.fromUtf8(payloadBytes)
            recordHit()
            Some(html)
        } catch (_: Exception) {
            recordMiss()
            None
        }
    }

    public func store(key: String, html: String): Unit {
        if (html.size > RENDER_ARTIFACT_LIMIT) { return }
        let path = match (entryPath(key)) {
            case Some(p) => p
            case None => return
        }
        if (exists(path)) { return }
        try {
            let bucket = path.parent
            if (!exists(bucket)) {
                try {
                    Directory.create(bucket, recursive: true)
                } catch (_: Exception) { () }
            }
            ensureNoSymbolicLinkAncestors(bucket, "render page cache directory")
            let digest = Sha256Digest.digest(html)
            let payload = "${digest}\n${html}".toArray()
            let tempPath = bucket.join("${key}.${nextTempSuffix()}.tmp")
            File.writeTo(tempPath, payload)
            try {
                rename(tempPath, to: path, overwrite: false)
            } catch (_: Exception) {
                let _ = removeIfExists(tempPath)
            }
        } catch (_: Exception) { () }
    }
}
