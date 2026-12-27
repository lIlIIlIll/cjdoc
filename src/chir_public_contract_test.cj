package cjdoc

import cjdoc.semantic.chir.{chirCompactSpelling, chirTypeRefFromNodes}
import cjdoc.source.cfg.compilerBuiltinCfgAssignment as compilerBuiltinCfgValue
import std.env.*
import std.fs.*
import std.unittest.*
import std.unittest.testmacro.*
import cjdoc.model as public_model
import cjdoc.provider as public_provider
import std.collection.*
import cjdoc_chir_protocol.*

private func chirTestOptions(compilerExecutable!: String = "cjc"): ChirOptions {
    ChirOptions(compilerExecutable: compilerExecutable,
        workerExecutable: getVariable("CJDOC_CHIR_WORKER"))
}

private func chirTestReportsMissingWorker(documentation: public_model.DocumentationSet): Bool {
    for (diagnostic in documentation.diagnostics) {
        if (diagnostic.code == "CJDOC2101" && (
            diagnostic.message.contains("CHIR worker executable is not configured") ||
            diagnostic.message.contains("CHIR worker executable is unavailable") ||
            diagnostic.message.contains("CHIR worker executable is not a regular file") ||
            diagnostic.message.contains("CHIR worker could not be started"))) {
            return true
        }
    }
    false
}

// Source declarations and the requested provider name survive a failed
// compile. They do not establish that the worker returned a usable batch.
private func assertChirCompilation(documentation: public_model.DocumentationSet): Unit {
    for (code in ["CJDOC2101", "CJDOC2102", "CJDOC2103", "CJDOC2104"]) {
        @Assert(publicHasDiagnostic(documentation, code), false)
    }
    @Assert(documentation.providers.size > 0)
    for (provider in documentation.providers) {
        @Assert(provider.name, "chir")
        @Assert(provider.capabilities.sourceBinding)
    }
}

private func assertChirInt64Result(declaration: public_model.SymbolDoc): Unit {
    @Assert(declaration.semantic.provider, "chir")
    @Assert(declaration.semantic.state, "partial")
    let result = declaration.returnType.getOrThrow().semantic
    @Assert(result.state, "resolved")
    @Assert(result.provider, Some("chir"))
    @Assert(result.canonical, Some("Int64"))
}

private func assertChirEdge(owner: public_model.SymbolDoc, kind: String, target: public_model.SymbolDoc): Unit {
    var symbolMatches: Int64 = 0
    for (edge in owner.symbolRelationships where edge.kind == kind && edge.targetDisplay == target.name) {
        @Assert(edge.state, "resolved")
        @Assert(edge.targetSymbolId, Some(target.id))
        symbolMatches++
    }
    @Assert(symbolMatches, 1)
    if (kind == "override") { return }
    var typeMatches: Int64 = 0
    for (edge in owner.typeRelationships where edge.kind == kind && edge.target.spelling == target.name) {
        @Assert(edge.target.semantic.provider, Some("chir"))
        @Assert(edge.target.semantic.state, "resolved")
        @Assert(edge.target.semantic.canonical, Some(target.packageName + "." + target.name))
        typeMatches++
    }
    @Assert(typeMatches, 1)
}

private func assertChirHierarchy(documentation: public_model.DocumentationSet): Unit {
    let child = declarationNamed(documentation, "Child")
    let parent = declarationNamed(documentation, "Parent")
    let marker = declarationNamed(documentation, "Marker")
    let derived = declarationNamed(documentation, "Derived")
    let reader = declarationNamed(documentation, "Reader")
    let choice = declarationNamed(documentation, "Choice")
    @Assert(child.typeRelationships.size, 2)
    @Assert(parent.typeRelationships.size, 0)
    assertChirEdge(child, "superType", parent)
    assertChirEdge(child, "superType", derived)
    assertChirEdge(derived, "superType", marker)
    assertChirEdge(choice, "superType", marker)
    var point: ?public_model.SymbolDoc = None
    var block: ?public_model.SymbolDoc = None
    var baseMethod: ?public_model.SymbolDoc = None
    var childMethod: ?public_model.SymbolDoc = None
    var properties: Int64 = 0
    for (item in documentation.declarations) {
        if (item.kind == "extend") { block = Some(item) }
        if (item.kind == "struct" && item.name == "Point") { point = Some(item) }
        if (item.kind == "property" && item.name == "size") {
            properties++
            if (item.ownerId == Some(child.id)) {
                assertChirInt64Result(item)
                @Assert(item.returnType.getOrThrow().spelling, "Alias")
                @Assert(item.documentation.getOrThrow().summary, "Stored size.")
            } else {
                @Assert(item.returnType.getOrThrow().semantic.canonical, Some("std.core.String"))
            }
        }
        if (item.name != "count") { continue }
        if (item.ownerId == Some(parent.id) && item.parameters[0].typeRef.spelling == "Int64") {
            baseMethod = Some(item)
        }
        if (item.ownerId == Some(child.id)) { childMethod = Some(item) }
    }
    @Assert(properties, 2)
    @Assert(point.getOrThrow().typeRelationships.size, 1)
    assertChirEdge(point.getOrThrow(), "superType", marker)
    assertChirEdge(block.getOrThrow(), "extensionTarget", point.getOrThrow())
    assertChirEdge(block.getOrThrow(), "superType", reader)
    assertChirEdge(childMethod.getOrThrow(), "override", baseMethod.getOrThrow())
}

