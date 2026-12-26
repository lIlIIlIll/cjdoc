protected package cjdoc.cli

import cjdoc.filesystem.{
    ensureNoSymbolicLinkAncestors, ensureRegularNonSymlink, pathContains, readFileBounded}
import cjdoc.output.{isSafeOutputPath, prepareOutputAndCacheDirectories}
import cjdoc.model.DOC_IR_MAX_OUTPUT_ARTIFACT_BYTES
import std.collection.*
import std.fs.*
import std.net.*
import std.process.*
import std.sync.{AtomicBool, Mutex, ReadWriteLock}

internal let SERVE_REQUEST_LIMIT: Int64 = 64 * 1024
internal let SERVE_FILE_LIMIT: Int64 = DOC_IR_MAX_OUTPUT_ARTIFACT_BYTES
internal let SERVE_ACCEPT_TIMEOUT = Some(Duration.second / 4)
internal let SERVE_WATCH_POLL_MS: Int64 = 150
internal let SERVE_DEBOUNCE_MS: Int64 = 250
internal let SERVE_MAX_DEBOUNCE_MS: Int64 = 1500
internal let SERVE_RELOAD_CSS_TAG = "<link rel=\"stylesheet\" href=\"/__cjdoc/reload.css\">"
internal let SERVE_RELOAD_SCRIPT_PREFIX = "<script defer src=\"/__cjdoc/reload.js\""

internal func serveReloadScriptTag(generation: Int64): String {
    "${SERVE_RELOAD_SCRIPT_PREFIX} data-generation=\"${generation}\"></script>"
}

internal let SERVE_RELOAD_STYLESHEET: String = """
.cjdoc-live-reload-banner {
  position: fixed;
  right: 16px;
  bottom: 16px;
  z-index: 2147483647;
  max-width: min(480px, calc(100vw - 32px));
  padding: 8px 12px;
  border-radius: 8px;
  font-family: system-ui, -apple-system, sans-serif;
  font-size: 13px;
  line-height: 1.4;
  box-shadow: 0 4px 16px rgba(0, 0, 0, 0.18);
  background: #1e293b;
  color: #f8fafc;
  display: none;
}
.cjdoc-live-reload-banner--visible {
  display: block;
}
.cjdoc-live-reload-banner--error {
  background: #991b1b;
}
"""

internal let SERVE_RELOAD_SCRIPT: String = """
(() => {
  const STATUS_URL = '/__cjdoc/status.json';
  const POLL_MS = 500;
  const scriptEl = document.currentScript || document.querySelector('script[src="/__cjdoc/reload.js"]');
  const embeddedGen = scriptEl ? Number(scriptEl.getAttribute('data-generation')) : NaN;
  let baselineGeneration = Number.isFinite(embeddedGen) ? embeddedGen : null;
  let banner = null;

  function ensureBanner() {
    if (banner) { return banner; }
    banner = document.createElement('div');
    banner.id = 'cjdoc-live-reload-status';
    banner.className = 'cjdoc-live-reload-banner';
    banner.setAttribute('aria-live', 'polite');
    document.body.appendChild(banner);
    return banner;
  }

  function showNotice(text, isError) {
    const el = ensureBanner();
    el.setAttribute('role', isError ? 'alert' : 'status');
    el.className = isError
      ? 'cjdoc-live-reload-banner cjdoc-live-reload-banner--visible cjdoc-live-reload-banner--error'
      : 'cjdoc-live-reload-banner cjdoc-live-reload-banner--visible';
    el.textContent = text;
  }

  function hideNotice() {
    if (banner) { banner.className = 'cjdoc-live-reload-banner'; }
  }

  async function poll() {
    try {
      const response = await fetch(STATUS_URL, { cache: 'no-store' });
      if (!response.ok) { return; }
      const data = await response.json();
      const generation = typeof data.generation === 'number'
        ? data.generation : Number(data.successfulBuilds || 0);
      if (baselineGeneration === null) { baselineGeneration = generation; }
      if (data.building) {
        showNotice('cjdoc serve: rebuilding documentation...', false);
      } else if (data.status === 'error') {
        const detail = typeof data.lastError === 'string' && data.lastError
          ? data.lastError : 'documentation build failed';
        showNotice('cjdoc serve: ' + detail, true);
      } else if (generation > baselineGeneration) {
        window.location.reload();
        return;
      } else {
        hideNotice();
      }
    } catch (_) {
      // Preview server may be restarting; retry on next interval.
    }
  }

  window.setInterval(poll, POLL_MS);
  poll();
})();
"""

