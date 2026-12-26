#!/usr/bin/env python3
"""Table-driven `#derive(Json)` / `#derive(Show)` cases for std/json/e2e.

    python3 gen.py <out_dir>

writes
  <out_dir>/shapes/   a package with one derived type per cell of
                      {0, 1, 2 type parameters} x {fields using all / some of
                      them} x {field kind: plain, Option, Array, nested Array,
                      Array of Option, Option of Array, Map, Map of Array,
                      tuples, Option of tuple, Array of tuple, ImmArray alone,
                      nested, in an Option and in an Array} x {element:
                      Int, String, a derived struct, a type parameter}, plus
                      enums with such payloads; `main` round-trips every value
                      (encode -> decode -> encode, and `Show`) and prints
                      `ok <n>` or `FAIL <case>`;
  <out_dir>/attrs/<case>/  one package per attribute case, and
  <out_dir>/attrs.tsv  `<case>\t<expected code or ok>`.
"""
import os
import re
import sys

OUT = sys.argv[1]
TOML = '[package]\nname = "%s"\nversion = "0.1.0"\n\n[dependencies]\njson = { std = true }\nfmt = { std = true }\n'

KINDS = [
    "{X}", "Option[{X}]", "Array[{X}]", "Array[Array[{X}]]", "Array[Option[{X}]]", "Option[Array[{X}]]",
    "Map[String, {X}]", "Map[String, Array[{X}]]", "({X}, Int)", "Option[({X}, String)]", "Array[(Int, {X})]",
    "ImmArray[{X}]", "ImmArray[ImmArray[{X}]]", "Option[ImmArray[{X}]]", "Array[ImmArray[Option[{X}]]]",
]
CONCRETE = {"A": "Int", "B": "String"}


def value(t):
    """A Pion expression of type `t` (type parameters already concrete)."""
    t = t.strip()
    if t == "Int":
        return "7"
    if t == "String":
        return '"s\\"q"'
    if t == "Item":
        return 'Item::{ id: 1, name: "n" }'
    if t.startswith("Option[") and t.endswith("]"):
        return "Some(" + value(t[7:-1]) + ")"
    if (t.startswith("Array[") or t.startswith("ImmArray[")) and t.endswith("]"):
        v = value(t[t.index("[") + 1 : -1])
        return "[" + v + ", " + v + "]"
    if t.startswith("Map[String, ") and t.endswith("]"):
        inner = t[12:-1]
        return "{ let m : %s = Map([]); m.set(\"b\", %s); m.set(\"a\", %s); m }" % (t, value(inner), value(inner))
    if t.startswith("(") and t.endswith(")"):
        parts = split_top(t[1:-1])
        return "(" + ", ".join(value(p) for p in parts) + ")"
    raise SystemExit("no value for " + t)


def split_top(s):
    out, depth, cur = [], 0, ""
    for ch in s:
        if ch in "[(":
            depth += 1
        elif ch in "])":
            depth -= 1
        if ch == "," and depth == 0:
            out.append(cur.strip())
            cur = ""
        else:
            cur += ch
    out.append(cur.strip())
    return out


def subst(t, tps):
    """`t` with the type parameters in `tps` replaced by their instantiation."""
    return re.sub(r"\b[AB]\b", lambda m: CONCRETE[m.group(0)] if m.group(0) in tps else m.group(0), t)


