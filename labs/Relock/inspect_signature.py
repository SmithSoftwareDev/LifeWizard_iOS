"""Inspect each thin Mach-O slice and verify the linker's CodeDirectory."""
import argparse
import hashlib
from pathlib import Path
import re
import struct


def require(condition, message):
    if not condition:
        raise ValueError(message)


def verify_directory(blob, code):
    magic, length, count, slot, offset = struct.unpack_from(">5I", blob)
    require((magic, count, slot, offset) == (0xFADE0CC0, 1, 0, 20),
            "unexpected signature components (including CMS or entitlements)")
    require(108 <= length <= len(blob) and not any(blob[length:]), "invalid signature extent")
    cd = blob[offset:length]
    magic, size, version, flags, hashes, ident, special, pages, limit = struct.unpack_from(">9I", cd)
    hash_size, hash_type, platform, shift = struct.unpack_from(">4B", cd, 36)
    require((magic, size, version, flags) == (0xFADE0C02, len(cd), 0x20400, 0x20002),
            "unsupported CodeDirectory version or signature flags")
    require((special, hash_size, hash_type, platform, shift) == (0, 32, 2, 0, 12),
            "unexpected special slots or digest parameters")
    spare, scatter, team, spare3, limit64 = struct.unpack_from(">4IQ", cd, 40)
    require(not any((spare, scatter, team, spare3, limit64)), "unexpected CodeDirectory extensions")
    require(88 <= ident < hashes <= len(cd), "invalid identifier or hash offsets")
    identifier, separator, padding = cd[ident:hashes].partition(b"\0")
    require(identifier and separator and not any(padding) and not any(cd[88:ident]),
            "invalid CodeDirectory identifier")
    require(limit == len(code) and pages == (limit + 4095) // 4096
            and hashes + pages * 32 == len(cd), "CodeDirectory does not cover the entire code region")
    for index in range(pages):
        start = hashes + index * 32
        page = code[index * 4096:(index + 1) * 4096]
        require(hashlib.sha256(page).digest() == cd[start:start + 32],
                f"code-page digest mismatch at page {index}")
    return pages


