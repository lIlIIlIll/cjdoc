package cjdoc_chir_protocol

import std.collection.*
import std.fs.*

public let CHIR_WORKER_PROTOCOL = "cjdoc-chir-worker/5"
public let CJDOC_PRODUCT_VERSION = "0.7.10"
public let CHIR_WORKER_BASENAME = "chir-worker-main"
public let MAX_CHIR_REQUEST_BYTES: Int64 = 4 * 1024 * 1024
public let MAX_CHIR_RESPONSE_BYTES: Int64 = 16 * 1024 * 1024

// The deepest type nesting a signature record may describe. Matches the Doc IR
// model limit so a record can never exceed what the model can represent.
public let MAX_CHIR_SIGNATURE_DEPTH: Int64 = 64

// One resolved type in a signature, in pre-order, with its depth in the
// argument tree. `qualifiedName` is the name CHIR resolved, which distinguishes
// same-spelled types from different packages.
public class ChirTypeNode {
    public let depth: Int64
    public let qualifiedName: String

    public init(depth: Int64, qualifiedName: String) {
        this.depth = depth
        this.qualifiedName = qualifiedName
    }
}

// The parameter/return type structure CHIR resolved for one declaration. The
// first `paramCount` top-level entries are the parameters, in source order; the
// remaining top-level entry, when present, is the return type.
public class ChirWorkerSignatureRecord {
    public let packageName: String
    public let name: String
    public let ownerKind: String
    public let ownerPackageName: String
    public let ownerName: String
    public let targetPackageName: String
    public let targetName: String
    public let genericArity: Int64
    public let paramCount: Int64
    public let types: ArrayList<ChirTypeNode>

    public init(packageName: String, name: String, ownerKind: String, ownerPackageName: String,
        ownerName: String, targetPackageName: String, targetName: String, genericArity: Int64,
        paramCount: Int64, types: ArrayList<ChirTypeNode>) {
        this.packageName = packageName
        this.name = name
        this.ownerKind = ownerKind
        this.ownerPackageName = ownerPackageName
        this.ownerName = ownerName
        this.targetPackageName = targetPackageName
        this.targetName = targetName
        this.genericArity = genericArity
        this.paramCount = paramCount
        this.types = types
    }
}

public class ChirWorkerFunctionRecord {
    public let packageName: String
    public let name: String
    public let ownerKind: String
    public let ownerPackageName: String
    public let ownerName: String
    public let targetPackageName: String
    public let targetName: String
    public let genericArity: Int64
    public let parameterCount: Int64

    public init(packageName: String, name: String, ownerKind: String, ownerPackageName: String,
        ownerName: String, targetPackageName: String, targetName: String,
        genericArity: Int64, parameterCount: Int64) {
        this.packageName = packageName
        this.name = name
        this.ownerKind = ownerKind
        this.ownerPackageName = ownerPackageName
        this.ownerName = ownerName
        this.targetPackageName = targetPackageName
        this.targetName = targetName
        this.genericArity = genericArity
        this.parameterCount = parameterCount
    }
}

public class ChirWorkerMemberRecord {
    public let packageName: String
    public let name: String
    public let ownerPackageName: String
    public let ownerName: String

    public init(packageName: String, name: String, ownerPackageName: String, ownerName: String) {
        this.packageName = packageName
        this.name = name
        this.ownerPackageName = ownerPackageName
        this.ownerName = ownerName
    }
}

public class ChirWorkerTypeRecord {
    public let packageName: String
    public let name: String

    public init(packageName: String, name: String) {
        this.packageName = packageName
        this.name = name
    }
}

// An extension owns its contracts, not the nominal type it extends. In that
// case the owner identity is the extended type and packageName is the extender.
public class ChirWorkerRelationRecord {
    public let packageName: String
    public let ownerPackageName: String
    public let ownerName: String
    public let kind: String
    public let targetPackageName: String
    public let targetName: String
    public let types: ArrayList<ChirTypeNode>

    public init(packageName: String, ownerPackageName: String, ownerName: String, kind: String,
        targetPackageName: String, targetName: String, types: ArrayList<ChirTypeNode>) {
        this.packageName = packageName
        this.ownerPackageName = ownerPackageName
        this.ownerName = ownerName
        this.kind = kind
        this.targetPackageName = targetPackageName
        this.targetName = targetName
        this.types = types
    }
}

