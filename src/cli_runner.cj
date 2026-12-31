package cjdoc

import cjdoc.semantic.SemanticProvider
import cjdoc.cli.{NewCliOptions, capturedCliReports, cliErrorText, currentCjdocExecutablePath, newUsage,
    orderedFormats, parseNewCli, passesCliCoverageGates, runCommandHelp, runDocumentationReadCli,
    runSchema, runServeCommand, runVersionsCompose, selectedApiOrder, selectedCliChirWorker, selectedCliRenderLocale, selectedOutputDirectory,
    selectedSourceCacheDirectory}
import cjdoc.manifest.docIrLimitBytes
import cjdoc.filesystem.{canonicalForWrite, ensureNoSymbolicLinkAncestors}
import cjdoc.output.{DiskRenderPageCache, OutputPublication, pathsOverlapIncludingPortableAliases,
    prepareOutputAndCacheDirectories, withOutputPublication}
import cjdoc.storage.readDocIrBundle
import cjdoc.versions.appendDocumentVersionArtifactInto
import cjdoc.model as public_model
import cjdoc.render as public_render
import cjdoc.render.foundation.{RenderArtifactStore, RenderPageCache}
import cjdoc.render.reading.ApiOrderOptions
import std.collection.*
import std.env.*
import std.fs.*
import cjdoc_chir_protocol.CJDOC_PRODUCT_VERSION

private func renderArtifacts(documentation: public_model.DocumentationSet,
    formats: Array<String>, locale!: String = "zh-CN", docVersion!: ?String = None,
    allLanguages!: Bool = false, agentFull!: Bool = false,
    reports!: Array<public_render.DocumentationReportAttachment> = [],
    htmlFonts!: public_render.HtmlFontOptions = public_render.HtmlFontOptions(),
    apiOrder!: ApiOrderOptions = ApiOrderOptions(),
    jobs!: Int64 = 1):
    Array<public_render.RenderArtifact> {
    public_render.renderDocumentationFormatsWithOptions(documentation, formats,
        locale: locale, docVersion: docVersion, allLanguages: allLanguages,
        agentFull: agentFull, reports: reports, htmlFonts: htmlFonts,
        apiOrder: apiOrder, jobs: jobs)
}


/**
 * The one renderer-resource fallback for directory output.
 *
 * Only `RenderResourceLimitException` may downgrade generated documentation,
 * and only when a generation request exists. The spool is destroyed and
 * recreated strictly before the bounded documentation replaces the input, so
 * the retry starts from an empty inventory. The retry happens exactly once;
 * disk, lock, and output-validation failures are never converted here.
 */
internal func renderArtifactsIntoWithCommandFallback(store: RenderArtifactStore,
    restartDraft: () -> Unit, documentation: public_model.DocumentationSet, formats: Array<String>,
    generationRequest: ?GenerationRequest,
    locale!: String = "zh-CN",
    docVersion!: ?String = None, injectResourceLimitForTest!: Bool = false,
    allLanguages!: Bool = false, agentFull!: Bool = false,
    reports!: Array<public_render.DocumentationReportAttachment> = [],
    htmlFonts!: public_render.HtmlFontOptions = public_render.HtmlFontOptions(),
    apiOrder!: ApiOrderOptions = ApiOrderOptions(),
    jobs!: Int64 = 1, pageCache!: ?RenderPageCache = None, siteBaseUrl!: ?String = None):
        public_model.DocumentationSet {
    try {
        if (injectResourceLimitForTest) {
            throw public_render.RenderResourceLimitException("injected renderer resource limit")
        }
        public_render.renderDocumentationInto(store, documentation, formats, locale: locale,
            docVersion: docVersion, allLanguages: allLanguages, agentFull: agentFull, siteBaseUrl: siteBaseUrl,
            reports: reports, htmlFonts: htmlFonts, apiOrder: apiOrder, jobs: jobs, pageCache: pageCache)
        documentation
    } catch (error: public_render.RenderResourceLimitException) {
        match (generationRequest) {
            case Some(request) =>
                restartDraft()
                let fallback = boundGeneratedDocumentation(documentation, request, force: true,
                    reason: Some(error.message))
                public_render.renderDocumentationInto(store, fallback, formats, locale: locale,
                    docVersion: docVersion, allLanguages: allLanguages, agentFull: agentFull, siteBaseUrl: siteBaseUrl,
                    reports: reports, htmlFonts: htmlFonts, apiOrder: apiOrder, jobs: jobs, pageCache: None)
                fallback
            case None => throw error
        }
    }
}

