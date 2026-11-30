#!/usr/bin/env python3
"""Provision the exact native STS toolchain used by CI and stable releases."""

from __future__ import annotations

import argparse
import os
from pathlib import Path
import platform

try:
    from .install_cangjie_sdk import archive_name, install_combined
except ImportError:  # Direct script execution.
    from install_cangjie_sdk import archive_name, install_combined

SDK_VERSION = "1.2.1"
# SDK: official download center, SHA-256 from cangjie-version-manifest.
# stdx: official Cangjie/cangjie_stdx v1.2.1.1 release asset URL and SHA-256.
ARCHIVES = {
    "linux-x64": {
        "sdk_url": "https://cangjie-lang.cn/v1/files/auth/downLoad?nsId=142267&fileName=cangjie-sdk-linux-x64-1.2.1.tar.gz&objectKey=6af2edbae4bd101f57762f7c",
        "sdk_sha256": "5616624fcb48db150df2accde6669a2c8cc5e851d79e623a5469c4e4cd7a491f",
        "stdx_url": "https://gitcode.com/Cangjie/cangjie_stdx/releases/download/v1.2.1.1/cangjie-stdx-linux-x64-1.2.1.1.zip",
        "stdx_sha256": "21464b7a53ebf22f8f6a00d6f5837a11c177f35f37cecb9b5422e49b3237c89b",
    },
    "windows-x64": {
        "sdk_url": "https://cangjie-lang.cn/v1/files/auth/downLoad?nsId=142267&fileName=cangjie-sdk-windows-x64-1.2.1.zip&objectKey=6af2eb3ce4bd101f57762f75",
        "sdk_sha256": "35cc462a3cc3a560141e514f9ad4acf29d5fb7b98300978baf453bb7e0bd8aff",
        "stdx_url": "https://gitcode.com/Cangjie/cangjie_stdx/releases/download/v1.2.1.1/cangjie-stdx-windows-x64-1.2.1.1.zip",
        "stdx_sha256": "36a91c5b588895944d2f317b1f0427f5f64f25290e5507c1655645a3343247b8",
    },
    "macos-arm64": {
        "sdk_url": "https://cangjie-lang.cn/v1/files/auth/downLoad?nsId=142267&fileName=cangjie-sdk-mac-aarch64-1.2.1.tar.gz&objectKey=6af2ec43e4bd101f57762f78",
        "sdk_sha256": "6b7bdc3bed5b8ecd7ce07741b3793b911f775d5c70a2d8a316088e2dc621d8d9",
        "stdx_url": "https://gitcode.com/Cangjie/cangjie_stdx/releases/download/v1.2.1.1/cangjie-stdx-mac-aarch64-1.2.1.1.zip",
        "stdx_sha256": "95f891aa9dae3f08328af830cd3d48ad0c7aad009b76930b748463d96dc8e57b",
    },
}


def native_platform() -> str:
    system = {"Linux": "linux", "Windows": "windows", "Darwin": "macos"}.get(platform.system())
    arch = {"amd64": "x64", "x86_64": "x64", "arm64": "arm64", "aarch64": "arm64"}.get(
        platform.machine().lower())
    result = f"{system}-{arch}"
    if result not in ARCHIVES:
        raise ValueError(f"no pinned STS SDK for {platform.system()} {platform.machine()}")
    return result


def pins_for(platform_id: str) -> dict[str, str]:
    pair = ARCHIVES[platform_id]
    # Stable package metadata records the three-part compatibility version;
    # the archive name and checksum identify the exact stdx release.
    return {
        **pair, "sdk_version": SDK_VERSION, "stdx_version": SDK_VERSION,
        "sdk_name": archive_name(pair["sdk_url"]), "stdx_name": archive_name(pair["stdx_url"]),
    }


def append_lines(path: Path, lines: list[str]) -> None:
    if any("\n" in line or "\r" in line for line in lines):
        raise ValueError("GitHub Actions environment entry contains a line break")
    with path.open("a", encoding="utf-8", newline="\n") as stream:
        stream.writelines(f"{line}\n" for line in lines)


def export_github_environment() -> None:
    # Run after sourcing the SDK's envsetup.sh. In particular, Windows needs
    # the vendor runtime and tool DLL directories on native PATH, not just bin/.
    root = Path(os.environ["CANGJIE_SDK_ROOT"]).resolve()
    paths = [Path(entry) for entry in os.environ["PATH"].split(os.pathsep) if entry]
    sdk_paths = [entry for entry in paths if entry.is_relative_to(root)]
    if root / "bin" not in sdk_paths or root / "tools" / "bin" not in sdk_paths:
        raise ValueError("envsetup did not put the pinned compiler and package manager on PATH")
    # The SDK shell runs in the composite action; later macOS builds still
    # need its Xcode sysroot to resolve the system libraries.
    if platform.system() == "Darwin" and not os.environ.get("SDKROOT"):
        raise ValueError("envsetup did not locate the macOS system SDK")
    append_lines(Path(os.environ["GITHUB_PATH"]), [str(entry) for entry in reversed(sdk_paths)])
    toolchain_environment = [
        f"{key}={os.environ[key]}"
        for key in ("LD_LIBRARY_PATH", "DYLD_FALLBACK_LIBRARY_PATH", "SDKROOT")
        if key in os.environ
    ]
    append_lines(Path(os.environ["GITHUB_ENV"]), [f"CANGJIE_SDK_ROOT={root.as_posix()}",
                 f"CANGJIE_HOME={root.as_posix()}", *toolchain_environment])


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    commands = parser.add_subparsers(dest="command", required=True)
    pins = commands.add_parser("pins")
    pins.add_argument("--platform", choices=ARCHIVES)
    pins.add_argument("--github-output", required=True, type=Path)
    install = commands.add_parser("install")
    install.add_argument("--destination", required=True, type=Path)
    install.add_argument("--github-output", type=Path)
    commands.add_parser("github-env")
    args = parser.parse_args()

    if args.command == "github-env":
        export_github_environment()
        return 0
    if args.command == "pins":
        info = pins_for(args.platform or native_platform())
        append_lines(args.github_output, [f"{key}={value}" for key, value in info.items()])
        return 0
    info = pins_for(native_platform())
    return install_combined(argparse.Namespace(
        url=info["sdk_url"], sha256=info["sdk_sha256"], stdx_url=info["stdx_url"],
        stdx_sha256=info["stdx_sha256"], stdx_archive_name=None,
        destination=args.destination, github_output=args.github_output,
    ))


if __name__ == "__main__":
    raise SystemExit(main())
