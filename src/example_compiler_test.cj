package cjdoc

import cjdoc.examples.{attributeExampleCompilerOutput, memoryBoundedCommand,
    syntheticSourceForHeader, ExampleCompileAttribution}
import cjdoc.model as public_model
import cjdoc.source.cfg.CfgProfile
import cjdoc.source.cfg.compilerBuiltinCfgAssignment as compilerBuiltinCfgValue
import std.collection.*
import std.env.*
import std.fs.*
import std.io.*
import std.time.*
import std.unittest.*
import std.unittest.testmacro.*

private func createExampleProject(source: String): Path {
    let root = Directory.createTemp(getTempDirectory())
    Directory.create(root.join("src"), recursive: true)
    File.writeTo(root.join("cjpm.toml"),
        """
        [package]
        cjc-version = "1.1.0"
        name = "example_compile"
        version = "0.1.0"
        output-type = "static"
        """.toArray())
    File.writeTo(root.join("src/api.cj"), source.toArray())
    root
}

private func createExampleProjectWithPathDependencies(): Path {
    let root = Directory.createTemp(getTempDirectory())
    Directory.create(root.join("src"), recursive: true)
    Directory.create(root.join("deps/alpha/src"), recursive: true)
    Directory.create(root.join("deps/beta/src"), recursive: true)
    File.writeTo(root.join("cjpm.toml"),
        """
        [package]
        cjc-version = "1.1.0"
        name = "example_compile"
        version = "0.1.0"
        output-type = "static"

        [dependencies]
        path_dep_alpha = { path = "deps/alpha", output-type = "static" }
        """.toArray())
    File.writeTo(root.join("src/api.cj"),
        """
        package example_compile

        import path_dep_alpha.*

        /**
         * Calls an imported package.
         * @example Transitive local package
         * ```cangjie
         * let result = alphaApi()
         * ```
         */
        public func rootApi(): Unit { () }
        """.toArray())
    File.writeTo(root.join("deps/alpha/cjpm.toml"),
        """
        [package]
        cjc-version = "1.1.0"
        name = "path_dep_alpha"
        version = "0.1.0"
        output-type = "static"

        [dependencies]
        path_dep_beta = { path = "../beta", output-type = "static" }
        """.toArray())
    File.writeTo(root.join("deps/alpha/src/alpha.cj"),
        """
        package path_dep_alpha

        import path_dep_beta.*

        public func alphaApi(): Int64 { betaApi() }
        """.toArray())
    File.writeTo(root.join("deps/beta/cjpm.toml"),
        """
        [package]
        cjc-version = "1.1.0"
        name = "path_dep_beta"
        version = "0.1.0"
        output-type = "static"
        """.toArray())
    File.writeTo(root.join("deps/beta/src/beta.cj"),
        """
        package path_dep_beta

        public func betaApi(): Int64 { 42 }
        """.toArray())
    root
}

private func exampleRequest(root: Path, checkExamples: Bool): GenerationRequest {
    GenerationRequest(root.toString(), lintProfile: "off", audience: "all",
        checkExamples: checkExamples, astPreflightExecutable: Some(nativeTestBinary()))
}

private func cachedExampleRequest(root: Path, cache: String): GenerationRequest {
    GenerationRequest(root.toString(), lintProfile: "off", audience: "all",
        checkExamples: true, cacheDirectory: Some(cache),
        astPreflightExecutable: Some(nativeTestBinary()))
}

private func hasExampleDiagnostic(documentation: public_model.DocumentationSet, code: String): Bool {
    for (diagnostic in documentation.diagnostics) {
        if (diagnostic.code == code) { return true }
    }
    false
}

private func hasExampleDiagnosticAbout(documentation: public_model.DocumentationSet,
    code: String, label: String): Bool {
    for (diagnostic in documentation.diagnostics) {
        if (diagnostic.code == code && diagnostic.message.contains(label)) { return true }
    }
    false
}

private func hasExampleDiagnosticSeverity(documentation: public_model.DocumentationSet,
    code: String, severity: String): Bool {
    for (diagnostic in documentation.diagnostics) {
        if (diagnostic.code == code && diagnostic.severity == severity) { return true }
    }
    false
}

private func invalidCangjieExampleSource(): String {
    """
    package example_compile

    /**
     * Adds two values.
     * @example Invalid call
     * ```cangjie
     * let result = missingApi(1, 2)
     * ```
     */
    public func add(left: Int64, right: Int64): Int64 { left + right }
    """
}

private func exampleDiagnosticSummary(documentation: public_model.DocumentationSet): Array<String> {
    let summary = ArrayList<String>()
    for (diagnostic in documentation.diagnostics) {
        summary.add("${diagnostic.severity}[${diagnostic.code}]${diagnostic.message}")
    }
    summary.toArray()
}

// A `{run}` example either executes on this host or it does not. The documented
// macOS fail-closed contract is one exact refusal from the address-space limiter:
// cjdoc refuses to launch user code when no limit can be established. A build or
// link failure also reports CJDOC3074 but proves nothing about that contract, so
// the two are never collapsed into a single "example unavailable" outcome.
private let EXAMPLE_LIMIT_REFUSAL = "address-space memory limit is unavailable on this platform"
private let EXAMPLE_REFUSAL_PREFIX = "could not be executed (artifact extension"