internal func renderArtifactsWithCommandFallback(documentation: public_model.DocumentationSet,
    formats: Array<String>, generationRequest: ?GenerationRequest,
    locale!: String = "zh-CN",
    docVersion!: ?String = None, injectResourceLimitForTest!: Bool = false,
    allLanguages!: Bool = false, agentFull!: Bool = false,
    reports!: Array<public_render.DocumentationReportAttachment> = [],
    htmlFonts!: public_render.HtmlFontOptions = public_render.HtmlFontOptions(),
    apiOrder!: ApiOrderOptions = ApiOrderOptions(),
    jobs!: Int64 = 1):
        (public_model.DocumentationSet, Array<public_render.RenderArtifact>) {
    try {
        if (injectResourceLimitForTest) {
            throw public_render.RenderResourceLimitException("injected renderer resource limit")
        }
        (documentation, renderArtifacts(documentation, formats, locale: locale,
            docVersion: docVersion, allLanguages: allLanguages, agentFull: agentFull, reports: reports,
            htmlFonts: htmlFonts, apiOrder: apiOrder, jobs: jobs))
    } catch (error: public_render.RenderResourceLimitException) {
        match (generationRequest) {
            case Some(request) =>
                let fallback = boundGeneratedDocumentation(documentation, request, force: true,
                    reason: Some(error.message))
                (fallback, renderArtifacts(fallback, formats, locale: locale,
                    docVersion: docVersion, allLanguages: allLanguages, agentFull: agentFull, reports: reports,
                    htmlFonts: htmlFonts, apiOrder: apiOrder, jobs: jobs))
            case None => throw error
        }
    }
}

private class CommandDiagnostics {
    let denyWarnings: Bool
    var failed = false

    init(denyWarnings: Bool) {
        this.denyWarnings = denyWarnings
    }

    func report(diagnostic: public_model.Diagnostic): Unit {
        eprintln("${diagnostic.severity}[${diagnostic.code}]: ${diagnostic.message}")
        match (diagnostic.source) {
            case Some(source) => eprintln(" --> ${source.path}:${source.start.line}:${source.start.column}")
            case None => ()
        }
        if (diagnostic.severity == "error" || (denyWarnings && diagnostic.severity == "warning")) {
            failed = true
        }
    }
}

private func apiSurfaceBaselineGate(documentation: public_model.DocumentationSet, path: String): Bool {
    let baseline = readApiContractSnapshot(path)
    let current = public_render.apiContractSnapshotForDocumentation(documentation)
    let report = compareApiContracts(baseline, current)
    for (entry in report.entries) {
        if (entry.classification != "unchanged") {
            let id = match (entry.newId) {
                case Some(value) => value
                case None => match (entry.oldId) { case Some(value) => value case None => "<unknown>" }
            }
            eprintln("error: API surface " + entry.classification + " at " + entry.kind + " " + id)
            return false
        }
    }
    true
}

private func contractGateExitCode(documentation: public_model.DocumentationSet,
    options: NewCliOptions): Int64 {
    var failed = !passesCliCoverageGates(documentation, options)
    match (options.apiSurfaceBaseline) {
        case Some(path) =>
            if (!apiSurfaceBaselineGate(documentation, path)) { failed = true }
        case None => ()
    }
    if (failed) { 1 } else { 0 }
}

