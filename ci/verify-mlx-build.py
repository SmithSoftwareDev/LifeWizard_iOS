"""Bind MLX link and Metal build evidence to the final iPhoneOS app."""
import argparse
import hashlib
from pathlib import Path
import plistlib
import re
import shutil
import sys

DEPENDENCIES = ("MLXLLM", "MLXLMCommon", "Cmlx", "Tokenizers")
RESOURCE = Path("mlx-swift_Cmlx.bundle/default.metallib")
MLX_TARGET = "(in target 'mlx-swift_Cmlx' from project 'mlx-swift')"


def require(condition, message):
    if not condition:
        raise ValueError(message)


def verify(app, executable_name, derived, build_log, evidence):
    executable = app / executable_name
    matches = []
    for path in derived.glob("Build/**/*LinkMap*.txt"):
        with path.open(encoding="utf-8") as stream:
            header = stream.readline().rstrip()
            architecture = stream.readline().rstrip()
        if header.startswith("# Path: ") and Path(header.removeprefix("# Path: ")).resolve() == executable.resolve():
            if architecture == "# Arch: arm64":
                matches.append(path)
    require(len(matches) == 1, f"Expected one ARM64 link map for {executable}, found {len(matches)}")
    link_map = matches[0]
    text = link_map.read_text(encoding="utf-8")
    shutil.copyfile(link_map, evidence / "device-executable-link-map.txt")
    objects = text.split("# Object files:\n", 1)[1].split("# Sections:", 1)[0]
    symbol_table = text.split("# Symbols:\n", 1)[1].split("# Dead Stripped Symbols:", 1)[0]
    live_ids = set(re.findall(r"^0x[\da-fA-F]+\s+0x[\da-fA-F]+\s+\[\s*(\d+)\]", symbol_table, re.MULTILINE))
    entries = re.findall(r"^\[\s*(\d+)\]\s+(.*)$", objects, re.MULTILINE)
    for target in DEPENDENCIES:
        component = re.compile(rf"(?:^|/)(?:lib)?{target}(?:\.build/|\.(?:a|o)(?:\(|$))")
        linked = [name for index, name in entries if index in live_ids and component.search(name)]
        require(linked, f"No live {target} symbol attributed in the app executable's link map")
        print(f"Verified live {target} linkage")

    lines = build_log.read_text(encoding="utf-8", errors="replace").splitlines()
    compiles = [line for line in lines if line.startswith("CompileMetalFile ") and line.endswith(MLX_TARGET)]
    links = [line for line in lines if line.startswith("MetalLink ") and line.endswith(f"/{RESOURCE} {MLX_TARGET}")]
    require(compiles and len(links) == 1, "Missing or ambiguous Cmlx Metal compile/link steps")
    product = Path(links[0].removeprefix("MetalLink ").removesuffix(f" {MLX_TARGET}"))
    require(product.parent.parent.resolve() == (derived / "Build/Products/Release-iphoneos").resolve(),
            f"Cmlx Metal link output is outside the expected iPhoneOS products: {product}")
    (evidence / "device-metal-build-steps.txt").write_text("\n".join(compiles + links) + "\n", encoding="utf-8")

    metal = app / RESOURCE
    require(metal.is_file() and not metal.is_symlink() and not metal.parent.is_symlink(),
            f"Missing or redirected packaged {RESOURCE}")
    with (metal.parent / "Info.plist").open("rb") as info:
        metadata = plistlib.load(info)
    require(isinstance(metadata, dict) and metadata.get("CFBundleIdentifier"), "Invalid Cmlx bundle metadata")
    for shadow in ("mlx.metallib", "Resources/mlx.metallib"):
        require(not (app / shadow).exists() and not (app / shadow).is_symlink(),
                f"Competing Metal library would take precedence: {shadow}")
    packaged = metal.read_bytes()
    require(len(packaged) > 4 and packaged[:4] == b"MTLB", "Packaged file does not have a Metal library header")
    require(product.read_bytes() == packaged, "Packaged MLX library bytes differ from the device link output")
    digest = hashlib.sha256(packaged).hexdigest()
    print(f"{digest}  {RESOURCE}")
    (evidence / "device-metallib.sha256").write_text(f"{digest}  {RESOURCE}\n", encoding="utf-8")


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("app", type=Path)
    parser.add_argument("executable")
    parser.add_argument("derived", type=Path)
    parser.add_argument("build_log", type=Path)
    parser.add_argument("evidence", type=Path)
    args = parser.parse_args()
    try:
        verify(args.app, args.executable, args.derived, args.build_log, args.evidence)
    except (ValueError, OSError, IndexError, plistlib.InvalidFileException) as error:
        print(f"MLX build evidence rejected: {error}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