private enum ExampleRunAvailability {
    /** The example ran; the caller asserts its output, exit code or timeout. */
    | Executed
    /** The documented platform refusal: no example code ran on this host. */
    | RefusedByPlatform
    /** Any other obstacle; the caller must not treat the behavior as verified. */
    | Unavailable
}

private func exampleRunUnverified(code: String): Bool {
    code == "CJDOC3030" || code == "CJDOC3031" || code == "CJDOC3032" || code == "CJDOC3033" ||
        code == "CJDOC3070" || code == "CJDOC3075"
}

private func exampleRunAvailability(documentation: public_model.DocumentationSet,
    requirement: String): ExampleRunAvailability {
    let failures = ArrayList<String>()
    var exactRefusal = true
    for (diagnostic in documentation.diagnostics) {
        if (exampleRunUnverified(diagnostic.code)) {
            reportNativeDegraded(requirement, "example run outcome could not be verified: ${diagnostic.code}")
            return ExampleRunAvailability.Unavailable
        }
        if (diagnostic.code != "CJDOC3074") { continue }
        failures.add(diagnostic.message)
        if (!diagnostic.message.contains(EXAMPLE_REFUSAL_PREFIX) ||
            !diagnostic.message.contains(EXAMPLE_LIMIT_REFUSAL)) {
            exactRefusal = false
        }
    }
    if (failures.isEmpty()) { return ExampleRunAvailability.Executed }
    if (!exactRefusal) {
        reportNativeDegraded(requirement,
            "CJDOC3074 outside the address-space refusal: ${failures[0]}")
        return ExampleRunAvailability.Unavailable
    }
    let host = nativeTestHost()
    if (host != "macOS") {
        // Only macOS documents this refusal (docs/maintainer/release-process.md). The
        // limiter is provided on Linux (prlimit) and Windows (Job memory limit), so its
        // absence there is an environment gap to fix, not a contract this suite accepts.
        reportNativeDegraded(requirement,
            "address-space refusal has no documented contract for ${host}")
        return ExampleRunAvailability.Unavailable
    }
    // This host's documented fail-closed result. It is asserted at every call site
    // and recorded separately from degradations, so a green macOS job proves the
    // refusal happened instead of counting an unverified output comparison.
    reportNativePlatformRefusal(requirement, EXAMPLE_LIMIT_REFUSAL)
    ExampleRunAvailability.RefusedByPlatform
}

private func proveExampleLinkFailure(): Unit {
    let root = createExampleProject(sourceWith(
        """
         * @example Missing link target {run}
         * ```cangjie
         * unsafe { println(cjdoc_test_link_failure_sentinel()) }
         * ```
         * ```output
         * 3
         * ```
        """) + "\nforeign func cjdoc_test_link_failure_sentinel(): Int32\n")
    try {
        let documentation = DocumentationEngine().generate(exampleRequest(root, true))
        @Expect(hasExampleDiagnosticAbout(documentation, "CJDOC3074", "could not be built as an executable"))
        @Expect(hasExampleDiagnosticAbout(documentation, "CJDOC3074", "cjdoc_test_link_failure_sentinel"))
        match (exampleRunAvailability(documentation, "runExamplePinsItsStandardOutput/link-failure")) {
            case ExampleRunAvailability.Unavailable => ()
            case _ => @Expect(false, true)
        }
    } finally {
        let _ = removeIfExists(root, recursive: true)
    }
}

// The call-site assertion for the documented macOS contract: cjdoc refused before
// launching user code, and it said so with the limiter's own reason.
private func refusedExactlyAtTheAddressSpaceLimit(
    documentation: public_model.DocumentationSet): Bool {
    var seen = false
    for (diagnostic in documentation.diagnostics where diagnostic.code == "CJDOC3074") {
        if (!diagnostic.message.contains(EXAMPLE_REFUSAL_PREFIX) ||
            !diagnostic.message.contains(EXAMPLE_LIMIT_REFUSAL)) {
            return false
        }
        seen = true
    }
    seen
}

private func noExampleCheckDiagnostics(documentation: public_model.DocumentationSet): Bool {
    for (diagnostic in documentation.diagnostics) {
        if (exampleRunUnverified(diagnostic.code) || diagnostic.code.startsWith("CJDOC307")) {
            return false
        }
    }
    true
}

private let arithmeticSource = """
    package example_compile

    import std.env.*

    public func add(left: Int64, right: Int64): Int64 { left + right }

    public func at(values: Array<Int64>, index: Int64): Int64 { values[index] }
    """

private func sourceWith(body: String): String {
    "${arithmeticSource}\n/**\n * Adds two values.\n *\n${body}\n * @param left left operand.\n */\npublic func probe(): Unit { () }\n"
}

@Test
class ExampleCompilerTest {
    @TestCase
    func validCangjieExampleCompilesWithoutChangingDefaultBehavior(): Unit {
        let root = createExampleProject(
            """
            package example_compile

            /**
             * Adds two values.
             * @example Basic addition
             * ```cangjie
             * let result = add(1, 2)
             * ```
             */
            public func add(left: Int64, right: Int64): Int64 { left + right }
            """)
        try {
            let withoutCheck = DocumentationEngine().generate(exampleRequest(root, false))
            @Expect(!hasExampleDiagnostic(withoutCheck, "CJDOC3030"))
            let withCheck = DocumentationEngine().generate(exampleRequest(root, true))
            @Expect(!hasExampleDiagnostic(withCheck, "CJDOC3030"))
            @Expect(!hasExampleDiagnostic(withCheck, "CJDOC3031"))
            @Expect(!hasExampleDiagnostic(withCheck, "CJDOC3032"))
        } finally {
            let _ = removeIfExists(root, recursive: true)
        }
    }

