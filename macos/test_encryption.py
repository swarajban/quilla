import plistlib
import re
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

from macos import test_verify  # noqa: F401  (puts ci_scripts on the import path)

import encryption  # noqa: E402

SOURCE = Path(__file__).parent
LINKED = b"""/tmp/Quilla.app/Contents/MacOS/Quilla:
\t/System/Library/Frameworks/Security.framework/Versions/A/Security (compatibility version 1.0.0, current version 61439.0.0)
\t/usr/lib/swift/libswiftCore.dylib (compatibility version 1.0.0, current version 6.2.0)
\t/usr/lib/libSystem.B.dylib (compatibility version 1.0.0, current version 1356.0.0)
"""
IMPORTED = ["_SecItemAdd", "_SecItemCopyMatching", "_SecItemDelete", "_SecTaskCreateFromSelf",
            "_SecTaskCopyValueForEntitlement", "_kSecAttrAccount", "_kSecClass", "_OBJC_CLASS_$_AVAudioEngine",
            "_$s10Foundation10URLSessionC6sharedACvgZ", "_AudioHardwareCreateProcessTap", "_seconds_description",
            "_$s7SwiftUI4ViewPAAE11descriptionSSvg", "dyld_stub_binder"]


class InventoryTests(unittest.TestCase):
    def setUp(self):
        directory = tempfile.TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        self.root = Path(directory.name)
        self.app = self.root / "Quilla.app"
        self.main = self.app / "Contents/MacOS/Quilla"
        self.main.parent.mkdir(parents=True)
        self.main.write_bytes(bytes.fromhex("cffaedfe") + b"synthetic executable")
        (self.app / "Contents/Resources").mkdir()
        (self.app / "Contents/Resources/Quilla.icns").write_bytes(b"icns")
        info = plistlib.loads((SOURCE / "Info.plist").read_bytes())
        info.update(CFBundleExecutable="Quilla", CFBundleIdentifier="com.example.quilla",
                    CFBundleShortVersionString="1.0", CFBundleVersion="7")
        self.info = self.app / "Contents/Info.plist"
        self.info.write_bytes(plistlib.dumps(info))
        self.linked = LINKED
        self.imported = list(IMPORTED)
        self.sources = self.root / "Sources"
        self.sources.mkdir()
        (self.sources / "Access.swift").write_text("import Foundation\nimport Security\n")

    def output(self, tool, *args):
        self.assertEqual(args[-1], self.main)
        if tool == "otool":
            self.assertEqual(args[0], "-L")
            return self.linked
        self.assertEqual((tool, args[0]), ("nm", "-u"))
        return "".join(f"                 U {name}\n" for name in self.imported).encode()

    def inventory(self, *roots):
        with patch.object(encryption.verify, "output", side_effect=self.output), patch("builtins.print") as printed:
            encryption.inventory(self.app, list(roots) or [self.sources])
        return [call.args[0] for call in printed.call_args_list]

    def test_reports_only_operating_system_keychain_calls(self):
        lines = self.inventory()
        self.assertEqual(lines[0], f"Encryption inventory for com.example.quilla 1.0 (7), {self.main.stat().st_size} bytes")
        self.assertIn("- Links 3 libraries, all from the operating system.", lines)
        self.assertIn("- Operating-system security calls (7): _SecItemAdd, _SecItemCopyMatching, _SecItemDelete, "
                      "_SecTaskCopyValueForEntitlement, _SecTaskCreateFromSelf, _kSecAttrAccount, _kSecClass", lines)
        self.assertIn("- Sources import Security in 1 file(s): Access.swift", lines)
        self.assertIn("- ITSAppUsesNonExemptEncryption in Info.plist: not set", lines)

    def test_reads_the_flat_layout_of_an_iphone_app(self):
        phone = self.root / "Phone.app"
        phone.mkdir()
        self.main = phone / "Quilla"
        self.main.write_bytes(bytes.fromhex("cffaedfe") + b"synthetic executable")
        (phone / "Assets.car").write_bytes(b"assets")
        (phone / "Info.plist").write_bytes(plistlib.dumps(
            {"CFBundleExecutable": "Quilla", "CFBundleIdentifier": "com.example.phone",
             "CFBundleShortVersionString": "1.0", "CFBundleVersion": "4"}, fmt=plistlib.FMT_BINARY))
        self.app = phone
        self.assertEqual(self.inventory()[0],
                         f"Encryption inventory for com.example.phone 1.0 (4), {self.main.stat().st_size} bytes")
        (phone / "Frameworks").mkdir()
        (phone / "Frameworks/Helper.dylib").write_bytes(bytes.fromhex("cffaedfe"))
        with self.assertRaisesRegex(SystemExit, "Embedded code.*Frameworks/Helper.dylib"):
            self.inventory()

    def test_checked_in_plists_set_no_export_compliance_key(self):
        for plist in (SOURCE / "Info.plist", SOURCE.parent / "Sources/quill/Info.plist",
                      SOURCE.parent / "ios/App/Info.plist"):
            self.assertNotIn("ITSAppUsesNonExemptEncryption", plistlib.loads(plist.read_bytes()), plist)

    def test_new_encryption_calls_change_the_surface(self):
        for symbol in ("_CC_SHA256", "_CCCrypt", "_CCHmac", "_kCCAlgorithmAES", "_SecKeyCreateEncryptedData",
                       "_SecKeyCreateRandomKey", "_SecTrustEvaluateWithError", "_SecRandomCopyBytes", "_SSLHandshake",
                       "_sec_protocol_options_set_min_tls_protocol_version", "_nw_parameters_create_secure_tcp",
                       "_$s9CryptoKit3AESO3GCMO4seal_5using5nonce", "_$s9CryptoKit6SHA256V", "_EVP_EncryptInit_ex",
                       "_AES_encrypt", "_SHA256_Init", "_crypto_secretbox_xchacha20poly1305_easy",
                       "_mbedtls_aes_init", "_wolfSSL_new", "_OPENSSL_init_ssl", "_crypto_sign_ed25519"):
            with self.subTest(symbol=symbol), self.assertRaisesRegex(SystemExit, "surface changed.*" + re.escape(symbol[:12])):
                self.imported = IMPORTED + [symbol]
                self.inventory()

    def test_embedded_or_foreign_code_is_not_covered(self):
        helper = self.app / "Contents/Frameworks/Crypto.framework/Crypto"
        helper.parent.mkdir(parents=True)
        for magic in ("cffaedfe", "cafebabe", "feedfacf"):
            helper.write_bytes(bytes.fromhex(magic) + b"helper")
            with self.subTest(magic=magic), self.assertRaisesRegex(SystemExit, "Embedded code.*Crypto.framework/Crypto"):
                self.inventory()
        helper.unlink()
        for path in ("@rpath/libcrypto.3.dylib", "/opt/homebrew/lib/libsodium.dylib", "@executable_path/../Frameworks/X"):
            with self.subTest(path=path), self.assertRaisesRegex(SystemExit, "outside the operating system"):
                self.linked = LINKED + f"\t{path} (compatibility version 1.0.0, current version 1.0.0)\n".encode()
                self.inventory()
        self.linked = b"/tmp/Quilla.app/Contents/MacOS/Quilla:\n"
        with self.assertRaisesRegex(SystemExit, "No linked libraries"):
            self.inventory()
        self.linked, self.imported = LINKED, []
        with self.assertRaisesRegex(SystemExit, "No imported symbols"):
            self.inventory()
        self.imported = IMPORTED
        self.main.rename(self.main.with_name("Other"))
        with self.assertRaisesRegex(SystemExit, "Missing main executable"):
            self.inventory()

    def test_statically_linked_cryptography_is_found_by_its_constants(self):
        original = self.main.read_bytes()
        for name, value in encryption.CONSTANTS.items():
            with self.subTest(name=name), self.assertRaisesRegex(SystemExit, "its own cryptography: .*" + re.escape(name[:8])):
                self.main.write_bytes(original + b"\0" * 64 + value + b"\0" * 64)
                self.inventory()
        self.assertGreaterEqual(len(encryption.CONSTANTS), 20)

    def test_sources_may_only_import_platform_security(self):
        for name, text in (
            ("Seal.swift", "import Foundation\nimport CryptoKit\n"),
            ("Seal.swift", "#if canImport(CryptoKit)\n  @preconcurrency import CryptoKit\n#endif\n"),
            ("Seal.swift", "import struct CryptoKit.SHA256\n"), ("Seal.swift", "@_implementationOnly import CommonCrypto\n"),
            ("Seal.swift", "import Crypto\n"), ("Seal.swift", "import Sodium\n"), ("Seal.swift", "import NIOSSL\n"),
            ("digest.c", "#include <CommonCrypto/CommonDigest.h>\n"), ("tls.cpp", '#  include "openssl/evp.h"\n'),
            ("box.m", "#import <sodium.h>\n"),
        ):
            with self.subTest(text=text), self.assertRaisesRegex(SystemExit, "Sources import cryptography.*" + name):
                path = self.sources / "Nested" / name
                path.parent.mkdir(exist_ok=True)
                path.write_text(text)
                self.inventory()
            path.unlink()
        (self.sources / "Nested/Fine.swift").write_text(
            "import Network\n// import CryptoKit\nlet text = \"import CryptoKit\"\nimport Cryptography101Notes\n")
        (self.sources / "Nested/keychain.m").write_text("#import <Security/Security.h>\n")
        (self.sources / "Nested/notes.md").write_text("import CryptoKit\n")
        lines = self.inventory()
        self.assertIn("- Sources import Network in 1 file(s): Nested/Fine.swift", lines)
        self.assertIn("- Sources import Security/Security.h in 1 file(s): Nested/keychain.m", lines)
        with self.assertRaisesRegex(SystemExit, "Missing source directory"):
            self.inventory(self.root / "missing")

    def test_quilla_sources_import_only_the_keychain(self):
        with patch("builtins.print"):
            found = encryption.sources([SOURCE.parent / "Sources/quill"])
        self.assertEqual(found, {"Security": ["MacAccess.swift"]})
        with patch("builtins.print"):
            found = encryption.sources([SOURCE.parent / "ios/App", SOURCE.parent / "ios/Core"])
        self.assertEqual(found, {"Security": ["Keychain.swift"]})

    @unittest.skipUnless(sys.platform == "darwin", "requires Apple clang, otool and nm")
    def test_real_binaries_are_read_with_apple_tools(self):
        programs = {
            "keychain": ("#include <Security/Security.h>\nint main(void) { CFTypeRef item = NULL; "
                         "return SecItemCopyMatching((CFDictionaryRef)CFSTR(\"\"), &item) == errSecSuccess; }", None),
            "digest": ("#include <CommonCrypto/CommonDigest.h>\nint main(void) { unsigned char out[32]; "
                       "CC_SHA256(\"\", 0, out); return out[0]; }", "surface changed.*_CC_SHA256"),
            "cipher": ("#include <Security/Security.h>\nint main(void) { CFErrorRef error = NULL; "
                       "return SecKeyCreateRandomKey((CFDictionaryRef)CFSTR(\"\"), &error) != NULL; }",
                       "surface changed.*_SecKeyCreateRandomKey"),
            "table": ("#include <stdio.h>\nstatic const unsigned char box[16] = {0x63,0x7c,0x77,0x7b,0xf2,0x6b,0x6f,0xc5,"
                      "0x30,0x01,0x67,0x2b,0xfe,0xd7,0xab,0x76};\nint main(int count, char **names) "
                      "{ return printf(\"%d\", box[count & 15]); }", "its own cryptography: AES S-box"),
        }
        for name, (program, failure) in programs.items():
            with self.subTest(name=name):
                subprocess.run(["/usr/bin/clang", "-x", "c", "-", "-O0", "-framework", "Security",
                                "-framework", "CoreFoundation", "-o", self.main], input=program.encode(), check=True)
                if failure:
                    with self.assertRaisesRegex(SystemExit, failure), patch("builtins.print"):
                        encryption.inventory(self.app, [self.sources])
                else:
                    with patch("builtins.print") as printed:
                        encryption.inventory(self.app, [self.sources])
                    lines = [call.args[0] for call in printed.call_args_list]
                    self.assertTrue(any(line.startswith("- Operating-system security calls (1): _SecItemCopyMatching")
                                        for line in lines), lines)
                    self.assertTrue(any(line.endswith("all from the operating system.") for line in lines), lines)
