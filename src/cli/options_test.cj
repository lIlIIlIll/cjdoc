protected package cjdoc.cli

import std.unittest.*
import std.unittest.testmacro.*

@Test
class CliOptionsTest {
    @TestCase
    func namedValuesSplitOnlyTheFirstEqualsSign(): Unit {
        let (dependency, path) = splitNamedValue("dep=C:\\sdk=preview\\pkg", "--dependency-source")
        @Expect(dependency, "dep")
        @Expect(path, "C:\\sdk=preview\\pkg")

        let (name, value) = splitNamedValue("feature=target=linux", "--cfg")
        @Expect(name, "feature")
        @Expect(value, "target=linux")
    }

    @TestCase
    func runtimeErrorsDoNotIncludeCommandUsage(): Unit {
        let parseError = cliErrorText("unknown option", true)
        let runtimeError = cliErrorText("missing input file", false)
        @Expect(parseError.contains("usage:"), true)
        @Expect(runtimeError, "error: missing input file")
        @Expect(runtimeError.contains("usage:"), false)
    }

    @TestCase
    func diffParsesApiDenyFlagsAndRejectsGenerationOnlyOptions(): Unit {
        let strict = parseNewCli(["diff", "--baseline", "old.json", "--current", "new.json",
            "--deny-breaking-api", "--format", "json"])
        @Expect(strict.denyBreakingApi, true)
        @Expect(strict.diffFormat, "json")
        let markdown = parseNewCli(["diff", "old.json", "new.json", "--format", "markdown"])
        @Expect(markdown.diffFormat, "markdown")
        @ExpectThrows[IllegalArgumentException](parseNewCli([
            "diff", "old.json", "new.json", "--format", "html"]))
        let potential = parseNewCli(["diff", "old.json", "new.json",
            "--deny-potentially-breaking-api"])
        @Expect(potential.denyPotentiallyBreakingApi, true)
        @ExpectThrows[IllegalArgumentException](parseNewCli([
            "diff", "old.json", "new.json", "--check-examples"]))
        @ExpectThrows[IllegalArgumentException](parseNewCli([
            "diff", "old.json", "new.json", "--semantic", "source"]))
        @ExpectThrows[IllegalArgumentException](parseNewCli([
            "diff", "old.json", "new.json", "--doc-version", "v1"]))
        @ExpectThrows[IllegalArgumentException](parseNewCli([
            "diff", "old.json", "new.json", "--stdlib-doc-version", "1.2.0"]))
        @ExpectThrows[IllegalArgumentException](parseNewCli([
            "diff", "old.json", "new.json", "--stdlib-doc-base-url",
            "https://docs.example.test/1.2.0/libs/std"]))
    }

    @TestCase
    func checkExamplesIsAnExplicitGenerationOption(): Unit {
        let options = parseNewCli(["check", "--check-examples"])
        @Expect(options.checkExamples, true)
        @ExpectThrows[IllegalArgumentException](parseNewCli([
            "render", "--input", "doc-ir", "--check-examples"]))
    }

    @TestCase
    func verifyAndExportAcceptOnlyTheirStrictContracts(): Unit {
        let verify = parseNewCli(["verify", "--input", "doc-ir"])
        @Expect(verify.command, "verify")
        @Expect(verify.input, Some("doc-ir"))
        @ExpectThrows[IllegalArgumentException](parseNewCli(["verify"]))
        @ExpectThrows[IllegalArgumentException](parseNewCli(["verify", "--input", ""]))
        @ExpectThrows[IllegalArgumentException](parseNewCli(["verify", "--input", "doc-ir", "--stdout"]))
        @ExpectThrows[IllegalArgumentException](parseNewCli(["verify", "--input", "doc-ir", "--max-doc-ir-mib", "8"]))

        let exported = parseNewCli(["export", "--input", "doc-ir", "--format", "json", "--stdout"])
        @Expect(exported.command, "export")
        @Expect(exported.input, Some("doc-ir"))
        @Expect(exported.formats.toArray(), ["json"])
        @Expect(exported.stdout, true)
        let reordered = parseNewCli(["export", "--stdout", "--format", "json", "--input", "doc-ir"])
        @Expect(reordered.command, "export")
        @ExpectThrows[IllegalArgumentException](parseNewCli(["export", "--input", "doc-ir", "--format", "json"]))
        @ExpectThrows[IllegalArgumentException](parseNewCli(["export", "--input", "doc-ir", "--format", "html", "--stdout"]))
        @ExpectThrows[IllegalArgumentException](parseNewCli(["export", "--input", "doc-ir", "--stdout"]))
        @ExpectThrows[IllegalArgumentException](parseNewCli(["export", "--input", "doc-ir", "--format", "json", "--stdout", "--output", "out"]))
    }

