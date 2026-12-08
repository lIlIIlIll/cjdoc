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
    from .real_repository_smoke import resolve_binary
else:
    from real_repository_smoke import resolve_binary

REPO = Path(__file__).resolve().parent.parent
# Documentation this tool reads, declared here so `ci_changes.py` can route the page
# to native work without holding a copy of the path. `smoke` parses this page and
# executes the command in it, so an edit there is a change to a gate input.
DOC_INPUTS = ("docs/how-to/troubleshoot.md",)
GUIDE = REPO / DOC_INPUTS[0]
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


def read_table(section: str, columns: tuple[str, ...]) -> tuple[list[tuple[str, ...]], tuple[int, int]]:
    tables = []
    for block in re.finditer(r"(?:^\|[^\n]*\|[ \t]*\n)+", section, flags=re.M):
        rows = [tuple(cell.strip().strip("`") for cell in line.strip().split("|")[1:-1])
                for line in block[0].splitlines()]
        if len(rows) >= 2 and rows[0] == columns and len(rows[1]) == len(columns) and all(
            re.fullmatch(r":?-{3,}:?", cell) for cell in rows[1]
        ):
            tables.append((rows[2:], block.span()))
    if len(tables) != 1:
        raise ValueError(f"Out of memory guide must provide exactly one table {columns}")
    return tables[0]


def read_remedy(guide: str) -> tuple[str, list[str], PurePosixPath]:
    sections = re.split(r"^## ", guide, flags=re.M)
    section = next((part for part in sections if part.startswith("生成时出现 Out of memory\n")), "")
    bash_fence = re.compile(r"^```bash\n(.*?)\n```$", re.M | re.S)
    blocks = bash_fence.findall(section)
    if len(blocks) != 1:
        raise ValueError("Out of memory guide must provide one runnable Bash remedy")
    words = shlex.split(blocks[0])
    if len(words) != 9 or words[1:3] != ["cjdoc", "generate"]:
        raise ValueError("Out of memory remedy must run cjdoc generate from the project root")
    heap = re.fullmatch(r"cjHeapSize=([1-9][0-9]*(?:MB|GB))", words[0])
    options = dict(zip(words[3::2], words[4::2]))
    if not heap or options.keys() != {"--project", "--format", "--output"} or (
        options["--project"] != "." or options["--format"] != "html"
    ):
        raise ValueError("Out of memory remedy must set cjHeapSize, not the Doc IR budget")
    output = PurePosixPath(options["--output"])
    if output.parts[:1] != ("target",) or len(output.parts) < 2 or ".." in output.parts or (
        "\\" in options["--output"] or ":" in options["--output"]
    ):
        raise ValueError("Out of memory remedy must use a new output under the fixture's target/")

    limits, _ = read_table(section, ("设置", "限制对象", "能否修复运行时堆耗尽"))
    if limits != [("cjHeapSize", "运行时堆", "是"), ("--max-doc-ir-mib", "编码后的 Doc IR 大小", "否")]:
        raise ValueError("Out of memory guide must distinguish the runtime heap from Doc IR size")
    # #229 observed these two heaps on the same repository snapshot. The modern
    # smoke test is not a remeasurement of the 256 MiB failure.
    observations, (start, end) = read_table(
        section, ("记录性质", "仓颉源文件", "源码行数", "256 MiB 堆", "2 GB 堆"))
    if observations != [("单次观测（非项目规模阈值）", "522", "113,212", "Out of memory", "完成生成")]:
        raise ValueError("Out of memory guide must report the #229 observation, not a project-size threshold")
    prose = bash_fence.sub("", section[:start] + section[end:])
    if SIZE_THRESHOLD.search(prose.replace("`", "")):
        raise ValueError("Out of memory guide must not add an unverified "
                         "project-size threshold outside the #229 observation")
    return heap[1], words[2:], output


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--binary", type=Path, required=True)
    parser.add_argument("--workdir", type=Path, required=True)
    args = parser.parse_args()
    try:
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