private func repositoryForOptions(options: NewCliOptions): ?public_model.RepositoryInfo {
    match ((options.repositoryUrl, options.repositoryRevision)) {
        case (Some(url), Some(revision)) => Some(public_model.RepositoryInfo(url, revision))
        case _ => None
    }
}

private func repositoryRootForOptions(options: NewCliOptions, repository: ?public_model.RepositoryInfo): ?String {
    if (repository.isNone()) { return None }
    match (options.repositoryRoot) {
        case Some(path) => Some(path)
        case None => Some(options.project)
    }
}



internal func executeDocumentCommand(options: NewCliOptions, selectedCache: ?String,
    publication: ?OutputPublication): Int64 {
    // The source parser worker and the installed CHIR companion are both
    // located from the real executable, never from argv[0], PATH, or the cwd.
    let astPreflightExecutable = currentCjdocExecutablePath()
    let chirOptions: ?ChirOptions = if (options.semanticMode == "chir") {
        Some(ChirOptions(compilerExecutable: options.cjcExecutable,
            importPaths: options.chirImportPaths.toArray(),
            workerExecutable: selectedCliChirWorker(options, astPreflightExecutable)))
    } else {
        None
    }
    let generationRequest: ?GenerationRequest = if (options.command == "render") {
        None
    } else {
        let repository = repositoryForOptions(options)
        Some(GenerationRequest(options.project, repository: repository,
            repositoryRoot: repositoryRootForOptions(options, repository), jobs: options.jobs,
            audience: options.audience, lintProfile: options.lintProfile,
            checkExamples: options.checkExamples,
            includePathDependencies: options.includePathDependencies,
            includeCachedDependencies: options.includeCachedDependencies,
            dependencySources: Array<DependencySourceInput>(options.dependencySources.size, { index =>
                let (name, path) = options.dependencySources[index]
                DependencySourceInput(name, path)
            }),
            cfgValues: Array<CfgValue>(options.cfgValues.size, { index =>
                let (name, value) = options.cfgValues[index]
                CfgValue(name, value)
            }),
            cacheDirectory: selectedCache,
            astPreflightExecutable: astPreflightExecutable,
            chir: chirOptions,
            cjpmCacheRoot: options.cjpmCacheRoot,
            highlightAdapter: options.highlightAdapter, highlightNode: options.highlightNode,
            requiredLanguages: options.requiredLanguages.toArray(), buildContext: options.buildContext,
            documentSources: options.documentSources.toArray(), linkLanguage: options.linkLanguage,
            linkLanguageFallback: options.linkLanguageFallback, linkCompatible: options.linkCompatible,
            documentInventoryPins: Array<DocumentInventoryPin>(options.documentInventoryPins.size, { index =>
                let (path, digest) = options.documentInventoryPins[index]
                DocumentInventoryPin(path, digest)
            }),
            documentationRevision: options.docVersion.getOrDefault({ => "" }),
            standardLibraryDocsVersion: options.standardLibraryDocsVersion,
            standardLibraryDocsBaseUrl: options.standardLibraryDocsBaseUrl,
            maxDocIrMiB: options.maxDocIrMiB))
    }
    let renderLocale = selectedCliRenderLocale(options)
    let diagnostics = CommandDiagnostics(options.denyWarnings)
    var documentation = match (generationRequest) {
        case Some(request) =>
            let semanticProvider: SemanticProvider = match (request.chir) {
                case Some(chir) => AutoChirSemanticProvider(chir)
                case None => defaultSemanticProvider()
            }
            request.reportOmittedDiagnostic = Some({ diagnostic: public_model.Diagnostic => diagnostics.report(diagnostic) })
            request.directoryBundle = !options.stdout && options.command != "check" &&
                (options.formats.contains("json") || options.formats.contains("reader")) &&
                request.maxDocIrBytes == public_model.DOC_IR_MAX_JSON_DOCUMENT_BYTES
            request.requiresFlatHtmlSnapshot = request.directoryBundle &&
                options.formats.contains("html") && !options.formats.contains("reader")
            finishGeneratedDocumentation(generateDocumentation(request, semanticProvider: semanticProvider), request)
        case None =>
            let inputDir = validateDocIrBundleInputDirectory(options.input.getOrThrow(), "Doc IR input directory")
            let limit = docIrLimitBytes(options.maxDocIrMiB.getOrDefault({ => 64 }))
            let loaded = readDocIrBundle(inputDir, maxDocumentBytes: limit)
            let needsFlatOutput = options.command == "render" && !options.formats.contains("reader") &&
                (options.formats.contains("html") || (options.stdout && options.formats.contains("json")))
            if (!needsFlatOutput) {
                loaded
            } else {
                match (public_render.flatDocIrEncodingBudgetFailure(loaded, maxDocumentBytes: limit)) {
                    case None => loaded
                    case Some(reason) =>
                        let encoded = public_render.encodeDocIrWithoutHighlights(loaded, maxDocumentBytes: limit)
                        let stripped = public_render.decodeDocIr(encoded)
                        let diagnostic = flatDocIrFallbackDiagnostic(loaded, reason)
                        stripped.appendDiagnostic(diagnostic)
                        if (public_render.flatDocIrEncodingBudgetFailure(stripped,
                            maxDocumentBytes: limit).isSome()) {
                            diagnostics.report(diagnostic)
                            public_render.decodeDocIr(encoded)
                        } else {
                            stripped
                        }
                }
            }
    }
    if (options.command != "check" && !options.stdout) {
        let output = publication.getOrThrow()
        let selectedFormats = orderedFormats(options)
        let store = output.begin(readerOnly: selectedFormats.contains("reader"))
        let inputDocumentation = documentation
        let pageCache: ?RenderPageCache = selectedCache.map({ dir => DiskRenderPageCache(dir) })
        documentation = measureStage("render.artifacts", { =>
            let rendered = renderArtifactsIntoWithCommandFallback(store, { => output.restart() },
                inputDocumentation, selectedFormats, generationRequest, locale: renderLocale,
                docVersion: options.docVersion, allLanguages: options.allLanguages,
                agentFull: options.agentFull, reports: capturedCliReports(options),
                htmlFonts: public_render.HtmlFontOptions(sans: options.htmlFontSans,
                    mono: options.htmlFontMono), apiOrder: selectedApiOrder(options),
                jobs: options.jobs, pageCache: pageCache, siteBaseUrl: options.siteBaseUrl)
            match (options.docVersion) {
                case Some(version) =>
                    appendDocumentVersionArtifactInto(store, version, rendered.project.name)
                case None => ()
            }
            rendered
        })
    }
    let artifacts = if (options.command != "check" && options.stdout) {
        let inputDocumentation = documentation
        let (renderedDocumentation, rendered) = measureStage("render.artifacts", { =>
            renderArtifactsWithCommandFallback(inputDocumentation,
                orderedFormats(options), generationRequest, locale: renderLocale,
                docVersion: options.docVersion, allLanguages: options.allLanguages,
                agentFull: options.agentFull, reports: capturedCliReports(options),
                htmlFonts: public_render.HtmlFontOptions(sans: options.htmlFontSans, mono: options.htmlFontMono),
                apiOrder: selectedApiOrder(options), jobs: options.jobs)
        })
        documentation = renderedDocumentation
        rendered
    } else { Array<public_render.RenderArtifact>() }
    for (diagnostic in documentation.diagnostics) { diagnostics.report(diagnostic) }
    let contractExit = contractGateExitCode(documentation, options)
    if (options.command != "check" && options.stdout) {
        getStdOut().write(artifacts[0].content.toArray())
    }
    if (diagnostics.failed || contractExit != 0) { 1 } else { 0 }
}