    @TestCase
    func invalidCangjieExampleReportsCompilerDiagnostic(): Unit {
        let root = createExampleProject(invalidCangjieExampleSource())
        try {
            let documentation = DocumentationEngine().generate(exampleRequest(root, true))
            @Expect(hasExampleDiagnostic(documentation, "CJDOC3030"))
            @Expect(hasExampleDiagnosticSeverity(documentation, "CJDOC3030", "error"))
        } finally {
            let _ = removeIfExists(root, recursive: true)
        }
    }

    @TestCase
    func exampleNotCompilingRuleControlsNativeFailureSeverity(): Unit {
        let root = createExampleProject(invalidCangjieExampleSource())
        try {
            File.writeTo(root.join("cjdoc.toml"),
                "[lint]\nexample-not-compiling = \"warning\"\n".toArray())
            let warning = DocumentationEngine().generate(exampleRequest(root, true))
            @Expect(hasExampleDiagnosticSeverity(warning, "CJDOC3030", "warning"))

            File.writeTo(root.join("cjdoc.toml"),
                "[lint]\nexample-not-compiling = \"off\"\n".toArray())
            let disabled = DocumentationEngine().generate(exampleRequest(root, true))
            @Expect(!hasExampleDiagnostic(disabled, "CJDOC3030"))
        } finally {
            let _ = removeIfExists(root, recursive: true)
        }
    }

    @TestCase
    func nonCangjieExampleProducesAnActionableWarning(): Unit {
        let root = createExampleProject(
            """
            package example_compile

            /**
             * A text-only example.
             * @example Output
             * ```text
             * result: 3
             * ```
             */
            public func add(left: Int64, right: Int64): Int64 { left + right }
            """)
        try {
            let documentation = DocumentationEngine().generate(exampleRequest(root, true))
            @Expect(hasExampleDiagnostic(documentation, "CJDOC3032"))
        } finally {
            let _ = removeIfExists(root, recursive: true)
        }
    }

    @TestCase
    func pinnedFailureSatisfiesTheExpectation(): Unit {
        let root = createExampleProject(sourceWith(
            """
             * @example Missing call {must-fail}
             * ```cangjie
             * let result = missingApi(1, 2)
             * ```
            """))
        try {
            let documentation = DocumentationEngine().generate(exampleRequest(root, true))
            @Expect(noExampleCheckDiagnostics(documentation))
        } finally {
            let _ = removeIfExists(root, recursive: true)
        }
    }

    @TestCase
    func pinnedFailureRejectsAnExampleThatCompiles(): Unit {
        let root = createExampleProject(sourceWith(
            """
             * @example Compiling call {must-fail}
             * ```cangjie
             * let result = add(1, 2)
             * ```
            """))
        try {
            let documentation = DocumentationEngine().generate(exampleRequest(root, true))
            @Expect(hasExampleDiagnosticAbout(documentation, "CJDOC3070",
                "is pinned to fail but compiled successfully"))
        } finally {
            let _ = removeIfExists(root, recursive: true)
        }
    }

    @TestCase
    func pinnedFailureMessageIsComparedAgainstTheCompilerOutput(): Unit {
        let root = createExampleProject(sourceWith(
            """
             * @example Named failure {must-fail error="missingApi"}
             * ```cangjie
             * let result = missingApi(1, 2)
             * ```
             *
             * @example Other failure {must-fail error="missingApi"}
             * ```cangjie
             * let result = add(1, "two")
             * ```
            """))
        try {
            let documentation = DocumentationEngine().generate(exampleRequest(root, true))
            @Expect(hasExampleDiagnosticAbout(documentation, "CJDOC3070", "Other failure"))
            @Expect(!hasExampleDiagnosticAbout(documentation, "CJDOC3070", "Named failure"))
        } finally {
            let _ = removeIfExists(root, recursive: true)
        }
    }

    @TestCase
    func pinnedFailureIsNotCreditedWhenThePackageFails(): Unit {
        let root = createExampleProject(
            """
            package example_compile

            /**
             * Adds two values.
             * @example Unaffected {must-fail}
             * ```cangjie
             * let result = 1
             * ```
             */
            public func add(left: Int64, right: Int64): Int64 { "not a number" }
            """)
        try {
            File.writeTo(root.join("cjdoc.toml"),
                "[lint]\nexample-not-compiling = \"off\"\n".toArray())
            let documentation = DocumentationEngine().generate(exampleRequest(root, true))
            @Expect(hasExampleDiagnosticSeverity(documentation, "CJDOC3031", "error"))
            @Expect(hasExampleDiagnosticAbout(documentation, "CJDOC3070",
                "did not fail inside the example"))
            @Expect(hasExampleDiagnosticSeverity(documentation, "CJDOC3070", "error"))
        } finally {
            let _ = removeIfExists(root, recursive: true)
        }
    }

