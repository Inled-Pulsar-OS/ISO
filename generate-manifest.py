#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""
Pulsar OS - Release Manifest Generator
Generates and updates:
1. releases.json - Original format for SquashFS & Internet Recovery (strictly preserves schema).
2. isos.json     - Dedicated ISO manifest with identical schema listing ISO files, sizes, and SHA-256 hashes.
3. SHA256SUMS    - Checksum file for distribution verification.

The website is a separate static site (Inled-Pulsar-OS/downloads-os); this
script never generates HTML.
"""

import os
import argparse
import hashlib
import json
import urllib.request
from pathlib import Path

DEFAULT_PROJECT = "pulsaros-inled"
DEFAULT_BASE_URL = "https://downloads.sourceforge.net/project"

DEFAULT_MIRRORS = [
    {"id": "auto", "name": "Automático (SourceForge CDN / Fast Anycast)"},
    {"id": "netix", "name": "NetIX (Europa / Internacional)"},
    {"id": "deac-riga", "name": "DEAC Riga (Europa del Norte)"},
    {"id": "altushost-swe", "name": "AltusHost (Suecia)"},
    {"id": "liquidtelecom", "name": "Liquid Telecom (África / Global)"},
    {"id": "cfhcable", "name": "CFH Cable (Norteamérica)"}
]

ALL_BASES = ["arch", "debian"]
ALL_BOOTLOADERS = ["grub", "refind"]

def sha256_file(filepath: str) -> str:
    if not os.path.exists(filepath):
        return ""
    h = hashlib.sha256()
    with open(filepath, "rb") as f:
        while chunk := f.read(65536):
            h.update(chunk)
    return h.hexdigest()

def get_file_size(filepath: str) -> int:
    try:
        return os.path.getsize(filepath)
    except Exception:
        return 0

def format_size(bytes_val: int) -> str:
    if bytes_val <= 0:
        return "0 B"
    units = ["B", "KB", "MB", "GB", "TB"]
    i = 0
    val = float(bytes_val)
    while val >= 1024.0 and i < len(units) - 1:
        val /= 1024.0
        i += 1
    return f"{val:.2f} {units[i]}"

def fetch_remote_manifest(filename: str = "releases.json") -> dict:
    urls = [
        f"https://downloads-os.inled.es/{filename}",
        f"https://releases.pulsaros.inled.es/{filename}",
        f"https://pulsaros-releases.pages.dev/{filename}",
        f"https://raw.githubusercontent.com/Inled-Pulsar-OS/ISO/main/configs/{filename}"
    ]
    for u in urls:
        try:
            req = urllib.request.Request(u, headers={"User-Agent": "PulsarOS-Manifest-Builder/1.0"})
            with urllib.request.urlopen(req, timeout=4) as response:
                if response.status == 200:
                    return json.loads(response.read().decode("utf-8"))
        except Exception:
            continue
    return {}

def generate_manifest(args):
    manifest_path = Path(args.output_json)
    isos_json_path = manifest_path.parent / "isos.json"

    releases_data = {}
    isos_data = {}

    # 1. Load existing manifests (may contain multiple editions)
    if manifest_path.exists():
        try:
            with open(manifest_path, "r", encoding="utf-8") as f:
                releases_data = json.load(f)
        except Exception:
            pass

    if not releases_data or "editions" not in releases_data:
        for src in (Path("ISO/configs/releases.json"), Path("configs/releases.json")):
            if src.exists():
                try:
                    with open(src, "r", encoding="utf-8") as f:
                        releases_data = json.load(f)
                except Exception:
                    pass
                if "editions" in releases_data:
                    break

    if not releases_data or "editions" not in releases_data:
        releases_data = {"latest_edition": "", "mirrors": DEFAULT_MIRRORS, "editions": {}}

    if isos_json_path.exists():
        try:
            with open(isos_json_path, "r", encoding="utf-8") as f:
                isos_data = json.load(f)
        except Exception:
            pass

    if not isos_data or "editions" not in isos_data:
        for src in (Path("ISO/configs/isos.json"), Path("configs/isos.json")):
            if src.exists():
                try:
                    with open(src, "r", encoding="utf-8") as f:
                        isos_data = json.load(f)
                except Exception:
                    pass
                if "editions" in isos_data:
                    break

    if not isos_data or "editions" not in isos_data:
        isos_data = {"latest_edition": "", "mirrors": DEFAULT_MIRRORS, "editions": {}}

    # Edition we are building/updating
    edition = args.edition
    ver = args.version
    branch = args.branch
    full_tag = f"{ver}-{edition}"  # e.g. 0.4-beta-bittenfruit (matches SourceForge filenames)
    project = args.project or DEFAULT_PROJECT
    base_url = f"{DEFAULT_BASE_URL}/{project}"

    # Build the node for the current (edition, version)
    def build_version_node():
        node = {"branch": branch}
        if not args.dist_dir:
            for base in ALL_BASES:
                node[base] = {}
                for boot in ALL_BOOTLOADERS:
                    node[base][boot] = {
                        "iso": f"{base_url}/pulsaros-{full_tag}-{base}-{boot}-{full_tag}.iso",
                        "squashfs": f"{base_url}/pulsaros-{full_tag}-{base}-{boot}-{full_tag}.squashfs",
                        "sha256": "",
                        "size_bytes": 3145728000 if base == "arch" else 2800000000
                    }
        return node

    # Merge a version node into releases editions
    rel_ed = releases_data["editions"].setdefault(edition, {
        "id": edition,
        "name": args.edition_name or edition.title(),
        "latest_version": "",
        "versions": {}
    })
    rel_ed["versions"].setdefault(ver, build_version_node())

    # Merge into isos editions (same tree but ISO-focused)
    isos_ed = isos_data["editions"].setdefault(edition, {
        "id": edition,
        "name": args.edition_name or edition.title(),
        "latest_version": "",
        "versions": {}
    })
    isos_ed.setdefault("versions", {})
    iso_node = isos_ed["versions"].setdefault(ver, {})
    iso_node.setdefault("branch", branch)
    if not args.dist_dir:
        for base in ALL_BASES:
            iso_node.setdefault(base, {})
            for boot in ALL_BOOTLOADERS:
                rel_item = rel_ed["versions"][ver][base][boot]
                iso_node[base].setdefault(boot, {
                    "iso": rel_item["iso"],
                    "sha256": rel_item.get("sha256", ""),
                    "size_bytes": rel_item.get("size_bytes", 4800000000 if base == "arch" else 4500000000)
                })

    # 2. Scan dist-dir artifacts to populate exact sizes and SHA-256 sums
    scanned_hashes = {}
    scanned_pairs = set()
    if args.dist_dir and os.path.exists(args.dist_dir):
        print(f"Scanning build artifacts in dist directory: {args.dist_dir}")
        for entry in os.scandir(args.dist_dir):
            if not entry.is_file():
                continue
            fname = entry.name.lower()
            if not (fname.endswith(".iso") or fname.endswith(".squashfs")):
                continue

            detected_base = "debian" if "debian" in fname else ("arch" if "arch" in fname else None)
            detected_boot = "refind" if "refind" in fname else ("grub" if "grub" in fname else None)
            if not detected_base or not detected_boot:
                print(f"  Skipping unclassified artifact: {entry.name}")
                continue

            fsize = get_file_size(entry.path)
            fhash = sha256_file(entry.path)
            scanned_hashes[entry.name] = fhash
            scanned_pairs.add((detected_base, detected_boot))

            rel_base = rel_ed["versions"][ver].setdefault(detected_base, {})
            rel_item = rel_base.setdefault(detected_boot, {})
            iso_base = iso_node.setdefault(detected_base, {})
            iso_item = iso_base.setdefault(detected_boot, {})

            if fname.endswith(".squashfs"):
                rel_item["squashfs"] = f"{base_url}/{entry.name}"
                rel_item["sha256"] = fhash
                rel_item["size_bytes"] = fsize
                print(f"  [SquashFS] {detected_base}/{detected_boot}: {entry.name} ({format_size(fsize)})")
            elif fname.endswith(".iso"):
                rel_item["iso"] = f"{base_url}/{entry.name}"
                iso_item["iso"] = f"{base_url}/{entry.name}"
                iso_item["sha256"] = fhash
                iso_item["size_bytes"] = fsize
                print(f"  [ISO] {detected_base}/{detected_boot}: {entry.name} ({format_size(fsize)})")

        # Remove unbuilt placeholder entries (e.g. grub when only refind was built)
        if scanned_pairs:
            for base in list(ALL_BASES):
                for target_node in (rel_ed["versions"][ver], iso_node):
                    if base in target_node and isinstance(target_node[base], dict):
                        for boot in list(target_node[base].keys()):
                            if (base, boot) not in scanned_pairs and not target_node[base][boot].get("sha256"):
                                del target_node[base][boot]
                        if not target_node[base]:
                            del target_node[base]

    # 3. Set latest edition / latest version
    if args.set_latest or not releases_data.get("latest_edition"):
        releases_data["latest_edition"] = edition
        isos_data["latest_edition"] = edition
    if args.set_latest or not rel_ed.get("latest_version"):
        rel_ed["latest_version"] = ver
        isos_ed["latest_version"] = ver

    # 4. Write manifests (merge, preserving all editions)
    def write_json(path, data):
        path.parent.mkdir(parents=True, exist_ok=True)
        with open(path, "w", encoding="utf-8") as f:
            json.dump(data, f, indent=2, ensure_ascii=False)

    write_json(manifest_path, releases_data)
    write_json(isos_json_path, isos_data)
    print(f"Successfully wrote releases.json: {manifest_path}")
    print(f"Successfully wrote isos.json: {isos_json_path}")

    # Synchronize committed config copies
    for cfg in (Path("configs"), Path("ISO/configs")):
        write_json(cfg / "releases.json", releases_data)
        write_json(cfg / "isos.json", isos_data)
    print("Synced config copies to configs/ and ISO/configs/")

    # 5. SHA256SUMS file (only regenerate from an actual dist-dir scan,
    #    which emits both .iso and .squashfs entries with the correct hashes).
    #    When just regenerating the site, the committed configs/SHA256SUMS is preserved.
    if args.dist_dir and scanned_hashes:
        sha_path = manifest_path.parent / "SHA256SUMS"
        sha_path.parent.mkdir(parents=True, exist_ok=True)
        with open(sha_path, "w", encoding="utf-8") as f:
            for fname, fhash in sorted(scanned_hashes.items()):
                f.write(f"{fhash}  {fname}\n")
        for cfg in (Path("configs"), Path("ISO/configs")):
            with open(cfg / "SHA256SUMS", "w", encoding="utf-8") as f:
                for fname, fhash in sorted(scanned_hashes.items()):
                    f.write(f"{fhash}  {fname}\n")
        print(f"Generated SHA256SUMS to: {sha_path}")


def main():
    parser = argparse.ArgumentParser(description="Generate Pulsar OS releases.json & isos.json manifests")
    parser.add_argument("--version", default="0.4-beta", help="Release version tag (short, without edition suffix)")
    parser.add_argument("--edition", default="bittenfruit", help="Edition id (e.g. bittenfruit, tube-os, wintux)")
    parser.add_argument("--edition-name", default="", help="Display name for the edition (defaults to title-cased id)")
    parser.add_argument("--branch", default="stable", help="Release branch: 'stable' or 'unstable'")
    parser.add_argument("--dist-dir", help="Directory containing built ISO and SquashFS files to scan (e.g. dist/)")
    parser.add_argument("--project", default=DEFAULT_PROJECT, help="SourceForge project name")
    parser.add_argument("--output-json", default="ISO/configs/releases.json", help="Path to output releases.json")
    parser.add_argument("--set-latest", action="store_true", help="Set this edition and version as latest")

    args = parser.parse_args()
    generate_manifest(args)

if __name__ == "__main__":
    main()
