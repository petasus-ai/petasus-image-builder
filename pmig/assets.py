"""The files the repository stores for the guest: node_exporter and the Ubuntu packages."""
from __future__ import annotations

import glob
import os
import re
import shutil
import tarfile
import urllib.request

from .util import MigrateError, arch_info, log, sha256_file

# The official amd64 release tarball, replaced by `make node-exporter`.
NODE_EXPORTER_STORE = os.path.join("files", "node_exporter")
NODE_EXPORTER_RELEASES = "https://github.com/prometheus/node_exporter/releases/download"
# A flat APT repository per release, written by `make ubuntu-packages`.
UBUNTU_STORE = os.path.join("files", "ubuntu")


def node_exporter(root: str, arch: str, dest_dir: str) -> str:
    """Extract node_exporter for the guest: amd64 from the store, other platforms from the same release on GitHub."""
    platform = arch_info(arch)["platform"]
    pattern = os.path.join(root, NODE_EXPORTER_STORE, "node_exporter-*.linux-amd64.tar.gz")
    stored = glob.glob(pattern)
    if len(stored) != 1:
        raise MigrateError(f"{len(stored)} files match {pattern}; one is expected")
    version = os.path.basename(stored[0])[len("node_exporter-"):-len(".linux-amd64.tar.gz")]
    name = f"node_exporter-{version}.linux-{platform}"
    tarball = stored[0] if platform == "amd64" else download_node_exporter(version, name, dest_dir)
    binary = os.path.join(dest_dir, "node_exporter")
    with tarfile.open(tarball) as archive, archive.extractfile(f"{name}/node_exporter") as source, \
            open(binary, "wb") as handle:
        shutil.copyfileobj(source, handle)
    os.chmod(binary, 0o755)
    return binary


def download_node_exporter(version: str, name: str, dest_dir: str) -> str:
    base = f"{NODE_EXPORTER_RELEASES}/v{version}"
    log(f"downloading {name}.tar.gz from {base}")
    try:
        with urllib.request.urlopen(f"{base}/sha256sums.txt", timeout=60) as response:
            rows = [line.split() for line in response.read().decode().splitlines()]
        sums = {row[1]: row[0] for row in rows if len(row) == 2}
        tarball = os.path.join(dest_dir, f"{name}.tar.gz")
        with urllib.request.urlopen(f"{base}/{name}.tar.gz", timeout=60) as response, open(tarball, "wb") as handle:
            shutil.copyfileobj(response, handle)
    except OSError as err:
        raise MigrateError(f"could not download {name}.tar.gz from {base}: {err}") from None
    if sha256_file(tarball) != sums.get(f"{name}.tar.gz"):
        raise MigrateError(f"{name}.tar.gz does not match the release's sha256sums.txt")
    return tarball


def ubuntu_packages(root: str, codename: str) -> str | None:
    """The directory of the packages stored for an Ubuntu release, if there is one."""
    # The codename comes from the guest's os-release.
    if not re.fullmatch(r"[a-z]+", codename):
        return None
    path = os.path.join(root, UBUNTU_STORE, codename)
    return path if os.path.isfile(os.path.join(path, "Packages")) else None