    @TestCase
    func invalidDirectivesStopBeforeAnyCompilation(): Unit {
        let root = createExampleProject(sourceWith(
            """
             * @example Nonsense {run bogus}
             * ```cangjie
             * let result = add(1, 2)
             * ```
            """))
        try {
            let documentation = DocumentationEngine().generate(exampleRequest(root, true))
            @Expect(hasExampleDiagnosticAbout(documentation, "CJDOC3033", "unknown directive"))
            @Expect(!noExampleCheckDiagnostics(documentation))
            @Expect(!hasExampleDiagnostic(documentation, "CJDOC3030"))
            @Expect(!hasExampleDiagnostic(documentation, "CJDOC3031"))
            @Expect(!hasExampleDiagnostic(documentation, "CJDOC3070"))
            @Expect(!hasExampleDiagnostic(documentation, "CJDOC3074"))
        } finally {
            let _ = removeIfExists(root, recursive: true)
        }
    }

    @TestCase
    func rejectedCompilerOptionIsNotAnExampleFailure(): Unit {
        // `cjc` itself rejects a built-in `--cfg` key with a driver error that names no
        // source file, so the gate must report a context failure rather than blame the
        // documentation or credit a `must-fail` pin.
        let root = createExampleProject(sourceWith(
            """
             * @example Builtin key {flags="--cfg os=Linux"}
             * ```cangjie
             * let result = add(1, 2)
             * ```
            """))
        try {
            let documentation = DocumentationEngine().generate(exampleRequest(root, true))
            @Expect(hasExampleDiagnostic(documentation, "CJDOC3031"))
            @Expect(!hasExampleDiagnostic(documentation, "CJDOC3030"))
        } finally {
            let _ = removeIfExists(root, recursive: true)
        }
    }

    @TestCase
    func acceptedCompilerOptionReachesCjc(): Unit {
        let body = """
             * @example Wrapping {run flags="--int-overflow wrapping"}
             * ```cangjie
             * println(at([1, 2], 0) + 9223372036854775807)
             * ```
             * ```output
             * -9223372036854775808
             * ```
            """
        let root = createExampleProject(sourceWith(body))
        let withoutFlag = createExampleProject(sourceWith(
            body.replace("flags=\"--int-overflow wrapping\"", "")))
        try {
            let pinned = DocumentationEngine().generate(exampleRequest(root, true))
            let unpinned = DocumentationEngine().generate(exampleRequest(withoutFlag, true))
            match (exampleRunAvailability(pinned, "acceptedCompilerOptionReachesCjc/wrapping")) {
                case ExampleRunAvailability.Executed => @Expect(noExampleCheckDiagnostics(pinned), true)
                case ExampleRunAvailability.RefusedByPlatform =>
                    @Expect(refusedExactlyAtTheAddressSpaceLimit(pinned), true)
                case ExampleRunAvailability.Unavailable => ()
            }
            match (exampleRunAvailability(unpinned, "acceptedCompilerOptionReachesCjc/default")) {
                case ExampleRunAvailability.Executed =>
                    @Expect(hasExampleDiagnostic(unpinned, "CJDOC3071"), true)
                case ExampleRunAvailability.RefusedByPlatform =>
                    @Expect(refusedExactlyAtTheAddressSpaceLimit(unpinned), true)
                case ExampleRunAvailability.Unavailable => ()
            }
        } finally {
            let _ = removeIfExists(root, recursive: true)
            let _ = removeIfExists(withoutFlag, recursive: true)
        }
    }

    @TestCase
    func runExamplePinsItsStandardOutput(): Unit {
        // A separate, filtered process must report a real linker failure as a
        // degradation. The ordinary run still checks its output or exact refusal.
        if (getVariable("CJDOC_TEST_PROVE_EXAMPLE_LINK_FAILURE").getOrDefault({ => "" }) == "1") {
            proveExampleLinkFailure()
            return
        }
        let matching = createExampleProject(sourceWith(
            """
             * @example Prints {run}
             * ```cangjie
             * println(add(1, 2))
             * ```
             * ```output
             * 3
             * ```
            """))
        let differing = createExampleProject(sourceWith(
            """
             * @example Prints {run}
             * ```cangjie
             * println(add(1, 2))
             * ```
             * ```output
             * result: 4
             * ```
            """))
        try {
            let pinned = DocumentationEngine().generate(exampleRequest(matching, true))
            match (exampleRunAvailability(pinned, "runExamplePinsItsStandardOutput/matching")) {
                case ExampleRunAvailability.Executed => @Expect(noExampleCheckDiagnostics(pinned), true)
                case ExampleRunAvailability.RefusedByPlatform =>
                    @Expect(refusedExactlyAtTheAddressSpaceLimit(pinned), true)
                case ExampleRunAvailability.Unavailable => ()
            }
            let mismatched = DocumentationEngine().generate(exampleRequest(differing, true))
            match (exampleRunAvailability(mismatched, "runExamplePinsItsStandardOutput/mismatch")) {
                case ExampleRunAvailability.Executed =>
                    @Expect(hasExampleDiagnostic(mismatched, "CJDOC3072"), true)
                case ExampleRunAvailability.RefusedByPlatform =>
                    @Expect(refusedExactlyAtTheAddressSpaceLimit(mismatched), true)
                case ExampleRunAvailability.Unavailable => ()
            }
        } finally {
            let _ = removeIfExists(matching, recursive: true)
            let _ = removeIfExists(differing, recursive: true)
        }
    }