@Test
class ChirPublicContracts {
    @TestCase
    func extensionTargetsKeepPackageIdentityWhenNamesCollide(): Unit {
        let temporary = Directory.createTemp(getTempDirectory())
        let dependencyARoot = temporary.join("deps").join("a")
        let dependencyBRoot = temporary.join("deps").join("b")
        try {
            Directory.create(temporary.join("src"), recursive: true)
            Directory.create(dependencyARoot.join("src"), recursive: true)
            Directory.create(dependencyBRoot.join("src"), recursive: true)
            File.writeTo(temporary.join("cjpm.toml"),
                """
                [package]
                cjc-version = "1.3.0"
                name = "extension_identity"
                version = "0.1.0"
                output-type = "static"

                [dependencies]
                a = { path = "deps/a", output-type = "static" }
                b = { path = "deps/b", output-type = "static" }
                """.toArray())
            File.writeTo(dependencyARoot.join("cjpm.toml"),
                """
                [package]
                cjc-version = "1.3.0"
                name = "a"
                version = "0.1.0"
                output-type = "static"
                """.toArray())
            File.writeTo(dependencyBRoot.join("cjpm.toml"),
                """
                [package]
                cjc-version = "1.3.0"
                name = "b"
                version = "0.1.0"
                output-type = "static"
                """.toArray())
            File.writeTo(temporary.join("src/api.cj"),
                """
                package extension_identity

                import a as a
                import b as b

                extend a.Foo {
                    public func extra(): Int64 { 1 }
                }

                extend b.Foo {
                    public func extra(): Int64 { 2 }
                }
                """.toArray())
            File.writeTo(dependencyARoot.join("src/api.cj"),
                """
                package a
                public class Foo { public init() {} }
                """.toArray())
            File.writeTo(dependencyBRoot.join("src/api.cj"),
                """
                package b
                public class Foo { public init() {} }
                """.toArray())

            let documentation = DocumentationEngine().generate(
                GenerationRequest(temporary.toString(), lintProfile: "off",
                    includePathDependencies: true, chir: Some(chirTestOptions()),
                    astPreflightExecutable: Some(nativeTestBinary())))
            if (chirTestReportsMissingWorker(documentation)) {
                @Expect(documentation.declarations.size > 0, true)
                reportNativeDegraded("extensionTargetsKeepPackageIdentityWhenNamesCollide", "missing CJDOC_CHIR_WORKER")
                return
            }
            assertChirCompilation(documentation)
            let targets = HashMap<String, String>()
            let owners = HashMap<String, String>()
            for (symbol in documentation.declarations) {
                if (symbol.kind == "class" && symbol.name == "Foo") {
                    targets[symbol.packageName + ".Foo"] = symbol.id
                }
                if (symbol.kind == "extend" && symbol.packageName == "extension_identity") {
                    owners[symbol.name] = symbol.id
                }
            }
            @Assert(targets.size, 2)
            @Assert(owners.size, 2)
            @Assert(targets["a.Foo"] != targets["b.Foo"])
            @Assert(owners["a.Foo"] != owners["b.Foo"])
            for (name in ["a.Foo", "b.Foo"]) {
                let block = declarationNamed(documentation, name)
                @Assert(block.id, owners[name])
                @Assert(block.typeRelationships.size, 1)
                let relation = block.typeRelationships[0]
                @Assert(relation.kind, "extensionTarget")
                @Assert(relation.target.spelling, name)
                let navigation = relation.target.navigation.getOrThrow()
                @Assert(navigation.state, "resolved")
                @Assert(navigation.matchLevel, "exact")
                @Assert(navigation.symbolKey, targets[name])
                var matches: Int64 = 0
                for (member in documentation.declarations where member.ownerId == Some(block.id)) {
                    if (member.kind != "function" || member.name != "extra") { continue }
                    @Assert(member.qualifiedName, "extension_identity.${name}.extra")
                    assertChirInt64Result(member)
                    matches++
                }
                @Assert(matches, 1)
            }
            reportNativeVerified("extensionTargetsKeepPackageIdentityWhenNamesCollide")
        } finally {
            let _ = removeIfExists(temporary, recursive: true)
        }
    }