def gen_shapes():
    d = os.path.join(OUT, "shapes")
    os.makedirs(os.path.join(d, "src"), exist_ok=True)
    open(os.path.join(d, "pion.toml"), "w", newline="\n").write(TOML % "shapes")
    decls = ["import \"json\"\nimport \"fmt\"\n", "#derive(Json, Show)\npub struct Item {\n  id : Int\n  name : String\n}\n"]
    checks = []
    n = 0
    plans = []
    for elem in ["Int", "String", "Item"]:
        plans.append(([], [(k, elem) for k in KINDS]))
    for elem in ["A", "Int"]:
        plans.append((["A"], [(k, elem) for k in KINDS]))
    # two parameters, every field using only `A` (plus one `B` field), or only `B`
    plans.append((["A", "B"], [(k, "A") for k in KINDS]))
    plans.append((["A", "B"], [(k, "B") for k in KINDS]))
    for tps, fields in plans:
        for kind, elem in fields:
            n += 1
            name = "S%d" % n
            ftype = kind.replace("{X}", elem)
            tp_decl = ("[" + ", ".join(tps) + "]") if tps else ""
            body = "  f : %s\n" % ftype
            extra = []
            if len(tps) == 2:
                other = "B" if elem == "A" else "A"
                body += "  g : %s\n" % other
                extra.append(("g", other))
            # a field with a default that mentions no type parameter
            body += "  #json(default = 3)\n  d : Int\n"
            decls.append("#derive(Json, Show)\npub struct %s%s {\n%s}\n" % (name, tp_decl, body))
            inst = ("[" + ", ".join(CONCRETE[t] for t in tps) + "]") if tps else ""
            ct = subst(ftype, tps)
            inits = ["f: " + value(ct)] + ["%s: %s" % (fn, value(CONCRETE[ft])) for fn, ft in extra] + ["d: 4"]
            lit = "%s::{ %s }" % (name, ", ".join(inits))
            ty = name + inst
            if tps:
                enc1 = "v.to_json_string()"
                dec = "let back : Result[%s, json::DecodeError] = %s::from_json_str(t1)" % (ty, name)
                enc2 = "w.to_json_string()"
                show = "v.show_string() == w.show_string()"
            else:
                enc1 = "json::to_string(v)"
                dec = "let back : Result[%s, json::DecodeError] = json::from_str(t1)" % ty
                enc2 = "json::to_string(w)"
                show = "fmt::show(v) == fmt::show(w)"
            checks.append(
                "fn check_%s() -> Bool {\n  let v : %s = %s\n  let t1 = %s\n  %s\n  match back {\n    Ok(w) => %s == t1 && %s\n    Err(_) => false\n  }\n}\n"
                % (name, ty, lit, enc1, dec, enc2, show)
            )
    # enums: payload of every kind over a parameter
    for tps, elem in [([], "Int"), (["A"], "A"), (["A", "B"], "B")]:
        n += 1
        name = "E%d" % n
        tp_decl = ("[" + ", ".join(tps) + "]") if tps else ""
        variants = ["  Unit"]
        for i, kind in enumerate(KINDS):
            variants.append("  V%d(%s)" % (i, kind.replace("{X}", elem)))
        variants.append("  Two(%s, Int)" % elem)
        decls.append("#derive(Json, Show)\npub enum %s%s {\n%s\n}\n" % (name, tp_decl, "\n".join(variants)))
        inst = ("[" + ", ".join(CONCRETE[t] for t in tps) + "]") if tps else ""
        ty = name + inst
        vals = ["%s::Unit" % name]
        for i, kind in enumerate(KINDS):
            ct = subst(kind.replace("{X}", elem), tps)
            vals.append("%s::V%d(%s)" % (name, i, value(ct)))
        vals.append("%s::Two(%s, 9)" % (name, value(subst(elem, tps))))
        if tps:
            enc1, enc2 = "v.to_json_string()", "w.to_json_string()"
            dec = "let back : Result[%s, json::DecodeError] = %s::from_json_str(t1)" % (ty, name)
            show = "v.show_string() == w.show_string()"
        else:
            enc1, enc2 = "json::to_string(v)", "json::to_string(w)"
            dec = "let back : Result[%s, json::DecodeError] = json::from_str(t1)" % ty
            show = "fmt::show(v) == fmt::show(w)"
        checks.append(
            "fn check_%s() -> Bool {\n  let vs : Array[%s] = [%s]\n  for v in vs {\n    let t1 = %s\n    %s\n    let ok = match back {\n      Ok(w) => %s == t1 && %s\n      Err(_) => false\n    }\n    if !ok {\n      return false\n    }\n  }\n  true\n}\n"
            % (name, ty, ", ".join(vals), enc1, dec, enc2, show)
        )
    names = [c.split("(")[0][len("fn check_"):] for c in checks]
    main = "pub fn main(world : World) -> Int {\n  let mut bad = 0\n"
    for nm in names:
        main += "  if !check_%s() {\n    io_println(world, \"FAIL %s\")\n    bad = bad + 1\n  }\n" % (nm, nm)
    main += "  io_println(world, if bad == 0 { \"ok %d\" } else { \"failed \" + bad.to_string() })\n  0\n}\n" % len(names)
    open(os.path.join(d, "src", "main.pion"), "w", newline="\n").write("\n".join(decls) + "\n" + "\n".join(checks) + "\n" + main)


