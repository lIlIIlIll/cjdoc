protected package cjdoc.render.agent

import cjdoc.render.publication.{
    SourceReference, SymbolInventoryIdentity, capturedDependencyProjection,
    projectBundlePublicationDocumentation, projectDocumentationLanguage,
    projectPublicationDocumentation}
import cjdoc.render.html.RenderProjection
import cjdoc.render.routes.{ApiHtmlRoutes, ApiRouteProjection, selectedDocumentationPages}
import cjdoc.render.codec.{decodeDocIr, escapeJsonString, encodeDocIrParts, streamDocIrCanonical}
import cjdoc.digest.StreamingSha256
import cjdoc.render.foundation.{RenderTextBuffer, validateRenderArtifactPath}
import cjdoc.model.*
import std.collection.*

private func publicationForReading(documentation: DocumentationSet, locale: String,
    audience: ?String, readerOnly!: Bool = false): DocumentationSet {
    let selected = if (documentation.readingLanguage.getOrDefault({ => "" }) == locale) {
        documentation
    } else {
        projectDocumentationLanguage(documentation, locale)
    }
    if (readerOnly) {
        projectBundlePublicationDocumentation(selected, audience: audience)
    } else {
        projectPublicationDocumentation(selected, audience: audience)
    }
}

internal let CJDOC_READ_PROJECTION = "cjdoc.read/4"
private let EMPTY_DIAGNOSTIC_INDICES: ReadOnlyList<Int64> = ArrayList<Int64>()

internal func indexDiagnosticOrdinals(diagnostics: ReadOnlyList<Diagnostic>): HashMap<String, ArrayList<Int64>> {
    let result = HashMap<String, ArrayList<Int64>>()
    for (index in 0..diagnostics.size) {
        if (let Some(id) <- diagnostics[index].symbolId) {
            match (result.get(id)) {
                case Some(indices) => indices.add(index)
                case None => result[id] = ArrayList<Int64>([index])
            }
        }
    }
    result
}

private func apiRouteProjectionForReading(readProjection: String): ApiRouteProjection {
    match (readProjection) {
        case "cjdoc.read/1" => Historical
        case "cjdoc.read/2" => ReadableSymbols
        case "cjdoc.read/3" => ReadablePackagesV3
        case version where version == CJDOC_READ_PROJECTION => ReadablePackages
        case _ => throw IllegalArgumentException("unsupported documentation reading projection")
    }
}

internal func digestTextParts(parts: Array<String>, suffix!: String = ""): String {
    let digest = StreamingSha256()
    for (part in parts) { digest.update(part.toArray(), part.size) }
    if (!suffix.isEmpty()) { digest.update(suffix.toArray(), suffix.size) }
    digest.finish()
}

private func readSnapshotContentId(encoded: Array<String>, revision: String, readProjection: String): String {
    let configuration = "\n{\"projection\":" + escapeJsonString(readProjection) +
        ",\"publicationRevision\":" + escapeJsonString(revision) + "}"
    "cjdoc:snapshot:v1:" + digestTextParts(encoded, suffix: configuration)
}

private func readReaderSnapshotContentId(documentation: DocumentationSet, locale: String,
    revision: String, readProjection: String): String {
    let digest = StreamingSha256()
    streamDocIrCanonical(documentation, { chunk =>
        digest.update(chunk.toArray(), chunk.size)
    })
    let configuration = "\n{\"projection\":" + escapeJsonString(readProjection) +
        ",\"locale\":" + escapeJsonString(locale) +
        ",\"publicationRevision\":" + escapeJsonString(revision) + "}"
    digest.update(configuration.toArray(), configuration.size)
    "cjdoc:snapshot:v1:" + digest.finish()
}

/**
 * An immutable, audience-safe reading projection of captured documentation.
 *
 * Construction validates captured data; it never scans source, selects an SDK,
 * downloads dependencies or executes examples. The content identity is not
 * publisher authentication or proof of a consumer compilation.
 */
public class DocumentationReadSnapshot {
    protected let documentation: DocumentationSet
    public let locale: String
    public let snapshotId: String
    internal let readerOnly: Bool
    internal let encodedParts: Array<String>
    public prop encodedDocumentation: String {
        get() {
            if (readerOnly) {
                throw IllegalStateException("reader-only snapshot does not retain encoded Doc IR")
            }
            if (encodedParts.size == 1) { encodedParts[0] } else { String.join(encodedParts, delimiter: "") }
        }
    }
    public let publicationRevision: String
    internal let projection: RenderProjection
    protected func htmlRoutes(): ?ApiHtmlRoutes { projection.apiRoutes }
    internal let identity: SymbolInventoryIdentity
    internal let modulesById = HashMap<String, ModuleDoc>()
    private let pages: Array<DocumentationPage>
    private var markdownCache: ?DeclarationMarkdownProjection = None
    private var pageMarkdownCache: ?AgentPageMarkdownProjection = None
    private let dependencyStates: HashMap<String, (?DependencyInstance, String)>
    private let diagnosticsBySymbol: HashMap<String, ArrayList<Int64>>

