#!/usr/bin/env python3
"""Validate DockPager's actual rootless/roothide package layout and binaries."""
import io
import pathlib
import plistlib
import subprocess
import sys
import tarfile
import tempfile


def archive(deb, prefix):
    members = subprocess.check_output(["ar", "t", str(deb)], text=True).splitlines()
    name = next(n for n in members if n.startswith(prefix + ".tar"))
    data = subprocess.check_output(["ar", "p", str(deb), name])
    with tarfile.open(fileobj=io.BytesIO(data), mode="r:*") as tar:
        return {m.name.removeprefix("./"): tar.extractfile(m).read() for m in tar if m.isfile()}


def validate(path):
    controls = archive(path, "control")
    control = controls["control"].decode()
    fields = dict(line.split(": ", 1) for line in control.splitlines() if ": " in line and not line.startswith(" "))
    assert fields["Package"] == "com.gusing.dockpager"
    assert fields["Version"] == "1.7.68"
    arch = fields["Architecture"]
    assert arch in ("iphoneos-arm64", "iphoneos-arm64e")
    assert "mobilesubstrate" in fields["Depends"] and "preferenceloader" in fields["Depends"]
    files = archive(path, "data")
    base = "var/jb/" if arch == "iphoneos-arm64" else ""
    if not base:
        assert not any(n.startswith("var/jb/") for n in files)
    library = base + "Library/"
    dylib = library + "MobileSubstrate/DynamicLibraries/GUsingDockPager.dylib"
    inject = plistlib.loads(files[dylib.replace(".dylib", ".plist")])
    assert inject["Filter"]["Bundles"] == ["com.apple.springboard"]
    panel = library + "PreferenceBundles/GUsingDockPagerPrefs.bundle/"
    info = plistlib.loads(files[panel + "Info.plist"])
    executable = panel + info["CFBundleExecutable"]
    assert "entry" in plistlib.loads(files[library + "PreferenceLoader/Preferences/GUsingDockPagerPrefs.plist"])
    root = plistlib.loads(files[panel + "GUsingDockPagerRoot.plist"])
    assert root
    assert b"GUsingDockPagerRoot" in files[executable]
    assert b"becomeFirstResponder" not in files[dylib]
    with tempfile.TemporaryDirectory(prefix="dockpager-deb-check-") as temp:
        for name in (dylib, executable):
            binary = pathlib.Path(temp) / pathlib.Path(name).name
            binary.write_bytes(files[name])
            slices = subprocess.check_output(["lipo", "-archs", str(binary)], text=True).split()
            assert "arm64" in slices and "arm64e" in slices, slices
            headers = subprocess.check_output(["otool", "-hv", str(binary)], text=True)
            assert "DYLIB" in headers
            dependencies = subprocess.check_output(["otool", "-L", str(binary)], text=True)
            assert "/Users/" not in dependencies
            subprocess.run(["ldid", "-e", str(binary)], check=True, stdout=subprocess.DEVNULL)
    print(f"PASS {path.name}: version={fields['Version']}, layout={arch}, {len(files)} files, fat arm64+arm64e, dylib/panel/filter valid, signature inspection succeeded")
    print("NOTE: roothide reuses the rootless build with .jbroot rpaths; installation and runtime relocation require device validation.")


for argument in sys.argv[1:]:
    validate(pathlib.Path(argument).resolve())
