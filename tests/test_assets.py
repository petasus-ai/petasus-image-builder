import hashlib
import io
import os
import tarfile
import tempfile
import unittest
from unittest import mock

from pmig import assets
from pmig.assets import NODE_EXPORTER_STORE, UBUNTU_STORE, node_exporter, ubuntu_packages
from pmig.util import MigrateError


def tarball(platform: str, content: bytes) -> bytes:
    buffer = io.BytesIO()
    with tarfile.open(fileobj=buffer, mode="w:gz") as archive:
        info = tarfile.TarInfo(f"node_exporter-9.9.9.linux-{platform}/node_exporter")
        info.size = len(content)
        archive.addfile(info, io.BytesIO(content))
    return buffer.getvalue()


class NodeExporter(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.root = os.path.join(self.tmp.name, "repo")
        os.makedirs(os.path.join(self.root, NODE_EXPORTER_STORE))
        with open(os.path.join(self.root, NODE_EXPORTER_STORE, "node_exporter-9.9.9.linux-amd64.tar.gz"), "wb") as handle:
            handle.write(tarball("amd64", b"amd64 exporter"))

    def release(self, files: dict):
        def urlopen(url, timeout):
            return io.BytesIO(files[url.rsplit("/", 1)[1]])
        return mock.patch.object(assets.urllib.request, "urlopen", side_effect=urlopen)

    def read(self, path: str) -> bytes:
        with open(path, "rb") as handle:
            return handle.read()

    def test_extracts_the_stored_amd64_binary(self):
        with self.release({}) as urlopen:
            binary = node_exporter(self.root, "x86_64", self.tmp.name)
        self.assertEqual(self.read(binary), b"amd64 exporter")
        self.assertTrue(os.access(binary, os.X_OK))
        urlopen.assert_not_called()

    def test_downloads_the_same_release_for_arm64(self):
        data = tarball("arm64", b"arm64 exporter")
        sums = f"{hashlib.sha256(data).hexdigest()}  node_exporter-9.9.9.linux-arm64.tar.gz\n".encode()
        with self.release({"sha256sums.txt": sums, "node_exporter-9.9.9.linux-arm64.tar.gz": data}):
            binary = node_exporter(self.root, "aarch64", self.tmp.name)
        self.assertEqual(self.read(binary), b"arm64 exporter")

    def test_refuses_a_download_that_does_not_match_its_checksum(self):
        sums = f"{'0' * 64}  node_exporter-9.9.9.linux-arm64.tar.gz\n".encode()
        with self.release({"sha256sums.txt": sums, "node_exporter-9.9.9.linux-arm64.tar.gz": tarball("arm64", b"x")}):
            with self.assertRaisesRegex(MigrateError, "does not match"):
                node_exporter(self.root, "aarch64", self.tmp.name)


class UbuntuPackages(unittest.TestCase):
    def test_finds_the_release_with_an_index(self):
        with tempfile.TemporaryDirectory() as root:
            os.makedirs(os.path.join(root, UBUNTU_STORE, "noble"))
            os.makedirs(os.path.join(root, UBUNTU_STORE, "jammy"))
            open(os.path.join(root, UBUNTU_STORE, "noble", "Packages"), "w").close()
            self.assertEqual(ubuntu_packages(root, "noble"), os.path.join(root, UBUNTU_STORE, "noble"))
            self.assertIsNone(ubuntu_packages(root, "jammy"))
            self.assertIsNone(ubuntu_packages(root, ""))
            self.assertIsNone(ubuntu_packages(root, "../ubuntu/noble"))


if __name__ == "__main__":
    unittest.main()