internal func runServeRebuild(options: NewCliOptions, output: String, cache: ?String,
    writeOnFailure: Bool, aroundCommit!: (() -> Unit) -> Unit = { commit => commit() }): Int64 {
    withOutputPublication(output, options.forceOwned, { publication =>
        executeDocumentCommand(options, cache, Some(publication))
    }, writeOnFailure: writeOnFailure, aroundCommit: aroundCommit, jobs: options.jobs)
}

private func validateDocIrBundleInputDirectory(rawPath: String, description: String): Path {
    let path = Path(rawPath)
    ensureNoSymbolicLinkAncestors(path, description)
    if (!exists(path)) {
        throw IllegalArgumentException("missing ${description} '${rawPath}'")
    }
    let resolved = canonicalize(path)
    if (!FileInfo(resolved).isDirectory()) {
        throw IllegalArgumentException("${description} must be a Doc IR bundle directory: '${rawPath}'")
    }
    resolved
}

private func validateRenderInputOutputIsolation(inputDir: Path, outputDir: String): Unit {
    let output = canonicalForWrite(Path(outputDir), "output path")
    if (pathsOverlapIncludingPortableAliases(inputDir, output)) {
        throw IllegalArgumentException(
            "render output directory '${output}' overlaps Doc IR input directory '${inputDir}'")
    }
}

