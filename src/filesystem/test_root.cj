protected package cjdoc.filesystem

import std.fs.*

// Test support: the checkout that owns the fixtures is a fact of the build, not of
// the process that runs the suites. `cjpm test` compiles these sources from this
// tree, but a test process may be started from any working directory, and a bare
// `unittest_bin` executable receives no project environment at all.
//
// Only compiled source positions identify that checkout. The executable may be
// relocated below a different checkout even when its path is absolute. Avoid a
// global cache: this file is linked into the product but only tests call this.
private let TEST_ROOT_MANIFEST = "cjpm.toml"
private let TEST_ROOT_MANIFEST_MARKER = "name = \"cjdoc\""
private let TEST_ROOT_MAIN_SOURCE = "src/main.cj"

protected func testRepositoryRoot(): Path {
    try {
        throw Exception("cjdoc test root anchor")
    } catch (error: Exception) {
        for (element in error.getStackTrace()) {
            if (!element.fileName.isEmpty()) {
                if (let Some(root) <- repositoryRootAbove(element.fileName)) { return root }
            }
        }
    }
    throw IllegalStateException("cjdoc test root: no checkout above the compiled source positions")
}

private func repositoryRootAbove(anchor: String): ?Path {
    if (!Path(anchor).isAbsolute()) { return None }
    var directory = Path(anchor).parent
    var found: ?Path = None
    var searching = true
    while (searching) {
        if (isTestCheckout(directory)) {
            found = Some(canonicalize(directory))
            searching = false
        } else {
            let parent = directory.parent
            if (parent.toString() == directory.toString()) {
                searching = false
            } else {
                directory = parent
            }
        }
    }
    found
}

private func isTestCheckout(directory: Path): Bool {
    let manifest = directory.join(TEST_ROOT_MANIFEST)
    if (!exists(manifest) || !exists(directory.join(TEST_ROOT_MAIN_SOURCE))) { return false }
    // The upward walk may pass directories whose manifest this process cannot read;
    // an unreadable candidate is simply not this checkout.
    try {
        String.fromUtf8(File.readFrom(manifest)).contains(TEST_ROOT_MANIFEST_MARKER)
    } catch (_: Exception) {
        false
    }
}
