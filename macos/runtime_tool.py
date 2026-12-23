#!/usr/bin/env python3
"""Mach-O chores for the runtime of the Mac app (see macos/build-runtime.sh
and macos/build-app.sh). Runs on macOS with the Xcode command line tools
(lipo, otool, install_name_tool, codesign).

  relocate-pgsql DIR PREFIX
      DIR holds bin/, lib/ and share/ copied from a PostgreSQL installed
      into PREFIX. Points every reference to PREFIX/lib at the copy, relative
      to the binary, so the folder works wherever it is.

  combine ARM64_DIR X86_64_DIR OUT_DIR
      Joins the runtimes built on an Apple silicon and on an Intel Mac into
      one: every Mach-O file becomes a universal file (lipo), every other file
      is taken from ARM64_DIR. Fails when the two do not hold the same
      programs and libraries.

  sign DIR
      Signs every program and library in DIR ad hoc (Apple silicon only runs
      signed code; lipo and install_name_tool leave invalid signatures).

  check DIR --archs arm64[,x86_64] --minos 15.0
      Checks every Mach-O file in DIR: only the given architectures, built
      for that macOS version or older, linked only against macOS itself or
      files inside DIR, signed (programs and libraries).
"""

import argparse
import filecmp
import os
import shutil
import stat
import subprocess
import sys

MACHO_MAGICS = {
    b"\xfe\xed\xfa\xce", b"\xce\xfa\xed\xfe",  # 32-bit
    b"\xfe\xed\xfa\xcf", b"\xcf\xfa\xed\xfe",  # 64-bit
    b"\xca\xfe\xba\xbe", b"\xca\xfe\xba\xbf",  # universal
}
# Mach-O file types that carry a code signature.
MH_EXECUTE, MH_DYLIB, MH_BUNDLE = 2, 6, 8
SYSTEM_PREFIXES = ("/usr/lib/", "/System/Library/")


def run(*args):
    return subprocess.run(args, check=True, capture_output=True, text=True).stdout


def is_macho(path):
    if os.path.islink(path) or not os.path.isfile(path):
        return False
    with open(path, "rb") as f:
        return f.read(4) in MACHO_MAGICS


def macho_filetype(path):
    """File type (MH_EXECUTE, ...) of a thin file or of the first slice."""
    with open(path, "rb") as f:
        header = f.read(32)
        magic = header[:4]
        if magic in (b"\xca\xfe\xba\xbe", b"\xca\xfe\xba\xbf"):
            # Universal: big-endian fat_arch entries follow; offset of slice 1.
            if magic == b"\xca\xfe\xba\xbe":
                offset = int.from_bytes(header[16:20], "big")
            else:
                offset = int.from_bytes(header[16:24], "big")
            f.seek(offset)
            header = f.read(32)
            magic = header[:4]
        order = "little" if magic in (b"\xce\xfa\xed\xfe", b"\xcf\xfa\xed\xfe") else "big"
        return int.from_bytes(header[12:16], order)


def signable(path):
    return macho_filetype(path) in (MH_EXECUTE, MH_DYLIB, MH_BUNDLE)


def walk_files(root):
    for dirpath, dirnames, filenames in os.walk(root):
        dirnames.sort()
        for name in sorted(filenames):
            yield os.path.join(dirpath, name)


def macho_files(root):
    return [p for p in walk_files(root) if is_macho(p)]


def archs(path):
    return run("lipo", "-archs", path).split()


def load_commands(path):
    """Parsed `otool -l` output for every architecture: list of dicts."""
    commands, current = [], None
    for raw in run("otool", "-arch", "all", "-l", path).splitlines():
        line = raw.strip()
        if line.startswith("Load command"):
            current = {}
            commands.append(current)
        elif current is not None and " " in line:
            key, value = line.split(None, 1)
            current.setdefault(key, value)
    return commands


