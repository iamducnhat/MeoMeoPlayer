#!/usr/bin/env python3
"""Create the direct-root platform-tools ADB package from the reviewed package.

The input package is intentionally kept in its original ``bin/adb`` layout
for receipt compatibility.  This helper creates the layout consumed by the
AndroidEmulator packager: ``adb`` at the input root and ``lib/`` beside it.
It never follows or creates symlinks, and it rejects load commands that would
escape the package.
"""

from __future__ import annotations

import argparse
import hashlib
import json
import pathlib
import shutil
import subprocess


RELEASE = "20261030"


def run(*args: str, capture: bool = False) -> str:
    result = subprocess.run(
        list(args),
        check=True,
        text=True,
        stdout=subprocess.PIPE if capture else subprocess.DEVNULL,
        stderr=subprocess.PIPE if capture else subprocess.DEVNULL,
        timeout=30,
    )
    return result.stdout if capture else ""


def sha256(path: pathlib.Path) -> str:
    digest = hashlib.sha256()
    with path.open("rb") as stream:
        for chunk in iter(lambda: stream.read(1024 * 1024), b""):
            digest.update(chunk)
    return digest.hexdigest()


def deps(path: pathlib.Path) -> list[str]:
    lines = run("otool", "-L", str(path), capture=True).splitlines()[1:]
    return [line.strip().split(" (", 1)[0] for line in lines if line.strip()]


def rpaths(path: pathlib.Path) -> list[str]:
    lines = run("otool", "-l", str(path), capture=True).splitlines()
    values: list[str] = []
    for index, line in enumerate(lines):
        if line.strip() != "cmd LC_RPATH":
            continue
        for candidate in lines[index + 1 : index + 8]:
            if "path " in candidate:
                values.append(candidate.strip().split("path ", 1)[1].split(" (offset", 1)[0])
                break
    return values


def is_bundled(dep: str) -> bool:
    return dep.startswith("@executable_path/lib/") or dep.startswith("@loader_path/")


