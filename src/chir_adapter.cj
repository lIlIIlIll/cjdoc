package cjdoc

import cjdoc.semantic.{SemanticResult, SemanticProvider}
import cjdoc.toolchain.ToolchainIdentity
import cjdoc.source.model.SourceSnapshot
import cjdoc.semantic.chir.{ChirExecutionOptions, ChirSemanticProviderFactory}

// Keep authored declarations and comments from the source snapshot. Add only
// compiler-proven macro declarations before issuing source declaration IDs.
internal class AutoChirSemanticProvider <: SemanticProvider {
    private let options: ChirOptions

    init(options: ChirOptions) {
        this.options = options
    }

    public func providerName(): String { "chir" }

    public func providerVersion(): String {
        "1/" + ToolchainIdentity(compilerExecutable: Some(options.compilerExecutable)).compilerVersion
    }

    public func analyze(source: SourceSnapshot): SemanticResult {
        let execution = ChirExecutionOptions(options.compilerExecutable, options.workerExecutable,
            options.importPaths)
        let factory = ChirSemanticProviderFactory(source, execution, providerVersion())
        try {
            factory.captureMacroExpansions()
            return FactorySemanticProviderAdapter(factory).analyze(source)
        } finally {
            factory.dispose()
        }
    }
}
