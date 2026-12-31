"""Combine kcov line hits by path and line, excluding in-source Zig tests."""
from collections import defaultdict
import os
from pathlib import Path
import sys
import xml.etree.ElementTree as ET


def test_lines(path):
    inside = False
    excluded = set()
    for number, line in enumerate(path.read_text().splitlines(), 1):
        if line.startswith("test "):
            inside = True
        if inside:
            excluded.add(number)
            if line == "}":
                inside = False
    if inside:
        raise ValueError(f"Unterminated test block in {path}")
    return excluded


def main(report):
    source = Path("src").resolve()
    excluded = {p: test_lines(p) for p in source.rglob("*.zig")
                if p.name not in {"api.zig", "api_test.zig"}}
    totals = defaultdict(dict)
    for suite in ("unit", "integration", "e2e"):
        files = list((report / suite).rglob("cobertura.xml"))
        if not files:
            raise SystemExit(f"No coverage report for {suite}")
        hits = 0
        for file in files:
            for obj in ET.parse(file).iter("class"):
                path = Path(obj.attrib["filename"]).resolve()
                if path not in excluded:
                    continue
                for entry in obj.iter("line"):
                    line = int(entry.attrib["number"])
                    if line <= 0 or line in excluded[path]:
                        continue
                    covered = int(entry.attrib["hits"]) > 0
                    hits += covered
                    totals[path][line] = totals[path].get(line, False) or covered
        if not hits:
            raise SystemExit(f"No SDK lines were hit in {suite}")

    covered = sum(sum(lines.values()) for lines in totals.values())
    executable = sum(len(lines) for lines in totals.values())
    percent = 100 * covered / executable
    rows = [f"## SDK line coverage {percent:.2f}% ({covered}/{executable})",
            "", "Target 80%. Unit, integration and loopback tests combined.",
            "", "| Source | Hit | Executable | Coverage |", "|---|---:|---:|---:|"]
    for path in sorted(excluded):
        lines = totals[path]
        rate = f"{100 * sum(lines.values()) / len(lines):.2f}%" if lines else "No emitted lines"
        rows.append(f"| {path.relative_to(source)} | {sum(lines.values())} | {len(lines)} | {rate} |")
    summary = "\n".join(rows) + "\n"
    print(summary)
    (report / "summary.md").write_text(summary)
    if "GITHUB_STEP_SUMMARY" in os.environ:
        with open(os.environ["GITHUB_STEP_SUMMARY"], "a") as out:
            out.write(summary)
    if percent < 80:
        raise SystemExit("SDK line coverage below 80%")


if __name__ == "__main__":
    main(Path(sys.argv[1]))
