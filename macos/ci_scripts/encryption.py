"""Inventory the encryption a built Quilla app can reach, without launching it.

Apple's export-compliance answer depends on whether the app uses only the encryption built into
the operating system. This fails when the built app or its sources reach for anything else, or
when the set of operating-system security calls changes, so the answer is re-checked on evidence.
It sets no export-compliance key and does not decide the declaration."""
import argparse
import plistlib
import re
from pathlib import Path

import verify
from verify import check

SYSTEM = ("/usr/lib/", "/System/Library/")
MACH_O = {bytes.fromhex(magic) for magic in ("feedface", "feedfacf", "cefaedfe", "cffaedfe", "cafebabe", "bebafeca")}
# Operating-system security calls the app is known to make: Keychain items and its own entitlements.
EXPECTED = re.compile(r"_(SecItem(Add|CopyMatching|Delete|Update)|SecTask(CreateFromSelf|CopyValueForEntitlement)"
                      r"|SecCopyErrorMessageString|kSec[A-Za-z0-9]+)")
FAMILIES = {
    "Security framework": re.compile(r"^_(Sec[A-Z]|kSec|SSL[A-Z]|sec_)"),
    "CommonCrypto": re.compile(r"^_(CC[A-Z_]|kCC)"),
    "CryptoKit": re.compile(r"CryptoKit"),
    "Network transport security": re.compile(r"^_(nw_|tls_|boringssl_)"),
    "Bundled or third-party cryptography": re.compile(
        r"^_(EVP|AES|DES|RSA|DSA|ECDSA|ECDH|HMAC|BN|EC|SHA1|SHA224|SHA256|SHA384|SHA512|MD5)_[A-Za-z]"
        r"|(?i:openssl|libressl|sodium|mbedtls|wolfssl|chacha|poly1305|curve25519|ed25519|x25519|blake2|argon2)"),
}
CONSTANTS = {
    "AES S-box": bytes.fromhex("637c777bf26b6fc53001672bfed7ab76"),
    "AES inverse S-box": bytes.fromhex("52096ad53036a538bf40a39e81f3d7fb"),
    "AES encryption table": bytes.fromhex("c66363a5f87c7c84ee777799f67b7b8d"),
    "AES encryption table (little-endian)": bytes.fromhex("a56363c6847c7cf8997777ee8d7b7bf6"),
    "ChaCha or Salsa20 constant": b"expand 32-byte k",
    "SHA-256 round constants": bytes.fromhex("428a2f9871374491b5c0fbcfe9b5dba5"),
    "SHA-256 round constants (little-endian)": bytes.fromhex("982f8a4291443771cffbc0b5a5dbb5e9"),
    "SHA-512 round constants": bytes.fromhex("428a2f98d728ae227137449123ef65cd"),
    "SHA-512 round constants (little-endian)": bytes.fromhex("22ae28d7982f8a42cd65ef2391443771"),
    "MD5 sine table (little-endian)": bytes.fromhex("78a46ad756b7c7e8db702024eecebdc1"),
    "Blowfish P-array": bytes.fromhex("243f6a8885a308d313198a2e03707344"),
    "Curve25519 base point multiple": bytes.fromhex("5866666666666666666666666666666666666666666666666666666666666666"),
    "OpenSSL": b"OpenSSL", "BoringSSL": b"BoringSSL", "LibreSSL": b"LibreSSL", "libsodium": b"libsodium",
    "Mbed TLS": b"Mbed TLS", "mbedTLS": b"mbedtls", "wolfSSL": b"wolfSSL", "Crypto++": b"CryptoPP",
}
SOURCES = {".swift", ".c", ".cc", ".cpp", ".h", ".hpp", ".m", ".mm"}
IMPORTS = re.compile(
    r"^\s*(?:@[A-Za-z_]+(?:\([^)]*\))?\s+)*import\s+(?:(?:struct|class|enum|protocol|func|var|let|typealias)\s+)?"
    r"(CryptoKit|CommonCrypto|Crypto|_CryptoExtras|CryptoSwift|NIOSSL|Sodium|Clibsodium|OpenSSL|BoringSSL|CNIOBoringSSL"
    r"|Security|Network)\b"
    r"|^\s*#\s*(?:include|import)\s*[<\"]((?:CommonCrypto|openssl|sodium|mbedtls|wolfssl|Security)/[^>\"]+|sodium\.h)[>\"]",
    re.MULTILINE)
