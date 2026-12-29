protected package cjdoc.semantic

import cjdoc.source.model.SourceSnapshot

// Source facts are already captured. Bind them one declaration at a time rather
// than retaining a second graph of partial types until identity finalization.
protected class SyntaxSemanticProvider <: SemanticProvider {
    public func providerName(): String { "syntax" }
    public func providerVersion(): String { "1" }

    public func analyze(source: SourceSnapshot): SemanticResult {
        let result = SemanticResult(fromSource: true)
        for (module in source.modules) {
            result.modules.add(ModuleSemanticResult(module.id, providerName(), providerVersion(),
                SemanticCapabilities(true, true, true, false, false, symbolRelationships: true)))
        }
        result
    }
}
