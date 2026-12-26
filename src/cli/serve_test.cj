protected package cjdoc.cli

import std.sync.AtomicBool
import std.unittest.*
import std.unittest.testmacro.*

@Test
class ServePreviewSuite {
    @TestCase
    func serveStateTracksBuildingAndGenerationAcrossTransitions(): Unit {
        let state = ServeState()
        let initial = String.fromUtf8(state.statusJson(8080))
        @Expect(initial.contains("\"schemaVersion\":\"cjdoc.serve-status/1\""), true)
        @Expect(initial.contains("\"status\":\"ok\""), true)
        @Expect(initial.contains("\"building\":false"), true)
        @Expect(initial.contains("\"generation\":0"), true)

        state.beginBuild()
        let during = String.fromUtf8(state.statusJson(8080))
        @Expect(during.contains("\"building\":true"), true)
        @Expect(during.contains("\"generation\":0"), true)

        state.markBuild(0)
        let ready = String.fromUtf8(state.statusJson(8080))
        @Expect(ready.contains("\"status\":\"ok\""), true)
        @Expect(ready.contains("\"building\":false"), true)
        @Expect(ready.contains("\"builds\":1"), true)
        @Expect(ready.contains("\"successfulBuilds\":1"), true)
        @Expect(ready.contains("\"generation\":1"), true)

        state.beginBuild()
        state.markFailure("bad \"toml\"\n<script>")
        let failed = String.fromUtf8(state.statusJson(8080))
        @Expect(failed.contains("\"status\":\"error\""), true)
        @Expect(failed.contains("\"building\":false"), true)
        @Expect(failed.contains("\"builds\":2"), true)
        @Expect(failed.contains("\"successfulBuilds\":1"), true)
        @Expect(failed.contains("\"generation\":1"), true)
        @Expect(failed.contains("\"lastError\":\"bad \\\"toml\\\"\\n<script>\""), true)
    }

    @TestCase
    func liveReloadInjectionUpgradesCspAddsStylesheetAndIsIdempotent(): Unit {
        let html = "<!doctype html><html><head>" +
            "<meta http-equiv=\"Content-Security-Policy\" content=\"default-src &#39;none&#39;; script-src &#39;self&#39; file:; style-src &#39;self&#39; file:; img-src &#39;self&#39; file:; base-uri &#39;none&#39;; form-action &#39;none&#39;\">" +
            "</head><body><h1>Hi</h1></body></html>"
        let injected = String.fromUtf8(injectServeLiveReload(html.toArray(), generation: 3))
        let expectedTag = serveReloadScriptTag(3)
        @Expect(injected.contains("form-action &#39;none&#39;; connect-src &#39;self&#39;"), true)
        @Expect(injected.contains(SERVE_RELOAD_CSS_TAG), true)
        @Expect(injected.indexOf(SERVE_RELOAD_CSS_TAG).getOrThrow() <
            injected.indexOf("</head>").getOrThrow(), true)
        @Expect(injected.contains(expectedTag), true)
        let tagPos = injected.indexOf(expectedTag).getOrThrow()
        let closePos = injected.indexOf("</body>").getOrThrow()
        @Expect(tagPos < closePos, true)
        // Re-injecting does not duplicate tags or CSP directives.
        @Expect(String.fromUtf8(injectServeLiveReload(injected.toArray(), generation: 4)), injected)

        let upper = "<html><BODY><p>ok</p></BODY></html>"
        let injectedUpper = String.fromUtf8(injectServeLiveReload(upper.toArray(), generation: 1))
        @Expect(injectedUpper.indexOf(serveReloadScriptTag(1)).getOrThrow() <
            injectedUpper.indexOf("</BODY>").getOrThrow(), true)

        let fragment = "<h1>No body tag</h1>"
        let injectedFragment = String.fromUtf8(injectServeLiveReload(fragment.toArray(), generation: 2))
        @Expect(injectedFragment.endsWith("\n" + serveReloadScriptTag(2) + "\n"), true)
    }

    @TestCase
    func liveReloadOptionIsScopedToServeCommand(): Unit {
        let options = parseNewCli(["serve", "--port", "0", "--live-reload"])
        @Expect(options.serveLiveReload, true)
        let defaults = parseNewCli(["serve"])
        @Expect(defaults.serveLiveReload, false)
        @ExpectThrows[IllegalArgumentException](parseNewCli(["generate", "--live-reload"]))
        @ExpectThrows[IllegalArgumentException](parseNewCli(["check", "--live-reload"]))
        @ExpectThrows[IllegalArgumentException](parseNewCli(["render", "--input", "docs.json", "--live-reload"]))
    }

    @TestCase
    func liveReloadScriptUsesTextContentWithoutInlineStylesOrInnerHtml(): Unit {
        @Expect(SERVE_RELOAD_SCRIPT.contains("/__cjdoc/status.json"), true)
        @Expect(SERVE_RELOAD_SCRIPT.contains("data-generation"), true)
        @Expect(SERVE_RELOAD_SCRIPT.contains("el.textContent = text"), true)
        @Expect(SERVE_RELOAD_SCRIPT.contains("innerHTML"), false)
        @Expect(SERVE_RELOAD_SCRIPT.contains(".style."), false)
        @Expect(SERVE_RELOAD_STYLESHEET.contains(".cjdoc-live-reload-banner"), true)
    }

    @TestCase
    func serveStateCoordinatesSiteReadsAndCommits(): Unit {
        let state = ServeState()
        let committed = AtomicBool(false)
        @Expect(state.withSiteRead({ gen => gen }), 0)
        state.withSiteCommit({ => committed.store(true) })
        let observed = state.withSiteRead({ gen =>
            if (committed.load()) { gen } else { -1 }
        })
        @Expect(observed, 1)
    }
}