PLATFORM = {"Security", "Network"}


def executables(app):
    found = []
    for path in sorted(app.rglob("*")):
        if path.is_file() and not path.is_symlink():
            with path.open("rb") as file:
                if file.read(4) in MACH_O:
                    found.append(path)
    return found


def binary(app):
    info = next((path for path in (app / "Contents/Info.plist", app / "Info.plist") if path.is_file()), None)
    check(info, "Missing Info.plist")
    values = plistlib.loads(info.read_bytes())
    main = info.parent / "MacOS" / values["CFBundleExecutable"] if info.parent.name == "Contents" \
        else app / values["CFBundleExecutable"]
    found = executables(app)
    check(main in found, "Missing main executable")
    extra = [str(path.relative_to(app)) for path in found if path != main]
    check(not extra, f"Embedded code that this inventory does not cover: {', '.join(extra)}")
    return main, values


def libraries(main):
    lines = verify.output("otool", "-L", main).decode().splitlines()
    paths = [line.split(" (compatibility")[0].strip() for line in lines if line.startswith(("\t", " "))]
    check(paths, "No linked libraries found")
    foreign = [path for path in paths if not path.startswith(SYSTEM)]
    check(not foreign, f"Links code outside the operating system: {', '.join(foreign)}")
    return paths


def imports(main):
    symbols = sorted({line.split()[-1] for line in verify.output("nm", "-u", main).decode().splitlines() if line.strip()})
    check(symbols, "No imported symbols found")
    found = {family: [symbol for symbol in symbols if pattern.search(symbol)] for family, pattern in FAMILIES.items()}
    unexpected = sorted({symbol for names in found.values() for symbol in names if not EXPECTED.fullmatch(symbol)})
    check(not unexpected, "Encryption surface changed. Review the export-compliance answer, then update the "
          f"expected list: {', '.join(unexpected[:20])}")
    return found["Security framework"]


def constants(main):
    data = main.read_bytes()
    found = [name for name, value in CONSTANTS.items() if value in data]
    check(not found, f"The executable contains its own cryptography: {', '.join(found)}")


def sources(roots):
    found = {}
    for root in roots:
        check(root.is_dir(), f"Missing source directory: {root}")
        for path in sorted(root.rglob("*")):
            if path.suffix in SOURCES and path.is_file():
                for match in IMPORTS.finditer(path.read_text(errors="replace")):
                    found.setdefault(match.group(1) or match.group(2), []).append(str(path.relative_to(root)))
    foreign = sorted(set(found) - PLATFORM - {name for name in found if name.startswith("Security/")})
    check(not foreign, "Sources import cryptography beyond the operating system's Keychain and networking: "
          + ", ".join(f"{name} in {found[name][0]}" for name in foreign))
    return found


def inventory(app, roots):
    main, info = binary(app)
    linked = libraries(main)
    security = imports(main)
    constants(main)
    imported = sources(roots)
    declared = info.get("ITSAppUsesNonExemptEncryption", "not set")
    print(f"Encryption inventory for {info.get('CFBundleIdentifier')} {info.get('CFBundleShortVersionString')} "
          f"({info.get('CFBundleVersion')}), {main.stat().st_size} bytes")
    print("- One executable, no embedded frameworks, libraries or helpers.")
    print(f"- Links {len(linked)} libraries, all from the operating system.")
    print(f"- Operating-system security calls ({len(security)}): {', '.join(security) or 'none'}")
    print("- No CommonCrypto, CryptoKit, direct TLS or third-party cryptography imports.")
    print(f"- No known cipher or hash implementation constants among {len(CONSTANTS)} signatures.")
    for name in sorted(imported):
        print(f"- Sources import {name} in {len(set(imported[name]))} file(s): {', '.join(sorted(set(imported[name]))[:8])}")
    if not imported:
        print("- Sources import no security or cryptography modules." if roots else "- No sources were scanned.")
    print(f"- ITSAppUsesNonExemptEncryption in Info.plist: {declared}")
    print("Network encryption is the operating system's TLS through URLSession. This is evidence, not a declaration.")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description="Inventory encryption in a built app without launching it.")
    parser.add_argument("app", type=Path)
    parser.add_argument("--source", type=Path, action="append", default=[])
    args = parser.parse_args()
    inventory(args.app, args.source)
