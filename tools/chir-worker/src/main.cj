package cjdoc_chir_worker

import std.collection.*
import std.fs.*

import stdx.chir.*
import cjdoc_chir_protocol.*

private let MAX_CHIR_ARTIFACT_BYTES: Int64 = 128 * 1024 * 1024

main(args: Array<String>): Int64 {
    if (args.size == 1 && args[0] == "--version") {
        println("cjdoc-chir-worker " + CJDOC_PRODUCT_VERSION)
        return 0
    }
    if (args.size == 1 && args[0] == "--protocol-version") {
        println(CHIR_WORKER_PROTOCOL)
        return 0
    }
    if (args.size != 3 || args[0] != "--internal-chir-analyze") { return 2 }
    runChirAnalyzeWorker(args[1], args[2])
}

internal func runChirAnalyzeWorker(requestPath: String, responsePath: String): Int64 {
    let response = Path(responsePath)
    try {
        let request = Path(requestPath)
        validateChirWorkerFile(request)
        let root = request.parent
        let fields = readChirWorkerRequest(readTextBounded(request, MAX_CHIR_REQUEST_BYTES))
        let compiler = requiredChirWorkerField(fields, "compiler")
        let moduleName = requiredChirWorkerField(fields, "module")
        let packageName = requiredChirWorkerField(fields, "package")
        let sources = chirWorkerFields(fields, "source")
        if (sources.isEmpty()) { throw IllegalArgumentException("CHIR worker source set is empty") }
        for (pathValue in sources) { validateChirWorkerStagedFile(root, Path(pathValue)) }
        let output = root.join("chir-out")
        Directory.create(output)
        let args = ArrayList<String>()
        args.add(all: chirWorkerFields(fields, "compiler-option"))
        args.add("--emit-chir=raw")
        args.add("--output-type"); args.add("staticlib")
        args.add("--module-name"); args.add(moduleName)
        args.add("--output-dir"); args.add(output.toString())
        args.add("-o"); args.add("package.chir")
        for (pathValue in chirWorkerFields(fields, "import")) {
            args.add("--import-path"); args.add(pathValue)
        }
        for (cfgValue in chirWorkerFields(fields, "cfg")) {
            args.add("--cfg"); args.add(cfgValue)
        }
        for (pathValue in sources) { args.add(pathValue) }
        let (exitCode, stdout, stderr) = try {
            executeWithBoundedOutput(compiler, args.toArray(), workingDirectory: Some(root))
        } catch (error: Exception) {
            writeChirWorkerFailure(response, "CJDOC2101: compiler is unavailable: " + error.message)
            return 0
        }
        if (exitCode != 0) {
            writeChirWorkerFailure(response, "CJDOC2103: compiler failed: " +
                boundedWorkerCompilerOutput(stdout, stderr, root))
            return 0
        }
        let artifact = output.join("package.chir")
        let info = FileInfo(artifact)
        if (!info.isRegular() || info.isSymbolicLink() || info.size <= 0) {
            writeChirWorkerFailure(response, "CJDOC2104: compiler produced no valid raw CHIR artifact")
            return 0
        }
        let bytes = readFileBounded(artifact, MAX_CHIR_ARTIFACT_BYTES)
        let summary = deserializeAndSummarizeChir(bytes, packageName)
        writeChirWorkerSuccess(response, summary)
        0
    } catch (error: Exception) {
        try { writeChirWorkerFailure(response, "CJDOC2104: " + error.message) } catch (_: Exception) {}
        1
    }
}

