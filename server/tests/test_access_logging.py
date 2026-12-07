import logging
import unittest

from utils.logging_config import _AccessLogRedactionFilter


class AccessLoggingTests(unittest.TestCase):
    def test_only_successful_status_reads_are_suppressed(self):
        log_filter = _AccessLogRedactionFilter()
        for method, path, status, visible in [
            ("GET", "/api/agent/jobs/1?view=items", 200, False),
            ("GET", "/api/roots/scan-status", 200, False),
            ("GET", "/api/steam/scan-patches/status", 200, False),
            ("GET", "/api/scrape/jobs?offset=0", 503, True),
            ("POST", "/api/agent/jobs", 200, True),
            ("GET", "/api/games/1?key=private", 200, True),
        ]:
            with self.subTest(path=path, status=status):
                record = logging.makeLogRecord({
                    "name": "uvicorn.access", "args": ("client", method, path, "1.1", status),
                })
                self.assertEqual(log_filter.filter(record), visible)
                if visible:
                    self.assertNotIn("?", record.args[2])