    @TestCase
    func chirOptionsCopyInputsAndRejectInvalidValues(): Unit {
        let paths = ["existing-import-root"]
        let worker = Some("worker-executable")
        let options = ChirOptions(compilerExecutable: "cjc", importPaths: paths,
            workerExecutable: worker)
        paths[0] = "mutated-after-construction"
        @Expect(options.compilerExecutable, "cjc")
        @Expect(options.workerExecutable, worker)
        @Expect(options.importPaths[0], "existing-import-root")
        @ExpectThrows[IllegalArgumentException](ChirOptions(compilerExecutable: " "))
        @ExpectThrows[IllegalArgumentException](ChirOptions(importPaths: [""]))
        @ExpectThrows[IllegalArgumentException](ChirOptions(workerExecutable: Some(" ")))
    }

    @TestCase
    func explicitChirCompilesStructuredSourceAndKeepsCurrentDocIr(): Unit {
        let temporary = Directory.createTemp(getTempDirectory())
        let dependencyRoot = temporary.join("deps").join("chir_dependency")
        try {
            Directory.create(temporary.join("src"), recursive: true)
            Directory.create(dependencyRoot.join("src"), recursive: true)
            File.writeTo(temporary.join("cjpm.toml"),
                """
                [package]
                cjc-version = "1.3.0"
                name = "chir_contract"
                version = "0.1.0"
                output-type = "static"

                [dependencies]
                chir_dependency = { path = "deps/chir_dependency", output-type = "static" }
                """.toArray())
            File.writeTo(dependencyRoot.join("cjpm.toml"),
                """
                [package]
                cjc-version = "1.3.0"
                name = "chir_dependency"
                version = "0.1.0"
                output-type = "static"
                """.toArray())
            File.writeTo(temporary.join("src/api.cj"),
                """
                package chir_contract

                public import chir_dependency.Widget

                public enum State {
                    | Ready
                    | Failed(String)
                }

                public func useWidget(value: Widget): Widget { value }

                public type Alias = Int64

                public interface Marker {}
                public interface Derived <: Marker {}
                public interface Reader { func read(): Int64 }
                public open class Parent {
                    public open func count(value: Int64): Int64 { value }
                    public open func count(value: String): Int64 { value.size }
                }
                public class Child <: Parent & Derived {
                    public override func count(value: Alias): Int64 { value + 1 }
                    /** Stored size. */
                    public mut prop size: Alias {
                        get() { 0 }
                        set(value) {}
                    }
                }
                public struct Point <: Marker {
                    public prop size: String { get() { "small" } }
                }
                public enum Choice <: Marker { | First | Last }
                extend Point <: Reader {
                    public func read(): Int64 { 1 }
                }
                """.toArray())
            File.writeTo(dependencyRoot.join("src/api.cj"),
                """
                package chir_dependency

                public class Widget {
                    public init() {}
                }
                """.toArray())
            let documentation = DocumentationEngine().generate(
                GenerationRequest(temporary.toString(), lintProfile: "off",
                    includePathDependencies: true, chir: Some(chirTestOptions()),
                    astPreflightExecutable: Some(nativeTestBinary())))
            @Assert(documentation.schemaVersion, "cjdoc.doc-ir/22")
            @Assert(documentation.providers[0].name, "chir")
            @Assert(documentation.declarations.size > 0, true)
            if (chirTestReportsMissingWorker(documentation)) {
                reportNativeDegraded("explicitChirCompilesStructuredSourceAndKeepsCurrentDocIr", "missing CJDOC_CHIR_WORKER")
                return
            }
            assertChirCompilation(documentation)
            @Assert(publicHasDiagnostic(documentation, "CJDOC2105"), false)
            @Assert(publicHasDiagnostic(documentation, "CJDOC2106"), false)
            @Assert(declarationNamed(documentation, "Alias").semantic.state, "partial")
            assertChirHierarchy(documentation)
            var foundImportedFunction = false
            for (declaration in documentation.declarations) {
                if (declaration.kind == "function" && declaration.name == "useWidget") {
                    foundImportedFunction = true
                    let result = declaration.returnType.getOrThrow()
                    @Assert(result.semantic.state, "resolved")
                    @Assert(result.semantic.provider, Some("chir"))
                    @Assert(result.semantic.canonical, Some("chir_dependency.Widget"))
                    @Assert(result.navigation.getOrThrow().symbolKey, declarationNamed(documentation, "Widget").id)
                }
            }
            @Assert(foundImportedFunction, true)
            reportNativeVerified("explicitChirCompilesStructuredSourceAndKeepsCurrentDocIr")
        } finally {
            let _ = removeIfExists(temporary, recursive: true)
        }
    }