internal class ServeSnapshot {
    let entries: HashMap<String, String>
    let paths: ArrayList<String>

    init(entries: HashMap<String, String>, paths: ArrayList<String>) {
        this.entries = entries
        this.paths = paths
    }
}

internal class ServeState {
    private let lock = Mutex()
    private let siteLock = ReadWriteLock()
    var buildCount: Int64 = 0
    var successfulBuildCount: Int64 = 0
    var committedGeneration: Int64 = 0
    var building = false
    var lastError = ""

    func withSiteRead<T>(body: (Int64) -> T): T {
        synchronized(siteLock.readLock) {
            let generation = synchronized(lock) { committedGeneration }
            body(generation)
        }
    }

    func withSiteCommit(commit: () -> Unit): Unit {
        synchronized(siteLock.writeLock) {
            commit()
            synchronized(lock) {
                committedGeneration++
            }
        }
    }

    func beginBuild(): Unit {
        synchronized(lock) {
            building = true
        }
    }

    func markBuild(result: Int64): Unit {
        synchronized(lock) {
            building = false
            buildCount++
            if (result == 0) {
                successfulBuildCount++
                lastError = ""
            } else {
                lastError = "documentation build failed"
            }
        }
    }

    func markException(): Unit {
        synchronized(lock) {
            building = false
            buildCount++
            lastError = "documentation build failed"
        }
    }

    func markFailure(message: String): Unit {
        synchronized(lock) {
            building = false
            buildCount++
            lastError = message
        }
    }

    func statusJson(port: Int64): Array<Byte> {
        synchronized(lock) {
            let status = if (lastError.isEmpty()) { "ok" } else { "error" }
            let buildingText = if (building) { "true" } else { "false" }
            let generation = if (committedGeneration > successfulBuildCount) {
                committedGeneration
            } else { successfulBuildCount }
            ("{\"schemaVersion\":\"cjdoc.serve-status/1\",\"status\":\"${status}\",\"port\":${port}," +
                "\"builds\":${buildCount},\"successfulBuilds\":${successfulBuildCount}," +
                "\"generation\":${generation},\"building\":${buildingText}," +
                "\"lastError\":\"${serveJsonEscape(lastError)}\"}\n").toArray()
        }
    }
}

private func serveWatchedFile(info: FileInfo): Bool {
    if (!info.isRegular() || info.isSymbolicLink() || info.isHidden()) { return false }
    info.name == "cjpm.toml" || info.name == "cjpm.lock" || info.name == "cjdoc.toml" ||
        info.path.extensionName == "cj" || info.path.extensionName == "md"
}
private func servePathMatchesExclusion(path: Path, excludedDirectories: ArrayList<String>): Bool {
    let candidate = canonicalize(path).toString()
    for (excluded in excludedDirectories) {
        if (candidate == excluded) { return true }
    }
    false
}

private func collectServeSnapshotInDirectory(directory: Path, entries: HashMap<String, String>,
    paths: ArrayList<String>, excludedDirectories: ArrayList<String>): Unit {
    for (info in Directory.readFrom(directory)) {
        if (info.isSymbolicLink() || info.isHidden()) { continue }
        if (info.isDirectory()) {
            if (info.name != "target" && info.name != ".git" &&
                !servePathMatchesExclusion(info.path, excludedDirectories)) {
                collectServeSnapshotInDirectory(info.path, entries, paths, excludedDirectories)
            }
            continue
        }
        if (serveWatchedFile(info)) {
            let path = info.path.toString()
            entries[path] = "${info.size}:${info.lastModificationTime.toString()}"
            paths.add(path)
        }
    }
}