def install_name(path):
    lines = run("otool", "-D", path).splitlines()
    return lines[-1].strip() if len(lines) > 1 else None


def linked_libraries(path):
    """Libraries a Mach-O file loads (without its own install name)."""
    own = install_name(path)
    libs = set()
    for raw in run("otool", "-arch", "all", "-L", path).splitlines():
        if raw.startswith("\t"):
            lib = raw.strip().rsplit(" (compatibility", 1)[0]
            if lib != own:
                libs.add(lib)
    return sorted(libs)


def version_tuple(text):
    return tuple(int(part) for part in text.split("."))


# ---- relocate-pgsql ----------------------------------------------------------

def relocate_pgsql(directory, prefix):
    prefix_lib = os.path.join(os.path.realpath(prefix), "lib") + "/"
    raw_prefix_lib = os.path.join(prefix, "lib") + "/"
    changed = 0
    for path in macho_files(directory):
        rel_dir = os.path.relpath(os.path.dirname(path), directory)
        own = install_name(path)
        if own and (own.startswith(prefix_lib) or own.startswith(raw_prefix_lib)):
            run("install_name_tool", "-id", "@rpath/" + os.path.basename(own), path)
            changed += 1
        for lib in linked_libraries(path):
            for start in (prefix_lib, raw_prefix_lib):
                if lib.startswith(start):
                    target = os.path.join("lib", lib[len(start):])
                    if not os.path.exists(os.path.join(directory, target)):
                        sys.exit(f"{path} needs {lib}, which is not in {directory}/lib")
                    if rel_dir == "bin":
                        new = "@executable_path/../" + target
                    else:
                        new = "@loader_path/" + os.path.relpath(target, rel_dir)
                    run("install_name_tool", "-change", lib, new, path)
                    changed += 1
                    break
        for command in load_commands(path):
            if command.get("cmd") == "LC_RPATH":
                rpath = command["path"].rsplit(" (offset", 1)[0]
                if not rpath.startswith("@"):
                    run("install_name_tool", "-delete_rpath", rpath, path)
                    changed += 1
    print(f"relocated {changed} references in {directory}")


# ---- combine -----------------------------------------------------------------

def combine(arm_dir, x86_dir, out_dir):
    if os.path.exists(out_dir):
        shutil.rmtree(out_dir)
    problems, only_arm, only_x86, differing, joined = [], [], [], [], 0

    for dirpath, dirnames, filenames in os.walk(arm_dir):
        dirnames.sort()
        rel_dir = os.path.relpath(dirpath, arm_dir)
        os.makedirs(os.path.join(out_dir, rel_dir), exist_ok=True)
        entries = sorted(filenames) + [d for d in dirnames if os.path.islink(os.path.join(dirpath, d))]
        for name in entries:
            rel = os.path.normpath(os.path.join(rel_dir, name))
            a, x, o = (os.path.join(d, rel) for d in (arm_dir, x86_dir, out_dir))
            if os.path.islink(a):
                os.symlink(os.readlink(a), o)
                if not os.path.islink(x) or os.readlink(x) != os.readlink(a):
                    differing.append(rel)
            elif is_macho(a):
                if not is_macho(x):
                    problems.append(f"{rel}: no Intel counterpart")
                    continue
                if archs(a) != ["arm64"] or archs(x) != ["x86_64"]:
                    problems.append(f"{rel}: architectures {archs(a)} / {archs(x)}")
                    continue
                run("lipo", "-create", a, x, "-output", o)
                os.chmod(o, stat.S_IMODE(os.lstat(a).st_mode))
                joined += 1
            else:
                shutil.copy2(a, o)
                if not os.path.lexists(x):
                    only_arm.append(rel)
                elif not os.path.isfile(x) or not filecmp.cmp(a, x, shallow=False):
                    differing.append(rel)

    for path in walk_files(x86_dir):
        rel = os.path.relpath(path, x86_dir)
        if not os.path.lexists(os.path.join(arm_dir, rel)):
            if is_macho(path):
                problems.append(f"{rel}: only in the Intel runtime")
            else:
                only_x86.append(rel)

    print(f"joined {joined} Mach-O files into universal files")
    for title, items in (("only in the arm64 runtime", only_arm),
                         ("only in the x86_64 runtime", only_x86),
                         ("different, taken from arm64", differing)):
        if items:
            print(f"{len(items)} files {title}:")
            for item in items[:40]:
                print(f"  {item}")
            if len(items) > 40:
                print(f"  ... and {len(items) - 40} more")
    if problems:
        print("\n".join(problems), file=sys.stderr)
        sys.exit("the two runtimes do not match")


