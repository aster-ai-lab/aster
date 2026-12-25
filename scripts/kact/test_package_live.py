from unittest import TestCase
from package_live import identify
from stage_cli import TAG, name_for
from cli_archive import binaries


class PackageIdentity(TestCase):
    def test_receipt_requires_both_probes_and_matching_source(self):
        target = "linux-x64-musl"
        stamp = "aster-cli-pair-v1:"+"a"*40+":x86_64-unknown-linux-musl"
        data = dict(target=target, build_id=stamp, source_head="abc", k_digest="def", tag=TAG,
                    schema="aster.k.cli-archive.v1", profile="release-dist", release_eligible=False,
                    archive=dict(name=name_for(target)),
                    runtime=dict(probes={k:{"build-id":stamp} for k in binaries(target)}))
        self.assertEqual(identify(data,"abc","def"),target)
        for key,bad in (("source_head","bad"),("k_digest","bad"),("profile","debug"),
                        ("target","linux-x64"),("release_eligible",True),("tag","old")):
            with self.assertRaises(ValueError):
                identify(data|{key:bad},"abc","def")
        data["runtime"]["probes"][binaries(target)[0]]["build-id"] = "bad"
        with self.assertRaises(ValueError):
            identify(data,"abc","def")

    def test_binding_does_not_allow_another_executable(self):
        from package_live_audit import bind
        target = "linux-arm64"
        data = dict(target=target, build_id="stamp", archive=dict(members={
                    binaries(target)[1]:dict(sha256="expected")}))
        manifest = dict(target=target,build_id="stamp",binary="expected")
        bind(data,manifest)
        for field in manifest:
            with self.assertRaises(ValueError):
                bind(data,manifest|{field:"foreign"})