public class ChirWorkerEnumCaseRecord {
    public let packageName: String
    public let ownerName: String
    public let name: String

    public init(packageName: String, ownerName: String, name: String) {
        this.packageName = packageName
        this.ownerName = ownerName
        this.name = name
    }
}

public class ChirWorkerSummary {
    public let functionRecords = ArrayList<ChirWorkerFunctionRecord>()
    public let memberRecords = ArrayList<ChirWorkerMemberRecord>()
    public let typeRecords = ArrayList<ChirWorkerTypeRecord>()
    public let relationRecords = ArrayList<ChirWorkerRelationRecord>()
    // Indices into signatureRecords, not stable IDs or source identities.
    public let overrideCandidates = HashMap<Int64, Int64>()
    public let signatureRecords = ArrayList<ChirWorkerSignatureRecord>()
    public let enumCaseRecords = ArrayList<ChirWorkerEnumCaseRecord>()
    public var functionCount: Int64 = 0
    public var typeCount: Int64 = 0
    public var extendCount: Int64 = 0
}

public func writeChirWorkerRequest(path: Path, compiler: String, moduleName: String,
    packageName: String, importPaths: ReadOnlyList<String>, cfgValues: ReadOnlyList<String>,
    sourcePaths: ReadOnlyList<String>, compilerOptions!: Array<String> = []): Unit {
    let lines = ArrayList<String>()
    lines.add("protocol=${CHIR_WORKER_PROTOCOL}")
    lines.add("compiler=${compiler}")
    lines.add("module=${moduleName}")
    lines.add("package=${packageName}")
    for (pathValue in importPaths) { lines.add("import=${pathValue}") }
    for (cfgValue in cfgValues) { lines.add("cfg=${cfgValue}") }
    for (option in compilerOptions) { lines.add("compiler-option=${option}") }
    for (pathValue in sourcePaths) { lines.add("source=${pathValue}") }
    File.writeTo(path, chirWorkerLinesText(lines).toArray())
}

public func readChirWorkerResponse(text: String): ChirWorkerSummary {
    let lines = text.split("\n")
    if (lines.isEmpty() || lines[0] != "protocol=${CHIR_WORKER_PROTOCOL}") {
        throw IllegalArgumentException("CHIR worker response protocol mismatch")
    }
    var status = ""
    var failure = ""
    var protocolSeen = false
    var statusSeen = false
    var errorSeen = false
    var functionsSeen = false
    var typesSeen = false
    var extendsSeen = false
    let summary = ChirWorkerSummary()
    for (line in lines) {
        if (line.isEmpty()) { continue }
        let parts = line.split("=", 2)
        if (parts.size < 2) {
            throw IllegalArgumentException("CHIR worker response line is malformed")
        }
        let key = parts[0]
        let value = parts[1]
        match (key) {
            case "protocol" =>
                if (protocolSeen) {
                    throw IllegalArgumentException("CHIR worker response protocol is duplicated")
                }
                protocolSeen = true
                if (value != CHIR_WORKER_PROTOCOL) {
                    throw IllegalArgumentException("CHIR worker response protocol mismatch")
                }
            case "status" =>
                if (statusSeen) { throw IllegalArgumentException("CHIR worker response status is duplicated") }
                statusSeen = true
                status = value
            case "error" =>
                if (errorSeen) { throw IllegalArgumentException("CHIR worker response error is duplicated") }
                errorSeen = true
                failure = value
            case "function" => summary.functionRecords.add(parseFunctionRecord(value))
            case "signature" => summary.signatureRecords.add(parseSignatureRecord(value))
            case "member" => summary.memberRecords.add(parseMemberRecord(value))
            case "type" => summary.typeRecords.add(parseTypeRecord(value))
            case "relation" => summary.relationRecords.add(parseRelationRecord(value))
            case "override" =>
                let fields = recordFields(value, 2)
                let child = parseWorkerCount(fields[0])
                let parent = parseWorkerCount(fields[1])
                if (child == parent || child >= summary.signatureRecords.size ||
                    parent >= summary.signatureRecords.size || summary.overrideCandidates.contains(child) ||
                    !compatibleOverrideRecords(summary.signatureRecords[child], summary.signatureRecords[parent])) {
                    throw IllegalArgumentException("invalid CHIR override candidate")
                }
                summary.overrideCandidates[child] = parent
            case "enumCase" => summary.enumCaseRecords.add(parseEnumCaseRecord(value))
            case "functions" =>
                if (functionsSeen) { throw IllegalArgumentException("CHIR worker response functions is duplicated") }
                functionsSeen = true
                summary.functionCount = parseWorkerCount(value)
            case "types" =>
                if (typesSeen) { throw IllegalArgumentException("CHIR worker response types is duplicated") }
                typesSeen = true
                summary.typeCount = parseWorkerCount(value)
            case "extends" =>
                if (extendsSeen) { throw IllegalArgumentException("CHIR worker response extends is duplicated") }
                extendsSeen = true
                summary.extendCount = parseWorkerCount(value)
            case _ => throw IllegalArgumentException("CHIR worker response contains unknown field")
        }
    }
    if (!protocolSeen || !statusSeen || !functionsSeen || !typesSeen || !extendsSeen) {
        throw IllegalArgumentException("CHIR worker response is incomplete")
    }
    if (status != "ok") {
        if (failure.isEmpty()) { failure = "worker did not produce a successful CHIR package" }
        throw IllegalArgumentException(failure)
    }
    summary
}

