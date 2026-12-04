import os
import unittest
from types import SimpleNamespace
from unittest import mock

from pmig.convert import migrate
from pmig.util import MigrateError


class RepoUrl(unittest.TestCase):
    def test_is_refused_on_arm64_before_anything_runs(self):
        args = SimpleNamespace(name="app01", repo_url="http://192.0.2.10/rhel")
        with mock.patch.object(os, "uname", return_value=SimpleNamespace(machine="aarch64")), \
                mock.patch("pmig.convert.need") as need:
            with self.assertRaisesRegex(MigrateError, "x86_64 only"):
                migrate(args, "/nonexistent")
        need.assert_not_called()


if __name__ == "__main__":
    unittest.main()