def inspect_slice(data, arch, platform):
    magic, cpu, subtype, kind, count, size, _, _ = struct.unpack_from("<8I", data)
    require((magic, cpu, subtype & 0xffffff, kind) ==
            (0xFEEDFACF, {"arm64": 0x0100000C, "x86_64": 0x01000007}[arch],
             {"arm64": 0, "x86_64": 3}[arch], 2), "unexpected Mach-O header or architecture")
    end = 32 + size
    require(end <= len(data) and count <= size // 8, "invalid load command table")
    pos = 32
    signature = None
    platforms = []
    for _ in range(count):
        cmd, length = struct.unpack_from("<2I", data, pos)
        require(length >= 8 and length % 8 == 0 and pos + length <= end, "invalid load command")
        if cmd == 0x1D:
            require(length == 16 and signature is None, "invalid or duplicate signature command")
            signature = struct.unpack_from("<2I", data, pos + 8)
        if cmd == 0x32:
            require(length >= 24, "invalid build-version command")
            platforms.append(struct.unpack_from("<I", data, pos + 8)[0])
        if cmd == 0x19:
            require(length >= 72, "invalid segment command")
            sections = struct.unpack_from("<I", data, pos + 64)[0]
            require(length == 72 + sections * 80, "invalid section table")
            for section in range(sections):
                start = pos + 72 + section * 80
                require(data[start:start + 16].rstrip(b"\0") not in (b"__entitlements", b"__ents_der"),
                        "embedded entitlement section")
        pos += length
    require(pos == end and platforms == [platform], "unexpected platform or load command extent")
    if signature is None:
        return "unsigned"
    offset, length = signature
    require(end <= offset < len(data) and offset + length == len(data), "invalid Mach-O signature extent")
    pages = verify_directory(data[offset:], data[:offset])
    return f"verified linker-generated ad hoc (0x20002, {pages} SHA-256 pages)"


def check_diagnostics(root):
    """Cross-check tool observations after all slices pass binary inspection."""
    slices = (root / "slices.txt").read_text().splitlines()
    slice_pattern = re.compile(
        r"(arm64|x86_64): (unsigned|verified linker-generated ad hoc "
        r"\(0x20002, [1-9][0-9]* SHA-256 pages\))")
    parsed_slices = [slice_pattern.fullmatch(line) for line in slices]
    require(bool(slices) and all(parsed_slices), "missing or malformed slice results")
    unsigned_architectures = {
        match.group(1) for match in parsed_slices if match.group(2) == "unsigned"
    }
    has_unsigned = bool(unsigned_architectures)
    has_adhoc = any(": verified linker-generated" in line for line in slices)

    def unsigned_failure(status, output, *, verification=False):
        if not has_unsigned or status != "1":
            return False
        lines = output.strip().splitlines()
        if len(lines) not in ((1, 2) if verification else (1,)):
            return False
        if not re.fullmatch(r"[^\r\n]+: code object is not signed at all", lines[0]):
            return False
        if len(lines) == 2:
            architecture = re.fullmatch(r"In architecture: (arm64|x86_64)", lines[1])
            return bool(architecture and architecture.group(1) in unsigned_architectures)
        return True

    for target in ("bundle", "executable"):
        def read(suffix):
            return (root / f"{target}.{suffix}").read_text(encoding="utf-8")

        status, details = read("status").strip(), read("details")
        verify_status, verification = read("verify-status").strip(), read("verify")
        ent_status, ent_stderr = read("ent-status").strip(), read("ent-stderr")
        lines = details.splitlines()
        require(not any(line.startswith("Authority=") for line in lines),
                f"{target}: certificate authority present")
        if status == "0":
            require(has_adhoc and [l for l in lines if l.startswith("Signature=")] == ["Signature=adhoc"]
                    and [l for l in lines if l.startswith("TeamIdentifier=")] == ["TeamIdentifier=not set"]
                    and sum(bool(re.search(r"^CodeDirectory .* flags=0x20002\(", l)) for l in lines) == 1
                    and sum(l.startswith("CodeDirectory") for l in lines) == 1,
                    f"{target}: conflicting or incomplete ad hoc diagnostics")
        else:
            require(unsigned_failure(status, details), f"{target}: ambiguous signature display")
        if verify_status == "0":
            require(has_adhoc and any(l.endswith(": valid on disk") for l in verification.splitlines()),
                    f"{target}: missing or conflicting verification diagnostics")
        else:
            require(unsigned_failure(verify_status, verification, verification=True),
                    f"{target}: ambiguous verification failure")
        require(not read("entitlements").strip(), f"{target}: unexpected entitlements")
        if ent_status == "0":
            require(has_adhoc and (not ent_stderr.strip() or
                    re.fullmatch(r"Executable=[^\r\n]+", ent_stderr.strip())),
                    f"{target}: ambiguous entitlement diagnostics")
        else:
            require(unsigned_failure(ent_status, ent_stderr), f"{target}: entitlement inspection failed")


if __name__ == "__main__":
    parser = argparse.ArgumentParser()
    commands = parser.add_subparsers(dest="command", required=True)
    thin = commands.add_parser("slice")
    thin.add_argument("slice", type=Path)
    thin.add_argument("arch", choices=["arm64", "x86_64"])
    thin.add_argument("platform", type=int, choices=[2, 7])
    diagnostics = commands.add_parser("diagnostics")
    diagnostics.add_argument("directory", type=Path)
    args = parser.parse_args()
    try:
        if args.command == "slice":
            print(f"{args.arch}: {inspect_slice(args.slice.read_bytes(), args.arch, args.platform)}")
        else:
            check_diagnostics(args.directory)
    except (ValueError, OSError, struct.error) as error:
        parser.exit(1, f"Signature inspection failed: {error}\n")