public func readChirWorkerRequest(text: String): HashMap<String, ArrayList<String>> {
    let fields = HashMap<String, ArrayList<String>>()
    let lines = text.split("\n")
    if (lines.isEmpty() || lines[0] != "protocol=${CHIR_WORKER_PROTOCOL}") {
        throw IllegalArgumentException("CHIR worker request protocol mismatch")
    }
    for (line in lines[1..]) {
        if (line.isEmpty()) { continue }
        let parts = line.split("=", 2)
        if (parts.size < 2) {
            throw IllegalArgumentException("CHIR worker request line is malformed")
        }
        let key = parts[0]
        let value = parts[1]
        match (key) {
            case "compiler" | "module" | "package" | "import" | "cfg" | "source" => ()
            case "compiler-option" =>
                if (value != "--experimental" && value != "--enable-local-mode" && value != "--debug-macro") {
                    throw IllegalArgumentException("CHIR worker request contains unsupported compiler option")
                }
            case _ => throw IllegalArgumentException("CHIR worker request contains unknown field")
        }
        if (let Some(values) <- fields.get(key)) {
            values.add(value)
        } else {
            let values = ArrayList<String>()
            values.add(value)
            fields[key] = values
        }
    }
    fields
}


public func requiredChirWorkerField(fields: HashMap<String, ArrayList<String>>, key: String): String {
    match (fields.get(key)) {
        case Some(values) =>
            if (values.size != 1) {
                throw IllegalArgumentException("CHIR worker field '${key}' must occur exactly once")
            }
            if (values[0].isEmpty()) {
                throw IllegalArgumentException("CHIR worker field '${key}' is empty")
            }
            values[0]
        case None => throw IllegalArgumentException("CHIR worker field '${key}' is missing")
    }
}

public func chirWorkerFields(fields: HashMap<String, ArrayList<String>>, key: String): Array<String> {
    match (fields.get(key)) {
        case Some(values) => values.toArray()
        case None => []
    }
}

private func recordFields(value: String, count: Int64): Array<String> {
    let fields = value.split("\t")
    if (fields.size != count) {
        throw IllegalArgumentException("CHIR worker declaration record is malformed")
    }
    for (field in fields) {
        if (field.contains("\n") || field.contains("\r")) {
            throw IllegalArgumentException("CHIR worker declaration record contains a newline")
        }
    }
    fields
}

private func recordValue(value: String): String {
    if (value == "-") { "" } else { value }
}

private func parseFunctionRecord(value: String): ChirWorkerFunctionRecord {
    let fields = recordFields(value, 9)
    ChirWorkerFunctionRecord(fields[0], fields[1], fields[2], recordValue(fields[3]),
        recordValue(fields[4]), recordValue(fields[5]), recordValue(fields[6]),
        parseWorkerCount(fields[7]), parseWorkerCount(fields[8]))
}

private func parseMemberRecord(value: String): ChirWorkerMemberRecord {
    let fields = recordFields(value, 4)
    ChirWorkerMemberRecord(fields[0], fields[1], recordValue(fields[2]), recordValue(fields[3]))
}

