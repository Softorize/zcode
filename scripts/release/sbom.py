#!/usr/bin/env python3
"""Write or check the CycloneDX SBOM of ONE zcode release binary.

  sbom.py generate <version> <target> <binary> <zig_version> <musl_version|-> <out>
  sbom.py check    <sbom> <binary>

The SBOM it replaces was shared by all four binaries and the VSIX, carried no
hashes, recorded the Zig version as "unknown" (the job that wrote it had no
Zig), left out the musl libc the Linux binaries link statically, and named a
dependency `ref` that no component declared. This one describes a single
binary: its SHA-256, the Zig standard library it was compiled with, and, for
Linux, the bundled musl with a CPE so vulnerability scanners can match musl
advisories. `check` is the regression test: CI runs it on every SBOM it
produces.

Standard library only.
"""

import hashlib
import json
import sys
import uuid
from datetime import datetime, timezone


def sha256(path):
    h = hashlib.sha256()
    with open(path, "rb") as f:
        for chunk in iter(lambda: f.read(1 << 20), b""):
            h.update(chunk)
    return h.hexdigest()


def split_target(target):
    arch, _, os_name = target.partition("-")
    if arch not in ("x86_64", "aarch64") or os_name not in ("linux", "macos"):
        raise SystemExit("sbom.py: unsupported target %r" % target)
    return arch, os_name


def generate(version, target, binary, zig_version, musl_version, out):
    arch, os_name = split_target(target)
    if not zig_version or zig_version == "unknown":
        raise SystemExit("sbom.py: refusing to write an SBOM without the Zig version")
    if os_name == "linux" and (not musl_version or musl_version == "-"):
        raise SystemExit("sbom.py: a Linux binary links musl statically; its version is required")

    app_ref = "pkg:generic/zcode@%s?arch=%s&os=%s" % (version, arch, os_name)
    zig_ref = "pkg:generic/zig-std@%s" % zig_version
    components = [
        {
            "type": "library",
            "bom-ref": zig_ref,
            "name": "zig-std",
            "version": zig_version,
            "description": "Zig standard library and compiler-rt, compiled into the binary by Zig %s" % zig_version,
            "licenses": [{"license": {"id": "MIT"}}],
            "purl": zig_ref,
            "scope": "required",
        }
    ]
    depends = [zig_ref]
    linkage = "dynamic (libSystem, provided by macOS)"
    if os_name == "linux":
        musl_ref = "pkg:generic/musl@%s" % musl_version
        components.append(
            {
                "type": "library",
                "bom-ref": musl_ref,
                "name": "musl",
                "version": musl_version,
                "description": "musl libc %s, statically linked (the copy bundled with Zig %s)" % (musl_version, zig_version),
                "licenses": [{"license": {"id": "MIT"}}],
                "purl": musl_ref,
                "cpe": "cpe:2.3:a:musl-libc:musl:%s:*:*:*:*:*:*:*" % musl_version,
                "scope": "required",
            }
        )
        depends.append(musl_ref)
        linkage = "static"

    asset = "zcode-%s-%s" % (os_name, arch)
    bom = {
        "bomFormat": "CycloneDX",
        "specVersion": "1.5",
        "serialNumber": "urn:uuid:%s" % uuid.uuid4(),
        "version": 1,
        "metadata": {
            "timestamp": datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"),
            "tools": {
                "components": [
                    {"type": "application", "name": "zcode-sbom-generator", "version": version}
                ]
            },
            "component": {
                "type": "application",
                "bom-ref": app_ref,
                "name": "zcode",
                "version": version,
                "description": "zcode %s release binary %s" % (version, asset),
                "licenses": [{"license": {"id": "Apache-2.0"}}],
                "purl": app_ref,
                "hashes": [{"alg": "SHA-256", "content": sha256(binary)}],
                "properties": [
                    {"name": "zcode:asset", "value": asset},
                    {"name": "zcode:target", "value": target},
                    {"name": "zcode:libc-linkage", "value": linkage},
                    {"name": "zcode:zig-version", "value": zig_version},
                    {"name": "zcode:third-party-packages", "value": "none (build.zig.zon declares no dependencies)"},
                ],
            },
        },
        "components": components,
        "dependencies": [{"ref": app_ref, "dependsOn": depends}]
        + [{"ref": c["bom-ref"], "dependsOn": []} for c in components],
    }
    with open(out, "w") as f:
        json.dump(bom, f, indent=2)
        f.write("\n")


def check(sbom_path, binary):
    with open(sbom_path) as f:
        bom = json.load(f)
    problems = []
    if bom.get("bomFormat") != "CycloneDX" or bom.get("specVersion") != "1.5":
        problems.append("not a CycloneDX 1.5 document")
    app = bom.get("metadata", {}).get("component", {})
    hashes = {h.get("alg"): h.get("content") for h in app.get("hashes", [])}
    if hashes.get("SHA-256") != sha256(binary):
        problems.append("metadata.component SHA-256 is not the hash of %s" % binary)
    refs = {app.get("bom-ref")}
    for c in bom.get("components", []):
        if not c.get("bom-ref"):
            problems.append("component %s has no bom-ref" % c.get("name"))
        refs.add(c.get("bom-ref"))
        if not c.get("version") or c.get("version") == "unknown":
            problems.append("component %s has version %r" % (c.get("name"), c.get("version")))
    for d in bom.get("dependencies", []):
        for r in [d.get("ref")] + d.get("dependsOn", []):
            if r not in refs:
                problems.append("dependency ref %r is not declared by any component" % r)
    names = {c.get("name") for c in bom.get("components", [])}
    target = {p["name"]: p["value"] for p in app.get("properties", [])}.get("zcode:target", "")
    if "zig-std" not in names:
        problems.append("no zig-std component")
    if target.endswith("-linux") and "musl" not in names:
        problems.append("Linux binary without its statically linked musl component")
    if problems:
        for p in problems:
            print("FAIL: %s: %s" % (sbom_path, p), file=sys.stderr)
        return 1
    print("sbom ok: %s describes %s" % (sbom_path, binary))
    return 0


def main(argv):
    if len(argv) == 8 and argv[1] == "generate":
        generate(*argv[2:8])
        return 0
    if len(argv) == 4 and argv[1] == "check":
        return check(argv[2], argv[3])
    print(__doc__, file=sys.stderr)
    return 2


if __name__ == "__main__":
    sys.exit(main(sys.argv))