private func collectServeSnapshot(root: Path, excludedDirectories: ArrayList<String>): ServeSnapshot {
    let entries = HashMap<String, String>()
    let paths = ArrayList<String>()
    collectServeSnapshotInDirectory(root, entries, paths, excludedDirectories)
    ServeSnapshot(entries, paths)
}

private func serveSnapshotsEqual(first: ServeSnapshot, second: ServeSnapshot): Bool {
    if (first.paths.size != second.paths.size) { return false }
    for (path in first.paths) {
        match (second.entries.get(path)) {
            case Some(value) => match (first.entries.get(path)) {
                case Some(previous) => if (previous != value) { return false }
                case None => return false
            }
            case None => return false
        }
    }
    true
}

private func serveJsonEscape(value: String): String {
    let out = StringBuilder()
    for (rune in value.runes()) {
        match (rune) {
            case '"' => out.append("\\\"")
            case '\\' => out.append("\\\\")
            case '\n' => out.append("\\n")
            case '\r' => out.append("\\r")
            case '\t' => out.append("\\t")
            case _ => out.append(rune)
        }
    }
    out.toString()
}

private func serveStatusJson(state: ServeState, port: Int64): Array<Byte> {
    state.statusJson(port)
}

private func upgradePreviewCsp(html: String): String {
    let lowered = html.toAsciiLower()
    let marker = "http-equiv=\"content-security-policy\""
    let metaStart = match (lowered.indexOf(marker)) {
        case Some(index) => index
        case None => return html
    }
    let tagEnd = match (lowered.indexOf(">", metaStart)) {
        case Some(index) => index
        case None => return html
    }
    let contentAttr = "content=\""
    let contentStart = match (lowered.indexOf(contentAttr, metaStart)) {
        case Some(index) =>
            if (index >= tagEnd) { return html }
            index + contentAttr.size
        case None => return html
    }
    let contentEnd = match (lowered.indexOf("\"", contentStart)) {
        case Some(index) =>
            if (index >= tagEnd) { return html }
            index
        case None => return html
    }
    let policy = lowered[contentStart..contentEnd]
    if (policy.contains("connect-src")) { return html }
    // Always prepend a directive separator: HtmlWriter escapes apostrophes as
    // `&#39;`, so a trailing `;` in the raw HTML attribute can be an entity
    // terminator rather than a CSP directive separator.
    html[0..contentEnd] + "; connect-src &#39;self&#39;" + html[contentEnd..html.size]
}

internal func injectServeLiveReload(content: Array<Byte>, generation!: Int64 = 0): Array<Byte> {
    let original = try { String.fromUtf8(content) } catch (_: Exception) { return content }
    if (original.contains(SERVE_RELOAD_SCRIPT_PREFIX)) { return content }
    var text = upgradePreviewCsp(original)
    if (!text.contains(SERVE_RELOAD_CSS_TAG)) {
        let cssInjection = "\n" + SERVE_RELOAD_CSS_TAG + "\n"
        match (text.toAsciiLower().indexOf("</head>")) {
            case Some(index) =>
                text = text[0..index] + cssInjection + text[index..text.size]
            case None =>
                text = cssInjection + text
        }
    }
    let scriptInjection = "\n" + serveReloadScriptTag(generation) + "\n"
    match (text.toAsciiLower().lastIndexOf("</body>")) {
        case Some(index) =>
            (text[0..index] + scriptInjection + text[index..text.size]).toArray()
        case None =>
            (text + scriptInjection).toArray()
    }
}
private func serveContentType(path: String): String {
    if (path.endsWith(".html")) { return "text/html; charset=utf-8" }
    if (path.endsWith(".css")) { return "text/css; charset=utf-8" }
    if (path.endsWith(".js")) { return "text/javascript; charset=utf-8" }
    if (path.endsWith(".json")) { return "application/json; charset=utf-8" }
    if (path.endsWith(".svg")) { return "image/svg+xml" }
    if (path.endsWith(".png")) { return "image/png" }
    if (path.endsWith(".jpg") || path.endsWith(".jpeg")) { return "image/jpeg" }
    if (path.endsWith(".gif")) { return "image/gif" }
    "application/octet-stream"
}

