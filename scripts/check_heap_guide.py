#!/usr/bin/env python3
"""Exercise the documented OOM remedy and check its historical observation."""

from __future__ import annotations

import argparse
import os
from pathlib import Path, PurePosixPath
import re
import shlex
import shutil
import subprocess
import tempfile

if __package__:
    from .guide_table import read_table
    from .real_repository_smoke import resolve_binary
else:
    from guide_table import read_table
    from real_repository_smoke import resolve_binary

REPO = Path(__file__).resolve().parent.parent
# `ci_changes.py` routes both pages to the smoke stage via this declaration.
DOC_INPUTS = ("docs/how-to/troubleshoot.md", "docs/reference/states-and-limits.md")
GUIDE, REFERENCE = (REPO / path for path in DOC_INPUTS)
# Look for project-size claims, not unrelated version numbers, diagnostics or
# exit codes. The recorded observation itself is checked separately below.
COUNT = r"(?:\d+(?:[,.]\d+)*\s*[kKmM]?|[零〇一二两三四五六七八九十百千万亿]+)"
FILE_COUNT = r"(?:个\s*)?(?:仓颉\s*)?(?:源(?:码)?文件|文件)"
LINE_COUNT = r"行(?:\s*(?:源码|代码))?"
SIZE_THRESHOLD = re.compile(
    rf"(?:超(?:过)?|至少|达到|多于|大于|不低于)\s*{COUNT}\s*(?:{FILE_COUNT}|{LINE_COUNT})"
    rf"|(?:文件数|源码行数|代码行数)[^。！？；\n]{{0,24}}?(?:超(?:过)?|至少|达到|大于|[≥>])\s*{COUNT}"
    rf"|{COUNT}\s*(?:{FILE_COUNT}|{LINE_COUNT})[^。！？；\n]{{0,32}}?"
    r"(?:以上|起就|必须|一定|才(?:能|够))"
)


def heap_section(document: str, heading: str) -> str:
    sections = re.split(r"^## ", document, flags=re.M)
    matches = [part for part in sections[1:] if part.startswith(heading + "\n")]
    if len(matches) != 1:
        raise ValueError(f"expected one heap section: {heading}")
    section = matches[0]
    limits, (start, end) = read_table(section, ("设置", "限制对象", "能否修复运行时堆耗尽"), source=heading)
    if limits != [("cjHeapSize", "运行时堆", "是"), ("--max-doc-ir-mib", "编码后的 Doc IR 大小", "否")]:
        raise ValueError(f"{heading} must distinguish the runtime heap from Doc IR size")
    prose = (section[:start] + section[end:]).replace("`", "")
    if SIZE_THRESHOLD.search(prose):
        raise ValueError(f"{heading} must not add a project-size threshold outside the #229 observation")
    # The remedy and limits reference share one table. Keep actionable
    # advice about the encoding budget out of both runtime-heap sections.
    for clause in re.split(r"[，,。！？；;]|但(?:是)?|而是", prose):
        if "--max-doc-ir-mib" not in clause:
            continue
        if re.search(r"不能|不会|无法|不要|不应|不可|无需|无效|无关|不起作用|仅限制|只限制", clause):
            continue
        if re.search(r"提高|增加|调大|增大|调高|扩大|设置|修复|解决|缓解|重试|避免|耗尽|out of memory", clause, re.I):
            raise ValueError(f"{heading} must not recommend --max-doc-ir-mib as a heap remedy")
    return section


def read_remedy(guide: str) -> tuple[str, list[str], PurePosixPath]:
    section = heap_section(guide, "生成时出现 Out of memory")
    bash_fence = re.compile(r"^```bash\n(.*?)\n```$", re.M | re.S)
    blocks = bash_fence.findall(section)
    if len(blocks) != 1:
        raise ValueError("Out of memory guide must provide one runnable Bash remedy")
    # The smoke runs argv, not a shell. Accept only a single literal Bash
    # invocation so a command boundary or expansion cannot disappear in shlex.
    command = blocks[0].strip(" \t")
    if not re.fullmatch(r"cjHeapSize=[\w./=-]+(?:[ \t]+(?:\\\n[ \t]*)?(?:[\w./=-]+|'[\w./= -]+'|\"[\w./= -]+\"))+", command):
        raise ValueError("Out of memory guide must provide one literal Bash command")
    words = shlex.split(command.replace("\\\n", ""))
    if len(words) != 9 or words[1:3] != ["cjdoc", "generate"]:
        raise ValueError("Out of memory remedy must run cjdoc generate from the project root")
    # The small smoke fixture can also run at the failing heap. Require the
    # documented command to use the successful observation, not just any size.
    heap = re.fullmatch(r"cjHeapSize=(2GB|2048MB)", words[0])
    options = dict(zip(words[3::2], words[4::2]))
    if not heap or options.keys() != {"--project", "--format", "--output"} or (
        options["--project"] != "." or options["--format"] != "html"
    ):
        raise ValueError("Out of memory remedy must use the observed 2 GB cjHeapSize, not the Doc IR budget")
    output = PurePosixPath(options["--output"])
    if output.parts[:1] != ("target",) or len(output.parts) < 2 or ".." in output.parts or (
        "\\" in options["--output"] or ":" in options["--output"]
    ):
        raise ValueError("Out of memory remedy must use a new output under the fixture's target/")

    # #229 observed these two heaps on the same repository snapshot. The modern
    # smoke test is not a remeasurement of the 256 MiB failure.
    observations, _ = read_table(
        section, ("记录性质", "仓颉源文件", "源码行数", "当时的默认堆（256 MiB）", "2 GB 堆"), source="Out of memory guide")
    if observations != [("单次观测（非项目规模阈值）", "522", "113,212",
                         "Out of memory，日志无堆栈，无法确定失败阶段",
                         "完成生成，但目标目录已存在且不属于 cjdoc，未发布")]:
        raise ValueError("Out of memory guide must report the #229 observation, not a project-size threshold")
    return heap[1], words[2:], output


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--binary", type=Path, required=True)
    parser.add_argument("--workdir", type=Path, required=True)
    args = parser.parse_args()
    try:
        heap_section(REFERENCE.read_text(encoding="utf-8"), "运行时堆")
        heap, command, output = read_remedy(GUIDE.read_text(encoding="utf-8"))
        binary = resolve_binary(args.binary)
        with tempfile.TemporaryDirectory(prefix="heap-guide-", dir=args.workdir) as work:
            project = Path(work) / "basic"
            shutil.copytree(REPO / "tests/fixtures/projects/basic", project)
            result = subprocess.run([str(binary), *command], cwd=project, timeout=120,
                                    env={**os.environ, "cjHeapSize": heap}, check=False)
            if result.returncode != 0 or not (project.joinpath(*output.parts) / "html/index.html").is_file():
                raise ValueError(f"documented heap command did not publish HTML (exit {result.returncode})")
    except (OSError, ValueError, subprocess.TimeoutExpired) as error:
        parser.error(str(error))
    print("Heap guide: published remedy generated an HTML artifact; historical measurement and scope verified")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
