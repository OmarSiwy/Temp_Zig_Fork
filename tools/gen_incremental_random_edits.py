#!/usr/bin/env python3
"""Usage: gen_incremental_random_edits.py <directory> [seed]...

Writes one incremental test case per seed. test/incremental_random.sh generates and runs them.

Each case is a small generated program and 50 random edits to it: change a constant, change its
type, rename, add or remove a declaration, change the number of fields of a struct, or break one
reference and repair it in the next step. The program prints a hash over the value and the type size
of every declaration. This script evaluates the program itself, so the expected output of each step
does not come from a compiler. The last step builds the final sources with a new compiler, which
also checks this script.

The output depends only on the seeds below. Nothing here is random between runs.
"""

import os
import random
import sys

SEEDS = (1, 2, 3, 4)
STEPS = 50
MODULES = 6
INITIAL_DECLS = 24
MODULUS = 1000003
MASK = (1 << 64) - 1

# This snapshot's test runner has no comments: the description is the docstring above. Random
# edits, seed in the file name. Race: none in particular. The edits mix every kind of invalidation
# (values, types, function bodies, names, dropped structs, errors), and workers re-analyze the
# affected units in any order. The output is a hash over all declarations, so a single declaration
# that was not re-analyzed changes it. LLVM does not use analysis workers, and the C backend starts a
# C compiler for each step.
HEADER = """#skip x86_64-linux-none-incremental-llvm-lld-nopic
#skip x86_64-linux-musl-incremental-cbe-old-nopic
"""

ZIG = """
#exe {
--name test
-Mroot=test.zig
#}
"""


class Decl:
    """`refs` only point at older declarations, so the program has no dependency loop."""

    def __init__(self, module, nested, kind, bits, literal, refs):
        self.module = module
        self.nested = nested  # inside `pub const S = struct { ... }`
        self.kind = kind  # "leaf": typed constant, "const": expression, "fn": function
        self.bits = bits
        self.literal = literal
        self.refs = refs
        self.name = None

    def value(self):
        if self.kind == "leaf":
            return self.literal
        return (sum(r.value() for r in self.refs) + self.literal) % MODULUS

    def path(self, module):
        """How code in `module` refers to this declaration."""
        prefix = "" if module == self.module else "m%d." % self.module
        return prefix + ("S." if self.nested else "") + self.name + ("()" if self.kind == "fn" else "")

    def render(self):
        indent = "    " if self.nested else ""
        if self.kind == "leaf":
            return "%spub const %s = @as(u%d, %d);\n" % (indent, self.name, self.bits, self.literal)
        terms = ["@as(u64, %s)" % r.path(self.module) for r in self.refs] + [str(self.literal)]
        expr = "(%s) %% %d" % (" + ".join(terms), MODULUS)
        if self.kind == "const":
            return "%spub const %s: u64 = %s;\n" % (indent, self.name, expr)
        return "%spub fn %s() u64 {\n%s    return %s;\n%s}\n" % (indent, self.name, indent, expr, indent)