private func serveResponse(socket: TcpSocket, status: String, contentType: String,
    body: Array<Byte>, headOnly!: Bool = false, location!: String = ""): Unit {
    let redirect = if (location.isEmpty()) { "" } else { "Location: ${location}\r\n" }
    let header = "HTTP/1.1 ${status}\r\nContent-Type: ${contentType}\r\n" + redirect +
        "Content-Length: ${body.size}\r\nCache-Control: no-cache\r\nConnection: close\r\n\r\n"
    socket.write(header.toArray())
    if (!headOnly) { socket.write(body) }
}

private func serveError(socket: TcpSocket, status: String, message: String, headOnly!: Bool = false): Unit {
    let body = "${status}\n${message}\n".toArray()
    // A client can disconnect after any read or write. Reporting its error is
    // best-effort: another failed write must never escape into the accept loop.
    try {
        serveResponse(socket, status, "text/plain; charset=utf-8", body, headOnly: headOnly)
    } catch (_: Exception) { () }
}

private func readServeRequest(socket: TcpSocket): String {
    let bytes = ArrayList<Byte>()
    let buffer = Array<Byte>(4096, repeat: 0)
    var request = ""
    while (bytes.size < SERVE_REQUEST_LIMIT && !request.contains("\r\n\r\n")) {
        let count = socket.read(buffer)
        if (count <= 0) { break }
        for (byte in buffer[0..count]) { bytes.add(byte) }
        request = String.fromUtf8(bytes.toArray())
    }
    request
}

private func serveHexDigit(value: Byte): Int64 {
    if (value >= b'0' && value <= b'9') { return Int64(value - b'0') }
    if (value >= b'a' && value <= b'f') { return Int64(value - b'a') + 10 }
    if (value >= b'A' && value <= b'F') { return Int64(value - b'A') + 10 }
    -1
}

private func servePercentDecode(value: String): String {
    let source = value.toArray()
    let decoded = ArrayList<Byte>()
    var index: Int64 = 0
    while (index < source.size) {
        let byte = source[index]
        if (byte != b'%') {
            decoded.add(byte)
            index++
            continue
        }
        if (index + 2 >= source.size) { throw IllegalArgumentException("invalid URL path encoding") }
        let high = serveHexDigit(source[index + 1])
        let low = serveHexDigit(source[index + 2])
        if (high < 0 || low < 0) { throw IllegalArgumentException("invalid URL path encoding") }
        let decodedByte = UInt8(high * 16 + low)
        if (decodedByte == b'/' || decodedByte == b'\\' || decodedByte < 0x20 || decodedByte == 0x7F) {
            throw IllegalArgumentException("unsafe encoded HTTP path byte")
        }
        decoded.add(decodedByte)
        index += 3
    }
    try { String.fromUtf8(decoded.toArray()) } catch (_: Exception) {
        throw IllegalArgumentException("invalid URL path encoding")
    }
}

private struct ServeRequestPath {
    let relative: String
    let headOnly: Bool
    let directory: Bool
    let encodedPath: String
    let query: String

    init(path: String, encodedPath: String, query: String, headOnly: Bool) {
        relative = path.removePrefix("/")
        directory = path.endsWith("/")
        this.encodedPath = encodedPath
        this.query = query
        this.headOnly = headOnly
    }
}

private func serveRequestPath(request: String): ServeRequestPath {
    let lines = request.split("\r\n")
    if (lines.isEmpty()) { throw IllegalArgumentException("empty HTTP request") }
    let fields = lines[0].split(" ")
    if (fields.size != 3 || (fields[0] != "GET" && fields[0] != "HEAD") || fields[2] != "HTTP/1.1") {
        throw IllegalArgumentException("unsupported HTTP request")
    }
    let target = fields[1]
    for (byte in target.toArray()) {
        if (byte <= 0x20 || byte >= 0x7F || byte == b'#') { throw IllegalArgumentException("unsafe HTTP target") }
    }
    let queryOffset = target.indexOf(b'?').getOrDefault({ => target.size })
    let encodedPath = target[0..queryOffset]
    if (!encodedPath.startsWith("/") || encodedPath.startsWith("//") || encodedPath.contains("\\")) {
        throw IllegalArgumentException("unsafe HTTP path")
    }
    let rawPath = servePercentDecode(encodedPath)
    if (!rawPath.startsWith("/") || rawPath.contains("\\") ||
        rawPath.contains("..") || rawPath.contains("\u{0000}")) {
        throw IllegalArgumentException("unsafe HTTP path")
    }
    ServeRequestPath(rawPath, encodedPath, target[queryOffset..target.size], fields[0] == "HEAD")
}

