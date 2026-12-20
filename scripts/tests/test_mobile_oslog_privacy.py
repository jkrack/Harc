"""Guard against public OSLog payloads in the iPhone app and widget."""
from pathlib import Path
import re
import unittest

ROOT = Path(__file__).resolve().parents[2]
PUBLIC_LOG_VALUE = re.compile(r"\bprivacy\s*:\s*\.public\b|%\{public[,}]")


class MobileOSLogPrivacyTests(unittest.TestCase):
    def test_synthetic_log_values(self):
        for message in (
            r'logger.info("Retry \(recordingID, privacy: .public)")',
            r'logger.error("Failed \(String(reflecting: error), privacy: .public)")',
            r'logger.error("Failed \(error.localizedDescription, privacy: .public)")',
            'os_log("Retry %{public}@", recordingID)',
        ):
            self.assertRegex(message, PUBLIC_LOG_VALUE)
        self.assertNotRegex('logger.info("Starting Host transfer retry")', PUBLIC_LOG_VALUE)
        self.assertNotRegex(r'logger.error("Failed \(error, privacy: .private)")', PUBLIC_LOG_VALUE)

    def test_mobile_sources_do_not_opt_into_public_logging(self):
        for directory in ("HarcMobileApp", "HarcMobileActivityShared", "HarcMobileWidgets"):
            sources = list((ROOT / directory).rglob("*.swift"))
            self.assertTrue(sources, directory)
            for path in sources:
                source = path.read_text()
                for match in PUBLIC_LOG_VALUE.finditer(source):
                    line = source.count("\n", 0, match.start()) + 1
                    with self.subTest(path=str(path.relative_to(ROOT)), line=line):
                        self.fail("Keep log values private or use a static event")