    @TestCase
    func existingMainKeywordIsReusedForRunExamples(): Unit {
        let root = createExampleProject(
            """
            package example_compile

            /**
             * Runs a documented example with the existing entry point.
             * @example Existing entry point {run}
             * ```cangjie
             * println("example output")
             * ```
             * ```output
             * output probe
             * ```
             */
            public func sample(): Unit { () }

            main(): Unit {
                println("original main")
            }
            """)
        try {
            let documentation = DocumentationEngine().generate(exampleRequest(root, true))
            @Expect(!hasExampleDiagnostic(documentation, "CJDOC3030"))
            @Expect(!hasExampleDiagnostic(documentation, "CJDOC3031"))
            match (exampleRunAvailability(documentation, "existingMainKeywordIsReusedForRunExamples")) {
                case ExampleRunAvailability.Executed =>
                    // A mismatch proves the staged example ran instead of the
                    // original main; neither the old entry point nor skipping
                    // execution can produce this captured output.
                    @Expect(hasExampleDiagnosticAbout(documentation, "CJDOC3072",
                        "expected output probe, got example output"), true)
                case ExampleRunAvailability.RefusedByPlatform =>
                    @Expect(refusedExactlyAtTheAddressSpaceLimit(documentation), true)
                case ExampleRunAvailability.Unavailable => ()
            }
        } finally {
            let _ = removeIfExists(root, recursive: true)
        }
    }

    @TestCase
    func runtimeFailureReportsCapturedEvidence(): Unit {
        let root = createExampleProject(sourceWith(
            """
             * @example Exits {run}
             * ```cangjie
             * exit(3)
             * ```
            """))
        try {
            let documentation = DocumentationEngine().generate(exampleRequest(root, true))
            match (exampleRunAvailability(documentation, "runtimeFailureReportsCapturedEvidence")) {
                case ExampleRunAvailability.Executed =>
                    @Expect(hasExampleDiagnosticAbout(documentation, "CJDOC3071", "exit code 3"), true)
                case ExampleRunAvailability.RefusedByPlatform =>
                    @Expect(refusedExactlyAtTheAddressSpaceLimit(documentation), true)
                case ExampleRunAvailability.Unavailable => ()
            }
        } finally {
            let _ = removeIfExists(root, recursive: true)
        }
    }

    @TestCase
    func timedOutExampleTerminatesDescendantProcesses(): Unit {
        let source = """
            package example_compile

            import std.process.*
            import std.fs.*

            /**
             * Spawns a child that keeps inherited output pipes open.
             * @example Descendant timeout {run}
             * ```cangjie
             * let descendant = try {
             *     launch("sleep", ["60"],
             *         stdIn: ProcessRedirect.Discard,
             *         stdOut: ProcessRedirect.Inherit,
             *         stdErr: ProcessRedirect.Inherit)
             * } catch (_: Exception) {
             *     launch("cmd.exe", ["/c", "ping", "-n", "61", "127.0.0.1"],
             *         stdIn: ProcessRedirect.Discard,
             *         stdOut: ProcessRedirect.Inherit,
             *         stdErr: ProcessRedirect.Inherit)
             * }
             * let _ = descendant.pid
             * ```
             */
            public func exampleEntry(): Unit { () }
            """
        let root = createExampleProject(source)
        let marker = root.join("run-marker")
        let markerLiteral = marker.toString().replace("\\", "\\\\").replace("\"", "\\\"")
        let markedSource = source.replace("let descendant = try {",
            "File.writeTo(Path(\"${markerLiteral}\"), \"executed\".toArray())\n * let descendant = try {")
        File.writeTo(root.join("src/api.cj"), markedSource.toArray())
        let start = MonoTime.now()
        try {
            let documentation = DocumentationEngine().generate(exampleRequest(root, true))
            let elapsed = (MonoTime.now() - start).toMilliseconds()
            match (exampleRunAvailability(documentation,
                "timedOutExampleTerminatesDescendantProcesses")) {
                case ExampleRunAvailability.Executed =>
                    @Expect(hasExampleDiagnostic(documentation, "CJDOC3073"), true)
                    @Expect(exists(marker), true)
                case ExampleRunAvailability.RefusedByPlatform =>
                    // Refused before launch: the example never wrote its marker, so the
                    // documented fail-closed behavior is what this host establishes.
                    @Expect(refusedExactlyAtTheAddressSpaceLimit(documentation), true)
                    @Expect(exists(marker), false)
                case ExampleRunAvailability.Unavailable => ()
            }
            // Includes compilation while remaining below the descendant's 60s lifetime.
            @Expect(elapsed < 45000, true)
        } finally {
            let _ = removeIfExists(root, recursive: true)
        }
    }

    @TestCase
    func uncaughtPanicIsReportedAsARuntimeFailure(): Unit {
        // Only the code is asserted: the exception rendering, and the absolute temporary
        // paths it embeds, are platform-shaped. `<temporary>` normalisation is covered by
        // the determinism case below.
        let root = createExampleProject(sourceWith(
            """
             * @example Out of range {run}
             * ```cangjie
             * println(at([1, 2], 5))
             * ```
            """))
        try {
            let documentation = DocumentationEngine().generate(exampleRequest(root, true))
            match (exampleRunAvailability(documentation,
                "uncaughtPanicIsReportedAsARuntimeFailure")) {
                case ExampleRunAvailability.Executed =>
                    @Expect(hasExampleDiagnostic(documentation, "CJDOC3071"), true)
                case ExampleRunAvailability.RefusedByPlatform =>
                    @Expect(refusedExactlyAtTheAddressSpaceLimit(documentation), true)
                case ExampleRunAvailability.Unavailable => ()
            }
        } finally {
            let _ = removeIfExists(root, recursive: true)
        }
    }

