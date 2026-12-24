"""Regression checks for the OOM guide's historical observation."""

import unittest

if __package__:
    from .check_heap_guide import GUIDE, REFERENCE, heap_section, read_remedy
else:
    from check_heap_guide import GUIDE, REFERENCE, heap_section, read_remedy


class HeapGuideTest(unittest.TestCase):
    def setUp(self) -> None:
        self.guide = GUIDE.read_text(encoding="utf-8")

    def test_both_pages_must_distinguish_the_heap_from_the_encoding_budget(self) -> None:
        for page, heading in ((GUIDE, "生成时出现 Out of memory"), (REFERENCE, "运行时堆")):
            document = page.read_text(encoding="utf-8")
            row, = (line for line in document.splitlines() if line.startswith("| `--max-doc-ir-mib` | 编码后的"))
            for replacement in ("", row.replace("否", "是"), row.replace("编码后的 Doc IR 大小", "运行时堆")):
                with self.subTest(page=page.name, replacement=replacement), self.assertRaises(ValueError):
                    heap_section(document.replace(row, replacement), heading)

    def test_heap_prose_cannot_contradict_the_settings_table(self) -> None:
        for page, heading in ((GUIDE, "生成时出现 Out of memory"), (REFERENCE, "运行时堆")):
            original = page.read_text(encoding="utf-8")
            title = f"## {heading}\n"
            for claim in ("超过 500 个仓颉源文件的项目必须提高运行时堆上限。",
                          "发生 Out of memory 时，提高 `--max-doc-ir-mib` 就能解决问题。",
                          "无需调整 `cjHeapSize`，提高 `--max-doc-ir-mib` 即可解决堆耗尽。"):
                with self.subTest(page=page.name, claim=claim), self.assertRaises(ValueError):
                    heap_section(original.replace(title, title + claim + "\n"), heading)
            for effect in ("不能解决堆耗尽", "对堆耗尽无效"):
                heap_section(original.replace(title, title + f"提高 `--max-doc-ir-mib` {effect}。\n"), heading)

    def test_command_uses_the_observed_successful_heap(self) -> None:
        for size in ("128MB", "256MB", "3GB"):
            with self.subTest(size=size), self.assertRaisesRegex(ValueError, "2 GB cjHeapSize"):
                read_remedy(self.guide.replace("cjHeapSize=2GB", f"cjHeapSize={size}"))
        alternate = self.guide.replace("cjHeapSize=2GB", "cjHeapSize=2048MB")
        self.assertEqual(read_remedy(alternate)[0], "2048MB")

    def test_remedy_preserves_bash_command_boundaries(self) -> None:
        command = read_remedy(self.guide)
        for split in ("\n", " \n  ", " ; ", " \\\n\n", " \\ \n"):
            with self.subTest(split=split), self.assertRaisesRegex(ValueError, "Bash command"):
                read_remedy(self.guide.replace(" --output ", split + "--output "))
        for shell_word in ("target/$USER", "target/*", "target/$(pwd)", "target/out;true"):
            with self.subTest(shell_word=shell_word), self.assertRaisesRegex(ValueError, "Bash command"):
                read_remedy(self.guide.replace("target/doc-retry", shell_word))
        continued = self.guide.replace(" --output target/doc-retry", " \\\n  --output 'target/doc-retry'")
        self.assertEqual(read_remedy(continued), command)

    def test_other_guide_sections_can_contain_source_counts(self) -> None:
        read_remedy(self.guide + "\n## 示例项目\n\n示例项目有 500 个仓颉源文件。\n")

    def test_oom_section_can_name_a_diagnostic_version_and_exit_status(self) -> None:
        heading = "## 生成报项目根错误"
        facts = "使用 SDK `1.2.1` 时，记下 `CJDOC3031` 和退出码 `1`，并保留前 5 行日志。"
        read_remedy(self.guide.replace(heading, f"{facts}\n\n{heading}"))

    def test_rejects_threshold_prose_even_with_the_observation_intact(self) -> None:
        next_heading = "## 生成报项目根错误"
        for claim in (
            "超过 500 个仓颉源文件的项目必须提高运行时堆上限。",
            "有 `113,212 行源码` 的项目必须把堆提高到 2 GB。",
            "如果项目文件数超过 500，应直接扩大堆。",
            "达到十万行源码时，默认堆一定不够。",
            "文件数大于 500 的项目必须调整运行时堆。",
            "仓颉项目有 120k 行以上就需要 2 GB 堆。",
        ):
            with self.subTest(claim=claim), self.assertRaisesRegex(ValueError, "threshold outside the #229"):
                read_remedy(self.guide.replace(next_heading, f"{claim}\n\n{next_heading}"))

    def test_rejects_modified_or_additional_observations(self) -> None:
        with self.assertRaises(ValueError):
            read_remedy(self.guide.replace("当时的默认堆（256 MiB）", "256 MiB 堆"))
        row, = (line for line in self.guide.splitlines() if line.startswith("| 单次观测"))
        for replacement in (row.replace("522", "500"), row.replace("113,212", "100,000"),
                            row.replace("无法确定失败阶段", "编码阶段失败"),
                            row.replace("未发布", "已发布"), row + "\n" + row):
            with self.subTest(replacement=replacement), self.assertRaisesRegex(ValueError, "#229 observation"):
                read_remedy(self.guide.replace(row, replacement))


if __name__ == "__main__":
    unittest.main()