    @TestCase
    func chirSemanticFixtureUsesStructuredPackageRecords(): Unit {
        let documentation = DocumentationEngine().generate(
            GenerationRequest(nativeFixturePath("tests/fixtures/projects/chir_semantics"), lintProfile: "off",
                chir: Some(chirTestOptions()),
                astPreflightExecutable: Some(nativeTestBinary())))
        @Assert(documentation.providers[0].name, "chir")
        @Assert(documentation.declarations.size > 0, true)
        if (chirTestReportsMissingWorker(documentation)) {
            reportNativeDegraded("chirSemanticFixtureUsesStructuredPackageRecords", "missing CJDOC_CHIR_WORKER")
            return
        }
        assertChirCompilation(documentation)
        // The unused alias has no CHIR declaration or uniquely bound use.
        @Assert(publicHasDiagnostic(documentation, "CJDOC2106"))
        @Assert(declarationNamed(documentation, "Alias").semantic.state, "partial")
        var sawState = false
        var sawExtra = false
        for (declaration in documentation.declarations) {
            if (declaration.name == "State") {
                @Assert(declaration.semantic.state, "partial")
                sawState = true
            }
            if (declaration.name == "extra") {
                assertChirInt64Result(declaration)
                sawExtra = true
            }
        }
        @Assert(sawState, true)
        @Assert(sawExtra, true)
        reportNativeVerified("chirSemanticFixtureUsesStructuredPackageRecords")
    }

    @TestCase
    func chirDoesNotMixSameLogicalPathsAcrossModules(): Unit {
        let temporary = Directory.createTemp(getTempDirectory())
        let dependencyRoot = temporary.join("deps").join("foreign")
        try {
            Directory.create(temporary.join("src"), recursive: true)
            Directory.create(dependencyRoot.join("src"), recursive: true)
            File.writeTo(temporary.join("cjpm.toml"),
                """
                [package]
                cjc-version = "1.3.0"
                name = "collision"
                version = "0.1.0"
                output-type = "static"

                [dependencies]
                foreign = { path = "deps/foreign", output-type = "static" }
                """.toArray())
            File.writeTo(dependencyRoot.join("cjpm.toml"),
                """
                [package]
                cjc-version = "1.3.0"
                name = "collision"
                version = "0.1.0"
                output-type = "static"
                """.toArray())
            File.writeTo(temporary.join("src").join("api.cj"),
                """
                package collision

                public class Duplicate {
                    public init() {}
                }

                public func rootApi(): Int64 { 1 }
                """.toArray())
            File.writeTo(dependencyRoot.join("src").join("api.cj"),
                """
                package collision

                import decoy

                public class Duplicate {
                    public init() {}
                }

                public func foreignApi(): Int64 { 2 }
                """.toArray())
            File.writeTo(dependencyRoot.join("src").join("decoy.cj"),
                """
                package decoy

                public func unavailableApi(): MissingType { 1 }
                """.toArray())

            let documentation = DocumentationEngine().generate(
                GenerationRequest(temporary.toString(), lintProfile: "off",
                    includePathDependencies: true, chir: Some(chirTestOptions()),
                    astPreflightExecutable: Some(nativeTestBinary())))
            if (chirTestReportsMissingWorker(documentation)) {
                @Expect(documentation.declarations.size > 0, true)
                reportNativeDegraded("chirDoesNotMixSameLogicalPathsAcrossModules", "missing CJDOC_CHIR_WORKER")
                return
            }
            let localApi = declarationNamed(documentation, "rootApi")
            let foreignApi = declarationNamed(documentation, "foreignApi")
            @Assert(localApi.packageName, "collision")
            @Assert(foreignApi.packageName, localApi.packageName)
            @Assert(localApi.moduleId != foreignApi.moduleId)
            assertChirInt64Result(localApi)
            @Assert(foreignApi.semantic.state, "unavailable")
            @Assert(foreignApi.returnType.getOrThrow().semantic.state, "unavailable")
            reportNativeVerified("chirDoesNotMixSameLogicalPathsAcrossModules")
        } finally {
            let _ = removeIfExists(temporary, recursive: true)
        }
    }