    public init(documentation: DocumentationSet, locale!: ?String = None,
        audience!: ?String = None, version!: ?String = None, readerOnly!: Bool = false) {
        this(documentation, locale, audience, version, CJDOC_READ_PROJECTION, { _ => true }, readerOnly)
    }

    // The identity names the pinned bundle and projection, not the subset loaded for one symbol.
    protected static func forLookup(doc: DocumentationSet, digest: String, locale!: ?String = None,
        audience!: ?String = None): DocumentationReadSnapshot {
        DocumentationReadSnapshot(doc, locale, audience, None, CJDOC_READ_PROJECTION,
            { _ => true }, false, lookupDigest: Some(digest))
    }

    protected static func readPackaged(documentation: DocumentationSet, version: ?String,
        readProjection: String, legacyRoutesMatch: (ApiHtmlRoutes) -> Bool): DocumentationReadSnapshot {
        DocumentationReadSnapshot(documentation, None, None, version, readProjection, legacyRoutesMatch, false)
    }

    private init(documentation: DocumentationSet, locale: ?String, audience: ?String,
        version: ?String, readProjection: String, legacyRoutesMatch: (ApiHtmlRoutes) -> Bool,
        readerOnly: Bool, lookupDigest!: ?String = None) {
        if (version == Some("")) { throw IllegalArgumentException("publication revision must not be empty when specified") }
        this.readerOnly = readerOnly
        this.locale = locale.map({ value => documentationLanguage(value) }).getOrDefault({ =>
            documentation.readingLanguage.getOrDefault({ => "en" })
        })
        this.publicationRevision = version.getOrDefault({ => documentation.documentationRevision })
        this.documentation = publicationForReading(documentation, this.locale, audience, readerOnly: readerOnly)
        // The typed snapshot and its wire array share ordinals only after audience filtering.
        this.diagnosticsBySymbol = indexDiagnosticOrdinals(this.documentation.diagnostics)
        for (module in this.documentation.modules) { modulesById[module.id] = module }
        dependencyStates = capturedDependencyProjection(this.documentation)
        identity = SymbolInventoryIdentity(this.documentation, publicationRevision: Some(publicationRevision))
        pages = selectedDocumentationPages(this.documentation, this.locale)
        if (readerOnly) {
            encodedParts = []
            snapshotId = readReaderSnapshotContentId(this.documentation, this.locale,
                publicationRevision, readProjection)
        } else {
            encodedParts = encodeDocIrParts(this.documentation)
            snapshotId = match (lookupDigest) {
                case Some(digest) => "cjdoc:snapshot:v1:" + contractFingerprint(
                    "touched_shards\n${digest}\n${readProjection}\n${this.locale}\n${this.documentation.configuration.audience}")
                case None => readSnapshotContentId(encodedParts, publicationRevision, readProjection)
            }
        }
        projection = RenderProjection(this.documentation, snapshotId: snapshotId, buildApiRoutes: true,
            routeProjection: apiRouteProjectionForReading(readProjection), legacyRoutesMatch: legacyRoutesMatch)
        if (!readerOnly) {
            markdownCache = Some(DeclarationMarkdownProjection(this.documentation, projection, this.locale))
            pageMarkdownCache = Some(AgentPageMarkdownProjection(this.documentation, projection, this.locale))
        }
    }

    private func markdownProjection(): DeclarationMarkdownProjection {
        match (markdownCache) {
            case Some(value) => value
            case None =>
                let value = DeclarationMarkdownProjection(documentation, projection, locale)
                markdownCache = Some(value)
                value
        }
    }

    private func pageMarkdownProjection(): AgentPageMarkdownProjection {
        match (pageMarkdownCache) {
            case Some(value) => value
            case None =>
                let value = AgentPageMarkdownProjection(documentation, projection, locale)
                pageMarkdownCache = Some(value)
                value
        }
    }

    protected func diagnosticIndices(symbolId: String): ReadOnlyList<Int64> {
        if (let Some(indices) <- diagnosticsBySymbol.get(symbolId)) { return indices }
        EMPTY_DIAGNOSTIC_INDICES
    }

