#!/usr/bin/env python3
"""Registers an existing .swift file with Maccy.xcodeproj.

The project lists its sources explicitly (no synchronized folders), so a new file that is
not registered compiles into nothing and fails silently. Usage:

    scripts/pbx-add.py <group-name> <file-name> [app|tests]

The group must already exist (e.g. Graph, Maintenance, Views). IDs are derived from the
file name, so re-running is a no-op.
"""
import hashlib, re, sys

PBX = "Maccy.xcodeproj/project.pbxproj"
group, name = sys.argv[1], sys.argv[2]
target = sys.argv[3] if len(sys.argv) > 3 else "app"

def ident(salt):
    return "DF" + hashlib.sha1((salt + name).encode()).hexdigest()[:22].upper()

ref, build = ident("ref:"), ident("build:")
s = open(PBX).read()
if ref in s:
    print("already registered:", name); sys.exit(0)

s = s.replace("/* End PBXBuildFile section */",
  f"\t\t{build} /* {name} in Sources */ = {{isa = PBXBuildFile; fileRef = {ref} /* {name} */; }};\n/* End PBXBuildFile section */", 1)
s = s.replace("/* End PBXFileReference section */",
  f"\t\t{ref} /* {name} */ = {{isa = PBXFileReference; lastKnownFileType = sourcecode.swift; path = {name}; sourceTree = \"<group>\"; }};\n/* End PBXFileReference section */", 1)

m = re.search(r"\t\t[0-9A-F]{24} /\* " + re.escape(group) + r" \*/ = \{\n\t\t\tisa = PBXGroup;\n\t\t\tchildren = \(\n", s)
if not m: sys.exit("group not found: " + group)
s = s[:m.end()] + f"\t\t\t\t{ref} /* {name} */,\n" + s[m.end():]

# Sources phases: first is UI tests, second unit tests, third the app (see the file).
phases = [m.end() for m in re.finditer(r"isa = PBXSourcesBuildPhase;\n\t\t\tbuildActionMask = 2147483647;\n\t\t\tfiles = \(\n", s)]
anchor = {"app": "GraphModel.swift in Sources", "tests": "GraphModelTests.swift in Sources"}[target]
for pos in phases:
    end = s.index(");", pos)
    if anchor in s[pos:end]:
        s = s[:pos] + f"\t\t\t\t{build} /* {name} in Sources */,\n" + s[pos:]
        break
else:
    sys.exit("sources phase not found")
open(PBX, "w").write(s)
print("registered", name, "in", group, "for", target)