    @TestCase
    func multilineCompilerOptionsRejectUnsupportedFlagsAndKeepSource(): Unit {
        let root = Directory.createTemp(getTempDirectory())
        try {
            Directory.create(root.join("src"))
            File.writeTo(root.join("src/api.cj"),
                "package multiline_options\npublic func stableApi(): Int64 { 7 }\n".toArray())
            for (key in ["compile-option", "override-compile-option"]) {
                for (option in ["-p alternate", "-B alternate"]) {
                    File.writeTo(root.join("cjpm.toml"),
                        ("[package]\nname = \"multiline_options\"\n" +
                         key + " = [\n \"-O2\", # allowed first element\n \"" + option + "\",\n]\n").toArray())
                    let documentation = DocumentationEngine().generate(GenerationRequest(root.toString(),
                        lintProfile: "off", chir: Some(chirTestOptions()),
                        astPreflightExecutable: Some(nativeTestBinary())))
                    @Expect(publicHasDiagnostic(documentation, "CJDOC2102"), true)
                    @Expect(publicHasDiagnostic(documentation, "CJDOC2101"), false)
                    @Expect(documentation.declarations[0].name, "stableApi")
                    @Expect(documentation.declarations[0].semantic.state, "unavailable")
                    @Expect(documentation.declarations[0].returnType.getOrThrow().spelling, "Int64")
                }
            }
        } finally {
            let _ = removeIfExists(root, recursive: true)
        }
    }

    @TestCase
    func builtinCfgValidationKeepsUserConditionalChirAndRejectsMismatches(): Unit {
        let root = Directory.createTemp(getTempDirectory())
        try {
            Directory.create(root.join("src"))
            File.writeTo(root.join("cjpm.toml"), "[package]\nname = \"native_cfg\"\n".toArray())
            File.writeTo(root.join("src/api.cj"),
                ("package native_cfg\n@When[feature == \"enabled\"]\n" +
                 "public func selectedApi(): Int64 { 7 }\n").toArray())
            let userCfg = CfgValue("feature", "enabled")
            let native = DocumentationEngine().generate(GenerationRequest(root.toString(),
                cfgValues: [CfgValue("os", compilerBuiltinCfgValue("os").getOrThrow()),
                    CfgValue("arch", compilerBuiltinCfgValue("arch").getOrThrow()),
                    CfgValue("debug", "false"), userCfg],
                lintProfile: "off", chir: Some(chirTestOptions()),
                astPreflightExecutable: Some(nativeTestBinary())))
            @Assert(publicHasDiagnostic(native, "CJDOC2102"), false)
            @Assert(publicHasDiagnostic(native, "CJDOC2104"), false)
            let workerAvailable = !chirTestReportsMissingWorker(native)
            if (workerAvailable) {
                assertChirCompilation(native)
                @Assert(native.declarations[0].name, "selectedApi")
                assertChirInt64Result(native.declarations[0])
            } else {
                @Assert(native.declarations[0].name, "selectedApi")
                @Assert(native.declarations[0].semantic.state, "unavailable")
            }
            let mismatch = DocumentationEngine().generate(GenerationRequest(root.toString(),
                cfgValues: [CfgValue("debug", "true"), userCfg],
                lintProfile: "off", chir: Some(chirTestOptions()),
                astPreflightExecutable: Some(nativeTestBinary())))
            @Assert(mismatch.declarations[0].name, "selectedApi")
            @Assert(mismatch.declarations[0].semantic.state, "unavailable")
            @Assert(mismatch.declarations[0].returnType.getOrThrow().spelling, "Int64")
            if (workerAvailable) {
                @Assert(publicHasDiagnostic(mismatch, "CJDOC2102"))
                reportNativeVerified("builtinCfgValidationKeepsUserConditionalChirAndRejectsMismatches")
            } else {
                // Worker availability is checked before compiler cfg arguments.
                @Assert(chirTestReportsMissingWorker(mismatch))
                reportNativeDegraded("builtinCfgValidationKeepsUserConditionalChirAndRejectsMismatches", "missing CJDOC_CHIR_WORKER")
            }
        } finally {
            let _ = removeIfExists(root, recursive: true)
        }
    }