def bundled_target(root: pathlib.Path, owner: pathlib.Path, dep: str) -> pathlib.Path | None:
    if dep.startswith("@executable_path/lib/"):
        return (root / "lib" / dep.removeprefix("@executable_path/lib/")).resolve()
    if dep.startswith("@loader_path/"):
        return (owner.parent / dep.removeprefix("@loader_path/")).resolve()
    return None


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("original_package", type=pathlib.Path)
    parser.add_argument("output_package", type=pathlib.Path)
    parser.add_argument("source_archive", type=pathlib.Path, nargs="?")
    parser.add_argument("--expected-dylibs", type=int, choices=(1, 86), default=86,
                        help="Reviewed runtime closure: 86 legacy dylibs or one replaceable libusb dylib.")
    parser.add_argument("--build-recipe", type=pathlib.Path,
                        help="Include the reproducible static-dependency recipe with its SHA-256.")
    arguments = parser.parse_args()
    original = arguments.original_package.resolve()
    output = arguments.output_package.resolve()
    source_archive = arguments.source_archive.resolve() if arguments.source_archive else None
    build_recipe = arguments.build_recipe
    if arguments.expected_dylibs == 1 and build_recipe is None:
        parser.error("the reduced closure requires --build-recipe")
    if build_recipe is not None:
        if build_recipe.is_symlink() or not build_recipe.is_file():
            parser.error("--build-recipe must be a regular non-symlink file")
        build_recipe = build_recipe.resolve()
    source_bin = original / "bin" / "adb"
    source_lib = original / "lib"
    if not source_bin.is_file() or not source_bin.stat().st_mode & 0o111:
        raise SystemExit(f"missing executable input: {source_bin}")
    if not source_lib.is_dir():
        raise SystemExit(f"missing input dylib directory: {source_lib}")

    if output.exists() or output.is_symlink():
        raise SystemExit(f"refusing to replace an existing output package: {output}")
    (output / "lib").mkdir(parents=True)
    dest_bin = output / "adb"
    shutil.copy2(source_bin, dest_bin)
    for source in sorted(source_lib.glob("*.dylib")):
        if source.is_symlink():
            raise SystemExit(f"symlink is not allowed in package input: {source}")
        shutil.copy2(source, output / "lib" / source.name)

    changes: list[dict[str, str]] = []
    direct = deps(dest_bin)
    edits: list[str] = []
    for dep in direct:
        if dep.startswith("@executable_path/../lib/"):
            name = dep.removeprefix("@executable_path/../lib/")
            replacement = "@executable_path/lib/" + name
            edits.extend(("-change", dep, replacement))
            changes.append({"file": "adb", "old": dep, "new": replacement})
    if edits:
        run("install_name_tool", *edits, str(dest_bin))

    runtime_files = [dest_bin, *sorted((output / "lib").glob("*.dylib"))]
    if len(runtime_files) != arguments.expected_dylibs + 1:
        raise SystemExit(
            f"expected {arguments.expected_dylibs} dylibs plus adb, found {len(runtime_files)} files"
        )
    if arguments.expected_dylibs == 1 and runtime_files[1].name != "libusb-1.0.0.dylib":
        raise SystemExit("the reduced closure must retain the replaceable libusb dylib")

    rpath_changes: list[dict[str, str]] = []
    for path in runtime_files:
        if path.is_symlink():
            raise SystemExit(f"symlink is not allowed in output: {path}")
        # The copied Homebrew Brotli/zstd dylibs carry a redundant
        # @loader_path/../lib RPATH. Their load commands already use
        # @loader_path, so deleting that RPATH removes traversal from the
        # whole-directory packager input without changing dependency edges.
        for rpath in rpaths(path):
            if rpath.startswith(("/opt/homebrew/", "@loader_path/../", "@executable_path/../")):
                run("install_name_tool", "-delete_rpath", rpath, str(path))
                rpath_changes.append({"file": str(path.relative_to(output)), "old": rpath, "new": "<deleted>"})
        run("codesign", "--force", "--sign", "-", str(path))

    all_nodes = {path.resolve() for path in runtime_files}
    direct_bundled = sorted(dep for dep in deps(dest_bin) if dep.startswith("@executable_path/lib/"))
    bundled_edges = 0
    system_edges = 0
    unresolved: list[dict[str, str]] = []
    bad_load_names: list[dict[str, str]] = []
    bad_rpaths: list[dict[str, str]] = []
    reachable: set[pathlib.Path] = set()
    queue = [dest_bin]
    while queue:
        owner = queue.pop(0)
        for rpath in rpaths(owner):
            if rpath != "@loader_path":
                bad_rpaths.append({"file": str(owner.relative_to(output)), "rpath": rpath})
        for dep in deps(owner):
            if dep.startswith(("/opt/homebrew/", "@rpath", "../")) or "/../" in dep:
                bad_load_names.append({"file": str(owner.relative_to(output)), "load_name": dep})
            if is_bundled(dep):
                bundled_edges += 1
                target = bundled_target(output, owner, dep)
                if target is None or not target.is_file() or target not in all_nodes:
                    unresolved.append({"file": str(owner.relative_to(output)), "load_name": dep})
                elif target not in reachable:
                    reachable.add(target)
                    queue.append(target)
            elif dep.startswith(("/usr/", "/System/")):
                system_edges += 1
            elif dep.startswith("@executable_path/../lib/") or dep.startswith("@loader_path/../"):
                bad_load_names.append({"file": str(owner.relative_to(output)), "load_name": dep})
            else:
                unresolved.append({"file": str(owner.relative_to(output)), "load_name": dep})

    unreachable = sorted(
        str(path.relative_to(output))
        for path in all_nodes
        if path != dest_bin.resolve() and path not in reachable
    )
    if bad_load_names or bad_rpaths or unresolved or unreachable:
        raise SystemExit(
            json.dumps(
                {
                    "bad_load_names": bad_load_names,
                    "bad_rpaths": bad_rpaths,
                    "unresolved_edges": unresolved,
                    "unreachable_dylibs": unreachable,
                },
                indent=2,
            )
        )

    if source_archive is not None:
        if not source_archive.is_file():
            raise SystemExit(f"corresponding-source archive is missing: {source_archive}")
        archive_hash = sha256(source_archive)
        archive_name = source_archive.name
    else:
        archive_hash = ""
        archive_name = ""
    notices = output / "NOTICES"
    notices.mkdir()
    notice = notices / f"SOURCE-ADB-{RELEASE}.md"
    notice.write_text(
        "# Source ADB notices and corresponding source\n\n"
        "Runtime: android-tools 37.0.0p1, Darwin arm64, macOS 27.0.\n\n"
        f"Corresponding-source asset: `{archive_name}`\n"
        f"Corresponding-source SHA-256: `{archive_hash}`\n"
        "The corresponding-source archive is kept beside this full release directory.\n"
        "It contains the pinned source checkout, exact submodule patch diffs, dependency source archives, and notices.\n\n"
        "This platform-tools directory is self-contained at runtime:\n"
        "- `adb` is at this directory root.\n"
        "- `lib/*.dylib` is the bundled runtime closure.\n"
        "- executable load names use `@executable_path/lib/...`; dylib load names use `@loader_path/...`.\n\n"
        "The existing SDK platform-tools ADB is not part of this directory.\n"
    )
    notices_hash = notices / f"SOURCE-ADB-{RELEASE}.sha256"
    notices_hash.write_text(f"{archive_hash}  {archive_name}\n")
    recipe_record = None
    if build_recipe is not None:
        recipe_output = notices / "SOURCE-ADB-BUILD-RECIPE.sh"
        shutil.copy2(build_recipe, recipe_output)
        recipe_record = {"path": str(recipe_output.relative_to(output)), "sha256": sha256(recipe_output)}
        with notice.open("a") as stream:
            stream.write(
                "\nThe included `SOURCE-ADB-BUILD-RECIPE.sh` records this runtime's build method.\n"
                "The corresponding-source archive supplies its pinned upstream and dependency sources.\n"
                "The reduced closure links permissive dependencies into ADB and keeps libusb dynamically replaceable.\n"
            )

    closure = {
        "bad_load_names": bad_load_names,
        "bad_rpaths": bad_rpaths,
        "bundled_edges": bundled_edges,
        "direct_bundled_from_adb": direct_bundled,
        "dylibs": len(runtime_files) - 1,
        "layout": "platform-tools-root-adb",
        "mach_o_nodes": len(runtime_files),
        "reachable_dylibs": len(reachable),
        "root_binary": "adb",
        "rpath_changes": rpath_changes,
        "symlinks": [],
        "system_edges": system_edges,
        "unreachable_dylibs": unreachable,
        "unresolved_edges": unresolved,
    }
    (output / "closure-report.json").write_text(json.dumps(closure, indent=2, sort_keys=True) + "\n")
    (output / "load-name-changes.json").write_text(json.dumps(changes, indent=2, sort_keys=True) + "\n")
    (output / "rpath-changes.json").write_text(json.dumps(rpath_changes, indent=2, sort_keys=True) + "\n")
    version = run(str(dest_bin), "version", capture=True)
    manifest = {
        "binary": {"path": "adb", "sha256": sha256(dest_bin), "version": version},
        "closure": closure,
        "corresponding_source": {
            "archive": archive_name,
            "sha256": archive_hash,
        },
        "dylibs": [
            {"path": str(path.relative_to(output)), "sha256": sha256(path)}
            for path in sorted((output / "lib").glob("*.dylib"))
        ],
        "load_name_changes": changes,
        "rpath_changes": rpath_changes,
        "schema": "meomeoplayer.source-adb-platform-tools.v1",
    }
    if recipe_record is not None:
        manifest["corresponding_build_recipe"] = recipe_record
    (output / "manifest.json").write_text(json.dumps(manifest, indent=2, sort_keys=True) + "\n")
    print(f"platform package: {output}")
    print(f"adb sha256: {sha256(dest_bin)}")
    print(f"dylibs: {len(runtime_files) - 1}; direct bundled: {len(direct_bundled)}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
