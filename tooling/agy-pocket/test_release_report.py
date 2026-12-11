import hashlib
import tempfile
import unittest
import zipfile
from pathlib import Path
from unittest.mock import patch

import release_report as report


class ReleaseReportTests(unittest.TestCase):
    def fixture(self, apk, *, extra=None):
        with zipfile.ZipFile(apk, "w", zipfile.ZIP_DEFLATED) as z:
            z.writestr(report.AGY, b"fixture-runtime")
            for n in report.FLUTTER:
                z.writestr(n, b"fixture-aot" * 12)
            z.writestr(report.LIB + "libsqlite3.so", b"another-runtime")
            z.writestr("assets/flutter_assets/example.txt", b"payload")
            if extra:
                z.writestr(extra, b"blocked")

    def test_accounting(self):
        with tempfile.TemporaryDirectory() as parent:
            apk = Path(parent) / "fixture.apk"
            self.fixture(apk)
            with patch.object(report, "AGY_HASH", hashlib.sha256(b"fixture-runtime").hexdigest()):
                totals = report.validate_archive(apk)
            self.assertEqual(sum(totals.values()), apk.stat().st_size)
            self.assertGreater(totals["other_native_runtime"], 0)
            self.assertGreater(totals["zip_and_signature_overhead"], 0)

    def test_reject_development_payloads_even_with_release_layout(self):
        for item in ("assets/flutter_assets/kernel_blob.bin",
                     report.LIB + "libVkLayer_khronos_validation.so"):
            with self.subTest(item=item), tempfile.TemporaryDirectory() as parent:
                apk = Path(parent) / "fixture.apk"
                self.fixture(apk, extra=item)
                with self.assertRaisesRegex(ValueError, "Development artifacts"):
                    report.validate_archive(apk)

    def test_reject_changed_runtime(self):
        with tempfile.TemporaryDirectory() as parent:
            apk = Path(parent) / "fixture.apk"
            self.fixture(apk)
            with self.assertRaisesRegex(ValueError, "AGY digest"):
                report.validate_archive(apk)


if __name__ == "__main__":
    unittest.main()