private func runVerifyCommand(options: NewCliOptions): Int64 {
    let inputDir = validateDocIrBundleInputDirectory(options.input.getOrThrow(), "Doc IR input directory")
    let _ = readDocIrBundle(inputDir, maxDocumentBytes: docIrLimitBytes(64))
    0
}

private func markdownCodeHighlightCount(node: public_model.MarkdownNode): Int64 {
    var count: Int64 = 0
    if (let Some(metadata) <- node.metadata) {
        if (metadata.codeHighlight.isSome()) { count++ }
    }
    for (child in node.children) { count += markdownCodeHighlightCount(child) }
    count
}

private func docCommentCodeHighlightCount(comment: public_model.DocComment): Int64 {
    var count = markdownCodeHighlightCount(comment.markdown)
    for (tag in comment.tags) {
        if (let Some(description) <- tag.descriptionMarkdown) {
            count += markdownCodeHighlightCount(description)
        }
        if (let Some(example) <- tag.exampleMarkdown) { count += markdownCodeHighlightCount(example) }
    }
    for (text in comment.localizedTexts) { count += markdownCodeHighlightCount(text.markdown) }
    count
}

private func flatDocIrFallbackDiagnostic(documentation: public_model.DocumentationSet,
    reason: String): public_model.Diagnostic {
    var omittedSignatures: Int64 = 0
    var omittedCodeBlocks: Int64 = 0
    for (declaration in documentation.declarations) {
        if (declaration.signatureHighlight.isSome()) { omittedSignatures++ }
        if (let Some(comment) <- declaration.documentation) {
            omittedCodeBlocks += docCommentCodeHighlightCount(comment)
        }
    }
    for (page in documentation.pages) { omittedCodeBlocks += markdownCodeHighlightCount(page.markdown) }
    public_model.Diagnostic("warning", "CJDOC3028",
        "flat Doc IR output exceeded its codec budget (${reason}); omitted ${omittedSignatures} signature " +
            "highlights and ${omittedCodeBlocks} code-block highlights; code text and declarations were preserved")
}

private func runExportCommand(options: NewCliOptions): Int64 {
    let inputDir = validateDocIrBundleInputDirectory(options.input.getOrThrow(), "Doc IR input directory")
    let documentation = readDocIrBundle(inputDir, maxDocumentBytes: docIrLimitBytes(64))
    let output = match (public_render.flatDocIrEncodingBudgetFailure(documentation)) {
        case None => renderArtifacts(documentation, ["json"])[0].content
        case Some(reason) =>
            let encoded = public_render.encodeDocIrWithoutHighlights(documentation)
            let stripped = public_render.decodeDocIr(encoded)
            let diagnostic = flatDocIrFallbackDiagnostic(documentation, reason)
            stripped.appendDiagnostic(diagnostic)
            if (public_render.flatDocIrEncodingBudgetFailure(stripped).isSome()) {
                eprintln("${diagnostic.severity}[${diagnostic.code}]: ${diagnostic.message}")
                encoded
            } else {
                public_render.encodeDocIr(stripped)
            }
    }
    getStdOut().write(output.toArray())
    0
}

