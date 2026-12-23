"""Read a single named Markdown table from a checked guide section."""

import re


def read_table(section: str, columns: tuple[str, ...], *, source: str) -> tuple[list[tuple[str, ...]], tuple[int, int]]:
    tables = []
    for block in re.finditer(r"(?:^\|[^\n]*\|[ \t]*\n)+", section, flags=re.M):
        rows = [tuple(cell.strip().strip("`") for cell in line.strip().split("|")[1:-1])
                for line in block[0].splitlines()]
        if len(rows) >= 2 and rows[0] == columns and len(rows[1]) == len(columns) and all(
            re.fullmatch(r":?-{3,}:?", cell) for cell in rows[1]
        ):
            tables.append((rows[2:], block.span()))
    if len(tables) != 1:
        raise ValueError(f"{source} must provide exactly one table {columns}")
    return tables[0]