    @TestCase
    func failedChirCompilationPreservesSourceDeclarations(): Unit {
        let documentation = DocumentationEngine().generate(
            GenerationRequest(nativeFixturePath("tests/fixtures/projects/basic"), lintProfile: "off",
                chir: Some(chirTestOptions(compilerExecutable: "missing-cjc-for-cjdoc-test")),
                astPreflightExecutable: Some(nativeTestBinary())))
        @Assert(documentation.declarations.size, 25)
        let property = declarationNamed(documentation, "size")
        @Assert(property.documentation.getOrThrow().summary, "Current size.")
        @Assert(property.returnType.getOrThrow().spelling, "Int64")
        @Assert(property.returnType.getOrThrow().semantic.canonical.isNone())
        let parser = declarationNamed(documentation, "Parser")
        @Assert(parser.typeRelationships[0].target.spelling, "Reader")
        @Assert(parser.typeRelationships[0].target.semantic.canonical.isNone())
        @Assert(documentation.providers[0].name, "chir")
        @Assert(publicHasDiagnostic(documentation, "CJDOC2101"))
        if (chirTestReportsMissingWorker(documentation)) {
            reportNativeDegraded("failedChirCompilationPreservesSourceDeclarations", "missing CJDOC_CHIR_WORKER")
            return
        }
        // Without a configured toolchain version the missing compiler is
        // detected by the version probe, before the worker can be invoked.
        for (diagnostic in documentation.diagnostics where diagnostic.code.startsWith("CJDOC21")) {
            @Assert(diagnostic.code, "CJDOC2101")
            @Assert(diagnostic.message == "CHIR compiler version is unavailable" ||
                diagnostic.message.contains("is unavailable: compiler is unavailable:"))
        }
        reportNativeVerified("failedChirCompilationPreservesSourceDeclarations")
    }

    @TestCase
    func quotedCompilerOptionKeysPreserveManifestGuardSemantics(): Unit {
        let root = Directory.createTemp(getTempDirectory())
        try {
            Directory.create(root.join("src"))
            File.writeTo(root.join("src/api.cj"),
                "package quoted_options\npublic func stableApi(): Int64 { 7 }\n".toArray())
            let keys = ["\"compile-option\"", "'compile-option'", "\"compile\\u002doption\"",
                "\"override-compile-option\"", "'override-compile-option'",
                "\"override\\u002dcompile\\U0000002doption\""]
            var workerAvailable = true
            for (key in keys) {
                for (option in ["-p alternate", "-B alternate"]) {
                    File.writeTo(root.join("cjpm.toml"),
                        ("[package]\nname = \"quoted_options\"\n" + key +
                         " = [\n \"-O2\", # supported first element\n \"" + option + "\",\n]\n").toArray())
                    let documentation = DocumentationEngine().generate(GenerationRequest(root.toString(),
                        lintProfile: "off", chir: Some(chirTestOptions()),
                        astPreflightExecutable: Some(nativeTestBinary())))
                    @Assert(publicHasDiagnostic(documentation, "CJDOC2102"), true)
                    @Assert(publicHasDiagnostic(documentation, "CJDOC2101"), false)
                    @Assert(documentation.declarations[0].name, "stableApi")
                    @Assert(documentation.declarations[0].semantic.state, "unavailable")
                    @Assert(documentation.declarations[0].returnType.getOrThrow().spelling, "Int64")
                }
                File.writeTo(root.join("cjpm.toml"),
                    ("[package]\nname = \"quoted_options\"\n" + key + " = \"-O2\" # allowed\n").toArray())
                let supported = DocumentationEngine().generate(GenerationRequest(root.toString(),
                    lintProfile: "off", chir: Some(chirTestOptions()),
                    astPreflightExecutable: Some(nativeTestBinary())))
                @Assert(publicHasDiagnostic(supported, "CJDOC2102"), false)
                @Assert(publicHasDiagnostic(supported, "CJDOC2104"), false)
                if (chirTestReportsMissingWorker(supported)) {
                    workerAvailable = false
                    @Assert(supported.declarations[0].semantic.state, "unavailable")
                } else {
                    assertChirCompilation(supported)
                    assertChirInt64Result(declarationNamed(supported, "stableApi"))
                }
            }
            if (workerAvailable) {
                reportNativeVerified("quotedCompilerOptionKeysPreserveManifestGuardSemantics")
            } else {
                reportNativeDegraded("quotedCompilerOptionKeysPreserveManifestGuardSemantics", "missing CJDOC_CHIR_WORKER")
            }
        } finally {
            let _ = removeIfExists(root, recursive: true)
        }
    }

    @TestCase
    func malformedWorkerRelationshipsCannotClaimTargets(): Unit {
        let header = "protocol=${CHIR_WORKER_PROTOCOL}\nstatus=ok\nfunctions=0\ntypes=0\nextends=0\n"
        @ExpectThrows[IllegalArgumentException](readChirWorkerResponse(header + "override=0\t1\n"))
        let edge = "relation=p\tp\tChild\tinherits\tp\tParent\t"
        @ExpectThrows[IllegalArgumentException](readChirWorkerResponse(header + edge + "2\t0\tp.Parent\t0\tp.Other\n"))
        @ExpectThrows[IllegalArgumentException](readChirWorkerResponse(header + edge + "1\t2\tp.Parent\n"))
        @ExpectThrows[IllegalArgumentException](readChirWorkerResponse(header + edge + "1\t0\tp.Other\n"))
    }

