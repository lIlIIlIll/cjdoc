protected package cjdoc.render.agent

import cjdoc.model.*
import cjdoc.render.codec.{appendDocumentationMetadata, appendPackage, appendSymbol,
    decodeDocumentationMetadata, decodePackages, decodeSymbol}
import cjdoc.render.publication.selectedSymbol
import cjdoc.storage.{TouchedBundle, verifiedDocIrBundle}
import cjdoc.storage.wire.parseStored
import std.collection.*
import std.fs.Path
import std.sync.ReentrantMutex
import yjson.*

/** Logical identity and counts, independent of the physical package layout. */
public class DocumentationStoreManifest {
    public let bundleDigest: String
    public let project: ProjectInfo
    public let documentationRevision: String
    public let status: String
    public let apiCollectionState: String
    public let declarationCount: Int64
    public let diagnosticCount: Int64

    internal init(doc: DocumentationSet, digest: String,
        declarationCount: Int64, diagnosticCount: Int64) {
        bundleDigest = digest
        project = doc.project
        documentationRevision = doc.documentationRevision
        status = doc.status
        apiCollectionState = doc.apiCollectionState
        this.declarationCount = declarationCount
        this.diagnosticCount = diagnosticCount
    }
}

private class StoreContents {
    let document: DocumentationSet
    let summary: DocumentationStoreManifest
    let symbols = HashMap<String, SymbolDoc>()
    let ordinals: HashMap<String, ArrayList<Int64>>

    init(path: Path) {
        let (doc, digest) = verifiedDocIrBundle(path, DOC_IR_MAX_JSON_DOCUMENT_BYTES, None)
        document = doc
        summary = DocumentationStoreManifest(doc, digest, doc.declarations.size, doc.diagnostics.size)
        for (symbol in doc.declarations) { symbols[symbol.id] = symbol }
        ordinals = indexDiagnosticOrdinals(doc.diagnostics)
    }
}

private class TouchedStoreContents {
    let bundle: TouchedBundle
    let summary: DocumentationStoreManifest
    private let lock = ReentrantMutex()

    init(path: Path) {
        bundle = TouchedBundle(path)
        summary = DocumentationStoreManifest(bundle.summary(), bundle.digest,
            bundle.declarationCount, bundle.diagnosticCount)
    }

    func lookup(symbolId: String): DocumentationSet {
        synchronized(lock) { bundle.lookup(symbolId) }
    }
}

// A ReadOnlyList can still be backed by a mutable collection. Detach only the
// requested record, not an entire document or an audience-filtered projection.
private func detachedSymbol(symbol: SymbolDoc): SymbolDoc {
    let out = StringBuilder()
    appendSymbol(out, symbol)
    decodeSymbol(parseStored(out.toString()), "$.declarations[]")
}

/**
 * Frozen author data, including non-public declarations. Opening verifies the
 * entire directory by default (`whole_bundle`), or verifies startup tables and
 * touched shards on demand (`touched_shards`). Returned records are independent
 * of the store's lifetime.
 */
public class DocumentationStore {
    private var contents: ?StoreContents = None
    private var touched: ?TouchedStoreContents = None
    private let scope: String

    public init(directory: String, verificationScope!: String = "whole_bundle") {
        if (verificationScope == "whole_bundle") {
            contents = Some(StoreContents(Path(directory)))
            scope = "whole_bundle"
        } else if (verificationScope == "touched_shards") {
            touched = Some(TouchedStoreContents(Path(directory)))
            scope = "touched_shards"
        } else {
            throw IllegalArgumentException("unsupported verification scope '${verificationScope}'")
        }
    }

    private func ensureOpen(): Unit {
        if (contents.isNone() && touched.isNone()) {
            throw IllegalStateException("documentation store is closed")
        }
    }

    private func openedWhole(): StoreContents {
        ensureOpen()
        match (contents) {
            case Some(value) => value
            case None => throw IllegalStateException(
                "touched_shards verification scope supports symbol-keyed lookups only")
        }
    }