# ---- sign --------------------------------------------------------------------

def sign(directory):
    count = 0
    for path in macho_files(directory):
        if signable(path):
            run("codesign", "--force", "--sign", "-", "--timestamp=none", path)
            count += 1
    print(f"signed {count} programs and libraries in {directory}")


# ---- check -------------------------------------------------------------------

def check(directory, expected_archs, minos):
    root = os.path.realpath(directory)
    problems, count = [], 0
    for path in macho_files(directory):
        count += 1
        rel = os.path.relpath(path, directory)
        found = sorted(archs(path))
        if found != sorted(expected_archs):
            problems.append(f"{rel}: architectures {found}")

        for command in load_commands(path):
            cmd = command.get("cmd")
            version = command.get("minos") if cmd == "LC_BUILD_VERSION" else (
                command.get("version") if cmd == "LC_VERSION_MIN_MACOSX" else None)
            if version and version_tuple(version) > version_tuple(minos):
                problems.append(f"{rel}: needs macOS {version}")
            if cmd == "LC_RPATH":
                rpath = command["path"].rsplit(" (offset", 1)[0]
                if not rpath.startswith("@"):
                    problems.append(f"{rel}: search path {rpath}")

        for lib in linked_libraries(path):
            if lib.startswith(SYSTEM_PREFIXES):
                continue
            if lib.startswith("@loader_path/"):
                target = os.path.join(os.path.dirname(path), lib[len("@loader_path/"):])
            elif lib.startswith("@executable_path/"):
                target = os.path.join(os.path.dirname(path), lib[len("@executable_path/"):])
            else:
                problems.append(f"{rel}: links {lib}")
                continue
            target = os.path.realpath(target)
            if not target.startswith(root + "/") or not os.path.isfile(target):
                problems.append(f"{rel}: links {lib}, which is missing")

        if signable(path):
            result = subprocess.run(["codesign", "--verify", "--strict", path],
                                    capture_output=True, text=True)
            if result.returncode != 0:
                problems.append(f"{rel}: signature: {result.stderr.strip()}")

    print(f"checked {count} Mach-O files in {directory}")
    if count == 0:
        problems.append("no Mach-O files found")
    if problems:
        print("\n".join(problems), file=sys.stderr)
        sys.exit(f"{len(problems)} problems")


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    sub = parser.add_subparsers(dest="command", required=True)
    p = sub.add_parser("relocate-pgsql")
    p.add_argument("directory")
    p.add_argument("prefix")
    p = sub.add_parser("combine")
    p.add_argument("arm64_dir")
    p.add_argument("x86_64_dir")
    p.add_argument("out_dir")
    p = sub.add_parser("sign")
    p.add_argument("directory")
    p = sub.add_parser("check")
    p.add_argument("directory")
    p.add_argument("--archs", required=True)
    p.add_argument("--minos", required=True)
    args = parser.parse_args()

    if args.command == "relocate-pgsql":
        relocate_pgsql(args.directory, args.prefix)
    elif args.command == "combine":
        combine(args.arm64_dir, args.x86_64_dir, args.out_dir)
    elif args.command == "sign":
        sign(args.directory)
    else:
        check(args.directory, args.archs.split(","), args.minos)


if __name__ == "__main__":
    main()