    @TestCase
    func pinnedOutputRequiresTheRunDirective(): Unit {
        // Both are pre-spawn checks, so they hold on every host.
        let unrun = createExampleProject(sourceWith(
            """
             * @example Output only
             * ```cangjie
             * let result = add(1, 2)
             * ```
             * ```output
             * result: 3
             * ```
            """))
        let doubled = createExampleProject(sourceWith(
            """
             * @example Twice {run}
             * ```cangjie
             * println("a")
             * ```
             * ```output
             * a
             * ```
             * ```output
             * b
             * ```
            """))
        try {
            let withoutRun = DocumentationEngine().generate(exampleRequest(unrun, true))
            @Expect(hasExampleDiagnosticAbout(withoutRun, "CJDOC3033", "pins output without run"))
            let twoBlocks = DocumentationEngine().generate(exampleRequest(doubled, true))
            @Expect(hasExampleDiagnosticAbout(twoBlocks, "CJDOC3033", "more than one output block"))
        } finally {
            let _ = removeIfExists(unrun, recursive: true)
            let _ = removeIfExists(doubled, recursive: true)
        }
    }

    @TestCase
    func pinnedExampleWithoutCodeIsReportedAsUnchecked(): Unit {
        let root = createExampleProject(sourceWith(
            """
             * @example Prose only {must-fail}
             * ```text
             * not code
             * ```
            """))
        try {
            let documentation = DocumentationEngine().generate(exampleRequest(root, true))
            @Expect(hasExampleDiagnostic(documentation, "CJDOC3032"))
            @Expect(hasExampleDiagnosticAbout(documentation, "CJDOC3070", "was not checked"))
        } finally {
            let _ = removeIfExists(root, recursive: true)
        }
    }

    @TestCase
    func directivesAreInertWithoutTheExampleGate(): Unit {
        let root = createExampleProject(sourceWith(
            """
             * @example Nonsense {bogus}
             * ```cangjie
             * let result = missingApi(1, 2)
             * ```
            """))
        try {
            let documentation = DocumentationEngine().generate(exampleRequest(root, false))
            @Expect(!hasExampleDiagnostic(documentation, "CJDOC3030"))
            @Expect(!hasExampleDiagnostic(documentation, "CJDOC3033"))
            @Expect(!hasExampleDiagnostic(documentation, "CJDOC3070"))
        } finally {
            let _ = removeIfExists(root, recursive: true)
        }
    }

    @TestCase
    func importedPackageExamplesCompileAcrossColdAndWarmCaches(): Unit {
        let root = createExampleProjectWithPathDependencies()
        let cache = Directory.createTemp(getTempDirectory())
        let request = GenerationRequest(root.toString(), lintProfile: "off", audience: "all",
            checkExamples: true, includePathDependencies: true,
            cacheDirectory: Some(cache.toString()),
            astPreflightExecutable: Some(nativeTestBinary()))
        try {
            let cold = DocumentationEngine().generate(request)
            @Expect(!hasExampleDiagnostic(cold, "CJDOC3030"))
            @Expect(!hasExampleDiagnostic(cold, "CJDOC3031"))
            let warm = DocumentationEngine().generate(request)
            @Expect(!hasExampleDiagnostic(warm, "CJDOC3030"))
            @Expect(!hasExampleDiagnostic(warm, "CJDOC3031"))
        } finally {
            let _ = removeIfExists(root, recursive: true)
            let _ = removeIfExists(cache, recursive: true)
        }
    }

    @TestCase
    func pinnedDiagnosticsAreDeterministicAcrossRuns(): Unit {
        let root = createExampleProject(sourceWith(
            """
             * @example Other failure {must-fail error="missingApi"}
             * ```cangjie
             * let result = add(1, "two")
             * ```
             *
             * @example Prints {run}
             * ```cangjie
             * println(at([1, 2], 5))
             * ```
            """))
        try {
            let first = exampleDiagnosticSummary(DocumentationEngine().generate(exampleRequest(root, true)))
            let second = exampleDiagnosticSummary(DocumentationEngine().generate(exampleRequest(root, true)))
            @Expect(first, second)
        } finally {
            let _ = removeIfExists(root, recursive: true)
        }
    }

    @TestCase
    func warmSourceCacheKeepsPinnedExpectations(): Unit {
        let root = createExampleProject(sourceWith(
            """
             * @example Compiling call {must-fail}
             * ```cangjie
             * let result = add(1, 2)
             * ```
            """))
        let cache = Directory.createTemp(getTempDirectory())
        try {
            let cold = DocumentationEngine().generate(cachedExampleRequest(root, cache.toString()))
            @Expect(hasExampleDiagnostic(cold, "CJDOC3070"))
            let warm = DocumentationEngine().generate(cachedExampleRequest(root, cache.toString()))
            @Expect(hasExampleDiagnostic(warm, "CJDOC3070"))
        } finally {
            let _ = removeIfExists(root, recursive: true)
            let _ = removeIfExists(cache, recursive: true)
        }
    }