private func serveStaticFile(siteRoot: Path, relative: String): Path {
    if (!isSafeOutputPath(relative)) { throw IllegalArgumentException("unsafe static path") }
    let path = siteRoot.join(relative)
    ensureNoSymbolicLinkAncestors(path, "served artifact")
    ensureRegularNonSymlink(path, "served artifact")
    let canonicalRoot = canonicalize(siteRoot)
    let canonicalPath = canonicalize(path)
    if (!pathContains(canonicalRoot, canonicalPath)) {
        throw IllegalArgumentException("served artifact escaped site root")
    }
    canonicalPath
}

private enum ServeArtifactOutcome {
    | Served(Array<Byte>)
    | Redirect(String)
    | Missing
}

private func readServeArtifactLocked(siteRoot: Path, request: ServeRequestPath,
    liveReload: Bool, generation: Int64): (String, ServeArtifactOutcome) {
    let relative = if (request.directory) { request.relative + "index.html" } else { request.relative }
    let file = try { Some(serveStaticFile(siteRoot, relative)) } catch (_: Exception) { None<Path> }
    if (let Some(path) <- file) {
        let body = try { Some(readFileBounded(path, SERVE_FILE_LIMIT)) } catch (_: Exception) { None<Array<Byte>> }
        if (let Some(content) <- body) {
            let served = if (liveReload && relative.endsWith(".html")) {
                injectServeLiveReload(content, generation: generation)
            } else { content }
            return (relative, ServeArtifactOutcome.Served(served))
        }
    } else if (!request.directory) {
        let hasIndex = try {
            let _ = serveStaticFile(siteRoot, relative + "/index.html")
            true
        } catch (_: Exception) { false }
        if (hasIndex) {
            return (relative, ServeArtifactOutcome.Redirect(request.encodedPath + "/" + request.query))
        }
    }
    (relative, ServeArtifactOutcome.Missing)
}

private func serveArtifact(socket: TcpSocket, siteRoot: Path, state: ServeState,
    request: ServeRequestPath, liveReload: Bool): Unit {
    let (relative, outcome) = state.withSiteRead({ generation =>
        readServeArtifactLocked(siteRoot, request, liveReload, generation)
    })
    match (outcome) {
        case ServeArtifactOutcome.Served(served) =>
            serveResponse(socket, "200 OK", serveContentType(relative), served, headOnly: request.headOnly)
        case ServeArtifactOutcome.Redirect(location) =>
            serveResponse(socket, "308 Permanent Redirect", "text/plain; charset=utf-8", [],
                headOnly: request.headOnly, location: location)
        case ServeArtifactOutcome.Missing =>
            serveError(socket, "404 Not Found", "artifact not found", headOnly: request.headOnly)
    }
}

private func serveClient(socket: TcpSocket, siteRoot: Path, state: ServeState,
    port: Int64, liveReload: Bool): Unit {
    try {
        socket.readTimeout = Some(Duration.second * 5)
        let request = serveRequestPath(readServeRequest(socket))
        if (!request.directory && request.relative == "__cjdoc/status.json") {
            serveResponse(socket, "200 OK", "application/json; charset=utf-8",
                serveStatusJson(state, port), headOnly: request.headOnly)
        } else if (!request.directory && request.relative == "__cjdoc/reload.js") {
            serveResponse(socket, "200 OK", "text/javascript; charset=utf-8",
                SERVE_RELOAD_SCRIPT.toArray(), headOnly: request.headOnly)
        } else if (!request.directory && request.relative == "__cjdoc/reload.css") {
            serveResponse(socket, "200 OK", "text/css; charset=utf-8",
                SERVE_RELOAD_STYLESHEET.toArray(), headOnly: request.headOnly)
        } else {
            serveArtifact(socket, siteRoot, state, request, liveReload)
        }
    } catch (_: SocketTimeoutException) {
        serveError(socket, "408 Request Timeout", "request timed out")
    } catch (_: Exception) {
        serveError(socket, "400 Bad Request", "bad request")
    } finally {
        try { socket.close() } catch (_: Exception) { () }
    }
}