    public func manifest(): DocumentationStoreManifest {
        ensureOpen()
        match (contents) {
            case Some(state) => state.summary
            case None => touched.getOrThrow().summary
        }
    }

    public func verificationScope(): String { ensureOpen(); scope }

    public func metadata(): DocumentationMetadata {
        let raw = openedWhole().document.metadata
        let out = StringBuilder()
        appendDocumentationMetadata(out, raw)
        decodeDocumentationMetadata(parseStored(out.toString()), "$.metadata")
    }

    public func modules(): Array<ModuleDoc> {
        let items = openedWhole().document.modules
        Array<ModuleDoc>(items.size, { i =>
            let m = items[i]
            ModuleDoc(m.id, m.name, m.role, m.sourcePrefix, organization: m.organization,
                packageNames: m.packageNames.toArray(), dependencyIds: m.dependencyIds.toArray())
        })
    }

    public func packages(moduleId: String): Array<PackageDoc> {
        let packages = JsonArray()
        for (pkg in openedWhole().document.packages where pkg.moduleId == moduleId) {
            let out = StringBuilder()
            appendPackage(out, pkg)
            packages.add(parseStored(out.toString()))
        }
        let root = JsonObject()
        root.put("packages", packages)
        decodePackages(root)
    }

    public func declaration(symbolId: String): ?SymbolDoc {
        ensureOpen()
        match (contents) {
            case Some(state) => state.symbols.get(symbolId).map({ symbol => detachedSymbol(symbol) })
            case None =>
                let doc = touched.getOrThrow().lookup(symbolId)
                for (symbol in doc.declarations where symbol.id == symbolId) { return Some(symbol) }
                None
        }
    }

    /** Package names are local to a module. Preserve declaration order. */
    public func declarations(moduleId: String, packageName: String): Array<SymbolDoc> {
        let state = openedWhole()
        for (pkg in state.document.packages where pkg.moduleId == moduleId && pkg.name == packageName) {
            return Array<SymbolDoc>(pkg.symbolIds.size, { i => detachedSymbol(state.symbols[pkg.symbolIds[i]]) })
        }
        []
    }

    public func documentation(symbolId: String, language: String): ?DocComment {
        let locale = documentationLanguage(language)
        declaration(symbolId).flatMap({ symbol => selectedSymbol(symbol, locale).documentation })
    }

    /** None selects diagnostics not bound to a symbol. */
    public func diagnostics(symbolId: ?String): Array<Diagnostic> {
        ensureOpen()
        match (contents) {
            case Some(state) =>
                let rows = state.document.diagnostics
                if (let Some(id) <- symbolId) {
                    if (let Some(indices) <- state.ordinals.get(id)) {
                        return Array<Diagnostic>(indices.size, { i => rows[indices[i]] })
                    }
                    return []
                }
                let unbound = ArrayList<Diagnostic>()
                for (row in rows where row.symbolId.isNone()) { unbound.add(row) }
                unbound.toArray()
            case None =>
                match (symbolId) {
                    case Some(id) =>
                        let doc = touched.getOrThrow().lookup(id)
                        let found = ArrayList<Diagnostic>()
                        for (row in doc.diagnostics where row.symbolId == Some(id)) { found.add(row) }
                        found.toArray()
                    case None => throw IllegalStateException(
                        "touched_shards verification scope supports symbol-keyed lookups only")
                }
        }
    }

    public func relations(symbolId: String): ?(Array<TypeRelationship>, Array<SymbolRelationship>) {
        declaration(symbolId).map({ symbol =>
            (symbol.typeRelationships.toArray(), symbol.symbolRelationships.toArray())
        })
    }

    /** Idempotent. Later lookups fail rather than reading a replacement directory. */
    public func close(): Unit {
        contents = None
        touched = None
    }
}
