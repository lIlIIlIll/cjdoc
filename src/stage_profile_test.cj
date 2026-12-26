package cjdoc

import std.unittest.*
import std.unittest.testmacro.*

@Test
class StageProfileSuite {
    @TestCase
    func parsesLinuxProcStatusMemoryFields(): Unit {
        let sample = "Name:\tmain\nVmPeak:\t2048000 kB\nVmHWM:\t1138534 kB\nVmRSS:\t987654 kB\n"
        @Expect(parseLinuxProcStatusKiB(sample, "VmRSS"), Some(987654))
        @Expect(parseLinuxProcStatusKiB(sample, "VmHWM"), Some(1138534))
        @Expect(parseLinuxProcStatusKiB(sample, "Missing"), None)
    }

    @TestCase
    func inactiveProfilerHasNoSideEffects(): Unit {
        @Expect(stageProfilerActive(), false)
        let value = measureStage("noop", { => 42 })
        @Expect(value, 42)
        let ran = Array<Bool>(1, repeat: false)
        measureUnitStage("noop-unit", { => ran[0] = true })
        @Expect(ran[0], true)
    }

    @TestCase
    func profilerEncodesOrderedStagesAsValidJson(): Unit {
        let profiler = StageProfiler("stderr")
        profiler.record("source.collect", 12)
        profiler.record("render.artifacts", 34)
        let encoded = profiler.encodeJson()
        @Expect(encoded.contains("\"schemaVersion\":\"cjdoc.stage-profile/1\""), true)
        @Expect(encoded.contains("\"name\":\"source.collect\",\"elapsedMs\":12"), true)
        @Expect(encoded.contains("\"name\":\"render.artifacts\",\"elapsedMs\":34"), true)
        let first = encoded.indexOf("source.collect").getOrThrow()
        let second = encoded.indexOf("render.artifacts").getOrThrow()
        @Expect(first < second, true)
    }
}
