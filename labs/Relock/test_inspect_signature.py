import hashlib
import struct
import unittest

from inspect_signature import inspect_slice


def fixture(arch, signed=False, platform=7):
    cpu, subtype = {"arm64": (0x0100000C, 0), "x86_64": (0x01000007, 3)}[arch]
    commands = struct.pack("<6I", 0x32, 24, platform, 0, 0, 0)
    offset = 71 * 4096 - 16
    ident = b"ProtectionLab\0"
    hashes = 88 + len(ident)
    size = hashes + 71 * 32
    if signed:
        commands += struct.pack("<4I", 0x1D, 16, offset, size + 20)
    header = struct.pack("<8I", 0xFEEDFACF, cpu, subtype, 2, 1 + signed, len(commands), 0, 0)
    data = (header + commands).ljust(offset, b"\0")
    if not signed:
        return data
    directory = struct.pack(">9I4B4IQ3Q", 0xFADE0C02, size, 0x20400, 0x20002,
                            hashes, 88, 0, 71, offset, 32, 2, 0, 12,
                            0, 0, 0, 0, 0, 0, offset, 1) + ident
    directory += b"".join(hashlib.sha256(data[p:p + 4096]).digest() for p in range(0, offset, 4096))
    return data + struct.pack(">5I", 0xFADE0CC0, size + 20, 1, 0, 20) + directory


class InspectionTests(unittest.TestCase):
    def test_observed_mixed_simulator_slices(self):
        self.assertEqual(inspect_slice(fixture("x86_64"), "x86_64", 7), "unsigned")
        self.assertIn("71 SHA-256 pages", inspect_slice(fixture("arm64", True), "arm64", 7))

    def test_device_platform(self):
        self.assertIn("verified", inspect_slice(fixture("arm64", True, 2), "arm64", 2))
        with self.assertRaisesRegex(ValueError, "unexpected platform"):
            inspect_slice(fixture("arm64", True, 7), "arm64", 2)

    def test_corrupted_page(self):
        data = bytearray(fixture("arm64", True))
        data[4096] ^= 1
        with self.assertRaisesRegex(ValueError, "page 1"):
            inspect_slice(data, "arm64", 7)

    def test_extra_signature_components(self):
        data = bytearray(fixture("arm64", True))
        struct.pack_into(">I", data, 71 * 4096 - 16 + 8, 2)
        with self.assertRaisesRegex(ValueError, "unexpected signature components"):
            inspect_slice(data, "arm64", 7)

    def test_unexpected_flags_and_special_slots(self):
        for field, value in ((12, 0), (24, 1), (32, 4096)):
            with self.subTest(field=field):
                data = bytearray(fixture("arm64", True))
                struct.pack_into(">I", data, 71 * 4096 - 16 + 20 + field, value)
                with self.assertRaises(ValueError):
                    inspect_slice(data, "arm64", 7)

    def test_truncated_signature(self):
        with self.assertRaisesRegex(ValueError, "signature extent"):
            inspect_slice(fixture("arm64", True)[:-1], "arm64", 7)

    def test_wrong_architecture(self):
        with self.assertRaisesRegex(ValueError, "architecture"):
            inspect_slice(fixture("arm64", True), "x86_64", 7)

    def test_invalid_load_command(self):
        data = bytearray(fixture("arm64"))
        struct.pack_into("<I", data, 36, 4)
        with self.assertRaisesRegex(ValueError, "invalid load command"):
            inspect_slice(data, "arm64", 7)