class Program:
    def __init__(self, rng):
        self.rng = rng
        self.decls = []
        self.fields = [1] * MODULES
        self.next_name = 0
        for i in range(INITIAL_DECLS):
            self.add(module=i % MODULES)

    def fresh(self):
        self.next_name += 1
        return "n%d" % self.next_name

    def add(self, module=None):
        rng = self.rng
        if module is None:
            module = rng.randrange(MODULES)
        kind = rng.choice(("leaf", "const", "fn")) if len(self.decls) >= 4 else "leaf"
        refs = [] if kind == "leaf" else rng.sample(self.decls, 2)
        decl = Decl(module, rng.random() < 0.4, kind, rng.choice((8, 16, 32)), rng.randrange(200), refs)
        decl.name = self.fresh()
        self.decls.append(decl)

    def users(self, decl):
        return [d for d in self.decls if decl in d.refs]

    def render(self, module):
        own = [d for d in self.decls if d.module == module]
        imports = sorted({r.module for d in own for r in d.refs} - {module})
        out = "".join('const m%d = @import("m%d.zig");\n' % (m, m) for m in imports)
        out += "".join(d.render() for d in own if not d.nested)
        out += "pub const S = struct {\n"
        out += "".join("    f%d: u8,\n" % i for i in range(self.fields[module]))
        out += "".join(d.render() for d in own if d.nested)
        out += "};\npub fn hash() u64 {\n    var h: u64 = @sizeOf(S);\n"
        for d in own:
            ref = d.path(module)
            size = "@bitSizeOf(@TypeOf(%s))" % ref
            out += "    h = h *%% 31 +%% @as(u64, %s) +%% %s;\n" % (ref, size)
        # Keeps `h` mutated when the module has no declarations.
        return out + "    h +%= 1;\n    return h;\n}\n"

    def output(self):
        total = 0
        for module in range(MODULES):
            h = self.fields[module]
            for d in self.decls:
                if d.module == module:
                    h = (h * 31 + d.value() + (d.bits if d.kind == "leaf" else 64)) & MASK
            total = (total * MODULUS + h + 1) & MASK
        return total

    def edit(self):
        """Applies one random edit. Returns its name, or None if it does not apply right now."""
        rng = self.rng
        decl = rng.choice(self.decls)
        op = rng.choice(("literal", "literal", "type", "rename", "add", "add", "remove", "fields"))
        if op == "literal":
            decl.literal = (decl.literal + rng.randrange(1, 200)) % 200
            return "change the literal in %s" % decl.name
        if op == "type":
            if decl.kind != "leaf":
                return None
            decl.bits = rng.choice([b for b in (8, 16, 32) if b != decl.bits])
            return "change the type of %s" % decl.name
        if op == "rename":
            old = decl.name
            decl.name = self.fresh()
            return "rename %s to %s" % (old, decl.name)
        if op == "add":
            self.add()
            return "add %s" % self.decls[-1].name
        if op == "remove":
            if len(self.decls) <= 12 or len(self.users(decl)) > 2:
                return None
            for user in self.users(decl):
                user.refs = [r for r in user.refs if r is not decl]
            self.decls.remove(decl)
            return "remove %s" % decl.name
        module = rng.randrange(MODULES)
        self.fields[module] = self.fields[module] % 3 + 1
        return "change the fields of m%d.S" % module

    def breakable(self):
        """(declaration, user) pairs where a missing name gives exactly one error: the only user
        outside the module of the declaration is a constant, which is analyzed once."""
        pairs = []
        for decl in self.decls:
            users = self.users(decl)
            if decl.kind != "fn" and not decl.nested and len(users) == 1:
                if users[0].kind == "const" and users[0].module != decl.module:
                    pairs.append((decl, users[0]))
        return pairs


def generate(seed):
    rng = random.Random(seed)
    program = Program(rng)
    files = {}
    out = [HEADER, ZIG]

    main = "pub fn main() !void {\n    var total: u64 = 0;\n"
    for m in range(MODULES):
        main += '    total = total *%% %d +%% @import("m%d.zig").hash();\n' % (MODULUS, m)
    main += "    var stdout_writer = std.Io.File.stdout().writerStreaming(io, &.{});\n"
    main += '    try stdout_writer.interface.print("{d}\\n", .{total});\n}\n'
    main += 'const std = @import("std");\nconst io = std.Io.Threaded.global_single_threaded.io();\n'
    out.append("\n#write test.zig {\n%s#}\n" % main)

    def update(name, check, sources):
        for path, text in sources.items():
            if files.get(path) != text:
                out.append("#write %s {\n%s#}\n" % (path, text))
                files[path] = text
        out.append("#update%s\n%s" % (" {\n%s#}" % name if name else "", check))

    def sources():
        return {"m%d.zig" % m: program.render(m) for m in range(MODULES)}

    def stdout():
        return "#check stdout {\n%d\n#}\n" % program.output()

    update(None, stdout(), sources())
    step = 0
    while step < STEPS:
        pairs = program.breakable()
        if pairs and step + 2 <= STEPS and rng.random() < 0.15:
            # Rename a declaration but not its user in another file; the next step repairs the user.
            decl, user = rng.choice(pairs)
            old = decl.name
            user_path = "m%d.zig" % user.module
            stale = files[user_path]
            decl.name = program.fresh()
            broken = sources()
            broken[user_path] = stale
            needle = "m%d.%s)" % (decl.module, old)
            lines = [i for i, line in enumerate(stale.splitlines()) if needle in line]
            assert len(lines) == 1
            # The error points at the `.` of the field access. Lines and columns start at 1.
            column = stale.splitlines()[lines[0]].index(needle) + len("m%d" % decl.module) + 1
            errors = "%s:%d:%d: error: root source file struct 'm%d' has no member named '%s'\n" % (
                user_path, lines[0] + 1, column, decl.module, old)
            errors += "m%d.zig:1:1: note: struct declared here\n" % decl.module
            out.append("\n")
            update("%d: rename %s but not its user" % (step + 1, old), "#check errors {\n%s#}\n" % errors, broken)
            out.append("\n")
            update("%d: repair the user" % (step + 2), stdout(), sources())
            step += 2
            continue
        name = program.edit()
        if name is None:
            continue
        step += 1
        out.append("\n")
        update("%d: %s" % (step, name), stdout(), sources())

    out.append(ZIG)
    out.append("#update {\nclean build of the final sources#}\n" + stdout())
    with open(os.path.join(sys.argv[1], "random_edits_%d" % seed), "w", newline="\n") as f:
        f.write("".join(out))


for seed in [int(a) for a in sys.argv[2:]] or SEEDS:
    generate(seed)
