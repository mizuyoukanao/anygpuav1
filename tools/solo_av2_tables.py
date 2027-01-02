#!/usr/bin/env python3
"""Build the normative AV2 tables used by the Solo GPU AV2 encoder.

With deps/dav2d present (or --deps DIR) the tables are extracted from the
decoder sources and two snapshots are refreshed next to this script:
solo_av2_tables.json and solo_av2_butterflies.glsl. Without it the snapshots
alone are used. Both routes write byte-identical files into build/:

    av2_tables.bin          default CDFs and deblock thresholds
    solo_av2_tables.glsl    CDF layout and small constant tables
    solo_av2.spv            the encoder shader (skipped with --no-shader)
    solo_av2_dec.spv        the decoder shader (skipped with --no-shader)

The table values are derived from dav2d (BSD-2-Clause); see
docs/solo-av2-notices.md.
"""
import argparse
import json
import re
import shutil
import struct
import subprocess
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
JSON_PATH = ROOT / "tools/solo_av2_tables.json"
BUTTERFLY_PATH = ROOT / "tools/solo_av2_butterflies.glsl"

# name, group, dimensions taken from the decoder array, highest symbol (N)
CDFS = [
    ("part_split", "m", (0, slice(None)), 1),
    ("part_dir", "m", (0, slice(None)), 1),
    ("skip_txfm", "m", (slice(None),), 1),
    ("intra", "m", (slice(None),), 1),
    ("intra_y_set", "m", (), 3),
    ("intra_y_idx0", "m", (slice(None),), 7),
    ("intra_y_idx1", "m", (slice(None),), 5),
    ("intra_uv_mode", "m", (slice(None),), 7),
    ("cdef_idx0", "m", (slice(None),), 1),
    ("txtp_inter_dct_idtx", "m", (slice(None), slice(None)), 1),
    ("single_ref", "m", (slice(None), 0), 1),
    ("inter_mode", "m", (slice(None),), 2),
    ("drl_idx", "m", (slice(None), slice(None)), 1),
    ("shell_lower", "mv", (5,), None),
    ("shell_upper", "mv", (5,), None),
    ("shell_set", "mv", (), 1),
    ("shell_offset_low", "mv", (slice(None),), 1),
    ("shell_offset_cl2", "mv", (), 1),
    ("shell_offset_hi", "mv", (slice(None),), 1),
    ("col_component", "mv", (slice(None),), 1),
    ("col_index", "mv", (slice(None),), 1),
    ("skip", "coef", (slice(None), slice(None), slice(None)), 1),
    ("skip_v", "coef", (slice(None),), 1),
    ("eob_bin_16", "coef", (slice(None),), 4),
    ("eob_bin_64", "coef", (slice(None),), 6),
    ("eob_bin_256", "coef", (slice(None),), 7),
    ("eob_bin_1024", "coef", (slice(None),), 7),
    ("eob_hi_bit", "coef", (), 1),
    ("eob_base_y_tok_hf", "coef", (slice(None), slice(None)), 2),
    ("base_y_tok_hf", "coef", (slice(None), slice(None), 0), 3),
    ("br_y_tok_hf", "coef", (slice(None),), 3),
    ("eob_base_y_tok_lf", "coef", (slice(None), slice(None)), 4),
    ("base_y_tok_lf", "coef", (slice(None), slice(None), 0), 5),
    ("br_y_tok_lf", "coef", (slice(None),), 3),
    ("dc_sign", "coef", (0, slice(None)), 1),
    ("eob_base_uv_tok_hf", "coef", (slice(None),), 2),
    ("base_uv_tok_hf", "coef", (slice(None),), 3),
    ("br_uv_tok_hf", "coef", (slice(None),), 3),
    ("eob_base_uv_tok_lf", "coef", (slice(None),), 4),
    ("base_uv_tok_lf", "coef", (slice(None),), 5),
    ("cfl", "m", (slice(None),), 1),
    ("cfl_type", "m", (), 1),
    ("cfl_sign", "m", (), 7),
    ("cfl_alpha", "m", (slice(None),), 7),
    ("comp", "m", (slice(None),), 1),
    ("comp_mode_joint", "m", (slice(None),), 1),
    ("comp_mode", "m", (slice(None),), 4),
    ("ccso", "m", (slice(None), slice(None)), 1),
]