private func runApiDiff(options: NewCliOptions): Int64 {
    let baseline = readApiContractSnapshot(options.baselineInput.getOrThrow())
    let current = readApiContractSnapshot(options.currentInput.getOrThrow())
    let report = compareApiContracts(baseline, current)
    if (options.diffFormat == "json") {
        getStdOut().write(public_render.encodeApiDiffReport(report).toArray())
    } else if (options.diffFormat == "markdown") {
        getStdOut().write(renderApiDiffMarkdown(report).toArray())
    } else {
        print(renderApiDiffText(report))
    }
    apiDiffExitCode(report, options.denyBreakingApi, options.denyPotentiallyBreakingApi)
}

func runCli(args: Array<String>): Int64 {
    if (args.size == 1 && (args[0] == "--help" || args[0] == "-h")) { print(newUsage()); return 0 }
    if (args.size == 1 && args[0] == "--version") { println("cjdoc " + CJDOC_PRODUCT_VERSION); return 0 }
    if (let Some(exitCode) <- runCommandHelp(args)) { return exitCode }
    if (!args.isEmpty() && (args[0] == "query" || args[0] == "mcp")) {
        return runDocumentationReadCli(args, { execution =>
            let session = DocumentationQuerySession(execution)
            { request: String => session.execute(request) }
        }, documentationQueryExitCode, compareApiContracts)
    }
    let options = try {
        parseNewCli(args)
    } catch (error: Exception) {
        eprintln(cliErrorText(error.message, true))
        return 2
    }
    try {
        if (options.command == "schema") { return runSchema(options.schemaName) }
        if (options.command == "verify") { return runVerifyCommand(options) }
        if (options.command == "export") { return runExportCommand(options) }
        if (options.command == "diff") { return runApiDiff(options) }
        if (options.command == "versions") { return runVersionsCompose(options) }
        if (options.command == "serve") {
            return runServeCommand(options, { opts, out, cache, writeOnFailure, aroundCommit =>
                runServeRebuild(opts, out, cache, writeOnFailure, aroundCommit: aroundCommit)
            })
        }
        if (options.command == "check" || options.stdout) {
            let requestedCache: ?String = if (options.command == "render") { None }
                else { selectedSourceCacheDirectory(options) }
            let (_, selectedCache) = prepareOutputAndCacheDirectories(
                selectedOutputDirectory(options), requestedCache)
            return withStageProfiler({ =>
                executeDocumentCommand(options, selectedCache, None<OutputPublication>)
            })
        }
        let requestedOutput = selectedOutputDirectory(options)
        let requestedCache: ?String = if (options.command == "render") { None }
            else { selectedSourceCacheDirectory(options) }
        let (output, selectedCache) = prepareOutputAndCacheDirectories(requestedOutput, requestedCache)
        if (options.command == "render") {
            let inputDir = validateDocIrBundleInputDirectory(options.input.getOrThrow(), "Doc IR input directory")
            validateRenderInputOutputIsolation(inputDir, output)
        }
        withStageProfiler({ =>
            withOutputPublication(output, options.forceOwned, { publication =>
                executeDocumentCommand(options, selectedCache, Some(publication))
            }, afterRelease: { => println("generated ${selectedOutputDirectory(options)}") },
                jobs: options.jobs)
        })
    } catch (error: Exception) {
        eprintln(cliErrorText(error.message, false))
        2
    }
}