private func parseSignatureRecord(value: String): ChirWorkerSignatureRecord {
    let fields = value.split("\t")
    if (fields.size < 10) {
        throw IllegalArgumentException("CHIR worker signature record is malformed")
    }
    let genericArity = parseWorkerCount(fields[7])
    let paramCount = parseWorkerCount(fields[8])
    ChirWorkerSignatureRecord(fields[0], fields[1], fields[2], recordValue(fields[3]),
        recordValue(fields[4]), recordValue(fields[5]), recordValue(fields[6]), genericArity,
        paramCount, parseTypeNodes(fields, 9))
}

private func parseTypeNodes(fields: Array<String>, offset: Int64): ArrayList<ChirTypeNode> {
    let typeCount = parseWorkerCount(fields[offset])
    if (fields.size != offset + 1 + typeCount * 2) {
        throw IllegalArgumentException("CHIR worker record type count is inconsistent")
    }
    let types = ArrayList<ChirTypeNode>()
    var index: Int64 = 0
    var previousDepth: Int64 = -1
    while (index < typeCount) {
        let depth = parseWorkerCount(fields[offset + 1 + index * 2])
        // A pre-order tree never descends more than one level at a time and never
        // exceeds the model's depth limit; rejecting here keeps a malformed or
        // hostile record from being rebuilt at all.
        if (depth > MAX_CHIR_SIGNATURE_DEPTH || depth > previousDepth + 1) {
            throw IllegalArgumentException("CHIR worker signature record type depth is invalid")
        }
        previousDepth = depth
        types.add(ChirTypeNode(depth, recordValue(fields[offset + 2 + index * 2])))
        index++
    }
    types
}

private func parseTypeRecord(value: String): ChirWorkerTypeRecord {
    let fields = recordFields(value, 2)
    ChirWorkerTypeRecord(fields[0], fields[1])
}

private func compatibleOverrideRecords(child: ChirWorkerSignatureRecord, parent: ChirWorkerSignatureRecord): Bool {
    if (child.ownerKind != "type" || parent.ownerKind != "type" ||
        child.packageName != parent.packageName || child.ownerName == parent.ownerName ||
        child.name != parent.name || child.genericArity != parent.genericArity ||
        child.paramCount != parent.paramCount || child.types.size != parent.types.size) { return false }
    for (index in 0..child.types.size) {
        if (child.types[index].qualifiedName != parent.types[index].qualifiedName ||
            child.types[index].depth != parent.types[index].depth) { return false }
    }
    true
}

private func parseRelationRecord(value: String): ChirWorkerRelationRecord {
    let fields = value.split("\t")
    if (fields.size < 9 || (fields[3] != "inherits" && fields[3] != "conformsTo" &&
        fields[3] != "extendConformsTo" && fields[3] != "extensionTarget")) {
        throw IllegalArgumentException("invalid CHIR type relationship")
    }
    let nodes = parseTypeNodes(fields, 6)
    for (index in 0..nodes.size) {
        if ((index > 0 && nodes[index].depth == 0) || nodes[index].qualifiedName.isEmpty() ||
            nodes[index].qualifiedName.contains("\r")) {
            throw IllegalArgumentException("invalid CHIR relationship type tree")
        }
    }
    for (index in 0..6) {
        if (fields[index].isEmpty() || fields[index] == "-" || fields[index].contains("\r")) {
            throw IllegalArgumentException("missing CHIR relationship identity")
        }
    }
    if (nodes[0].qualifiedName != fields[4] + "." + fields[5] &&
        !(fields[4] == "std.core" && nodes[0].qualifiedName == fields[5])) {
        throw IllegalArgumentException("CHIR relationship type disagrees with its target")
    }
    ChirWorkerRelationRecord(fields[0], fields[1], fields[2], fields[3], fields[4], fields[5], nodes)
}

private func parseEnumCaseRecord(value: String): ChirWorkerEnumCaseRecord {
    let fields = recordFields(value, 3)
    ChirWorkerEnumCaseRecord(fields[0], recordValue(fields[1]), fields[2])
}

private func parseWorkerCount(value: String): Int64 {
    let bytes = value.toArray()
    if (bytes.isEmpty()) { throw IllegalArgumentException("CHIR worker count is empty") }
    var result: Int64 = 0
    for (byte in bytes) {
        if (byte < b'0' || byte > b'9') {
            throw IllegalArgumentException("CHIR worker count is not decimal")
        }
        result = result * 10 + Int64(byte) - 48
        if (result > 1000000000) {
            throw IllegalArgumentException("CHIR worker count is too large")
        }
    }
    result
}

