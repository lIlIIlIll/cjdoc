package cjdoc

import std.collection.*
import std.convert.*
import std.env.getVariable
import std.fs.*
import std.time.MonoTime

internal class StageSample {
    let name: String
    let elapsedMs: Int64
    let rssKiB: ?Int64
    let peakRssKiB: ?Int64

    init(name: String, elapsedMs: Int64, rssKiB: ?Int64, peakRssKiB: ?Int64) {
        this.name = name
        this.elapsedMs = elapsedMs
        this.rssKiB = rssKiB
        this.peakRssKiB = peakRssKiB
    }
}

private var activeStageProfiler: ?StageProfiler = None

internal func stageProfilerActive(): Bool {
    activeStageProfiler.isSome()
}

internal func parseLinuxProcStatusKiB(text: String, field: String): ?Int64 {
    let prefix = field + ":"
    for (line in text.split("\n")) {
        if (!line.startsWith(prefix)) { continue }
        let rest = line[prefix.size..line.size].trimAscii()
        let parts = rest.split(" ")
        for (part in parts) {
            let token = part.trimAscii()
            if (token.isEmpty()) { continue }
            return Int64.tryParse(token)
        }
    }
    None
}

@When[os == "Linux"]
private func readProcessMemoryKiB(): (?Int64, ?Int64) {
    try {
        let bytes = File.readFrom(Path("/proc/self/status"))
        let text = String.fromUtf8(bytes)
        (parseLinuxProcStatusKiB(text, "VmRSS"), parseLinuxProcStatusKiB(text, "VmHWM"))
    } catch (_: Exception) {
        (None, None)
    }
}

@When[os != "Linux"]
private func readProcessMemoryKiB(): (?Int64, ?Int64) {
    (None, None)
}

private func stageJsonEscape(value: String): String {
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

private func formatOptionalInt(value: ?Int64): String {
    match (value) {
        case Some(v) => "${v}"
        case None => "null"
    }
}

internal class StageProfiler {
    let target: String
    private let startedAt: MonoTime
    private let samples = ArrayList<StageSample>()

    init(target: String) {
        this.target = target
        this.startedAt = MonoTime.now()
    }

    func record(name: String, elapsedMs: Int64): Unit {
        let (rss, peak) = readProcessMemoryKiB()
        samples.add(StageSample(name, elapsedMs, rss, peak))
    }

    func encodeJson(): String {
        let totalMs = (MonoTime.now() - startedAt).toMilliseconds()
        let (finalRss, finalPeak) = readProcessMemoryKiB()
        let out = StringBuilder()
        out.append("{\"schemaVersion\":\"cjdoc.stage-profile/1\",\"totalMs\":${totalMs},")
        out.append("\"finalRssKiB\":${formatOptionalInt(finalRss)},")
        out.append("\"peakRssKiB\":${formatOptionalInt(finalPeak)},\"stages\":[")
        var index: Int64 = 0
        for (sample in samples) {
            if (index > 0) { out.append(",") }
            out.append("{\"name\":\"${stageJsonEscape(sample.name)}\",")
            out.append("\"elapsedMs\":${sample.elapsedMs},")
            out.append("\"rssKiB\":${formatOptionalInt(sample.rssKiB)},")
            out.append("\"peakRssKiB\":${formatOptionalInt(sample.peakRssKiB)}}")
            index++
        }
        out.append("]}\n")
        out.toString()
    }

    func flush(): Unit {
        let payload = encodeJson()
        if (target == "stderr") {
            eprintln(payload)
            return
        }
        try {
            File.writeTo(Path(target), payload.toArray())
        } catch (_: Exception) { () }
    }
}

internal func measureStage<T>(name: String, body: () -> T): T {
    match (activeStageProfiler) {
        case Some(profiler) =>
            let started = MonoTime.now()
            let outcome = body()
            profiler.record(name, (MonoTime.now() - started).toMilliseconds())
            outcome
        case None => body()
    }
}

internal func measureUnitStage(name: String, body: () -> Unit): Unit {
    match (activeStageProfiler) {
        case Some(profiler) =>
            let started = MonoTime.now()
            body()
            profiler.record(name, (MonoTime.now() - started).toMilliseconds())
        case None => body()
    }
}

internal func withStageProfiler<T>(body: () -> T): T {
    let destination = getVariable("CJDOC_STAGE_PROFILE").getOrDefault({ => "" }).trimAscii()
    if (destination.isEmpty()) { return body() }
    let previous = activeStageProfiler
    let profiler = StageProfiler(destination)
    activeStageProfiler = Some(profiler)
    try {
        body()
    } finally {
        profiler.flush()
        activeStageProfiler = previous
    }
}
