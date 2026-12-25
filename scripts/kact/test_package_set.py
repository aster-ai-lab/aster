from copy import deepcopy
from pathlib import Path
from tempfile import TemporaryDirectory
import unittest

from package_set import bind_desktop, check_file
from toolchain import sha


class PackageSet(unittest.TestCase):
    def test_desktop_uses_same_agent_and_build(self):
        probes = {"probes":{"aster-acp":{"build-id":"id"}}}
        receipt = dict(target="darwin-arm64", k_digest="source", build_id="id", runtime=probes,
                       archive={"members":{"aster-acp":{"sha256":"pin"}}})
        desktop = dict(companion=dict(target="darwin-arm64",k_digest="source",build_id="id",sha256="pin"),
                       files={"aster-acp":"pin"},probes=probes,release_eligible=False)
        bind_desktop(receipt,desktop)
        for field in ("target","k_digest","build_id","sha256"):
            changed=deepcopy(desktop)
            changed["companion"][field]="other"
            with self.assertRaises(ValueError):
                bind_desktop(receipt,changed)
        for key, value in (("files",{"aster-acp":"other"}),("probes",{"probes":{}}),("release_eligible",True)):
            with self.assertRaises(ValueError):
                bind_desktop(receipt,dict(desktop,**{key:value}))

    def test_changed_link_or_external_archive_rejected(self):
        with TemporaryDirectory() as temp:
            root=Path(temp)
            asset=root/"archive"
            asset.write_bytes(b"original")
            pin=sha(asset)
            check_file(root,asset.name,pin)
            (root/"link").symlink_to(asset)
            for path in ("link",str(asset),"../archive","./archive"):
                with self.assertRaises(ValueError):
                    check_file(root,path,pin)
            asset.write_bytes(b"changed")
            with self.assertRaises(ValueError):
                check_file(root,asset.name,pin)