private func deserializeAndSummarizeChir(bytes: Array<Byte>, packageName: String): ChirWorkerSummary {
    unsafe {
        let handle = acquireArrayRawData(bytes)
        try {
            let chirPackage = deserializePackage(handle.pointer, bytes.size)
            let summary = ChirWorkerSummary()
            let methodIndices = HashMap<Function, Int64>()
            for (value in chirPackage.functions) {
                if (value.isCompilerAdd() || value.isImported() || value.packageName != packageName) { continue }
                summary.functionCount++
                if (value.srcCodeName.isEmpty()) { continue }
                var ownerKind = "none"
                var ownerPackageName = ""
                var ownerName = ""
                var targetPackageName = ""
                var targetName = ""
                match (value.declaredParent) {
                    case Some(owner) =>
                        match (owner) {
                            case extendDef: ExtendDef =>
                                ownerKind = "extend"
                                ownerPackageName = extendDef.packageName
                                let target = chirCustomTypeIdentity(extendDef.extendedType)
                                targetPackageName = target[0]
                                targetName = target[1]
                            case _ =>
                                ownerKind = "type"
                                ownerPackageName = owner.packageName
                                ownerName = owner.srcCodeName
                        }
                    case None => ()
                }
                let funcType = value.funcSrcCodeType
                summary.functionRecords.add(ChirWorkerFunctionRecord(
                    value.packageName, value.srcCodeName, ownerKind, ownerPackageName, ownerName,
                    targetPackageName, targetName, value.genericTypeParams.size,
                    funcType.paramTypes.size))
                let nodes = ArrayList<ChirTypeNode>()
                for (parameterType in funcType.paramTypes) {
                    appendChirTypeNodes(nodes, parameterType, 0)
                }
                // The final type argument is the return type; the earlier ones
                // are the parameters, which were emitted above.
                let typeArgs = funcType.typeArgs
                if (typeArgs.size > funcType.paramTypes.size) {
                    appendChirTypeNodes(nodes, typeArgs[typeArgs.size - 1], 0)
                }
                // The signature record carries the same owner shape as the
                // function record, including the extension target, so the
                // provider can match it to its declaration the same way.
                if (ownerKind == "type" && value.isInstanceMemberMethod()) {
                    methodIndices[value] = summary.signatureRecords.size
                }
                summary.signatureRecords.add(ChirWorkerSignatureRecord(
                    value.packageName, value.srcCodeName, ownerKind, ownerPackageName, ownerName,
                    targetPackageName, targetName, value.genericTypeParams.size,
                    funcType.paramTypes.size, nodes))
            }
            for (value in chirPackage.allCustomTypeDefs) {
                if (value.isImported() || value.packageName != packageName) { continue }
                appendChirRelations(summary, value, methodIndices)
                match (value) {
                    case _: ExtendDef => summary.extendCount++
                    case _ =>
                        summary.typeCount++
                        if (!value.srcCodeName.isEmpty()) {
                            summary.typeRecords.add(ChirWorkerTypeRecord(
                                value.packageName, value.srcCodeName))
                        }
                        match (value) {
                            case enumDef: EnumDef =>
                                for (ctor in enumDef.constructors) {
                                    if (!ctor.srcCodeName.isEmpty()) {
                                        summary.enumCaseRecords.add(ChirWorkerEnumCaseRecord(
                                            value.packageName, value.srcCodeName, ctor.srcCodeName))
                                    }
                                }
                            case _ => ()
                        }
                        for (member in value.instanceVars) {
                            if (!member.name.isEmpty()) {
                                summary.memberRecords.add(ChirWorkerMemberRecord(
                                    value.packageName, member.name, value.packageName,
                                    value.srcCodeName))
                            }
                        }
                        for (member in value.staticVars) {
                            if (!member.srcCodeName.isEmpty()) {
                                summary.memberRecords.add(ChirWorkerMemberRecord(
                                    value.packageName, member.srcCodeName, value.packageName,
                                    value.srcCodeName))
                            }
                        }
                }
            }
            for (value in chirPackage.globalVars) {
                if (value.isCompilerAdd() || value.isImported() ||
                    value.packageName != packageName || value.srcCodeName.isEmpty()) {
                    continue
                }
                let owner = match (value.declaredParent) {
                    case Some(parent) => (parent.packageName, parent.srcCodeName)
                    case None => ("", "")
                }
                summary.memberRecords.add(ChirWorkerMemberRecord(
                    value.packageName, value.srcCodeName, owner[0], owner[1]))
            }
            summary
        } finally {
            releaseArrayRawData(handle)
        }
    }
}


private func appendChirRelations(summary: ChirWorkerSummary, owner: CustomTypeDef,
    indices: HashMap<Function, Int64>): Unit {
    let identity = match (owner) {
        case ext: ExtendDef => chirCustomTypeIdentity(ext.extendedType)
        case _ => (owner.packageName, owner.srcCodeName)
    }
    if (identity[1].isEmpty() || identity[1] == "-") { return }
    let parents = ArrayList<CustomTypeDef>()
    if (let Some(ext) <- (owner as ExtendDef)) {
        appendChirRelation(summary, owner.packageName, identity, "extensionTarget", ext.extendedType)
    }
    if (let Some(cls) <- (owner as ClassLikeDef)) {
        if (let Some(base) <- cls.superClass) {
            appendChirRelation(summary, owner.packageName, identity, "inherits", base)
            if (!base.def.isImported()) { parents.add(base.def) }
        }
    }
    for (base in owner.implementedInterfaceTypes where base.def.isInterface()) {
        let kind = if (owner is ExtendDef) { "extendConformsTo" } else { "conformsTo" }
        appendChirRelation(summary, owner.packageName, identity, kind, base)
        if (!base.def.isImported()) { parents.add(base.def) }
    }
    if (!parents.isEmpty() && !(owner is ExtendDef)) {
        appendOverrideCandidates(summary, owner, parents, indices)
    }
}

