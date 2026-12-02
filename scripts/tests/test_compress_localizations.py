import json
import os
import struct
import subprocess
import sys
import tempfile
import unittest
import zlib
from pathlib import Path

SCRIPTS_DIR = Path(__file__).resolve().parents[1]
if str(SCRIPTS_DIR) not in sys.path:
    sys.path.insert(0, str(SCRIPTS_DIR))

import compress_localizations as cl


def _raw_inflate(data: bytes) -> bytes:
    return zlib.decompress(data, wbits=-15)


class CompressLocalizationsTests(unittest.TestCase):
    SAMPLE_CATALOG = {
        "sourceLanguage": "en",
        "version": "1.0",
        "strings": {
            "greeting": {
                "localizations": {
                    "en": {"stringUnit": {"state": "translated", "value": "Hello"}},
                    "es": {"stringUnit": {"state": "translated", "value": "Hola"}},
                }
            },
            "farewell": {
                "localizations": {
                    "en": {"stringUnit": {"state": "translated", "value": "Bye"}},
                }
            },
            "items_count": {
                "localizations": {
                    "en": {
                        "variations": {
                            "plural": {
                                "one": {"stringUnit": {"value": "%lld item"}},
                                "other": {"stringUnit": {"value": "%lld items"}},
                            }
                        }
                    }
                }
            },
        },
    }

    def test_is_plural_entry_detects_variations_and_substitutions(self) -> None:
        self.assertFalse(cl.is_plural_entry(self.SAMPLE_CATALOG["strings"]["greeting"]))
        self.assertTrue(cl.is_plural_entry(self.SAMPLE_CATALOG["strings"]["items_count"]))
        self.assertTrue(
            cl.is_plural_entry(
                {"localizations": {"en": {"substitutions": {"arg": {}}}}}
            )
        )

    def test_build_compressed_blob_bl10_round_trip(self) -> None:
        blob = cl.build_compressed_blob(self.SAMPLE_CATALOG)
        self.assertEqual(blob[:4], b"BL10")
        (index_len,) = struct.unpack(">I", blob[4:8])
        index = json.loads(blob[8 : 8 + index_len].decode("utf-8"))
        payload = blob[8 + index_len :]

        keys_slice = index["k"]
        keys = json.loads(
            _raw_inflate(payload[keys_slice["o"] : keys_slice["o"] + keys_slice["n"]]).decode("utf-8")
        )
        # Plural keys are excluded from the compressed non-plural blob
        self.assertEqual(keys, ["farewell", "greeting"])

        en_slice = index["l"]["en"]
        en_vals = json.loads(
            _raw_inflate(payload[en_slice["o"] : en_slice["o"] + en_slice["n"]]).decode("utf-8")
        )
        self.assertEqual(en_vals, ["Bye", "Hello"])

        es_slice = index["l"]["es"]
        es_vals = json.loads(
            _raw_inflate(payload[es_slice["o"] : es_slice["o"] + es_slice["n"]]).decode("utf-8")
        )
        # Missing locale entries serialize as empty string
        self.assertEqual(es_vals, ["", "Hola"])

    def test_build_plurals_catalog_retains_only_plurals(self) -> None:
        plurals = cl.build_plurals_catalog(self.SAMPLE_CATALOG)
        self.assertEqual(plurals["sourceLanguage"], "en")
        self.assertEqual(list(plurals["strings"].keys()), ["items_count"])

    def test_cli_writes_both_outputs(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            in_path = os.path.join(tmp, "Localizable.xcstrings")
            zlib_out = os.path.join(tmp, "out", "Localizations.zlib")
            plurals_out = os.path.join(tmp, "out", "LocalizablePlurals.xcstrings")
            with open(in_path, "w", encoding="utf-8") as f:
                json.dump(self.SAMPLE_CATALOG, f)

            subprocess.run(
                [
                    sys.executable,
                    str(SCRIPTS_DIR / "compress_localizations.py"),
                    "--input",
                    in_path,
                    "--zlib-out",
                    zlib_out,
                    "--plurals-out",
                    plurals_out,
                ],
                check=True,
            )
            self.assertTrue(os.path.isfile(zlib_out))
            self.assertTrue(os.path.isfile(plurals_out))
            with open(zlib_out, "rb") as f:
                self.assertEqual(f.read(4), b"BL10")
            with open(plurals_out, "r", encoding="utf-8") as f:
                parsed = json.load(f)
            self.assertEqual(list(parsed["strings"].keys()), ["items_count"])


if __name__ == "__main__":
    unittest.main()
