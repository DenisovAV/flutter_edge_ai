#!/usr/bin/env python3
"""The LiteRT-LM runtime gate: the runtime side imports neither Flutter nor
core, nor anything outside itself.

usage: check_litertlm_runtime_gate.py <lib dir> <package name> <runtime dir>...

<lib dir> is a package's lib/; a file under lib/src/<runtime dir>/ is on the
runtime side. Every import, export and part directive of a runtime file is
read, wherever its URIs sit: the conditional branches (`if (dart.library.x)
'...'`), double quotes, a directive over several lines, `part of`. A
violation is:
  - dart:ui, package:flutter*, package:path_provider* (Flutter, its
    plugins, and flutter_edge_ai*: core and its satellites);
  - any other package that is not in ALLOWED below;
  - a URI of this package, relative or package:<name>/, that resolves outside
    the runtime side.
Exits 1 on a violation, on a missing lib dir, or when no runtime file was
found: a gate that examined nothing is not a pass.
"""
import os
import re
import sys

# The keyword with a string right after it: a variable may be called "part".
DIRECTIVE = re.compile(r"\b(import|export|part(?:\s+of)?)\s*(\0[^;]*);")
STRING = re.compile(r"\0(\d+)\0")
FORBIDDEN = re.compile(r"^(dart:ui|package:flutter|package:path_provider)")
# The packages a runtime side may import, each free of Flutter. A new one is
# added here after its own dependencies were read: a Flutter plugin under
# another name would otherwise pass.
ALLOWED = {
    "code_assets", "crypto", "ffi", "hooks", "meta", "mutex", "yaml",
}
TOKEN = re.compile(
    r"""(?P<string>r?\'\'\'.*?\'\'\'|r?\"\"\".*?\"\"\"|r'[^'\n]*'|r"[^"\n]*"
    |'(?:\\.|[^'\\\n])*'|"(?:\\.|[^"\\\n])*")|//[^\n]*|(?P<block>/\*)""",
    re.S | re.X,
)


def directive_uris(text):
    """Every string of every import, export and part directive.

    One pass from the left takes the comments out, nested ones too, and the
    strings aside, so neither a word nor a ";" inside them reads as code.
    """
    code, strings, at = [], [], 0
    while token := TOKEN.search(text, at):
        code.append(text[at:token.start()])
        at = token.end()
        if token.group("string"):
            code.append(f"\0{len(strings)}\0")
            strings.append(token.group("string").lstrip("r").strip("'\""))
        elif token.group("block"):
            depth = 1
            while depth and (edge := re.compile(r"/\*|\*/").search(text, at)):
                depth += 1 if edge.group() == "/*" else -1
                at = edge.end()
            code.append(" ")
    code.append(text[at:])
    for directive in DIRECTIVE.finditer("".join(code)):
        for string in STRING.finditer(directive.group(2)):
            yield strings[int(string.group(1))]


# Read on every run: a parser that misses one of these passes nothing.
HIDDEN = [
    "import 'x';",
    'export\n  "x";',
    "import 'a.dart' if (dart.library.io) 'x';",
    "import /* a /* b */ ; */ 'x';",
    "@Deprecated('no longer part of it')\nimport 'x';",
    "// it's /* no comment\nimport 'x';",
    "import r'''x''';",
]


def main(argv):
    if len(argv) < 4:
        print(__doc__)
        return 2
    missed = [text for text in HIDDEN if "x" not in directive_uris(text)]
    if missed:
        print(f"::error::runtime gate: the parser misses {missed}")
        return 1
    lib, package, runtime_dirs = argv[1], argv[2], argv[3:]
    src = os.path.join(lib, "src")
    if not os.path.isdir(lib):
        print(f"::error::runtime gate: no such directory {lib}")
        return 1

    def on_runtime_side(path):
        rel = os.path.relpath(path, src)
        return not rel.startswith("..") and rel.split(os.sep)[0] in runtime_dirs

    violations = []
    files = 0
    for root, _, names in os.walk(src):
        for name in names:
            if not name.endswith(".dart"):
                continue
            path = os.path.join(root, name)
            if not on_runtime_side(path):
                continue
            files += 1
            text = open(path, encoding="utf-8").read()
            for uri in directive_uris(text):
                rel = os.path.relpath(path, lib)
                target = None
                scheme = uri.split(":")[0] if ":" in uri else None
                if "\\" in uri or scheme not in (None, "dart", "package"):
                    violations.append(f"{rel}: {uri} is not a plain URI")
                    continue
                if uri.startswith(f"package:{package}/"):
                    target = os.path.join(lib, uri[len(f"package:{package}/"):])
                elif FORBIDDEN.match(uri):
                    violations.append(f"{rel}: {uri} (Flutter or core)")
                    continue
                elif uri.startswith("package:"):
                    if uri[len("package:"):].split("/")[0] not in ALLOWED:
                        violations.append(f"{rel}: {uri} is not in ALLOWED")
                    continue
                elif ":" not in uri:
                    target = os.path.normpath(os.path.join(os.path.dirname(path), uri))
                if target is not None and not on_runtime_side(target):
                    violations.append(
                        f"{rel}: {uri} is outside the runtime side"
                    )
    for v in violations:
        print(f"[runtime] {v}")
    print(f"runtime gate: {files} runtime file(s), {len(violations)} violation(s)")
    if files == 0:
        print("::error::runtime gate: no runtime file found; a check that "
              "examined nothing is not a pass")
        return 1
    if violations:
        print("::error::runtime gate: the runtime side imports Flutter, core or "
              "a file outside it")
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