# --- extraction from the decoder sources ----------------------------------

TOKEN = re.compile(r"\s+|/\*.*?\*/|//[^\n]*|(\.[A-Za-z_]\w*|[A-Za-z_]\w*|0x[0-9a-fA-F]+|\d+|.)", re.S)


def tokens(text):
    return [m.group(1) for m in TOKEN.finditer(text) if m.group(1)]


class Initializer:
    """Parses the C initializer subset used by the decoder tables."""

    def __init__(self, text, names=None):
        self.t, self.i, self.names = tokens(text), 0, names or {}

    def take(self, want=None):
        tok = self.t[self.i]
        if want is not None and tok != want:
            raise ValueError(f"expected {want!r}, found {tok!r} near token {self.i}")
        self.i += 1
        return tok

    def number(self):
        value, op = 0, "+"
        while True:
            tok = self.take()
            sign = 1
            while tok == "-":
                sign, tok = -sign, self.take()
            term = sign * (self.names[tok] if tok in self.names else int(tok, 0))
            value = value + term if op == "+" else value - term
            if self.t[self.i] not in "+-":
                return value
            op = self.take()

    def macro(self, name):
        self.take("(")
        args = [self.number()]
        while self.t[self.i] == ",":
            self.take()
            args.append(self.number())
        self.take(")")
        if name == "PARA":
            a, b, c = args
            return [(a << 14) | ((b + 1) << 11) | ((c + 2) << 8)]
        if name.startswith("CDF") and int(name[3:]) == len(args):
            return [32768 - v for v in args]
        raise ValueError(f"unknown macro {name}")

    def value(self):
        if self.t[self.i] != "{":
            if re.fullmatch(r"CDF\d+|PARA", self.t[self.i]):
                return self.macro(self.take())
            return self.number()
        self.take("{")
        fields, items, index = {}, [], 0
        while self.t[self.i] != "}":
            tok = self.t[self.i]
            if tok.startswith(".") and len(tok) > 1:
                self.take()
                self.take("=")
                # Some one-dimensional members omit their braces.
                if self.t[self.i] != "{":
                    flat = self.value()
                    while self.t[self.i] == "," and self.t[self.i + 1] == "PARA":
                        self.take()
                        flat += self.value()
                    fields[tok[1:]] = flat
                else:
                    fields[tok[1:]] = self.value()
            else:
                if tok == "[":
                    self.take()
                    index = self.number()
                    self.take("]")
                    self.take("=")
                spread = re.fullmatch(r"CDF\d+|PARA", self.t[self.i])
                item = self.value()
                if spread:
                    items += item
                else:
                    while len(items) <= index:
                        items.append(None)
                    items[index] = item
                    index += 1
            if self.t[self.i] == ",":
                self.take()
        self.take("}")
        return fields or items


def initializer(path, declaration, names=None):
    text = path.read_text(encoding="utf-8")
    m = re.search(declaration, text)
    if not m:
        raise SystemExit(f"{path}: no match for {declaration}")
    return Initializer(text[text.index("{", m.end()):], names).value()


def pick(node, index):
    for n, axis in enumerate(index):
        if isinstance(axis, int):
            node = node[axis]
        else:
            return [pick(child, index[n + 1:]) for child in node]
    return node


def leaves(node):
    if node and isinstance(node[0], list):
        for child in node:
            yield from leaves(child)
    else:
        yield node


