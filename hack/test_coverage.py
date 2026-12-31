"""Exercise the coverage CLI against temporary Zig sources and synthetic kcov data."""

import os
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest
import xml.etree.ElementTree as ET


SCRIPT = Path(__file__).resolve().with_name("coverage.py")
SUITES = ("unit", "integration", "e2e")


class CoverageTests(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name).resolve()
        self.report = self.root / "reports"
        self.source = self.root / "src"
        self.source.mkdir()
        self.step_summary = self.root / "ci-summary.md"
        self.step_summary.write_text("Previous step\n")
        (self.source / "client.zig").write_text(
            "fn one() void {}\n"
            'test "excluded" {\n'
            "    if (true) {\n"
            "        one();\n"
            "    }\n"
            "}\n"
            "fn two() void {}\n"
            "fn three() void {}\n"
            "fn four() void {}\n"
        )
        (self.source / "cache").mkdir()
        (self.source / "cache" / "a&b.zig").write_text("fn foo() void {}\n")
        for name in ("api.zig", "api_test.zig", "unused.zig"):
            (self.source / name).write_text("fn unused() void {}\n")

    def fixture(self, suite, entries, name="kcov"):
        directory = self.report / suite / name
        directory.mkdir(parents=True, exist_ok=True)
        root = ET.Element("coverage")
        for path, hits in entries:
            obj = ET.SubElement(root, "class", filename=str(path))
            lines = ET.SubElement(obj, "lines")
            for number, count in hits:
                ET.SubElement(lines, "line", number=str(number), hits=str(count))
        ET.ElementTree(root).write(directory / "cobertura.xml")

    def run_cli(self):
        return subprocess.run(
            [sys.executable, "-B", str(SCRIPT), str(self.report)],
            cwd=self.root,
            env={**os.environ, "GITHUB_STEP_SUMMARY": str(self.step_summary)},
            text=True,
            capture_output=True,
            check=False,
        )

    def test_combined_report_deduplicates_and_passes_exact_threshold(self):
        self.fixture("unit", [
            (self.source / "client.zig", [(9, 0), (8, 0), (1, 3), (1, 0), (0, 1)]),
            ("src/api.zig", [(1, 2)]),
            ("src/api_test.zig", [(1, 3)]),
            ("vendor/dependency.zig", [(1, 1)]),
        ])
        self.fixture("unit", [("src/client.zig", [(8, 1), (8, 1)])], "duplicate")
        self.fixture("integration", [("src/client.zig", [(7, 2), (1, 0), (8, 0)])])
        self.fixture("e2e", [
            ("src/client.zig", [(n, 1) for n in range(2, 7)]),
            ("src/cache/a&b.zig", [(1, 12)]),
        ])
        result = self.run_cli()
        self.assertEqual(result.returncode, 0, result.stderr)
        summary = (self.report / "summary.md").read_text()
        self.assertIn("80.00% (4/5)", summary)
        self.assertIn("| unused.zig | 0 | 0 | No emitted lines |", summary)
        self.assertEqual(self.step_summary.read_text(), "Previous step\n" + summary)
        self.assertEqual(list(self.report.glob("*.xml")), [self.report / "codecov.xml"])
        root = ET.parse(self.report / "codecov.xml").getroot()
        self.assertEqual(root.tag, "coverage")
        self.assertEqual(root.get("lines-covered"), "4")
        self.assertEqual(root.get("lines-valid"), "5")
        self.assertEqual(root.get("line-rate"), "0.8")
        self.assertEqual(root.get("branches-valid"), "0")
        self.assertEqual(root.findtext("sources/source"), ".")
        package, = root.findall("packages/package")
        self.assertEqual(package.get("line-rate"), root.get("line-rate"))
        classes = package.findall("classes/class")
        self.assertEqual([c.get("filename") for c in classes],
                         ["src/cache/a&b.zig", "src/client.zig"])
        self.assertEqual([float(c.get("line-rate")) for c in classes], [1, 0.75])
        for obj in classes:
            self.assertIsNotNone(obj.find("methods"))
        self.assertEqual([(line.get("number"), line.get("hits"))
                          for line in classes[1].findall("lines/line")],
                         [("1", "1"), ("7", "1"), ("8", "1"), ("9", "0")])
        self.assertEqual(sum(int(line.get("hits")) for line in root.iter("line")), 4)

    def test_below_threshold_still_writes_both_reports(self):
        for suite in SUITES:
            self.fixture(suite, [("src/client.zig", [(1, 1), (7, 0)])])
        result = self.run_cli()
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("below 80%", result.stderr)
        self.assertIn("50.00% (1/2)", (self.report / "summary.md").read_text())
        self.assertEqual(ET.parse(self.report / "codecov.xml").getroot().get("line-rate"), "0.5")

    def test_missing_suite_is_an_error(self):
        self.fixture("unit", [("src/client.zig", [(1, 1)])])
        result = self.run_cli()
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("No coverage report for integration", result.stderr)
        self.assertFalse((self.report / "codecov.xml").exists())

    def test_generated_and_in_source_test_hits_do_not_qualify_a_suite(self):
        self.fixture("unit", [("src/api.zig", [(1, 1)]),
                              ("src/client.zig", [(1, 0), (4, 1), (6, 7)])])
        result = self.run_cli()
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("No SDK lines were hit in unit", result.stderr)
        self.assertFalse((self.report / "codecov.xml").exists())

    def test_unterminated_test_is_an_error(self):
        (self.source / "client.zig").write_text('test "unfinished" {\n')
        result = self.run_cli()
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("Unterminated test block", result.stderr)
        self.assertFalse((self.report / "codecov.xml").exists())


if __name__ == "__main__":
    unittest.main()