// One rebuild re-resolves the project configuration from the original command
// line, so [analysis] and [semantic] edits and removals take effect while CLI
// overrides keep winning. The output, cache, and listener stay fixed for the
// session: a change there would write somewhere the running server does not
// serve, so it is rejected with a restart hint and the old site is retained.
private func serveRebuildFromArguments(originalArgs: Array<String>, baselineOutput: String,
    baselineCache: ?String, state: ServeState, rebuild: ServeRebuild): Unit {
    let fresh = try {
        let parsed = reparseServeCommand(originalArgs)
        parsed.command = "generate"
        if (!parsed.formats.contains("html")) { parsed.formats.add("html") }
        parsed
    } catch (_: Exception) {
        state.markFailure("configuration is invalid; fix cjdoc.toml")
        eprintln("serve: configuration is invalid; keeping the last successful site")
        return
    }
    var moved = true
    try {
        let (output, cache) = prepareOutputAndCacheDirectories(
            selectedOutputDirectory(fresh), selectedSourceCacheDirectory(fresh))
        // The session serves one fixed location; a repositioned build would
        // silently publish outside the site this server is expecting.
        moved = !sameServeLocation(output, cache, baselineOutput, baselineCache)
    } catch (_: Exception) { moved = true }
    if (moved) {
        state.markFailure("output or cache location changed; restart serve")
        eprintln("serve: output or cache location changed; restart serve to use it; " +
            "keeping the last successful site")
        return
    }
    serveBuild(fresh, baselineOutput, baselineCache, state, rebuild)
}

private func sameServeLocation(output: String, cache: ?String,
    baselineOutput: String, baselineCache: ?String): Bool {
    if (output != baselineOutput) { return false }
    match ((cache, baselineCache)) {
        case (None, None) => return true
        case (Some(current), Some(previous)) => return current == previous
        case _ => return false
    }
}

private func serveBuild(options: NewCliOptions, output: String, cache: ?String,
    state: ServeState, rebuild: ServeRebuild): Unit {
    state.beginBuild()
    try {
        let result = rebuild(options, output, cache, false, { commit =>
            state.withSiteCommit(commit)
        })
        state.markBuild(result)
        if (result == 0) { eprintln("serve: generated html") }
        else { eprintln("serve: generated html with diagnostics") }
    } catch (_: Exception) {
        state.markException()
        eprintln("serve: rebuild failed; keeping the last successful site")
    }
}

@When[os == "Linux"]
private func serveBrowserCommand(url: String): (String, Array<String>) {
    ("xdg-open", [url])
}

@When[os == "macOS"]
private func serveBrowserCommand(url: String): (String, Array<String>) {
    ("open", [url])
}

@When[os == "Windows"]
private func serveBrowserCommand(url: String): (String, Array<String>) {
    ("cmd.exe", ["/c", "start", "", url])
}

private func launchServeBrowser(url: String): Unit {
    try {
        let (command, arguments) = serveBrowserCommand(url)
        let _ = launch(command, arguments)
    } catch (_: Exception) {
        eprintln("serve: unable to open a browser; visit ${url}")
    }
}


private func serveSnapshotExclusions(output: String, cache: ?String): ArrayList<String> {
    let exclusions = ArrayList<String>()
    exclusions.add(canonicalize(Path(output)).toString())
    match (cache) {
        case Some(path) => exclusions.add(canonicalize(Path(path)).toString())
        case None => ()
    }
    exclusions
}

