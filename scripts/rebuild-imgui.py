"""Rebuild only the vendored Windows library, preserving the existing bindings.

Run python scripts/rebuild-imgui.py from an x64 MSVC developer prompt with
Git, Python 3.10+ and llvm-objcopy on PATH. The first run downloads sources.
"""

import importlib.util
import os
from pathlib import Path
import re
import shutil
import subprocess
import sys
import tempfile

ROOT = Path(__file__).resolve().parents[1]
VENDOR = ROOT / "vendor" / "odin-imgui"
CACHE = ROOT / "build" / "imgui-rebuild"

# Pin the commits behind the tags selected by vendor/odin-imgui/build.py.
COMMITS = {
    "imgui": "b48d1afbe8ee8b238e2961dc363a949dd7304e23",
    "SDL2": "25f9ed87ff6947d9576fc9d79dee0784e638ac58",
    "SDL3": "683181b47cfabd293e3ea409f838915b8297a4fd",
    "glfw": "7b6aead9fb88b3623e3b3725ebb42670cbe4c579",
    "Vulkan-Headers": "952f776f6573aafbb62ea717d871cd1d6816c387",
}


def checkout(folder, url, tag):
    target = CACHE / folder
    if not target.exists():
        target.parent.mkdir(parents=True, exist_ok=True)
        subprocess.run(["git", "clone", "--depth=1", "--branch", tag, url, target], check=True)
    git = ["git", "-C", target]
    head = subprocess.check_output(git + ["rev-parse", "HEAD"]).decode().strip()
    if head != COMMITS[target.name] or subprocess.check_output(git + ["status", "--porcelain", "--ignored"]):
        raise SystemExit(f"Expected clean checkout of {tag} at {target}")
    return target


def invoke_msvc(args, description):
    # build.py normally passes through cmd.exe. Pass an argument list directly
    # so the trimming prefix can contain spaces and no shell quoting is needed.
    tool, *flags = args
    if tool == "cl":
        flags = [flag.replace('\\"', '"') for flag in flags]
        flags.append("/d1trimfile:" + str(Path.cwd()) + os.sep)
    elif tool == "lib":
        # MSVC also emits an absolute object name in each CodeView record.
        for obj in flags:
            if obj.endswith(".obj"):
                subprocess.run(["llvm-objcopy", "--strip-debug", obj], check=True)
    subprocess.run([tool, "/Brepro", *flags], check=True)


def symbols(library):
    # Ignore compiler-generated string literals (including __FILE__), floating
    # point and vector constants. Compare every remaining public symbol.
    output = subprocess.check_output(["dumpbin", "/linkermember:1", library], env={**os.environ, "VSLANG": "1033"})
    listing = output.split(b" public symbols")[1].split(b"Summary")[0]
    names = re.findall(rb"^\s+[A-F0-9]+\s+(\S+)\s*$", listing, re.MULTILINE)
    return {name for name in names if not name.startswith((b"??_C@", b"__xmm@", b"__real@"))}


def rebuild(stage):
    sys.dont_write_bytecode = True
    spec = importlib.util.spec_from_file_location("imgui_build", VENDOR / "build.py")
    build = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(build)
    build.exec_vcvars = invoke_msvc
    imgui = checkout("imgui", "https://github.com/ocornut/imgui.git", build.imgui_version)
    shutil.copytree(imgui, stage / "imgui", ignore=shutil.ignore_patterns(".git"))
    deps = sorted({dep for name in build.wanted_backends for dep in build.backends[name].get("deps", [])})
    for name in deps:
        dep = build.backend_deps[name]
        folder = Path("backend_deps") / dep["path"]
        source = checkout(folder, dep["repo"], dep["commit"])
        shutil.copytree(source / "include", stage / folder / "include")
    os.chdir(stage)
    Path("temp").mkdir()
    sources = []
    for folder in (Path("imgui"), VENDOR / "dcimgui"):
        build.glob_copy(folder, "*.h", "temp")
        sources.extend(sorted(build.glob_copy(folder, "*.cpp", "temp")))
    build.compile(deps, sources, False)

    library = stage / build.get_platform_imgui_lib_name()
    data = library.read_bytes()
    # Require a directory or file name after the drive. The three-byte
    # prefix alone also occurs in the middle of binary data.
    if re.search(rb"[A-Za-z]:(?:\\|/(?!/))[\x20-\xff]{3}", data) or re.search(rb"[A-Za-z]\0:\0(?:\\\0|/\0(?!/\0))", data):
        raise SystemExit("Found an absolute Windows path in the new library")
    previous = VENDOR / library.name
    before, after = symbols(previous), symbols(library)
    if not before or before != after:
        raise SystemExit(f"Symbol mismatch: {len(before - after)} removed, {len(after - before)} added")
    library.replace(previous)
    print(f"Rebuilt {previous.name} with {len(after)} matching symbols")


if __name__ == "__main__":
    for tool in ("git", "cl", "lib", "llvm-objcopy", "dumpbin"):
        if not shutil.which(tool):
            raise SystemExit(f"Missing tool on PATH: {tool}")
    CACHE.mkdir(parents=True, exist_ok=True)
    cwd = Path.cwd()
    with tempfile.TemporaryDirectory(dir=CACHE) as directory:
        try:
            rebuild(Path(directory))
        finally:
            os.chdir(cwd)