private func appendChirRelation(summary: ChirWorkerSummary, packageName: String,
    owner: (String, String), kind: String, target: Type): Unit {
    let identity = chirCustomTypeIdentity(target)
    if (identity[1].isEmpty() || identity[1] == "-") { return }
    let nodes = ArrayList<ChirTypeNode>()
    appendChirTypeNodes(nodes, target, 0)
    summary.relationRecords.add(ChirWorkerRelationRecord(packageName, owner[0], owner[1],
        kind, identity[0], identity[1], nodes))
}

// STS has no Function.isOverride. Only a source override may consume this
// candidate, after both signature records bind to unique declarations.
private func appendOverrideCandidates(summary: ChirWorkerSummary, owner: CustomTypeDef,
    parents: ArrayList<CustomTypeDef>, indices: HashMap<Function, Int64>): Unit {
    let methods = HashMap<String, ArrayList<Function>>()
    for (parent in parents) {
        for (method in parent.methods where (method.isOpen() || method.isAbstract()) &&
            indices.contains(method)) {
            if (!methods.contains(method.srcCodeName)) { methods[method.srcCodeName] = ArrayList<Function>() }
            methods[method.srcCodeName].add(method)
        }
    }
    for (method in owner.methods where indices.contains(method)) {
        let candidates = match (methods.get(method.srcCodeName)) {
            case Some(values) => values
            case None => continue
        }
        var target: ?Int64 = None
        for (parent in candidates where parent.funcSrcCodeType == method.funcSrcCodeType &&
            parent.genericTypeParams.size == method.genericTypeParams.size) {
            if (target.isSome()) { target = None; break }
            target = Some(indices[parent])
        }
        if (let Some(index) <- target) { summary.overrideCandidates[indices[method]] = index }
    }
}

// Pre-order flattening of a resolved CHIR type, keeping each node's depth so the
// consumer can rebuild the argument tree without re-parsing any spelling.
private func appendChirTypeNodes(nodes: ArrayList<ChirTypeNode>, value: Type, depth: Int64): Unit {
    if (depth > MAX_CHIR_SIGNATURE_DEPTH) {
        throw IllegalArgumentException("CHIR type exceeds the model depth limit")
    }
    // RefType carries the same qualified identity as its wrapped type. Its
    // representation is not an authored generic argument.
    let sourceType = match (value) {
        case reference: RefType => reference.baseType
        case _ => value
    }
    nodes.add(ChirTypeNode(depth, sourceType.qualifiedName))
    for (argument in sourceType.typeArgs) { appendChirTypeNodes(nodes, argument, depth + 1) }
}

private func chirCustomTypeIdentity(value: Type): (String, String) {
    match (value) {
        case custom: CustomType => (custom.def.packageName, custom.def.srcCodeName)
        case _ => if (value.isPrimitiveType()) { ("std.core", value.qualifiedName) } else { ("-", "-") }
    }
}

private func validateChirWorkerFile(path: Path): Unit {
    let info = FileInfo(path)
    if (!info.isRegular() || info.isSymbolicLink()) {
        throw IllegalArgumentException("CHIR worker request must be a regular non-symbolic-link file")
    }
}

private func validateChirWorkerStagedFile(root: Path, path: Path): Unit {
    validateChirWorkerFile(path)
    let canonicalRoot = canonicalize(root).toString()
    let actual = canonicalize(path).toString()
    if (actual == canonicalRoot || !hostPathIsWithin(canonicalRoot, actual)) {
        throw IllegalArgumentException("CHIR worker source escapes its staging directory")
    }
}

private func boundedWorkerCompilerOutput(stdout: Array<Byte>, stderr: Array<Byte>, stagingRoot: Path): String {
    let out = try { String.fromUtf8(stdout).trimAscii() } catch (_: Exception) { "" }
    let err = try { String.fromUtf8(stderr).trimAscii() } catch (_: Exception) { "" }
    let combined = if (out.isEmpty()) { err } else if (err.isEmpty()) { out } else { out + "\n" + err }
    // Per-analysis private directories must not change the captured Doc IR.
    let stagingPath = stagingRoot.toString()
    var normalized = combined.replace(stagingPath, "<chir-work>")
    let canonicalPath = try { canonicalize(stagingRoot).toString() } catch (_: Exception) { stagingPath }
    if (canonicalPath != stagingPath) { normalized = normalized.replace(canonicalPath, "<chir-work>") }
    let bytes = normalized.toArray()
    if (bytes.size <= 8192) { return normalized }
    String.fromUtf8(bytes[..8192]) + "\n... CHIR compiler output truncated"
}