private func serveDebounceSnapshot(projectRoot: Path, excludedDirectories: ArrayList<String>,
    initial: ServeSnapshot, stopFlag: AtomicBool): ServeSnapshot {
    var settled = initial
    var waitedMs: Int64 = 0
    while (!stopFlag.load() && waitedMs < SERVE_MAX_DEBOUNCE_MS) {
        sleep(Duration.millisecond * SERVE_DEBOUNCE_MS)
        waitedMs += SERVE_DEBOUNCE_MS
        let next = try {
            collectServeSnapshot(projectRoot, excludedDirectories)
        } catch (_: Exception) { return settled }
        if (serveSnapshotsEqual(settled, next)) { return next }
        settled = next
    }
    settled
}

private func serveWatchLoop(projectRoot: Path, excludedDirectories: ArrayList<String>,
    originalArgs: Array<String>, baselineOutput: String, baselineCache: ?String,
    state: ServeState, rebuild: ServeRebuild, initialSnapshot: ServeSnapshot,
    stopFlag: AtomicBool): Unit {
    var snapshot = initialSnapshot
    while (!stopFlag.load()) {
        sleep(Duration.millisecond * SERVE_WATCH_POLL_MS)
        if (stopFlag.load()) { break }
        let current = try {
            collectServeSnapshot(projectRoot, excludedDirectories)
        } catch (_: Exception) { continue }
        if (!serveSnapshotsEqual(snapshot, current)) {
            let settled = serveDebounceSnapshot(projectRoot, excludedDirectories, current, stopFlag)
            if (stopFlag.load()) { break }
            serveRebuildFromArguments(originalArgs, baselineOutput, baselineCache, state, rebuild)
            // Keep the pre-build settled snapshot so edits made while the
            // rebuild was running are detected on the next poll pass.
            snapshot = settled
        }
    }
}

protected type ServeRebuild = (NewCliOptions, String, ?String, Bool, (() -> Unit) -> Unit) -> Int64

protected func runServeCommand(options: NewCliOptions, rebuild: ServeRebuild): Int64 {
    let originalCommand = options.command
    options.command = "generate"
    if (!options.formats.contains("html")) { options.formats.add("html") }
    let output = selectedOutputDirectory(options)
    let requestedCache = selectedSourceCacheDirectory(options)
    let (preparedOutput, selectedCache) = prepareOutputAndCacheDirectories(output, requestedCache)
    let siteRoot = Path(preparedOutput).join("html")
    let requestedPort = options.servePort
    let liveReload = options.serveLiveReload
    let server = TcpServerSocket(bindAt: IPSocketAddress("127.0.0.1", UInt16(requestedPort)))
    let stopFlag = AtomicBool(false)
    var watcher: ?Future<Unit> = None
    try {
        server.reuseAddress = true
        try {
            server.bind()
        } catch (error: SocketException) {
            throw IllegalArgumentException("cannot listen on 127.0.0.1:${requestedPort}: ${error.message}")
        }
        let port = match (server.localAddress) {
            case address: IPSocketAddress => Int64(address.port)
            case _ => throw IllegalStateException("preview listener did not return an IP address")
        }
        let url = "http://127.0.0.1:${port}/"
        let state = ServeState()
        eprintln("serve: ${url}")
        serveBuild(options, preparedOutput, selectedCache, state, rebuild)
        if (options.serveOpen) { launchServeBrowser(url) }
        let projectRoot = canonicalize(Path(options.project))
        let excludedDirectories = serveSnapshotExclusions(preparedOutput, selectedCache)
        let initialSnapshot = collectServeSnapshot(projectRoot, excludedDirectories)
        let serveArgs = options.serveArgs
        watcher = Some(spawn {
            serveWatchLoop(projectRoot, excludedDirectories, serveArgs, preparedOutput,
                selectedCache, state, rebuild, initialSnapshot, stopFlag)
        })
        while (true) {
            try {
                let client = server.accept(timeout: SERVE_ACCEPT_TIMEOUT)
                serveClient(client, siteRoot, state, port, liveReload)
            } catch (_: SocketTimeoutException) { () }
        }
    } finally {
        stopFlag.store(true)
        if (let Some(handle) <- watcher) {
            try { handle.get() } catch (_: Exception) { () }
        }
        try { server.close() } catch (_: Exception) { () }
        options.command = originalCommand
    }
    0
}