def extract(deps):
    src = deps / "src"
    cdf = src / "cdf.c"
    base = initializer(cdf, r"default_cdf\s*=\s*")
    coef = initializer(cdf, r"default_coef_cdf\[4\]\s*=\s*")
    data = {"cdf": {}}
    for name, group, index, _ in CDFS:
        if group == "coef":
            data["cdf"][name] = [list(leaves(pick(c[name], index))) for c in coef]
        else:
            data["cdf"][name] = [list(leaves(pick(base[group][name], index)))]
    filters = {"DAV2D_FILTER_8TAP_REGULAR": 0, "DAV2D_FILTER_8TAP_SMOOTH": 1, "DAV2D_FILTER_8TAP_SHARP": 2}
    data["subpel"] = initializer(src / "tables.c", r"dav2d_mc_subpel_filters\[6\]\[15\]\[8\][^=]*=\s*", filters)
    data["smooth"] = [(row + [0] * 64)[:64] for row in
                      initializer(src / "tables.c", r"dav2d_sm_weights\[3[^=]*=\s*")]
    data["ccso_offset"] = initializer(src / "tables.c", r"dav2d_ccso_offset\[4\]\[8\]\s*=\s*")[0]
    data["div_mult"] = initializer(src / "refmvs.c", r"div_mult\[32\]\s*=\s*")[:17]
    data["side"] = initializer(src / "tables.c", r"dav2d_deblock_side_thresholds\[296\]\s*=\s*")
    data["dq"] = initializer(src / "quantizer.c", r"dq_lookup_tbl\[\]\s*=\s*")
    data["kernel"] = {str(n): initializer(src / "itx_1d.c", rf"\bdct{n}_kernel\[[^=]*=\s*") for n in (8, 16, 32)}
    text = (src / "itx_1d.c").read_text(encoding="utf-8")
    data["identity"] = [int(re.search(rf"inv_identity{n}_1d_c\([^{{]*\{{[^}}]*?\*=\s*(\d+);", text)[1])
                        for n in (4, 8, 16, 32)]
    m = re.search(r"b0 = c\[1 \* stride\] \* (\d+) \+ c\[3 \* stride\] \* (\d+)", text)
    data["kernel"]["4"] = [int(m[1]), int(m[2]), int(m[2]), -int(m[1])]
    m = re.search(r"\{(\s*\[ TX_4X4\].*?)\};", (src / "tables.c").read_text(encoding="utf-8")
                  .split("dav2d_tx_shift[N_RECT_TX_SIZES][2] =")[1], re.S)
    data["shift"] = {k: [int(a), int(b)] for k, a, b in
                     re.findall(r"\[ TX_(\d+)X\d+\]\s*=\s*\{\s*(\d+),\s*(\d+)\s*\}", m[1]) if int(k) <= 32}
    dirs = (src / "tables.c").read_text(encoding="utf-8")
    m = re.search(r"dav2d_cdef_directions\[[^=]*=\s*(\{.*?\n\};)", dirs, re.S)
    data["cdef"] = [[int(eval(v, {"__builtins__": {}})) for v in re.findall(r"-?\d+ \* 12 [+-] +\d+", row)]
                    for row in re.findall(r"\{([^{}]*)\}", m[1])]
    scans = {}
    for n in (4, 8, 16, 32):
        scans[n] = initializer(src / "scan.c", rf"ALIGN\(scan_{n}x{n}\[\], 32\)\s*=\s*")
        if scans[n] != diagonal(n):
            raise SystemExit(f"scan {n}x{n} is not the expected diagonal")
    data["scan"] = "rc = x * n + y along anti-diagonals, x ascending; checked for 4, 8, 16 and 32"
    return data


def diagonal(n):
    return [x * n + (d - x) for d in range(2 * n - 1) for x in range(max(0, d - n + 1), min(d, n - 1) + 1)]


# --- output ----------------------------------------------------------------

def layout(data):
    """Return ({name: (offset, stride)}, size) in 16-bit slots, two per word."""
    table, at = {}, 0
    for name, *_ in CDFS:
        rows = data["cdf"][name][0]
        width = len(rows[0])
        stride = 2 if width <= 2 else 4 if width <= 4 else 8
        table[name] = (at, stride)
        at += stride * len(rows)
    return table, at


def symbols(data, name, declared):
    width = {len(r) for bank in data["cdf"][name] for r in bank}
    if len(width) != 1:
        raise SystemExit(f"{name}: mixed CDF sizes {width}")
    n = width.pop() - 1
    if declared is not None and n != declared:
        raise SystemExit(f"{name}: {n} symbols, expected {declared}")
    return n