    @TestCase
    func sourceTypeArgumentsAreReadAtTheirOwnPositions(): Unit {
        let nodes = ArrayList<ChirTypeNode>([ChirTypeNode(0, "pkg.Pair"),
            ChirTypeNode(1, "pkg.Token"), ChirTypeNode(1, "pkg.Token")])
        let pair = chirTypeRefFromNodes(nodes, 0, "Pair < dep.Token , Token >")
        @Expect(pair.arguments.size, 2)
        @Expect(pair.arguments[0].spelling, "dep.Token")
        @Expect(pair.arguments[1].spelling, "Token")
        @Expect(pair.arguments[0].semantic.canonical, pair.arguments[1].semantic.canonical)
        let nestedNodes = ArrayList<ChirTypeNode>([ChirTypeNode(0, "pkg.Map"),
            ChirTypeNode(1, "std.core.String"), ChirTypeNode(1, "pkg.List"),
            ChirTypeNode(2, "std.core.Int64"), ChirTypeNode(2, "pkg.Token")])
        let nested = chirTypeRefFromNodes(nestedNodes, 0, "Map < String , List < Int64 , dep.Token > >")
        @Expect(nested.arguments.size, 2)
        @Expect(nested.arguments[1].arguments.size, 2)
        @Expect(nested.arguments[1].arguments[1].spelling, "dep.Token")
        @Expect(chirTypeRefFromNodes(ArrayList<ChirTypeNode>([ChirTypeNode(0, "pkg.Token")]), 0, "Token").arguments.size, 0)
    }

    @TestCase
    func nestedResolvedTypeKeepsEachArgumentSpelling(): Unit {
        // A doubly nested generic: each level keeps the spelling written at its
        // own source position, and the canonical identity survives at each node.
        let nodes = ArrayList<ChirTypeNode>()
        nodes.add(ChirTypeNode(0, "std.core.Array"))
        nodes.add(ChirTypeNode(1, "pkg.Inner"))
        nodes.add(ChirTypeNode(2, "pkg.Token"))
        let built = chirTypeRefFromNodes(nodes, 0, "Array < Inner < Token > >")
        @Expect(built.spelling, "Array<Inner<Token>>")
        @Expect(built.arguments.size, 1)
        @Expect(built.arguments[0].spelling, "Inner<Token>")
        @Expect(built.arguments[0].arguments.size, 1)
        @Expect(built.arguments[0].arguments[0].spelling, "Token")
        @Expect(built.arguments[0].arguments[0].semantic.canonical, Some("pkg.Token"))
    }

    @TestCase
    func recordedCustomTypeDoesNotInventAnArgument(): Unit {
        let nodes = ArrayList<ChirTypeNode>([ChirTypeNode(0, "pkg.TextReader")])
        let built = chirTypeRefFromNodes(nodes, 0, "TextReader")
        @Expect(built.arguments.size, 0)
        @Expect(built.semantic.canonical, Some("pkg.TextReader"))
    }

    @TestCase
    func recordedGenericKeepsItsSingleArgument(): Unit {
        let nodes = ArrayList<ChirTypeNode>([ChirTypeNode(0, "pkg.Box"), ChirTypeNode(1, "pkg.Token")])
        let built = chirTypeRefFromNodes(nodes, 0, "Box < Token >")
        @Expect(built.arguments.size, 1)
        @Expect(built.arguments[0].spelling, "Token")
        @Expect(built.arguments[0].semantic.canonical, Some("pkg.Token"))
    }

    @TestCase
    func recordedGenericKeepsTwoDistinctArgumentsInOrder(): Unit {
        let nodes = ArrayList<ChirTypeNode>([ChirTypeNode(0, "pkg.Pair"),
            ChirTypeNode(1, "pkg.Int64"), ChirTypeNode(1, "std.core.String")])
        let built = chirTypeRefFromNodes(nodes, 0, "Pair < Int64 , String >")
        @Expect(built.spelling, "Pair<Int64,String>")
        @Expect(built.arguments.size, 2)
        @Expect(built.arguments[0].spelling, "Int64")
        @Expect(built.arguments[1].spelling, "String")
        @Expect(built.arguments[0].semantic.canonical, Some("pkg.Int64"))
        @Expect(built.arguments[1].semantic.canonical, Some("std.core.String"))
    }