ATTR_CASES = [
    # (case, struct body / enum body, expected)
    ("rename_ok", 'struct S {\n  #json(rename = "x-y")\n  a : Int\n}', "ok"),
    ("rename_empty", 'struct S {\n  #json(rename = "")\n  a : Int\n}', "E_DERIVE_ATTR"),
    ("rename_dup", 'struct S {\n  #json(rename = "x", rename = "y")\n  a : Int\n}', "E_DERIVE_ATTR"),
    ("rename_novalue", 'struct S {\n  #json(rename)\n  a : Int\n}', "E_DERIVE_ATTR"),
    ("rename_collision", 'struct S {\n  #json(rename = "b")\n  a : Int\n  b : Int\n}', "E_DERIVE_ATTR"),
    ("rename_variant_ok", 'enum S {\n  #json(rename = "on")\n  On\n  Off(Int)\n}', "ok"),
    ("rename_unsupported", 'struct S {\n  #json(rename = "r")\n  raw : Bytes\n}', "E_DERIVE_UNSUPPORTED"),
    ("default_ok", 'struct S {\n  #json(default = 1 + 2)\n  a : Int\n}', "ok"),
    ("default_mismatch", 'struct S {\n  #json(default = "x")\n  a : Int\n}', "E_TYPE_MISMATCH"),
    ("default_novalue", 'struct S {\n  #json(default)\n  a : Int\n}', "E_DERIVE_ATTR"),
    ("default_dup", 'struct S {\n  #json(default = 1, default = 2)\n  a : Int\n}', "E_DERIVE_ATTR"),
    ("default_variant", 'enum S {\n  #json(default = 1)\n  On\n}', "E_DERIVE_ATTR"),
    ("default_unsupported", 'struct S {\n  #json(default = 1.0f)\n  a : Float\n}', "E_DERIVE_UNSUPPORTED"),
    ("skip_default_ok", 'struct S {\n  a : Int\n  #json(skip, default = 0)\n  b : Int\n}', "ok"),
    ("skip_option_ok", 'struct S {\n  a : Int\n  #json(skip)\n  b : Option[Int]\n}', "ok"),
    ("skip_nodefault", 'struct S {\n  a : Int\n  #json(skip)\n  b : Int\n}', "E_DERIVE_ATTR"),
    ("skip_dup", 'struct S {\n  #json(skip, skip, default = 0)\n  a : Int\n}', "E_DERIVE_ATTR"),
    ("skip_unsupported_ok", 'struct S {\n  a : Int\n  #json(skip, default = Bytes::new(0))\n  raw : Bytes\n}', "ok"),
    ("skip_float_ok", 'struct S {\n  a : Int\n  #json(skip, default = 0.0f)\n  f : Float\n}', "ok"),
    ("omit_option_ok", 'struct S {\n  #json(omit_default)\n  a : Option[Int]\n}', "ok"),
    ("omit_default_ok", 'struct S {\n  #json(omit_default, default = 1)\n  a : Int\n}', "ok"),
    ("omit_imm_ok", 'struct S {\n  #json(omit_default, default = [])\n  a : ImmArray[Int]\n}', "ok"),
    ("omit_nodefault", 'struct S {\n  #json(omit_default)\n  a : Int\n}', "E_DERIVE_ATTR"),
    ("omit_dup", 'struct S {\n  #json(omit_default, omit_default)\n  a : Option[Int]\n}', "E_DERIVE_ATTR"),
    ("omit_value", 'struct S {\n  #json(omit_default = true)\n  a : Option[Int]\n}', "E_DERIVE_ATTR"),
    ("omit_skip", 'struct S {\n  a : Int\n  #json(skip, omit_default)\n  b : Option[Int]\n}', "E_DERIVE_ATTR"),
    ("omit_variant", 'enum S {\n  #json(omit_default)\n  On\n}', "E_DERIVE_ATTR"),
    ("omit_no_eq", 'struct S {\n  #json(omit_default, default = Map([]))\n  a : Map[String, Int]\n}', "ok"),
    ("omit_no_eq_option_ok", 'struct S {\n  #json(omit_default)\n  a : Option[Map[String, Int]]\n}', "ok"),
    ("skip_variant", 'enum S {\n  #json(skip)\n  On\n}', "E_DERIVE_ATTR"),
    ("empty", 'struct S {\n  #json()\n  a : Int\n}', "E_DERIVE_ATTR"),
    ("bare", 'struct S {\n  #json\n  a : Int\n}', "E_DERIVE_ATTR"),
    ("unknown_key", 'struct S {\n  #json(renam = "x")\n  a : Int\n}', "E_DERIVE_ATTR"),
    ("two_attrs", 'struct S {\n  #json(rename = "x")\n  #json(skip, default = 1)\n  a : Int\n}', "E_DERIVE_ATTR"),
    ("other_attr", 'struct S {\n  #verify\n  a : Int\n}', "E_DERIVE_ATTR"),
    ("unsupported_field", 'struct S {\n  f : Float\n}', "E_DERIVE_UNSUPPORTED"),
    ("unsupported_fixed", 'struct S {\n  f : FixedArray[Int]\n}', "E_DERIVE_UNSUPPORTED"),
    ("map_int_key", 'struct S {\n  m : Map[Int, Int]\n}', "E_DERIVE_UNSUPPORTED"),
]
NO_DERIVE = [("json_without_derive", 'struct S {\n  #json(rename = "x")\n  a : Int\n}', "E_DERIVE_ATTR")]


def gen_attrs():
    rows = []
    for case, body, want in ATTR_CASES + NO_DERIVE:
        d = os.path.join(OUT, "attrs", case)
        os.makedirs(os.path.join(d, "src"), exist_ok=True)
        open(os.path.join(d, "pion.toml"), "w", newline="\n").write(TOML % ("a_" + case))
        derive = "" if (case, body, want) in NO_DERIVE else "#derive(Json)\n"
        src = 'import "json"\n\n%spub %s\n\npub fn main(world : World) -> Int {\n  io_println(world, "x")\n  0\n}\n' % (derive, body)
        open(os.path.join(d, "src", "main.pion"), "w", newline="\n").write(src)
        rows.append("%s\t%s" % (case, want))
    open(os.path.join(OUT, "attrs.tsv"), "w", newline="\n").write("\n".join(rows) + "\n")


gen_shapes()
gen_attrs()