public func writeChirWorkerSuccess(path: Path, summary: ChirWorkerSummary): Unit {
    let lines = ArrayList<String>()
    lines.add("protocol=${CHIR_WORKER_PROTOCOL}")
    lines.add("status=ok")
    lines.add("functions=" + summary.functionCount.toString())
    lines.add("types=" + summary.typeCount.toString())
    lines.add("extends=" + summary.extendCount.toString())
    for (record in summary.functionRecords) {
        lines.add("function=" + chirRecordValue(record.packageName) + "\t" +
            chirRecordValue(record.name) + "\t" + chirRecordValue(record.ownerKind) + "\t" +
            chirRecordValue(record.ownerPackageName) + "\t" + chirRecordValue(record.ownerName) + "\t" +
            chirRecordValue(record.targetPackageName) + "\t" + chirRecordValue(record.targetName) + "\t" +
            record.genericArity.toString() + "\t" + record.parameterCount.toString())
    }
    for (record in summary.memberRecords) {
        lines.add("member=" + chirRecordValue(record.packageName) + "\t" +
            chirRecordValue(record.name) + "\t" + chirRecordValue(record.ownerPackageName) + "\t" +
            chirRecordValue(record.ownerName))
    }
    for (record in summary.signatureRecords) {
        let fields = ArrayList<String>()
        fields.add(chirRecordValue(record.packageName))
        fields.add(chirRecordValue(record.name))
        fields.add(chirRecordValue(record.ownerKind))
        fields.add(chirRecordValue(record.ownerPackageName))
        fields.add(chirRecordValue(record.ownerName))
        fields.add(chirRecordValue(record.targetPackageName))
        fields.add(chirRecordValue(record.targetName))
        fields.add(record.genericArity.toString())
        fields.add(record.paramCount.toString())
        lines.add("signature=" + typedRecord(fields, record.types))
    }
    for (child in 0..summary.signatureRecords.size) {
        if (let Some(parent) <- summary.overrideCandidates.get(child)) {
            lines.add("override=${child}\t${parent}")
        }
    }
    for (record in summary.typeRecords) {
        lines.add("type=" + chirRecordValue(record.packageName) + "\t" +
            chirRecordValue(record.name))
    }
    for (record in summary.relationRecords) {
        let fields = ArrayList<String>([record.packageName, record.ownerPackageName, record.ownerName,
            record.kind, record.targetPackageName, record.targetName])
        lines.add("relation=" + typedRecord(fields, record.types))
    }
    for (record in summary.enumCaseRecords) {
        lines.add("enumCase=" + chirRecordValue(record.packageName) + "	" +
            chirRecordValue(record.ownerName) + "	" + chirRecordValue(record.name))
    }
    File.writeTo(path, chirWorkerLinesText(lines).toArray())
}

private func typedRecord(fields: ArrayList<String>, nodes: ArrayList<ChirTypeNode>): String {
    let joined = StringBuilder()
    for (field in fields) {
        joined.append(field)
        joined.append("\t")
    }
    joined.append(nodes.size.toString())
    for (node in nodes) {
        joined.append("\t")
        joined.append(node.depth.toString())
        joined.append("\t")
        joined.append(chirRecordValue(node.qualifiedName))
    }
    joined.toString()
}

private func chirRecordValue(value: String): String {
    if (value.isEmpty()) { "-" } else { value }
}

private func chirWorkerLinesText(lines: ArrayList<String>): String {
    let builder = StringBuilder()
    var first = true
    for (line in lines) {
        if (!first) { builder.append("\n") }
        builder.append(line)
        first = false
    }
    builder.append("\n")
    builder.toString()
}

public func writeChirWorkerFailure(path: Path, message: String): Unit {
    let safe = message.replace("\n", " ").replace("\r", " ")
    let lines = ArrayList<String>()
    lines.add("protocol=${CHIR_WORKER_PROTOCOL}")
    lines.add("status=error")
    lines.add("functions=0")
    lines.add("types=0")
    lines.add("extends=0")
    lines.add("error=${safe}")
    File.writeTo(path, chirWorkerLinesText(lines).toArray())
}