def table_words(data):
    where, size = layout(data)
    side = data["side"][:296]
    words = [0x32564153, (size + 1) // 2, 16, 16 + len(side)] + [0] * 12
    words += [v & 0xFFFFFFFF for v in side]
    for qcat in range(4):
        bank = [0] * size
        for name, *_ in CDFS:
            at, stride = where[name]
            sets = data["cdf"][name]
            for k, row in enumerate(sets[qcat if len(sets) == 4 else 0]):
                # Bit 15 marks the adaptation slot: count in bits 0 to 5, three rates above.
                bank[at + k * stride:at + k * stride + len(row)] = row[:-1] + [
                    0x8000 | (row[-1] >> 8 & 0x1FF) << 6 | row[-1] & 63]
        words += [lo | hi << 16 for lo, hi in zip(bank[::2], bank[1::2] + [0])]
    return words


def glsl_array(name, values, kind="int", per_line=16):
    lines = [", ".join(map(str, values[i:i + per_line])) for i in range(0, len(values), per_line)]
    return f"const {kind} {name}[{len(values)}] = {kind}[](\n    " + ",\n    ".join(lines) + ");\n"


def table_glsl(data):
    where, size = layout(data)
    out = ["// Generated by tools/solo_av2_tables.py. Do not edit.\n"]
    out.append(f"const uint CDF_WORDS = {(size + 1) // 2}u;\n")
    for name, _, _, declared in CDFS:
        at, stride = where[name]
        out.append(f"const uint C_{name.upper()} = {at}u; // stride {stride}, N {symbols(data, name, declared)}\n")
    out.append(f"const uint N_SHELL_LOWER = {symbols(data, 'shell_lower', None)}u;\n")
    out.append(f"const uint N_SHELL_UPPER = {symbols(data, 'shell_upper', None)}u;\n")
    # Four signed 8-bit taps per word; index = filter * 32 + phase * 2 + half.
    taps = []
    for table in (0, 3):
        for phase in range(16):
            row = data["subpel"][table][phase - 1] if phase else [0, 0, 0, 64, 0, 0, 0, 0]
            for half in (row[:4], row[4:]):
                taps.append(f"0x{sum((v & 255) << (8 * k) for k, v in enumerate(half)):08x}u")
    out.append(glsl_array("SUBPEL", taps, "uint", 8))
    out.append(glsl_array("SMOOTH", data["smooth"][0][:4] + data["smooth"][1][:16] + data["smooth"][2][:32]))
    out.append(glsl_array("DQ", data["dq"]))
    out.append(glsl_array("CCSO_OFFSET", data["ccso_offset"]))
    out.append(glsl_array("DIV_MULT", data["div_mult"]))
    out.append(glsl_array("CDEF_DIR", [v for row in data["cdef"] for v in row], "int", 4))
    return "".join(out)


def butterflies(data):
    """DCT schedules: even/odd recursion with exact 32-bit integer products."""
    k = {int(n): v for n, v in data["kernel"].items()}
    out = ["// Generated by tools/solo_av2_tables.py from the AV2 DCT kernels. Do not edit.\n"
           "// dctInverseN and dctForwardN transform dctLine[0..N) in place, unscaled.\n"
           "int dctLine[32];\n"]

    def product(coefs, terms):
        return " + ".join(f"({c}) * {t}" if c < 0 else f"{c} * {t}" for c, t in zip(coefs, terms))

    def inverse(n, inputs, prefix, body):
        if n == 4:
            body.append(f"int {prefix}a0 = ({inputs[0]} + {inputs[2]}) * 64, {prefix}a1 = ({inputs[0]} - {inputs[2]}) * 64;")
            row = k[4]
            body.append(f"int {prefix}b0 = {product(row[:2], [inputs[1], inputs[3]])}, "
                        f"{prefix}b1 = {product(row[2:], [inputs[1], inputs[3]])};")
            return [f"({prefix}a0 + {prefix}b0)", f"({prefix}a1 + {prefix}b1)",
                    f"({prefix}a1 - {prefix}b1)", f"({prefix}a0 - {prefix}b0)"]
        half = n // 2
        even = inverse(half, inputs[::2], prefix + "e", body)
        for i in range(half):
            body.append(f"int {prefix}e{i} = {even[i]}, {prefix}o{i} = {product(k[n][i * half:(i + 1) * half], inputs[1::2])};")
        return [f"({prefix}e{i} + {prefix}o{i})" for i in range(half)] + \
               [f"({prefix}e{i} - {prefix}o{i})" for i in reversed(range(half))]

    def forward(n, inputs, prefix, body):
        half = n // 2
        for i in range(half):
            body.append(f"int {prefix}s{i} = {inputs[i]} + {inputs[n - 1 - i]}, {prefix}d{i} = {inputs[i]} - {inputs[n - 1 - i]};")
        sums, diffs = [f"{prefix}s{i}" for i in range(half)], [f"{prefix}d{i}" for i in range(half)]
        odd = [product([k[n][i * half + j] for i in range(half)], diffs) for j in range(half)]
        if n == 4:
            even = [f"({sums[0]} + {sums[1]}) * 64", f"({sums[0]} - {sums[1]}) * 64"]
        else:
            even = forward(half, sums, prefix + "e", body)
        return [v for pair in zip(even, odd) for v in pair]

    for n in (4, 8, 16, 32):
        for kind, build in (("Inverse", inverse), ("Forward", forward)):
            body = [f"int x{i} = dctLine[{i}];" for i in range(n)]
            result = build(n, [f"x{i}" for i in range(n)], "v", body)
            body += [f"dctLine[{i}] = {expr};" for i, expr in enumerate(result)]
            out.append(f"void dct{kind}{n}() {{\n    " + "\n    ".join(body) + "\n}\n")
    shifts = data["shift"]
    out.append(glsl_array("IDTX_SCALE", data["identity"]))
    out.append("// Row and column shifts of the inverse transforms, indexed by log2(N) - 2.\n")
    out.append("const ivec2 DCT_SHIFT[4] = ivec2[](" +
               ", ".join(f"ivec2({shifts[str(n)][0]}, {shifts[str(n)][1]})" for n in (4, 8, 16, 32)) + ");\n")
    return "".join(out)


def write(path, data):
    data = data if isinstance(data, bytes) else data.encode("ascii")
    if not path.exists() or path.read_bytes() != data:
        path.write_bytes(data)


def main():
    ap = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    ap.add_argument("--deps", type=Path, default=ROOT / "deps/dav2d")
    ap.add_argument("--snapshot-only", action="store_true", help="ignore deps/ and use the committed snapshots")
    ap.add_argument("--out", type=Path, default=ROOT / "build")
    ap.add_argument("--no-shader", action="store_true")
    args = ap.parse_args()
    args.out.mkdir(parents=True, exist_ok=True)
    if not args.snapshot_only and (args.deps / "src/cdf.c").exists():
        data = extract(args.deps)
        rows = json.dumps(data, sort_keys=True, separators=(",", ":"))
        write(JSON_PATH, re.sub(r'("[a-zA-Z_0-9]+":)', r"\n\1", rows) + "\n")
        write(BUTTERFLY_PATH, butterflies(data))
        origin = "dav2d sources"
    else:
        origin = "snapshots"
    data = json.loads(JSON_PATH.read_text(encoding="ascii"))
    words = table_words(data)
    write(args.out / "av2_tables.bin", struct.pack(f"<{len(words)}I", *words))
    write(args.out / "solo_av2_tables.glsl", table_glsl(data))
    print(f"AV2 tables from {origin}: {len(words)} words, {layout(data)[1]} CDF slots")
    if args.no_shader:
        return
    glslc, val = shutil.which("glslc"), shutil.which("spirv-val")
    if not glslc or not val:
        raise SystemExit("glslc and spirv-val are required (Vulkan SDK or shaderc + spirv-tools)")
    for stem in ("solo_av2", "solo_av2_dec"):
        spv = args.out / f"{stem}.spv"
        subprocess.run([glslc, "--target-env=vulkan1.1", "-Werror", "-I", str(args.out), "-I", str(ROOT / "tools"),
                        "-I", str(ROOT / "src"), str(ROOT / f"src/{stem}.comp"), "-o", str(spv)], check=True)
        subprocess.run([val, "--target-env", "vulkan1.1", str(spv)], check=True)
        print(f"shader: {spv.stat().st_size} bytes, spirv-val passed")


if __name__ == "__main__":
    sys.exit(main())