    @TestCase
    func memoryWrapperPreservesBoundsOrRefusesUnavailableLimiter(): Unit {
        @ExpectThrows[IllegalArgumentException](memoryBoundedCommand("cjc", [], -1))
        let (unboundedCommand, unboundedArguments) = memoryBoundedCommand("cjc", ["--version"], 0)
        @Expect(unboundedCommand, "cjc")
        @Expect(unboundedArguments, ["--version"])
        if (!exists(Path("/usr/bin/prlimit")) && !exists(Path("/bin/prlimit"))) {
            var refusal = ""
            try {
                let _ = memoryBoundedCommand("cjc", [], 2048)
            } catch (error: IllegalStateException) {
                refusal = error.message
            }
            @Expect(refusal, "address-space memory limit is unavailable on this platform")
        } else {
            let (command, arguments) = memoryBoundedCommand("cjc", ["--version"], 2048)
            @Expect(command == "/usr/bin/prlimit" || command == "/bin/prlimit")
            @Expect(arguments, ["--as=2147483648", "--", "/usr/bin/env", "cjHeapSize=512MB", "cjc", "--version"])
        }
    }

    @TestCase
    func conditionalImportsKeepNativeExamplesValidThroughWarmCache(): Unit {
        let nativeOs = compilerBuiltinCfgValue("os").getOrThrow()
        let inactiveOs = if (nativeOs == "Windows") { "Linux" } else { "Windows" }
        let root = createExampleProject("""
            package example_compile
            @When[os == "INACTIVE_OS"]
            import absent_platform.api
            @When[os == "ACTIVE_OS"]
            import std.collection.ArrayList
            /**
             * @example Native conditional imports {must-pass}
             * ```cangjie
             * let values = ArrayList<Int64>()
             * values.add(7)
             * ```
             */
            public func sample(): Unit {}
            """.replace("INACTIVE_OS", inactiveOs).replace("ACTIVE_OS", nativeOs))
        try {
            let request = cachedExampleRequest(root, root.join("cache").toString())
            @Expect(exampleDiagnosticSummary(DocumentationEngine().generate(request)), [])
            @Expect(exampleDiagnosticSummary(DocumentationEngine().generate(request)), [])
        } finally {
            let _ = removeIfExists(root, recursive: true)
        }
    }

    @TestCase
    func exampleFlagsSelectConditionalImportsWithoutDroppingThem(): Unit {
        let root = createExampleProject("""
            package example_compile
            @When[feature == "on"]
            import std.collection.ArrayList
            /**
             * @example Enabled import {must-pass flags="--cfg feature=on"}
             * ```cangjie
             * let values = ArrayList<Int64>()
             * ```
             * @example Disabled import {must-fail error="ArrayList" flags="--cfg feature=off"}
             * ```cangjie
             * let values = ArrayList<Int64>()
             * ```
             */
            public func sample(): Unit {}
            """)
        try {
            @Expect(exampleDiagnosticSummary(DocumentationEngine().generate(exampleRequest(root, true))), [])
        } finally {
            let _ = removeIfExists(root, recursive: true)
        }
    }

    @TestCase
    func dependencyArtifactsRemainIsolatedAcrossExampleFlagSets(): Unit {
        let root = createExampleProjectWithPathDependencies()
        try {
            File.writeTo(root.join("src/api.cj"), """
                package example_compile
                import path_dep_alpha.*
                /**
                 * @example On profile {must-pass flags="--cfg feature=on"}
                 * ```cangjie
                 * let result: Int64 = alphaOnApi()
                 * ```
                 * @example Off profile {must-pass flags="--cfg feature=off"}
                 * ```cangjie
                 * let result: Int64 = alphaOffApi()
                 * ```
                 * @example Wrong profile {must-pass flags="--cfg feature=off"}
                 * ```cangjie
                 * let result: Int64 = alphaOnApi()
                 * ```
                 */
                public func rootApi(): Unit {}
                """.toArray())
            File.writeTo(root.join("deps/alpha/src/alpha.cj"), """
                package path_dep_alpha
                import path_dep_beta.*
                @When[feature == "on"]
                public func alphaOnApi(): Int64 { betaOnApi() }
                @When[feature == "off"]
                public func alphaOffApi(): Int64 { betaOffApi() }
                """.toArray())
            File.writeTo(root.join("deps/beta/src/beta.cj"), """
                package path_dep_beta
                @When[feature == "on"]
                public func betaOnApi(): Int64 { 7 }
                @When[feature == "off"]
                public func betaOffApi(): Int64 { 8 }
                """.toArray())
            let documentation = DocumentationEngine().generate(GenerationRequest(root.toString(),
                lintProfile: "off", audience: "all", checkExamples: true, includePathDependencies: true,
                astPreflightExecutable: Some(nativeTestBinary())))
            @Expect(hasExampleDiagnosticAbout(documentation, "CJDOC3030", "On profile"), false)
            @Expect(hasExampleDiagnosticAbout(documentation, "CJDOC3030", "Off profile"), false)
            @Expect(hasExampleDiagnosticAbout(documentation, "CJDOC3030", "Wrong profile"), true)
            @Expect(hasExampleDiagnostic(documentation, "CJDOC3031"), false)
            @Expect(hasExampleDiagnostic(documentation, "CJDOC3070"), false)
        } finally {
            let _ = removeIfExists(root, recursive: true)
        }
    }
}