    @TestCase
    func chirOptionsAreExplicitAndCommandScoped(): Unit {
        let options = parseNewCli(["generate", "--semantic", "chir", "--cjc", "custom-cjc",
            "--chir-worker", "custom-worker", "--chir-import-path", "dep-a",
            "--chir-import-path", "dep-b"])
        @Expect(options.semanticMode, "chir")
        @Expect(options.cjcExecutable, "custom-cjc")
        @Expect(options.chirWorkerExecutable, Some("custom-worker"))
        @Expect(options.chirImportPaths.toArray(), ["dep-a", "dep-b"])
        // CHIR is the command-line default, so compiler/worker options need no
        // explicit --semantic, while source mode still rejects them.
        @Expect(parseNewCli(["generate", "--cjc", "custom-cjc"]).semanticMode, "chir")
        @Expect(parseNewCli(["generate", "--chir-worker", "worker"]).semanticMode, "chir")
        @ExpectThrows[IllegalArgumentException](parseNewCli([
            "generate", "--semantic", "source", "--chir-worker", "worker"]))
        // serve shares the semantic switch; offline and analysis commands do not.
        @Expect(parseNewCli(["serve", "--semantic", "source"]).semanticMode, "source")
        @ExpectThrows[IllegalArgumentException](parseNewCli(["render", "--semantic", "chir"]))
    }
}

private func numericError(args: Array<String>): String {
    var message = ""
    try {
        let _ = parseNewCli(args)
    } catch (error: IllegalArgumentException) {
        message = error.message
    }
    message
}

@Test
class CliNumericOptionTest {
    @TestCase
    func numericOptionsRejectNonIntegersByName(): Unit {
        for (option in ["--jobs", "--max-doc-ir-mib", "--min-symbol-coverage",
            "--min-parameter-coverage"]) {
            for (value in ["abc", "1.5", "", "0x10"]) {
                let message = numericError(["check", option, value])
                @Expect(message, "${option} must be an integer")
                @Expect(message.contains("convert failed"), false)
            }
        }
        // Range failures keep their existing messages.
        @Expect(numericError(["check", "--jobs", "0"]), "--jobs must be in 1..64")
        @Expect(numericError(["check", "--max-doc-ir-mib", "65"]), "max-doc-ir-mib must be in 1..64")
        @Expect(numericError(["check", "--min-symbol-coverage", "101"]),
            "coverage thresholds must be in 0..100")
        @Expect(numericError(["serve", "--port", "abc"]), "--port must be an integer in 0..65535")
    }

    @TestCase
    func readerFormatOptionEnforcesScopeAndExclusivity(): Unit {
        let genReader = parseNewCli(["generate", "--format", "reader", "--output", "out"])
        @Expect(orderedFormats(genReader), ["reader"])
        let genReaderJson = parseNewCli(["generate", "--format", "json", "--format", "reader", "--output", "out"])
        @Expect(orderedFormats(genReaderJson), ["reader", "json"])
        let renderReader = parseNewCli(["render", "--input", "doc-ir", "--format", "reader", "--output", "out"])
        @Expect(orderedFormats(renderReader), ["reader"])
        @ExpectThrows[IllegalArgumentException](parseNewCli(["generate", "--format", "reader", "--stdout"]))
        @ExpectThrows[IllegalArgumentException](parseNewCli(["generate", "--format", "reader", "--all-languages"]))
        @ExpectThrows[IllegalArgumentException](parseNewCli(["generate", "--format", "reader", "--agent-full"]))
        @ExpectThrows[IllegalArgumentException](parseNewCli(["generate", "--format", "reader", "--format", "html"]))
        @ExpectThrows[IllegalArgumentException](parseNewCli(["render", "--input", "doc-ir", "--format", "reader", "--format", "markdown"]))
        @ExpectThrows[IllegalArgumentException](parseNewCli(["serve", "--format", "reader"]))
    }
}