    /** Return a detached model; caller diagnostics cannot mutate this frozen snapshot. */
    public func readDocumentation(): DocumentationSet {
        if (readerOnly) {
            throw IllegalStateException("reader-only snapshot does not retain encoded Doc IR")
        }
        decodeDocIr(encodedDocumentation)
    }

    /** Reuse captured inventory identity; absent modules have no synthesized identity. */
    public func documentSetForModule(moduleId: String): ?DocumentSetIdentity {
        identity.byModule.get(moduleId)
    }

    /** Resolve captured file evidence without consulting source files or receipts. */
    public func sourceReference(moduleId: String, range: SourceRange): SourceReference {
        projection.sourceReferences.project(moduleId, range)
    }

    /** The published HTML file for a declaration in this snapshot's audience. */
    public func symbolHtmlPath(symbolId: String): ?String {
        projection.apiRoutes.getOrThrow().filePath(symbolId)
    }

    protected func moduleFor(moduleId: String): ?ModuleDoc {
        modulesById.get(moduleId)
    }

    protected func moduleDependencyState(moduleId: String): (?DependencyInstance, String) {
        dependencyStates.get(moduleId).getOrDefault({ => (Option<DependencyInstance>.None, "unrecorded") })
    }

    /**
     * Versioned inventory whose links use the containing publication's document root.
     *
     * The snapshot already holds one projection of this model and proved its
     * typed validity by encoding it at construction, so the inventory is
     * serialized without building a second index or re-decoding a temporary
     * copy of the whole document.
     */
    public func renderSymbolInventory(): String { symbolInventoryBuffer().toString() }

    internal func symbolInventoryBuffer(): RenderTextBuffer {
        renderSymbolIndexProjected(documentation, projection, hrefPrefix: "",
            version: if (publicationRevision.isEmpty()) { None } else { Some(publicationRevision) })
    }

    /** Trusted projection access; mutable Markdown metadata must not escape the snapshot. */
    protected func selectedPages(): Array<DocumentationPage> {
        pages
    }

    /** Render a captured page through the same Markdown AST and binding routes. */
    public func renderPageMarkdown(pageId: String, pagePath!: String = "llms-full.txt"): ?String {
        validateRenderArtifactPath(pagePath)
        for (page in pages where page.id == pageId) {
            return Some(pageMarkdownProjection().render(page, pagePath))
        }
        None
    }

    /** Find only a declaration included in the captured audience/cfg boundary. */
    internal func findDeclaration(symbolId: String): ?SymbolDoc {
        projection.visibleIndex.get(symbolId)
    }

    /** Render intact selected chapters with links relative to an actual artifact path. */
    public func renderDeclarationMarkdown(symbolId: String,
        pagePath!: String = "llms-full.txt", sections!: Array<String> = []): ?String {
        validateRenderArtifactPath(pagePath)
        match (findDeclaration(symbolId)) {
            case Some(symbol) => Some(markdownProjection().renderSelected(symbol, pagePath, sections))
            case None => None
        }
    }

    /** Render one semantic chapter directly, without parsing generated Markdown. */
    protected func renderDeclarationChapter(symbolId: String, section: String,
        pagePath!: String = "llms-full.txt"): ?String {
        validateRenderArtifactPath(pagePath)
        match (findDeclaration(symbolId)) {
            case Some(symbol) => Some(markdownProjection().renderSection(symbol, pagePath, section))
            case None => None
        }
    }

    /** Read the complete versioned structured declaration, without field clipping. */
    public func renderDeclarationJson(symbolId: String): ?String {
        match (findDeclaration(symbolId)) {
            case Some(symbol) => Some(renderAgentDeclarationJson(this, symbol))
            case None => None
        }
    }
}

/** Return content identity for the same selected publication projection as reading. */
public func documentationSnapshotId(documentation: DocumentationSet, locale!: ?String = None,
    audience!: ?String = None, version!: ?String = None): String {
    if (version == Some("")) { throw IllegalArgumentException("publication revision must not be empty when specified") }
    let selectedLocale = locale.map({ value => documentationLanguage(value) }).getOrDefault({ =>
        documentation.readingLanguage.getOrDefault({ => "en" })
    })
    let selected = publicationForReading(documentation, selectedLocale, audience)
    readSnapshotContentId(encodeDocIrParts(selected), version.getOrDefault({ => documentation.documentationRevision }),
        CJDOC_READ_PROJECTION)
}
