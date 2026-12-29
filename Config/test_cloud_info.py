import plistlib
import tempfile
import unittest
from pathlib import Path

from cloud_info import KEYS, prepare, verify


class CloudInfoTests(unittest.TestCase):
    def test_debug_injection_is_local_and_allowlisted(self):
        with tempfile.TemporaryDirectory() as root:
            source, local, output = [Path(root, name) for name in ("source", "local", "output")]
            source.write_bytes(plistlib.dumps({"id": "original", "CapsoCloudURL": "https://api.awesomemacapp.com"}))
            local.write_bytes(plistlib.dumps({**dict.fromkeys(KEYS, "fixture"), "id": "different"}))
            prepare(source, local, output)
            self.assertEqual(plistlib.loads(output.read_bytes()), {"id": "original", **dict.fromkeys(KEYS, "fixture")})
            local.unlink()
            prepare(source, local, output)
            self.assertEqual(plistlib.loads(output.read_bytes()), {"id": "original"})

    def test_local_overrides_inject_only_the_api_origin(self):
        with tempfile.TemporaryDirectory() as root:
            source, local, output = [Path(root, name) for name in ("source", "local", "output")]
            source.write_bytes(plistlib.dumps({}))
            local.write_bytes(plistlib.dumps({"CapsoCloudURL": "https://worker.invalid",
                                              "UnrelatedKey": "unused"}))
            prepare(source, local, output)
            self.assertEqual(plistlib.loads(output.read_bytes()), {"CapsoCloudURL": "https://worker.invalid"})

    def test_release_source_works_without_local_configuration(self):
        info = Path(__file__).resolve().parents[1] / "App/Resources/Info.plist"
        self.assertEqual(plistlib.loads(info.read_bytes())["CapsoCloudURL"], "https://api.awesomemacapp.com")
        verify(info)

    def test_release_requires_the_exact_https_origin(self):
        with tempfile.TemporaryDirectory() as root:
            info = Path(root, "Info.plist")
            for url in (None, "", "https://worker.invalid", "http://api.awesomemacapp.com",
                        "https://api.awesomemacapp.com.invalid", "https://api.awesomemacapp.com/",
                        "https://api.awesomemacapp.com:443", "https://api.awesomemacapp.com?preview"):
                with self.subTest(origin=url), self.assertRaises(SystemExit):
                    info.write_bytes(plistlib.dumps({} if url is None else {"CapsoCloudURL": url}))
                    verify(info)

    def test_release_rejects_extra_configuration_even_with_valid_origin(self):
        with tempfile.TemporaryDirectory() as root:
            info = Path(root, "Info.plist")
            for extra in [
                {"CapsoExtraURL": ""}, {"CapsoExtraKey": ""},
                {"CapsoCloudKey": "fixture"}, {"API_KEY": "fixture"},
                {"Settings": [{"AccessToken": "fixture"}]}, {"OtherURL": "https://worker.invalid"},
            ]:
                with self.subTest(keys=list(extra)), self.assertRaises(SystemExit):
                    info.write_bytes(plistlib.dumps({"CapsoCloudURL": "https://api.awesomemacapp.com", **extra}))
                    verify(info)

    def test_release_rejects_bundled_local_files(self):
        with tempfile.TemporaryDirectory() as root:
            contents = Path(root, "Contents")
            resources = contents / "Resources"
            resources.mkdir(parents=True)
            info = contents / "Info.plist"
            info.write_bytes(plistlib.dumps({"CapsoCloudURL": "https://api.awesomemacapp.com"}))
            verify(info)
            for name in ("Cloud.local.plist", ".dev.vars", "fixture.p8"):
                path = resources / name
                path.touch()
                with self.subTest(filename=name), self.assertRaises(SystemExit):
                    verify(info)
                path.unlink()