    @TestCase
    func nestedSameNamedArgumentIsPreserved(): Unit {
        // Protocol records contain only real type arguments, even when a nested
        // argument and its outer type have the same canonical name.
        let nodes = ArrayList<ChirTypeNode>()
        nodes.add(ChirTypeNode(0, "p.Box"))
        nodes.add(ChirTypeNode(1, "p.Box"))
        nodes.add(ChirTypeNode(2, "p.Token"))
        let built = chirTypeRefFromNodes(nodes, 0, "Box < Box < Token >>")
        @Expect(built.arguments.size, 1)
        @Expect(built.arguments[0].spelling, "Box<Token>")
        @Expect(built.arguments[0].semantic.canonical, Some("p.Box"))
        @Expect(built.arguments[0].arguments.size, 1)
        @Expect(built.arguments[0].arguments[0].semantic.canonical, Some("p.Token"))
    }

    @TestCase
    func functionTypeReturnUsesItsOwnStructuredRole(): Unit {
        let nodes = ArrayList<ChirTypeNode>([ChirTypeNode(0, "function"), ChirTypeNode(1, "std.core.Int64"),
            ChirTypeNode(1, "std.core.Array"), ChirTypeNode(2, "pkg.Token")])
        let value = chirTypeRefFromNodes(nodes, 0, "(Int64) -> Array < Token >")
        @Expect(value.kind, "function")
        @Expect(value.arguments.size, 2)
        @Expect(value.arguments[0].semantic.canonical, Some("std.core.Int64"))
        @Expect(value.arguments[1].semantic.canonical, Some("std.core.Array"))
        @Expect(value.arguments[1].arguments[0].semantic.canonical, Some("pkg.Token"))
        let noParameters = ArrayList<ChirTypeNode>([ChirTypeNode(0, "function"), ChirTypeNode(1, "pkg.Box"),
            ChirTypeNode(2, "pkg.Token")])
        @Expect(chirTypeRefFromNodes(noParameters, 0, "() -> Box<Token>").arguments[0].arguments[0].spelling, "Token")
    }

    @TestCase
    func compactSpellingRemovesOnlyWhitespace(): Unit {
        // The renderer compares a signature range against this spelling with
        // whitespace removed, so the complete source subtree is kept.
        @Expect(chirCompactSpelling("Array < Token >"), "Array<Token>")
        @Expect(chirCompactSpelling("dep.List < Inner < Token > >"), "dep.List<Inner<Token>>")
    }

    @TestCase
    func tupleAndFunctionArgumentsKeepTheirOwnStructuredChildren(): Unit {
        let tupleNodes = ArrayList<ChirTypeNode>([ChirTypeNode(0, "std.core.Array"), ChirTypeNode(1, "tuple"),
            ChirTypeNode(2, "std.core.Int64"), ChirTypeNode(2, "std.core.String")])
        let tuple = chirTypeRefFromNodes(tupleNodes, 0, "Array < (Int64, String) >")
        @Expect(tuple.arguments.size, 1)
        @Expect(tuple.arguments[0].kind, "tuple")
        @Expect(tuple.arguments[0].arguments.size, 2)
        let functionNodes = ArrayList<ChirTypeNode>([ChirTypeNode(0, "pkg.Box"),
            ChirTypeNode(1, "function"), ChirTypeNode(2, "Int64"), ChirTypeNode(2, "std.core.String"),
            ChirTypeNode(2, "Bool")])
        let function = chirTypeRefFromNodes(functionNodes, 0, "Box < (Int64, String) -> Bool >")
        @Expect(function.arguments.size, 1)
        @Expect(function.arguments[0].kind, "function")
        @Expect(function.arguments[0].arguments.size, 3)
        @Expect(function.arguments[0].arguments[2].semantic.canonical, Some("Bool"))
    }

    @TestCase
    func optionalNestedSameNamedTypesDoNotShiftCanonicalChildren(): Unit {
        let nodes = ArrayList<ChirTypeNode>([ChirTypeNode(0, "std.core.Option"),
            ChirTypeNode(1, "library.Box"), ChirTypeNode(2, "library.Box"), ChirTypeNode(3, "library.Widget")])
        let value = chirTypeRefFromNodes(nodes, 0, "?RemoteBox<RemoteBox<library.Widget>>")
        @Expect(value.kind, "optional")
        @Expect(value.arguments[0].spelling, "RemoteBox<RemoteBox<library.Widget>>")
        @Expect(value.arguments[0].semantic.canonical, Some("library.Box"))
        @Expect(value.arguments[0].arguments[0].spelling, "RemoteBox<library.Widget>")
        let widget = value.arguments[0].arguments[0].arguments[0]
        @Expect(widget.spelling, "library.Widget")
        @Expect(widget.semantic.canonical, Some("library.Widget"))
    }
}