class DiagnosticTests(unittest.TestCase):
    def setUp(self):
        from pathlib import Path
        from tempfile import TemporaryDirectory

        directory = TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        self.root = Path(directory.name)
        self.unsigned = "object: code object is not signed at all\n"
        self.adhoc = ("CodeDirectory v=20400 size=123 flags=0x20002(adhoc,linker-signed) hashes=71\n"
                      "Signature=adhoc\nTeamIdentifier=not set\n")
        self.write("slices.txt", "x86_64: unsigned\narm64: verified linker-generated ad hoc (0x20002, 71 SHA-256 pages)\n")
        for target in ("bundle", "executable"):
            for suffix, value in {
                "status": "0", "details": self.adhoc, "verify-status": "1",
                "verify": self.unsigned, "ent-status": "0", "ent-stderr": "Executable=/tmp/lab\n",
                "entitlements": "",
            }.items():
                self.write(f"{target}.{suffix}", value)

    def write(self, name, value):
        (self.root / name).write_text(value)

    def check(self):
        from inspect_signature import check_diagnostics
        check_diagnostics(self.root)

    def use_unsigned_arm64_diagnostics(self, verification):
        self.write("slices.txt", "arm64: unsigned\n")
        for target in ("bundle", "executable"):
            for suffix, value in {
                "status": "1", "details": self.unsigned,
                "verify-status": "1", "verify": verification,
                "ent-status": "1", "ent-stderr": self.unsigned,
                "entitlements": "",
            }.items():
                self.write(f"{target}.{suffix}", value)

    def test_mixed_diagnostics(self):
        self.check()

    def test_fully_unsigned_diagnostics(self):
        self.write("slices.txt", "x86_64: unsigned\n")
        for target in ("bundle", "executable"):
            for suffix, value in {"status": "1", "details": self.unsigned,
                                  "ent-status": "1", "ent-stderr": self.unsigned}.items():
                self.write(f"{target}.{suffix}", value)
        self.check()

    def test_certificate_identity(self):
        self.write("bundle.details", self.adhoc + "Authority=Apple Development\n")
        with self.assertRaisesRegex(ValueError, "certificate authority"):
            self.check()

    def test_unexpected_or_missing_team(self):
        for team in ("TeamIdentifier=EXAMPLE", ""):
            with self.subTest(team=team):
                self.write("bundle.details", self.adhoc.replace("TeamIdentifier=not set", team))
                with self.assertRaisesRegex(ValueError, "incomplete ad hoc"):
                    self.check()

    def test_missing_diagnostic(self):
        (self.root / "executable.ent-status").unlink()
        with self.assertRaises(FileNotFoundError):
            self.check()

    def test_conflicting_unsigned_diagnostics(self):
        self.write("slices.txt", "arm64: verified linker-generated ad hoc (0x20002, 71 SHA-256 pages)\n")
        with self.assertRaisesRegex(ValueError, "ambiguous verification failure"):
            self.check()

    def test_ambiguous_verification_failure(self):
        self.write("bundle.verify", self.unsigned + "object: invalid resource seal\n")
        with self.assertRaisesRegex(ValueError, "ambiguous verification failure"):
            self.check()

    def test_unsigned_architecture_line_on_verification(self):
        self.use_unsigned_arm64_diagnostics(
            self.unsigned + "In architecture: arm64\n")
        self.check()

    def test_unknown_architecture_line_rejected(self):
        self.use_unsigned_arm64_diagnostics(
            self.unsigned + "In architecture: armv7\n")
        with self.assertRaisesRegex(ValueError, "ambiguous verification failure"):
            self.check()

    def test_architecture_line_for_signed_slice_rejected(self):
        self.write("slices.txt", "arm64: verified linker-generated ad hoc (0x20002, 71 SHA-256 pages)\n"
                                  "x86_64: unsigned\n")
        self.write("bundle.verify", self.unsigned + "In architecture: arm64\n")
        with self.assertRaisesRegex(ValueError, "ambiguous verification failure"):
            self.check()

    def test_duplicate_or_additional_verification_lines_rejected(self):
        for output in (
            self.unsigned + "In architecture: arm64\nIn architecture: arm64\n",
            self.unsigned + "In architecture: arm64\nobject: invalid resource seal\n",
        ):
            with self.subTest(output=output):
                self.write("bundle.verify", output)
                with self.assertRaisesRegex(ValueError, "ambiguous verification failure"):
                    self.check()

    def test_architecture_line_not_allowed_outside_verification(self):
        self.use_unsigned_arm64_diagnostics(self.unsigned)
        self.write("executable.details", self.unsigned + "In architecture: arm64\n")
        with self.assertRaisesRegex(ValueError, "ambiguous signature display"):
            self.check()

    def test_missing_success_diagnostic(self):
        self.write("executable.verify-status", "0")
        self.write("executable.verify", "")
        with self.assertRaisesRegex(ValueError, "missing or conflicting verification"):
            self.check()

    def test_entitlement_payload(self):
        self.write("executable.entitlements", "<plist>unexpected</plist>")
        with self.assertRaisesRegex(ValueError, "unexpected entitlements"):
            self.check()

    def test_entitlement_inspection_error(self):
        self.write("executable.ent-status", "1")
        self.write("executable.ent-stderr", "object: internal error\n")
        with self.assertRaisesRegex(ValueError, "entitlement inspection failed"):
            self.check()

    def test_entitlement_sections(self):
        for name in (b"__entitlements", b"__ents_der"):
            with self.subTest(name=name):
                data = bytearray(fixture("x86_64"))
                struct.pack_into("<2I", data, 16, 2, 24 + 152)
                struct.pack_into("<2I", data, 56, 0x19, 152)
                struct.pack_into("<I", data, 56 + 64, 1)
                data[128:128 + len(name)] = name
                with self.assertRaisesRegex(ValueError, "embedded entitlement"):
                    inspect_slice(data, "x86_64", 7)