@When[os != "macOS"]
@Test
class ExampleReleaseEntryPointTest {
    @TestCase
    func complementaryDebugMainsKeepTheReleaseRunWrapper(): Unit {
        let root = createExampleProject("""
            package example_compile
            /**
             * @example Selected entry point {run}
             * ```cangjie
             * println(7)
             * ```
             * ```output
             * 7
             * ```
             */
            public func sample(): Unit {}
            @When[debug]
            main(): Int64 { println("original debug main"); 0 }
            @When[!debug]
            main(): Int64 { println("original release main"); 0 }
            """)
        try {
            let documentation = DocumentationEngine().generate(GenerationRequest(root.toString(),
                lintProfile: "off", checkExamples: true,
                astPreflightExecutable: Some(nativeTestBinary())))
            @Expect(exampleDiagnosticSummary(documentation), [])
        } finally {
            let _ = removeIfExists(root, recursive: true)
        }
    }
}

private let EXAMPLE_HEADER = "package example_compile\n\nimport std.collection.ArrayList\n\n"

// Synthetic attribution cases: the generated file layout is fixed here, so these
// assert the classifier without a compiler.
private func attributedFor(bodyBlocks: Array<String>,
    bodyStartLine: Int64, bodyEndLine: Int64): ExampleCompileAttribution {
    let joined = StringBuilder()
    var first = true
    for (block in bodyBlocks) {
        if (!first) { joined.append("\n") }
        joined.append(block.trimAscii())
        first = false
    }
    attributeExampleCompilerOutput(joined.toString(), bodyStartLine, bodyEndLine)
}

@Test
class ExampleFailureAttributionTest {
    @TestCase
    func bodyRangeCoversExactlyTheExampleLines(): Unit {
        let staged = syntheticSourceForHeader(EXAMPLE_HEADER, "let a = 1\nlet b = 2",
            "func __cjdoc_compile_example(): Unit {\n", "}\n")
        // Header is package + blank + import + blank + wrapper = 5 lines.
        @Expect(staged.bodyStartLine, 6)
        @Expect(staged.bodyEndLine, 7)
        let lines = staged.text.split("\n")
        @Expect(lines[5].trimAscii(), "let a = 1")
        @Expect(lines[6].trimAscii(), "let b = 2")
    }

    @TestCase
    func headerDiagnosticIsContextNotBody(): Unit {
        let output = """
            error: can not find package 'example_compile.helper'
             ==> <generated-example>:4:16:
              | 
            4 | private import example_compile.helper.value
              |                ^^^^^^^^^^^^^^^^^^^^ 
              | 
            1 error generated, 1 error printed.
            """
        let attribution = attributedFor([output], 6, 7)
        @Expect(attribution.hasBodyFailure, false)
        @Expect(attribution.hasContextFailure, true)
    }

    @TestCase
    func bodyDiagnosticIsAttributedToTheExample(): Unit {
        let output = """
            error: undeclared identifier 'missingApi'
             ==> <generated-example>:6:18:
              | 
            6 |     let result = missingApi(1, 2)
              |                  ^ 
              | 
            1 error generated, 1 error printed.
            """
        let attribution = attributedFor([output], 6, 7)
        @Expect(attribution.hasBodyFailure, true)
        @Expect(attribution.hasContextFailure, false)
        @Expect(attribution.bodyMessageContains("missingApi"), true)
        @Expect(attribution.bodyMessageContains("let result"), false)
    }

    @TestCase
    func onlyTheFirstTrailerLineSharesBodyAttribution(): Unit {
        let closingBrace = "error: expected expression\n ==> <generated-example>:8:1:"
        let afterBrace = "error: unrelated location\n ==> <generated-example>:9:1:"
        let attribution = attributedFor([closingBrace, afterBrace], 6, 7)
        @Expect(attribution.bodyMessageContains("expected expression"), true)
        @Expect(attribution.bodyMessageContains("unrelated location"), false)
        @Expect(attribution.contextBlocks.size, 1)
    }

    @TestCase
    func mixedDiagnosticsKeepBothAttributionsSeparate(): Unit {
        let header = """
            error: can not find package 'example_compile.helper'
             ==> <generated-example>:4:16:
              | 
            4 | private import example_compile.helper.value
              |                ^^^^^^^^^^^^^^^^^^^^ 
              | 
            """
        let body = """
            error: mismatched types
             ==> <generated-example>:7:20:
              | 
            7 |     let s: Int64 = "abc"
              |                    ^^^^^ expected 'Int64', found 'Struct-String'
              | 
            """
        let attribution = attributedFor([header, body], 6, 7)
        @Expect(attribution.bodyBlocks.size, 1)
        @Expect(attribution.contextBlocks.size, 1)
        @Expect(attribution.bodyMessageContains("mismatched types"), true)
        @Expect(attribution.bodyMessageContains("can not find package"), false)
    }

    @TestCase
    func compilerOptionFailureBelongsToNoBody(): Unit {
        let output = """
            error: user defined condition's key can not be the same with builtin condition
            Invalid options. Try: 'cjc --help' for more information.
            """
        let attribution = attributedFor([output], 6, 7)
        @Expect(attribution.hasBodyFailure, false)
        @Expect(attribution.hasContextFailure, true)
    }

    @TestCase
    func otherContextFileFailureIsNeverBodyAttributed(): Unit {
        let output = """
            error: mismatched types
             ==> <temporary>/src/api.cj:6:53:
              | 
            6 | public func add(left: Int64, right: Int64): Int64 { "not a number" }
              |                                                     ^^^^^^^^^^^^^^ expected 'Int64', found 'Struct-String'
              | 
            """
        let attribution = attributedFor([output], 6, 7)
        @Expect(attribution.hasBodyFailure, false)
        @Expect(attribution.hasContextFailure, true)
    }
}
