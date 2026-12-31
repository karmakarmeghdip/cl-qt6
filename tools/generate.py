#!/usr/bin/env python3
"""
Generate Common Lisp (CFFI + CLOS) bindings and C++ callback/struct-wrapper shims
for qt6 (core or full) and all qt6/<subpkg> modules from upstream miqt CABI files,
without modifying any upstream repository files.
"""

import argparse
import glob
import os
import re
import shlex
from dataclasses import dataclass
from typing import Dict, List, Optional, Set, Tuple

CORE_MODULES = [
    "qnamespace", "qobject", "qcoreevent", "qcoreapplication",
    "qguiapplication", "qapplication", "qpaintdevice", "qwidget",
    "qframe", "qabstractbutton", "qpushbutton", "qlabel", "qlineedit",
    "qlayoutitem", "qlayout", "qboxlayout", "qgridlayout", "qmainwindow",
    "qgroupbox", "qcheckbox", "qradiobutton", "qtimer", "qsize", "qpoint",
    "qrect", "qcolor", "qbrush", "qpen", "qfont", "qpainter", "qpixmap",
    "qicon", "qevent", "qvariant", "qmessagebox", "qdialog",
]

C_PRIMITIVE_TO_CFFI = {
    "void": ":void",
    "bool": ":bool",
    "const bool": ":bool",
    "char": ":char",
    "const char": ":char",
    "signed char": ":int8",
    "int8_t": ":int8",
    "unsigned char": ":uint8",
    "uint8_t": ":uint8",
    "short": ":short",
    "unsigned short": ":ushort",
    "uint16_t": ":uint16",
    "int": ":int",
    "unsigned int": ":uint",
    "uint32_t": ":uint32",
    "long": ":long",
    "unsigned long": ":ulong",
    "long long": ":long-long",
    "unsigned long long": ":unsigned-long-long",
    "int64_t": ":int64",
    "uint64_t": ":uint64",
    "float": ":float",
    "double": ":double",
    "intptr_t": ":intptr",
    "uintptr_t": ":uintptr",
    "size_t": ":size",
    "ptrdiff_t": ":ptrdiff",
}

CL_RESERVED = {
    "t", "nil", "class", "method", "type", "object", "string", "list",
    "array", "map", "time", "format", "position", "length", "count",
    "delete", "remove", "replace", "read", "write", "open", "close",
    "values", "set", "get", "step", "error", "warning", "signal",
    "slot", "block", "return", "go", "if", "do", "let", "loop", "push",
    "pop", "first", "second", "rest", "last", "min", "max", "abs",
    "floor", "ceiling", "round", "truncate", "mod", "rem", "and", "or",
    "not", "equal", "eq", "eql", "null", "atom", "cons", "car", "cdr",
    "number", "float", "integer", "char", "byte", "bit", "symbol",
    "package", "function", "lambda", "apply", "funcall", "eval",
    "compile", "load", "print", "stream", "file", "pathname",
    "directory", "merge", "sort", "find", "search", "mismatch",
    "fill", "copy", "reverse", "append", "union", "intersection",
    "member", "assoc", "rassoc", "subst", "sublis", "mapcar", "reduce",
    "every", "some", "notany", "notevery", "shadow", "export", "import",
    "use", "unuse", "intern", "find-symbol", "make-instance", "slot-value",
    "initialize-instance", "shared-initialize", "update-instance",
    "change-class", "print-object", "describe", "inspect", "trace",
    "untrace", "break", "continue", "abort", "throw", "catch", "unwind-protect",
    "ignore", "declare", "special", "inline", "optimize", "safety", "speed",
    "debug", "space", "compilation-speed", "documentation",
}


def camel_to_kebab(s: str) -> str:
    s = s.replace("__", "--")
    s = re.sub(r"([a-z0-9])([A-Z])", r"\1-\2", s)
    s = re.sub(r"([A-Z]+)([A-Z][a-z])", r"\1-\2", s)
    return s.lower().replace("_", "-")


def lisp_class_name(c_name: str) -> str:
    return c_name.replace("__", "--").lower()


def split_cabi_fn(fn: str) -> Tuple[Optional[str], str]:
    m = re.match(r"^((?:[^_]|__)+)_(.+)$", fn)
    if m:
        return m.group(1), m.group(2)
    return None, fn


def lisp_fn_name(c_fn: str) -> str:
    cls, meth = split_cabi_fn(c_fn)
    if cls:
        return f"{lisp_class_name(cls)}-{camel_to_kebab(meth)}"
    return camel_to_kebab(c_fn)


def lisp_param_name(name: str, idx: int) -> str:
    k = camel_to_kebab(name) if name else f"arg-{idx}"
    if not k or k in CL_RESERVED:
        return f"p-{k}" if k else f"arg-{idx}"
    return k


def strip_c_comments(s: str) -> Tuple[str, Optional[str]]:
    m = re.search(r"/\*\s*(.*?)\s*\*/", s)
    comment = m.group(1).strip() if m else None
    clean = re.sub(r"/\*.*?\*/", "", s).strip()
    return clean, comment


def is_pointer_type(ctype: str) -> bool:
    return ctype.strip().endswith("*")


def is_byval_miqt_struct(ctype: str) -> bool:
    t = ctype.strip()
    return t in ("struct miqt_string", "struct miqt_array", "struct miqt_map")


def ctype_to_cffi(ctype: str) -> str:
    t = ctype.strip()
    if t.endswith("*"):
        return ":pointer"
    if t in C_PRIMITIVE_TO_CFFI:
        return C_PRIMITIVE_TO_CFFI[t]
    raise ValueError(f"Unsupported C type for direct CFFI: {t!r}")


def c_zero_return(ctype: str) -> str:
    t = ctype.strip()
    if t == "void":
        return ""
    if t.endswith("*"):
        return "return nullptr;"
    if t == "bool":
        return "return false;"
    if is_byval_miqt_struct(t):
        return f"{t} _zero = {{0}}; return _zero;"
    return "return 0;"


@dataclass
class Param:
    ctype: str
    name: str
    comment: Optional[str] = None


@dataclass
class CFunc:
    name: str
    ret_type: str
    ret_comment: Optional[str]
    params: List[Param]
    source_module: str

    @property
    def needs_wrapper(self) -> bool:
        if is_byval_miqt_struct(self.ret_type):
            return True
        return any(is_byval_miqt_struct(p.ctype) for p in self.params)


@dataclass
class CCallback:
    name: str
    ret_type: str
    ret_comment: Optional[str]
    param_types: List[Tuple[str, Optional[str]]]


@dataclass
class PackageData:
    name: str          # "qt6" or subpkg name e.g. "network"
    lisp_pkg: str      # "qt6" or "qt6-network"
    ffi_pkg: str       # "qt6-ffi" or "qt6-network-ffi"
    src_rel: str       # "qt6" or "qt6/network"
    pkg_config: str    # e.g. "Qt6Widgets" or "Qt6Network"
    cxxflags: str      # e.g. "-std=c++17"
    modules: List[str]
    classes: Set[str]
    funcs: List[CFunc]
    callbacks: List[CCallback]
    consts: List[Tuple[str, str]]
    gogc_fns: Set[str]
    bases: Dict[str, List[str]]
    virtreturncopy: Set[str]
    deps: List[str]    # ASDF dependencies besides :qt6


def parse_header(path: str, module_name: str) -> Tuple[Set[str], List[CFunc]]:
    classes: Set[str] = set()
    funcs: List[CFunc] = []
    in_extern = False
    with open(path, "r", encoding="utf-8") as f:
        for raw in f:
            s = raw.strip()
            if s == 'extern "C" {':
                in_extern = True
                continue
            if in_extern and s.startswith("}"):
                in_extern = False
                continue
            if not in_extern or not s:
                continue
            m_cls = re.match(r"^(?:class|typedef struct)\s+(\w+)", s)
            if m_cls:
                classes.add(m_cls.group(1))
                continue
            if s.endswith(");") and "(" in s:
                idx = s.index("(")
                pre = s[:idx].strip()
                args_str = s[idx + 1 : -2].strip()
                pre_clean, ret_comment = strip_c_comments(pre)
                m_pre = re.match(r"^(.+?)\s+(\w+)$", pre_clean)
                if not m_pre:
                    raise ValueError(f"Cannot parse decl {s!r} in {path}")
                ret_type = m_pre.group(1).strip()
                fname = m_pre.group(2).strip()
                params: List[Param] = []
                if args_str:
                    for raw_arg in args_str.split(","):
                        aclean, acomment = strip_c_comments(raw_arg.strip())
                        m_arg = re.match(r"^(.+?)\s+(\w+)$", aclean)
                        if not m_arg:
                            raise ValueError(f"Cannot parse arg {raw_arg!r} in {s!r}")
                        params.append(Param(m_arg.group(1).strip(), m_arg.group(2).strip(), acomment))
                funcs.append(CFunc(fname, ret_type, ret_comment, params, module_name))
    return classes, funcs


def parse_cpp(path: str) -> Tuple[List[CCallback], Set[str]]:
    callbacks: List[CCallback] = []
    defined_fns: Set[str] = set()
    in_extern = False
    after_extern = False
    with open(path, "r", encoding="utf-8") as f:
        for raw in f:
            s = raw.strip()
            if not after_extern and s == 'extern "C" {':
                in_extern = True
                continue
            if in_extern:
                if s.startswith("}"):
                    in_extern = False
                    after_extern = True
                    continue
                m = re.match(r"^(.+?)\s+(miqt_exec_callback_\w+)\((.*)\);$", s)
                if m:
                    ret_clean, ret_comment = strip_c_comments(m.group(1).strip())
                    name = m.group(2).strip()
                    args_str = m.group(3).strip()
                    ptypes: List[Tuple[str, Optional[str]]] = []
                    if args_str:
                        for raw_arg in args_str.split(","):
                            aclean, acomment = strip_c_comments(raw_arg.strip())
                            ptypes.append((aclean, acomment))
                    callbacks.append(CCallback(name, ret_clean, ret_comment, ptypes))
            elif raw and not raw[0].isspace() and raw[0] not in ("#", "/", "}") and raw.rstrip().endswith("{"):
                m_def = re.match(r"^.+?\s+(\w+)\([^)]*\)\s*\{$", s)
                if m_def:
                    defined_fns.add(m_def.group(1))
    return callbacks, defined_fns


def parse_go_metadata(path: str) -> Tuple[List[Tuple[str, str]], Set[str]]:
    consts: List[Tuple[str, str]] = []
    gogc_fns: Set[str] = set()
    if not os.path.exists(path):
        return consts, gogc_fns
    with open(path, "r", encoding="utf-8") as f:
        in_const = False
        last_new_c_fn: Optional[str] = None
        lines_since_new = 99
        for raw in f:
            s = raw.strip()
            if s == "const (":
                in_const = True
                continue
            if in_const and s == ")":
                in_const = False
                continue
            if in_const and "=" in s:
                lhs, rhs = s.split("=", 1)
                cname = lhs.strip().split()[0]
                val = rhs.split("//", 1)[0].strip()
                consts.append((cname, val))
                continue
            m_new = re.search(r"new\w+\(C\.(\w+)\(", s)
            if m_new:
                last_new_c_fn = m_new.group(1)
                lines_since_new = 0
            else:
                lines_since_new += 1
            if ".GoGC()" in s and last_new_c_fn and lines_since_new <= 3:
                gogc_fns.add(last_new_c_fn)
                last_new_c_fn = None
    return consts, gogc_fns


def parse_cflags_go(path: str) -> Tuple[str, str]:
    pkg_cfg = ""
    cxxflags = "-std=c++17"
    if not os.path.exists(path):
        return pkg_cfg, cxxflags
    with open(path, "r", encoding="utf-8") as f:
        for line in f:
            s = line.strip()
            if s.startswith("#cgo pkg-config:"):
                pkg_cfg = s.split(":", 1)[1].strip()
            elif s.startswith("#cgo CXXFLAGS:"):
                cxxflags = s.split(":", 1)[1].strip()
    return pkg_cfg, cxxflags


def extract_opaque_class_types(callbacks: List[CCallback]) -> Set[str]:
    types: Set[str] = set()
    skip = set(C_PRIMITIVE_TO_CFFI.keys()) | {"unsigned", "signed"}
    for cb in callbacks:
        all_t = [cb.ret_type] + [pt for pt, _ in cb.param_types]
        for t in all_t:
            t = t.strip()
            while t.endswith("*"):
                t = t[:-1].strip()
            if t.startswith("const "):
                t = t[6:].strip()
            if t not in skip and not t.startswith("struct ") and re.match(r"^[A-Za-z_]\w*$", t):
                types.add(t)
    return types


def emit_cl_callbacks(callbacks: List[CCallback], out_path: str, is_root: bool, up_prefix: str) -> None:
    opaque = sorted(extract_opaque_class_types(callbacks))
    lines = [
        "// Auto-generated by cl-qt6/tools/generate.py. Do not edit manually.",
        "#include <cstdlib>",
        "#include <cstdint>",
        "#include <cstddef>",
        f'#include "{up_prefix}/libmiqt/libmiqt.h"',
        "",
    ]
    for cls in opaque:
        lines.append(f"class {cls};")
    lines.append("")
    lines.append('extern "C" {')
    lines.append("")

    if is_root:
        lines.extend([
            "typedef void (*miqt_cb_t_mainthread_exec_handle)(intptr_t);",
            "static miqt_cb_t_mainthread_exec_handle miqt_cb_ptr_mainthread_exec_handle = nullptr;",
            "void miqt_set_cb_mainthread_exec_handle(miqt_cb_t_mainthread_exec_handle fn) {",
            "    miqt_cb_ptr_mainthread_exec_handle = fn;",
            "}",
            "void mainthread_exec_handle(intptr_t cb) {",
            "    if (miqt_cb_ptr_mainthread_exec_handle) {",
            "        miqt_cb_ptr_mainthread_exec_handle(cb);",
            "    }",
            "}",
            "",
        ])

    for cb in callbacks:
        cb_params = []
        free_stmts = []
        c_args_decl = []
        call_args = []
        for idx, (pt, pcomment) in enumerate(cb.param_types):
            aname = f"a{idx}"
            c_args_decl.append(f"{pt} {aname}")
            if is_byval_miqt_struct(pt):
                cb_params.append(f"{pt}*")
                call_args.append(f"&{aname}")
                if pt == "struct miqt_string":
                    free_stmts.append(f"free({aname}.data);")
                elif pt == "struct miqt_array":
                    if pcomment and "struct miqt_string" in pcomment:
                        free_stmts.append(
                            f"if ({aname}.data) {{ auto* _arr = static_cast<struct miqt_string*>({aname}.data); "
                            f"for (size_t _i = 0; _i < {aname}.len; ++_i) free(_arr[_i].data); free({aname}.data); }}"
                        )
                    else:
                        free_stmts.append(f"free({aname}.data);")
                elif pt == "struct miqt_map":
                    free_stmts.append(f"free({aname}.keys); free({aname}.values);")
            else:
                cb_params.append(pt)
                call_args.append(aname)

        ret_byval = is_byval_miqt_struct(cb.ret_type)
        if ret_byval:
            cb_ret = "void"
            cb_params.append(f"{cb.ret_type}*")
        else:
            cb_ret = cb.ret_type

        cb_typedef = f"typedef {cb_ret} (*miqt_cb_t_{cb.name})({', '.join(cb_params)});"
        lines.append(cb_typedef)
        lines.append(f"static miqt_cb_t_{cb.name} miqt_cb_ptr_{cb.name} = nullptr;")
        lines.append(f"void miqt_set_cb_{cb.name}(miqt_cb_t_{cb.name} fn) {{ miqt_cb_ptr_{cb.name} = fn; }}")
        lines.append(f"{cb.ret_type} {cb.name}({', '.join(c_args_decl)}) {{")
        if ret_byval:
            lines.append(f"    {cb.ret_type} _ret = {{0}};")
            lines.append(f"    if (miqt_cb_ptr_{cb.name}) {{")
            all_call = call_args + ["&_ret"]
            lines.append(f"        miqt_cb_ptr_{cb.name}({', '.join(all_call)});")
            lines.append("    }")
            for fs in free_stmts:
                lines.append(f"    {fs}")
            lines.append("    return _ret;")
        elif cb.ret_type == "void":
            lines.append(f"    if (miqt_cb_ptr_{cb.name}) {{")
            lines.append(f"        miqt_cb_ptr_{cb.name}({', '.join(call_args)});")
            lines.append("    }")
            for fs in free_stmts:
                lines.append(f"    {fs}")
        else:
            lines.append(f"    {cb.ret_type} _ret;")
            lines.append(f"    if (miqt_cb_ptr_{cb.name}) {{")
            lines.append(f"        _ret = miqt_cb_ptr_{cb.name}({', '.join(call_args)});")
            lines.append("    } else {")
            lines.append(f"        {c_zero_return(cb.ret_type)}")
            lines.append("    }")
            for fs in free_stmts:
                lines.append(f"    {fs}")
            lines.append("    return _ret;")
        lines.append("}")
        lines.append("")

    lines.append('} /* extern "C" */')
    os.makedirs(os.path.dirname(out_path), exist_ok=True)
    with open(out_path, "w", encoding="utf-8") as f:
        f.write("\n".join(lines) + "\n")


def emit_cl_wrappers(
    funcs: List[CFunc],
    header_paths: List[str],
    out_path: str,
    is_root: bool,
    up_prefix: str,
    wrap_prefix: str,
) -> None:
    lines = [
        "// Auto-generated by cl-qt6/tools/generate.py. Do not edit manually.",
        "#include <cstdlib>",
        "#include <cstdint>",
        "#include <cstddef>",
        f'#include "{up_prefix}/libmiqt/libmiqt.h"',
    ]
    if is_root:
        lines.append(f'#include "{up_prefix}/qt6/mainthread/mainthread.h"')
    for hp in header_paths:
        lines.append(f'#include "{up_prefix}/{hp}"')
    lines.extend([
        "",
        'extern "C" {',
        "",
    ])
    if is_root:
        lines.extend([
            "void miqt_cl_free(void* p) { free(p); }",
            "void* miqt_cl_alloc(size_t n) { return malloc(n); }",
            "",
        ])

    for fn in funcs:
        if not fn.needs_wrapper:
            continue
        wparams = []
        prep = []
        call_args = []
        ret_byval = is_byval_miqt_struct(fn.ret_type)
        if ret_byval:
            wparams.append(f"{fn.ret_type}* _out")

        for idx, p in enumerate(fn.params):
            aname = f"p{idx}"
            if p.ctype == "struct miqt_string":
                wparams.append(f"const char* {aname}_data")
                wparams.append(f"size_t {aname}_len")
                prep.append(f"struct miqt_string {aname}_ms; {aname}_ms.len = {aname}_len; {aname}_ms.data = const_cast<char*>({aname}_data);")
                call_args.append(f"{aname}_ms")
            elif p.ctype in ("struct miqt_array", "struct miqt_map"):
                wparams.append(f"const {p.ctype}* {aname}")
                call_args.append(f"*{aname}")
            else:
                wparams.append(f"{p.ctype} {aname}")
                call_args.append(aname)

        wret = "void" if ret_byval else fn.ret_type
        lines.append(f"{wret} {wrap_prefix}{fn.name}({', '.join(wparams)}) {{")
        for pr in prep:
            lines.append(f"    {pr}")
        call_expr = f"{fn.name}({', '.join(call_args)})"
        if ret_byval:
            lines.append(f"    *_out = {call_expr};")
        elif fn.ret_type == "void":
            lines.append(f"    {call_expr};")
        else:
            lines.append(f"    return {call_expr};")
        lines.append("}")
        lines.append("")

    lines.append('} /* extern "C" */')
    os.makedirs(os.path.dirname(out_path), exist_ok=True)
    with open(out_path, "w", encoding="utf-8") as f:
        f.write("\n".join(lines) + "\n")


def emit_ffi_chunks(
    pkg: PackageData,
    out_dir: str,
    chunk_size: int = 45,
) -> List[str]:
    is_root = pkg.name == "qt6"
    wrap_prefix = "miqt_cl_" if is_root else f"miqt_cl_{pkg.name}_"

    # Group funcs and callbacks by module chunks
    mod_to_idx = {m: i for i, m in enumerate(pkg.modules)}
    n_chunks = max(1, (len(pkg.modules) + chunk_size - 1) // chunk_size)
    chunk_funcs: List[List[CFunc]] = [[] for _ in range(n_chunks)]
    for fn in pkg.funcs:
        idx = mod_to_idx.get(fn.source_module, 0) // chunk_size
        chunk_funcs[idx].append(fn)

    # Distribute callbacks to first chunk or matching module? Wait: parse_cpp didn't store module on CCallback,
    # so put all callbacks in chunk 0 (only set-cb defcfuns, super fast!).
    emitted_files: List[str] = []
    for ci in range(n_chunks):
        fname = f"ffi-{ci:02d}.lisp" if n_chunks > 1 else "ffi.lisp"
        out_path = os.path.join(out_dir, fname)
        emitted_files.append(fname)
        lines = [
            ";;; Auto-generated by cl-qt6/tools/generate.py. Do not edit manually.",
            f"(in-package #:{pkg.ffi_pkg})",
            "",
        ]
        if ci == 0 and is_root:
            lines.extend([
                '(cffi:defcfun ("miqt_cl_free" miqt-cl-free) :void (p :pointer))',
                '(cffi:defcfun ("miqt_cl_alloc" miqt-cl-alloc) :pointer (n :size))',
                '(cffi:defcfun ("mainthread_exec" mainthread-exec) :void (cb :intptr))',
                '(cffi:defcfun ("mainthread_is_current" mainthread-is-current) :int)',
                '(cffi:defcfun ("miqt_set_cb_mainthread_exec_handle" miqt-set-cb-mainthread-exec-handle) :void (fn :pointer))',
                "",
            ])

        for fn in chunk_funcs[ci]:
            cname = f"{wrap_prefix}{fn.name}" if fn.needs_wrapper else fn.name
            lname = f"%{camel_to_kebab(fn.name)}"
            cffi_args = []
            if fn.needs_wrapper and is_byval_miqt_struct(fn.ret_type):
                cffi_ret = ":void"
                cffi_args.append("(-out :pointer)")
            else:
                cffi_ret = ctype_to_cffi(fn.ret_type)

            for idx, p in enumerate(fn.params):
                pname = lisp_param_name(p.name, idx)
                if fn.needs_wrapper and p.ctype == "struct miqt_string":
                    cffi_args.append(f"({pname}-data :pointer)")
                    cffi_args.append(f"({pname}-len :size)")
                elif fn.needs_wrapper and p.ctype in ("struct miqt_array", "struct miqt_map"):
                    cffi_args.append(f"({pname} :pointer)")
                else:
                    cffi_args.append(f"({pname} {ctype_to_cffi(p.ctype)})")

            args_str = " ".join(cffi_args)
            lines.append(f'(cffi:defcfun ("{cname}" {lname}) {cffi_ret}' + (f" {args_str})" if args_str else ")"))

        if ci == 0:
            lines.append("")
            for cb in pkg.callbacks:
                cname = f"miqt_set_cb_{cb.name}"
                lname = f"%set-cb-{lisp_fn_name(cb.name[len('miqt_exec_callback_'):])}"
                lines.append(f'(cffi:defcfun ("{cname}" {lname}) :void (fn :pointer))')

        os.makedirs(os.path.dirname(out_path), exist_ok=True)
        with open(out_path, "w", encoding="utf-8") as f:
            f.write("\n".join(lines) + "\n")
    return emitted_files


def emit_enums_lisp(pkg: PackageData, out_path: str) -> None:
    lines = [
        ";;; Auto-generated by cl-qt6/tools/generate.py. Do not edit manually.",
        f"(in-package #:{pkg.lisp_pkg})",
        "",
    ]
    seen: Dict[str, str] = {}
    exported = []
    for raw_name, val in pkg.consts:
        k = f"+{camel_to_kebab(raw_name)}+"
        if k in seen:
            k = f"+{camel_to_kebab(raw_name)}-upper+"
        seen[k] = raw_name
        lines.append(f"(defconstant {k} {val})")
        exported.append(k)
    lines.append("")
    if exported:
        lines.append("(export '(" + " ".join(exported) + "))")
    os.makedirs(os.path.dirname(out_path), exist_ok=True)
    with open(out_path, "w", encoding="utf-8") as f:
        f.write("\n".join(lines) + "\n")


def parse_type_descriptor(
    elem: str,
    class_to_pkg: Dict[str, str],
    cur_lisp_pkg: str,
) -> str:
    """Return a runtime.lisp kind descriptor form (:int, :double, :string, (:ptr #'wrap #'ptr), or :pointer)."""
    e = elem.strip()
    if e == "int":
        return ":int"
    if e == "double":
        return ":double"
    if e == "struct miqt_string":
        return ":string"
    m = re.match(r"^(\w+)\*$", e)
    if m:
        bcls = m.group(1)
        if bcls in class_to_pkg:
            bpkg = class_to_pkg[bcls]
            lc = lisp_class_name(bcls)
            pfx = "" if bpkg == cur_lisp_pkg else f"{bpkg}:"
            return f"(list :ptr #'{pfx}wrap-{lc} #'{pfx}ptr-{lc})"
    return ":pointer"


def parse_map_or_tuple_comment(comment: Optional[str]) -> Optional[Tuple[str, str, str]]:
    """
    Returns (mode, first_type, second_type) where mode is 'map' or 'tuple',
    or None if unparsed.
    """
    if not comment:
        return None
    m_tuple = re.match(r"^tuple of (.+?) and (.+)$", comment.strip())
    if m_tuple:
        return ("tuple", m_tuple.group(1).strip(), m_tuple.group(2).strip())
    m_map = re.match(r"^of (.+?) to (.+)$", comment.strip())
    if m_map:
        return ("map", m_map.group(1).strip(), m_map.group(2).strip())
    return None


def miqt_array_expr(
    ptr_expr: str,
    comment: Optional[str],
    class_to_pkg: Dict[str, str],
    cur_lisp_pkg: str,
    free_contents: bool = False,
) -> str:
    elem = None
    if comment and comment.startswith("of "):
        elem = comment[3:].strip()
    if elem == "struct miqt_string":
        return f"(qt6:miqt-array-strings->list {ptr_expr})"
    if elem == "int":
        return f"(qt6:miqt-array-ints->list {ptr_expr})"
    if elem in ("unsigned int", "uint"):
        return f"(qt6:miqt-array-uints->list {ptr_expr})"
    if elem == "uint16_t":
        return f"(qt6:miqt-array-uint16s->list {ptr_expr})"
    if elem == "double":
        return f"(qt6:miqt-array-doubles->list {ptr_expr})"
    if elem and elem.startswith("struct miqt_map"):
        sub = elem[len("struct miqt_map"):].strip()
        mt = parse_map_or_tuple_comment(sub)
        if mt and mt[0] == "tuple":
            kd1 = parse_type_descriptor(mt[1], class_to_pkg, cur_lisp_pkg)
            kd2 = parse_type_descriptor(mt[2], class_to_pkg, cur_lisp_pkg)
            free_flag = " :free t" if free_contents else ""
            return f"(qt6:miqt-array-tuples->list {ptr_expr} {kd1} {kd2}{free_flag})"
    if elem:
        m = re.match(r"^(\w+)\*$", elem)
        if m:
            bcls = m.group(1)
            if bcls in class_to_pkg:
                bpkg = class_to_pkg[bcls]
                pfx = "" if bpkg == cur_lisp_pkg else f"{bpkg}:"
                return f"(qt6:miqt-array-ptrs->list {ptr_expr} #'{pfx}wrap-{lisp_class_name(bcls)})"
    return f"(qt6:miqt-array-ptrs->list {ptr_expr} #'identity)"


def emit_package_lisp_files(
    pkg: PackageData,
    all_pkgs: Dict[str, PackageData],
    class_to_pkg: Dict[str, str],
    all_bases: Dict[str, List[str]],
    out_dir: str,
    chunk_size: int = 45,
) -> List[str]:
    cur_pkg = pkg.lisp_pkg
    is_root = pkg.name == "qt6"

    def sym_ref(c_name: str, prefix: str = "") -> str:
        lc = lisp_class_name(c_name)
        owner = class_to_pkg[c_name]
        if owner == cur_pkg:
            return f"{prefix}{lc}"
        return f"{owner}:{prefix}{lc}"

    def is_qobject_subclass(c_name: str) -> bool:
        seen: Set[str] = set()
        stack = [c_name]
        while stack:
            cur = stack.pop()
            if cur == "QObject":
                return True
            if cur in seen:
                continue
            seen.add(cur)
            stack.extend(all_bases.get(cur, []))
        return False

    func_map: Dict[str, CFunc] = {f.name: f for f in pkg.funcs}
    cb_map: Dict[str, CCallback] = {c.name: c for c in pkg.callbacks}

    # Topological sort of classes defined in this package
    visited: Set[str] = set()
    ordered_classes: List[str] = []

    def visit(c: str) -> None:
        if c in visited or c not in pkg.classes:
            return
        visited.add(c)
        for b in pkg.bases.get(c, []):
            if b in pkg.classes:
                visit(b)
        ordered_classes.append(c)

    for c in sorted(pkg.classes):
        visit(c)

    def pointer_base_class(ctype: str) -> Optional[str]:
        t = ctype.strip()
        if not t.endswith("*"):
            return None
        b = t[:-1].strip()
        if b.startswith("const "):
            b = b[6:].strip()
        if b in class_to_pkg:
            return b
        return None

    # 1. Emit classes-00-defs.lisp (or classes-defs.lisp)
    defs_lines = [
        ";;; Auto-generated by cl-qt6/tools/generate.py. Do not edit manually.",
        f"(in-package #:{cur_pkg})",
        "",
    ]
    defs_exports: List[str] = []

    for c in ordered_classes:
        lc = lisp_class_name(c)
        direct_bases = [sym_ref(b) for b in pkg.bases.get(c, []) if b in class_to_pkg]
        supers = " ".join(direct_bases) if direct_bases else "qt6:<qt-object>"
        defs_lines.append(f"(defclass {lc} ({supers}) ())")
        defs_exports.append(lc)

        ptr_fn = f"ptr-{lc}"
        defs_lines.append(f"(defgeneric {ptr_fn} (obj))")
        defs_lines.append(f"(defmethod {ptr_fn} ((obj null)) (cffi:null-pointer))")
        defs_lines.append(f"(defmethod {ptr_fn} ((obj {lc})) (qt6:qt-ptr obj))")
        defs_lines.append(
            f'(defmethod {ptr_fn} (obj) (if (cffi:pointerp obj) obj (error "Expected ~a or foreign pointer, got ~s" \'{lc} obj)))'
        )
        defs_exports.append(ptr_fn)

        wrap_fn = f"wrap-{lc}"
        has_delete = f"{c}_delete" in func_map
        defs_lines.append(f"(defun {wrap_fn} (ptr &key own)")
        defs_lines.append("  (declare (ignorable own))")
        defs_lines.append(f"  (when (or (null ptr) (cffi:null-pointer-p ptr)) (return-from {wrap_fn} nil))")
        defs_lines.append(f"  (let ((obj (make-instance '{lc} :ptr ptr)))")
        if has_delete:
            del_ffi = f"{pkg.ffi_pkg}::%{camel_to_kebab(c + '_delete')}"
            defs_lines.append("    (when own")
            defs_lines.append(f"      (tg:finalize obj (lambda () ({del_ffi} ptr))))")
        defs_lines.append("    obj))")
        defs_exports.append(wrap_fn)

        if has_delete:
            del_ffi = f"{pkg.ffi_pkg}::%{camel_to_kebab(c + '_delete')}"
            defs_lines.append(f"(defmethod qt6:qt-delete ((obj {lc}))")
            defs_lines.append("  (tg:cancel-finalization obj)")
            defs_lines.append("  (let ((p (qt6:qt-ptr obj)))")
            defs_lines.append("    (when (and p (not (cffi:null-pointer-p p)))")
            defs_lines.append(f"      ({del_ffi} p)")
            defs_lines.append("      (setf (slot-value obj 'qt6::ptr) (cffi:null-pointer)))))")
        defs_lines.append("")

    # Emit virtbase cast methods (supports cross-package base classes such as QWidget!)
    for c in ordered_classes:
        lc = lisp_class_name(c)
        vb_fn = f"{c}_virtbase"
        if vb_fn not in func_map:
            continue
        fdecl = func_map[vb_fn]
        direct_bases = [p.name[len("outptr_") :] for p in fdecl.params[1:] if p.name.startswith("outptr_")]
        vb_ffi = f"{pkg.ffi_pkg}::%{camel_to_kebab(vb_fn)}"
        for b in direct_bases:
            if b not in class_to_pkg:
                continue
            b_ref = sym_ref(b)
            b_ptr_fn = sym_ref(b, "ptr-")
            lb = lisp_class_name(b)

            ancestors: List[str] = []
            seen_a: Set[str] = set()
            stack = [b]
            while stack:
                cur = stack.pop(0)
                if cur in seen_a or cur not in class_to_pkg:
                    continue
                seen_a.add(cur)
                ancestors.append(cur)
                for bb in all_bases.get(cur, []):
                    stack.append(bb)

            defs_lines.append(f"(defmethod {b_ptr_fn} ((obj {lc}))")
            defs_lines.append(f"  (or (cdr (assoc '{lb} (qt6:qt-base-ptrs obj)))")
            defs_lines.append("      (cffi:with-foreign-objects (" + " ".join(f"(out-{i} :pointer)" for i in range(len(direct_bases))) + ")")
            defs_lines.append(f"        ({vb_ffi} (qt6:qt-ptr obj) " + " ".join(f"out-{i}" for i in range(len(direct_bases))) + ")")
            out_idx = direct_bases.index(b)
            defs_lines.append(f"        (let ((bp (cffi:mem-ref out-{out_idx} :pointer)))")
            defs_lines.append(f"          (push (cons '{lb} bp) (qt6:qt-base-ptrs obj))")
            defs_lines.append("          bp))))")

            for anc in ancestors:
                if anc == b:
                    continue
                lanc = lisp_class_name(anc)
                anc_ptr_fn = sym_ref(anc, "ptr-")
                defs_lines.append(f"(defmethod {anc_ptr_fn} ((obj {lc}))")
                defs_lines.append(f"  (or (cdr (assoc '{lanc} (qt6:qt-base-ptrs obj)))")
                defs_lines.append(f"      (let* ((base-obj (make-instance '{b_ref} :ptr ({b_ptr_fn} obj)))")
                defs_lines.append(f"             (ap ({anc_ptr_fn} base-obj)))")
                defs_lines.append(f"        (push (cons '{lanc} ap) (qt6:qt-base-ptrs obj))")
                defs_lines.append("        ap)))")
        defs_lines.append("")

    if defs_exports:
        defs_lines.append("(export '(" + " ".join(defs_exports) + "))")

    defs_fname = "classes-00-defs.lisp" if len(pkg.modules) > chunk_size else "classes-defs.lisp"
    defs_path = os.path.join(out_dir, defs_fname)
    os.makedirs(os.path.dirname(defs_path), exist_ok=True)
    with open(defs_path, "w", encoding="utf-8") as f:
        f.write("\n".join(defs_lines) + "\n")

    # 2. Emit functions/signals/overrides in chunks
    mod_to_idx = {m: i for i, m in enumerate(pkg.modules)}
    n_chunks = max(1, (len(pkg.modules) + chunk_size - 1) // chunk_size)
    chunk_funcs: List[List[CFunc]] = [[] for _ in range(n_chunks)]
    for fn in pkg.funcs:
        idx = mod_to_idx.get(fn.source_module, 0) // chunk_size
        chunk_funcs[idx].append(fn)

    emitted_files = [defs_fname]
    for ci in range(n_chunks):
        fname = f"classes-{ci+1:02d}.lisp" if n_chunks > 1 else "classes.lisp"
        out_path = os.path.join(out_dir, fname)
        emitted_files.append(fname)

        lines = [
            ";;; Auto-generated by cl-qt6/tools/generate.py. Do not edit manually.",
            f"(in-package #:{cur_pkg})",
            "",
        ]
        exported: List[str] = []

        for fn in chunk_funcs[ci]:
            cls, meth = split_cabi_fn(fn.name)
            if meth in ("virtbase", "delete") or meth.startswith("virtualreturncopy_"):
                continue
            lfn = lisp_fn_name(fn.name)
            ffi_fn = f"{pkg.ffi_pkg}::%{camel_to_kebab(fn.name)}"
            exported.append(lfn)

            # Case A: Signal connection
            if meth.startswith("connect_") and len(fn.params) == 2 and fn.params[1].ctype == "intptr_t":
                sig_name = meth[len("connect_") :]
                cb_name = f"miqt_exec_callback_{cls}_{sig_name}"
                cb = cb_map.get(cb_name)
                if cb is not None:
                    cb_k = lisp_fn_name(cls + '_' + sig_name)
                    cb_sym = f"%cb-{cb_k}"
                    reg_sym = f"%reg-{cb_k}"
                    set_cb_ffi = f"{pkg.ffi_pkg}::%set-cb-{cb_k}"
                    cb_cffi_args = []
                    cb_lisp_call_args = []
                    for pidx, (pt, pcomment) in enumerate(cb.param_types):
                        an = f"a{pidx}"
                        if pidx == 0:
                            cb_cffi_args.append(f"({an} :intptr)")
                        elif pt == "struct miqt_string":
                            cb_cffi_args.append(f"({an} :pointer)")
                            cb_lisp_call_args.append(f"(qt6:miqt-string-ptr->lisp {an})")
                        elif pt == "struct miqt_array":
                            cb_cffi_args.append(f"({an} :pointer)")
                            cb_lisp_call_args.append(miqt_array_expr(an, pcomment, class_to_pkg, cur_pkg))
                        elif pt == "struct miqt_map":
                            cb_cffi_args.append(f"({an} :pointer)")
                            cb_lisp_call_args.append(an)
                        elif is_pointer_type(pt):
                            cb_cffi_args.append(f"({an} :pointer)")
                            bcls = pointer_base_class(pt)
                            cb_lisp_call_args.append(f"({sym_ref(bcls, 'wrap-')} {an})" if bcls else an)
                        else:
                            cb_cffi_args.append(f"({an} {ctype_to_cffi(pt)})")
                            cb_lisp_call_args.append(an)

                    lines.append(f"(defvar *{reg_sym[1:]}-done* nil)")
                    lines.append(f"(cffi:defcallback {cb_sym} :void ({' '.join(cb_cffi_args)})")
                    lines.append("  (qt6:invoke-lisp-callback a0 nil")
                    lines.append("    (lambda (fn)")
                    lines.append(f"      (funcall fn {' '.join(cb_lisp_call_args)}))))")
                    lines.append(f"(defun {reg_sym} ()")
                    lines.append(f"  (unless *{reg_sym[1:]}-done*")
                    lines.append(f"    ({set_cb_ffi} (cffi:callback {cb_sym}))")
                    lines.append(f"    (setf *{reg_sym[1:]}-done* t)))")
                    lines.append(f"(defun {lfn} (self fn)")
                    lines.append(f"  ({reg_sym})")
                    lines.append("  (let ((handle (qt6:register-callback fn))")
                    lines.append(f"        (sptr ({sym_ref(cls, 'ptr-')} self)))")
                    lines.append(f"    ({ffi_fn} sptr handle)")
                    if cls and is_qobject_subclass(cls) and fn.name != "QObject_connect_destroyed":
                        lines.append("    (qt6:track-object-callback (qt6:ptr-qobject self) handle)")
                    lines.append("    handle))")
                    lines.append("")
                    continue

            # Case B: Virtual override
            if meth.startswith("override_virtual_") and len(fn.params) == 2 and fn.params[1].ctype == "intptr_t":
                vmeth = meth[len("override_virtual_") :]
                cb_name = f"miqt_exec_callback_{cls}_{vmeth}"
                vb_name = f"{cls}_virtualbase_{vmeth}"
                cb = cb_map.get(cb_name)
                vb_fn = func_map.get(vb_name)
                if cb is not None:
                    cb_k = lisp_fn_name(cls + '_' + vmeth)
                    cb_sym = f"%vcb-{cb_k}"
                    reg_sym = f"%vreg-{cb_k}"
                    set_cb_ffi = f"{pkg.ffi_pkg}::%set-cb-{cb_k}"
                    ret_byval = is_byval_miqt_struct(cb.ret_type)
                    cb_cffi_args = []
                    cb_lisp_call_args = []
                    for pidx, (pt, pcomment) in enumerate(cb.param_types):
                        an = f"a{pidx}"
                        if pidx == 0:
                            cb_cffi_args.append(f"({an} :pointer)")
                        elif pidx == 1:
                            cb_cffi_args.append(f"({an} :intptr)")
                        elif pt == "struct miqt_string":
                            cb_cffi_args.append(f"({an} :pointer)")
                            cb_lisp_call_args.append(f"(qt6:miqt-string-ptr->lisp {an})")
                        elif pt == "struct miqt_array":
                            cb_cffi_args.append(f"({an} :pointer)")
                            cb_lisp_call_args.append(miqt_array_expr(an, pcomment, class_to_pkg, cur_pkg))
                        elif pt == "struct miqt_map":
                            cb_cffi_args.append(f"({an} :pointer)")
                            cb_lisp_call_args.append(an)
                        elif is_pointer_type(pt):
                            cb_cffi_args.append(f"({an} :pointer)")
                            bcls = pointer_base_class(pt)
                            cb_lisp_call_args.append(f"({sym_ref(bcls, 'wrap-')} {an})" if bcls else an)
                        else:
                            cb_cffi_args.append(f"({an} {ctype_to_cffi(pt)})")
                            cb_lisp_call_args.append(an)

                    if ret_byval:
                        cb_cffi_args.append("(out-ret :pointer)")
                        cb_cffi_ret = ":void"
                    else:
                        cb_cffi_ret = ctype_to_cffi(cb.ret_type)

                    if vb_fn is not None:
                        vb_lisp = lisp_fn_name(vb_name)
                        super_params = [f"s{i}" for i in range(len(vb_fn.params) - 1)]
                        super_expr = f"(lambda ({' '.join(super_params)}) ({vb_lisp} a0 {' '.join(super_params)}))"
                    else:
                        super_expr = f'(lambda (&rest args) (declare (ignore args)) (error "No virtualbase for ~a" \'{lfn}))'

                    # Determine default return value on nil/error
                    if cb.ret_type == "void" or ret_byval:
                        default_val = "nil"
                    elif is_pointer_type(cb.ret_type):
                        default_val = "(cffi:null-pointer)"
                    elif cb.ret_type == "bool":
                        default_val = "nil"
                    elif cb.ret_type == "double":
                        default_val = "0.0d0"
                    elif cb.ret_type == "float":
                        default_val = "0.0f0"
                    else:
                        default_val = "0"

                    lines.append(f"(defvar *{reg_sym[1:]}-done* nil)")
                    lines.append(f"(cffi:defcallback {cb_sym} {cb_cffi_ret} ({' '.join(cb_cffi_args)})")
                    lines.append("  (declare (ignorable a0))")
                    lines.append(f"  (qt6:invoke-lisp-callback a1 {default_val}")
                    lines.append("    (lambda (fn)")
                    call_form = f"(funcall fn {super_expr} {' '.join(cb_lisp_call_args)})"
                    if cb.ret_type == "void":
                        lines.append(f"      {call_form}")
                        lines.append("      (values))))")
                    elif ret_byval:
                        if cb.ret_type == "struct miqt_string":
                            lines.append(f"      (qt6:lisp->miqt-string-ptr {call_form} out-ret)")
                        else:
                            lines.append(f"      (declare (ignore out-ret))")
                            lines.append(f"      {call_form}")
                        lines.append("      (values))))")
                    elif is_pointer_type(cb.ret_type):
                        ret_bcls = pointer_base_class(cb.ret_type)
                        if ret_bcls:
                            vrc = f"{cls}_virtualreturncopy_{ret_bcls}"
                            if vrc in pkg.virtreturncopy:
                                vrc_ffi = f"{pkg.ffi_pkg}::%{camel_to_kebab(vrc)}"
                                lines.append(f"      (let ((res {call_form})) (if res ({vrc_ffi} ({sym_ref(ret_bcls, 'ptr-')} res)) (cffi:null-pointer))))))")
                            else:
                                lines.append(f"      (let ((res {call_form})) (if res ({sym_ref(ret_bcls, 'ptr-')} res) (cffi:null-pointer))))))")
                        else:
                            lines.append(f"      (or {call_form} (cffi:null-pointer)))))")
                    elif cb.ret_type == "bool":
                        lines.append(f"      (not (null {call_form})))))")
                    elif cb.ret_type == "double":
                        lines.append(f"      (coerce {call_form} 'double-float))))")
                    elif cb.ret_type == "float":
                        lines.append(f"      (coerce {call_form} 'single-float))))")
                    else:
                        lines.append(f"      {call_form})))")

                    lines.append(f"(defun {reg_sym} ()")
                    lines.append(f"  (unless *{reg_sym[1:]}-done*")
                    lines.append(f"    ({set_cb_ffi} (cffi:callback {cb_sym}))")
                    lines.append(f"    (setf *{reg_sym[1:]}-done* t)))")
                    lines.append(f"(defun {lfn} (self fn)")
                    lines.append(f"  ({reg_sym})")
                    lines.append("  (let ((handle (qt6:register-callback fn))")
                    lines.append(f"        (sptr ({sym_ref(cls, 'ptr-')} self)))")
                    lines.append(f"    (unless ({ffi_fn} sptr handle)")
                    lines.append("      (qt6:unregister-callback handle)")
                    lines.append(f'      (error "~a: can only override virtual methods on directly constructed instances" \'{lfn}))')
                    if cls and is_qobject_subclass(cls):
                        lines.append("    (qt6:track-object-callback (qt6:ptr-qobject self) handle)")
                    lines.append("    handle))")
                    lines.append("")
                    continue

            # Case C: Normal function / constructor / method / virtualbase / protectedbase
            emit_normal_function(
                fn, lfn, ffi_fn, pkg, class_to_pkg, cur_pkg,
                pointer_base_class, sym_ref, lines
            )

        lines.append("")
        if exported:
            lines.append("(export '(" + " ".join(exported) + "))")
        with open(out_path, "w", encoding="utf-8") as f:
            f.write("\n".join(lines) + "\n")

    return emitted_files


def emit_normal_function(
    fn: CFunc,
    lfn: str,
    ffi_fn: str,
    pkg: PackageData,
    class_to_pkg: Dict[str, str],
    cur_pkg: str,
    pointer_base_class,
    sym_ref,
    lines: List[str],
) -> None:
    pnames = [lisp_param_name(p.name, i) for i, p in enumerate(fn.params)]
    lines.append(f"(defun {lfn} ({' '.join(pnames)})")

    call_args: List[str] = []
    wrappers_open: List[str] = []
    wrappers_close: List[str] = []

    for i, (p, pn) in enumerate(zip(fn.params, pnames)):
        if p.ctype == "struct miqt_string":
            dvar = f"%d-{i}"
            lvar = f"%l-{i}"
            wrappers_open.append(f"(qt6:with-miqt-string-input ({dvar} {lvar} {pn})")
            wrappers_close.append(")")
            call_args.extend([dvar, lvar])
        elif p.ctype == "const char*":
            cvar = f"%cs-{i}"
            wrappers_open.append(f"(qt6:with-nullable-cstr ({cvar} {pn})")
            wrappers_close.append(")")
            call_args.append(cvar)
        elif p.ctype == "struct miqt_array":
            avar = f"%arr-{i}"
            elem = p.comment[3:].strip() if (p.comment and p.comment.startswith("of ")) else ""
            if elem == "struct miqt_string":
                wrappers_open.append(f"(qt6:with-miqt-string-array ({avar} {pn})")
            elif elem == "int":
                wrappers_open.append(f"(qt6:with-miqt-int-array ({avar} {pn})")
            elif elem in ("unsigned int", "uint"):
                wrappers_open.append(f"(qt6:with-miqt-uint-array ({avar} {pn})")
            elif elem == "uint16_t":
                wrappers_open.append(f"(qt6:with-miqt-uint16-array ({avar} {pn})")
            elif elem == "double":
                wrappers_open.append(f"(qt6:with-miqt-double-array ({avar} {pn})")
            elif elem.startswith("struct miqt_map"):
                sub = elem[len("struct miqt_map"):].strip()
                mt = parse_map_or_tuple_comment(sub)
                if mt and mt[0] == "tuple":
                    kd1 = parse_type_descriptor(mt[1], class_to_pkg, cur_pkg)
                    kd2 = parse_type_descriptor(mt[2], class_to_pkg, cur_pkg)
                    wrappers_open.append(f"(qt6:with-miqt-tuple-array ({avar} {pn} {kd1} {kd2})")
                else:
                    wrappers_open.append(f"(let (({avar} {pn}))")
            elif re.match(r"^(\w+)\*$", elem):
                bcls = re.match(r"^(\w+)\*$", elem).group(1)
                conv = f"#'{sym_ref(bcls, 'ptr-')}" if bcls in class_to_pkg else "#'identity"
                wrappers_open.append(f"(qt6:with-miqt-ptr-array ({avar} {pn} {conv})")
            else:
                wrappers_open.append(f"(let (({avar} {pn}))")
            wrappers_close.append(")")
            call_args.append(avar)
        elif p.ctype == "struct miqt_map":
            mvar = f"%map-{i}"
            mt = parse_map_or_tuple_comment(p.comment)
            if mt and mt[0] == "map":
                kd1 = parse_type_descriptor(mt[1], class_to_pkg, cur_pkg)
                kd2 = parse_type_descriptor(mt[2], class_to_pkg, cur_pkg)
                wrappers_open.append(f"(qt6:with-miqt-map ({mvar} {pn} {kd1} {kd2})")
                wrappers_close.append(")")
                call_args.append(mvar)
            elif mt and mt[0] == "tuple":
                kd1 = parse_type_descriptor(mt[1], class_to_pkg, cur_pkg)
                kd2 = parse_type_descriptor(mt[2], class_to_pkg, cur_pkg)
                wrappers_open.append(f"(qt6:with-miqt-tuple ({mvar} {pn} {kd1} {kd2})")
                wrappers_close.append(")")
                call_args.append(mvar)
            else:
                call_args.append(pn)
        elif is_pointer_type(p.ctype):
            bcls = pointer_base_class(p.ctype)
            if bcls:
                call_args.append(f"({sym_ref(bcls, 'ptr-')} {pn})")
            else:
                call_args.append(f"(if (typep {pn} 'qt6:<qt-object>) (qt6:qt-ptr {pn}) (or {pn} (cffi:null-pointer)))")
        elif p.ctype in ("double", "float"):
            t = "double-float" if p.ctype == "double" else "single-float"
            call_args.append(f"(coerce {pn} '{t})")
        else:
            call_args.append(pn)

    indent = "  "
    for w in wrappers_open:
        lines.append(indent + w)
        indent += "  "

    ret_byval = is_byval_miqt_struct(fn.ret_type)
    own_return = fn.name in pkg.gogc_fns
    if ret_byval:
        cargs_str = f" {' '.join(call_args)}" if call_args else ""
        if fn.ret_type == "struct miqt_string":
            lines.append(indent + "(cffi:with-foreign-object (%out '(:struct qt6-ffi:miqt-string))")
            lines.append(indent + f"  ({ffi_fn} %out{cargs_str})")
            lines.append(indent + "  (qt6:miqt-string-ptr->lisp %out :free-data t))")
        elif fn.ret_type == "struct miqt_array":
            lines.append(indent + "(cffi:with-foreign-object (%out '(:struct qt6-ffi:miqt-array))")
            lines.append(indent + f"  ({ffi_fn} %out{cargs_str})")
            elem = fn.ret_comment[3:].strip() if (fn.ret_comment and fn.ret_comment.startswith("of ")) else ""
            if elem.startswith("struct miqt_map"):
                lines.append(indent + f"  {miqt_array_expr('%out', fn.ret_comment, class_to_pkg, cur_pkg, free_contents=True)})")
            else:
                lines.append(indent + f"  (prog1 {miqt_array_expr('%out', fn.ret_comment, class_to_pkg, cur_pkg)}")
                if fn.ret_comment and "struct miqt_string" in fn.ret_comment:
                    lines.append(indent + "    (qt6:free-miqt-string-array %out)))")
                else:
                    lines.append(indent + "    (qt6-ffi:miqt-cl-free (cffi:foreign-slot-value %out '(:struct qt6-ffi:miqt-array) 'qt6-ffi:data))))")
        else:
            lines.append(indent + "(cffi:with-foreign-object (%out '(:struct qt6-ffi:miqt-map))")
            lines.append(indent + f"  ({ffi_fn} %out{cargs_str})")
            mt = parse_map_or_tuple_comment(fn.ret_comment)
            if mt and mt[0] == "map":
                kd1 = parse_type_descriptor(mt[1], class_to_pkg, cur_pkg)
                kd2 = parse_type_descriptor(mt[2], class_to_pkg, cur_pkg)
                lines.append(indent + f"  (qt6:miqt-map->alist %out {kd1} {kd2} :free t))")
            elif mt and mt[0] == "tuple":
                kd1 = parse_type_descriptor(mt[1], class_to_pkg, cur_pkg)
                kd2 = parse_type_descriptor(mt[2], class_to_pkg, cur_pkg)
                lines.append(indent + f"  (qt6:miqt-tuple->cons %out {kd1} {kd2} :free t))")
            else:
                lines.append(indent + "  %out)")
    else:
        call_expr = f"({ffi_fn} {' '.join(call_args)})" if call_args else f"({ffi_fn})"
        if fn.ret_type == "const char*":
            lines.append(indent + f"(cffi:foreign-string-to-lisp {call_expr} :encoding :utf-8)")
        elif is_pointer_type(fn.ret_type):
            ret_bcls = pointer_base_class(fn.ret_type)
            if ret_bcls:
                own_arg = " :own t" if own_return else ""
                lines.append(indent + f"({sym_ref(ret_bcls, 'wrap-')} {call_expr}{own_arg})")
            else:
                lines.append(indent + call_expr)
        else:
            lines.append(indent + call_expr)

    if wrappers_close:
        lines.append("  " + "".join(wrappers_close) + ")")
    else:
        lines[-1] = lines[-1] + ")"


def emit_subpkg_package_and_runtime(pkg: PackageData, out_dir: str) -> None:
    pkg_file = os.path.join(out_dir, "package.lisp")
    rt_file = os.path.join(out_dir, "runtime.lisp")
    os.makedirs(out_dir, exist_ok=True)
    with open(pkg_file, "w", encoding="utf-8") as f:
        f.write("\n".join([
            ";;; Auto-generated by cl-qt6/tools/generate.py. Do not edit manually.",
            f"(defpackage #:{pkg.ffi_pkg}",
            "  (:use #:cl))",
            "",
            f"(defpackage #:{pkg.lisp_pkg}",
            f"  (:nicknames #:qt6.{pkg.name})",
            "  (:use #:cl))",
            "",
        ]))
    with open(rt_file, "w", encoding="utf-8") as f:
        f.write("\n".join([
            ";;; Auto-generated by cl-qt6/tools/generate.py. Do not edit manually.",
            f"(in-package #:{pkg.lisp_pkg})",
            "",
            f'(qt6::%load-miqt-library "{pkg.name}")',
            "",
        ]))


def load_package(name: str, src_dir: str, modules: List[str]) -> PackageData:
    all_classes: Set[str] = set()
    all_funcs: List[CFunc] = []
    all_callbacks: List[CCallback] = []
    all_consts: List[Tuple[str, str]] = []
    gogc_fns: Set[str] = set()

    for m in modules:
        hp = os.path.join(src_dir, f"gen_{m}.h")
        cp = os.path.join(src_dir, f"gen_{m}.cpp")
        gp = os.path.join(src_dir, f"gen_{m}.go")
        cls, fns = parse_header(hp, m)
        cbs, defs = parse_cpp(cp)
        all_classes.update(cls)
        all_funcs.extend(fn for fn in fns if fn.name in defs)
        all_callbacks.extend(cbs)
        consts, gcs = parse_go_metadata(gp)
        all_consts.extend(consts)
        gogc_fns.update(gcs)

    defined_classes: Set[str] = set()
    for fn in all_funcs:
        cls, meth = split_cabi_fn(fn.name)
        if cls and (meth == "delete" or meth == "virtbase" or meth.startswith("new")):
            defined_classes.add(cls)

    bases: Dict[str, List[str]] = {c: [] for c in defined_classes}
    virtreturncopy: Set[str] = set()
    for fn in all_funcs:
        if fn.name.endswith("_virtbase"):
            cls = fn.name[: -len("_virtbase")]
            if cls in bases:
                bases[cls] = [p.name[len("outptr_") :] for p in fn.params[1:] if p.name.startswith("outptr_")]
        elif "_virtualreturncopy_" in fn.name:
            virtreturncopy.add(fn.name)

    pkg_config, cxxflags = parse_cflags_go(os.path.join(src_dir, "cflags.go"))
    lisp_pkg = "qt6" if name == "qt6" else f"qt6-{name}"
    ffi_pkg = "qt6-ffi" if name == "qt6" else f"qt6-{name}-ffi"
    src_rel = "qt6" if name == "qt6" else f"qt6/{name}"
    return PackageData(
        name=name,
        lisp_pkg=lisp_pkg,
        ffi_pkg=ffi_pkg,
        src_rel=src_rel,
        pkg_config=pkg_config,
        cxxflags=cxxflags,
        modules=modules,
        classes=defined_classes,
        funcs=all_funcs,
        callbacks=all_callbacks,
        consts=all_consts,
        gogc_fns=gogc_fns,
        bases=bases,
        virtreturncopy=virtreturncopy,
        deps=[],
    )


def emit_asdf_system(
    root_pkg: PackageData,
    root_ffi_files: List[str],
    root_cls_files: List[str],
    subpkgs: List[PackageData],
    subpkg_files: Dict[str, Tuple[List[str], List[str]]],
    out_path: str,
) -> None:
    def comp_list(files: List[str]) -> str:
        return "\n      ".join(f'(:file "{os.path.splitext(f)[0]}")' for f in files)

    lines = [
        ";;; Auto-generated by cl-qt6/tools/generate.py. Do not edit manually.",
        '(asdf:defsystem #:cl-qt6',
        '  :description "Common Lisp (CFFI + CLOS) bindings for Qt6 via miqt CABI"',
        '  :author "miqt Common Lisp bindings"',
        '  :license "MIT"',
        '  :version "0.1.0"',
        '  :depends-on (#:cl-qt6/native #:cffi #:bordeaux-threads #:trivial-garbage #:uiop)',
        '  :serial t',
        '  :components',
        '  ((:module "src"',
        '    :serial t',
        '    :components',
        '    ((:file "package")',
        '     (:file "runtime")',
        '     (:module "generated"',
        '      :serial t',
        '      :components',
        '      (' + comp_list(root_ffi_files),
        '      (:file "enums")',
        '      ' + comp_list(root_cls_files) + '))))))',
        "",
        '(asdf:defsystem #:cl-qt6/native',
        '  :description "Native library locations shared by cl-qt6 and its builder"',
        '  :depends-on (#:uiop)',
        '  :components ((:static-file "native/miqt-revision")',
        '               (:static-file "native/targets.sexp")',
        '               (:file "native/paths")))',
        "",
        '(asdf:defsystem #:cl-qt6/build',
        '  :description "Build the native cl-qt6 libraries from pinned MIQT sources"',
        '  :depends-on (#:cl-qt6/native)',
        '  :components ((:file "native/build")))',
        "",
    ]

    for sp in subpkgs:
        ffi_fs, cls_fs = subpkg_files[sp.name]
        deps = ["#:cl-qt6"] + [f"#:cl-qt6/{d}" for d in sp.deps]
        lines.extend([
            f'(asdf:defsystem #:cl-qt6/{sp.name}',
            f'  :description "Common Lisp Qt6 {sp.name} bindings via miqt CABI"',
            f'  :depends-on ({" ".join(deps)})',
            '  :serial t',
            '  :components',
            f'  ((:module "src/subpkgs/{sp.name}"',
            '    :serial t',
            '    :components',
            '    ((:file "package")',
            '     (:file "runtime")',
            '     ' + comp_list(ffi_fs),
            '     (:file "enums")',
            '     ' + comp_list(cls_fs) + '))))',
            "",
        ])

    if any(sp.name == "qml" for sp in subpkgs):
        lines.extend([
            '(asdf:defsystem #:cl-qt6/quick',
            '  :description "Build desktop applications with Qt Quick and Lisp callbacks"',
            '  :depends-on (#:cl-qt6/qml)',
            '  :components ((:file "src/quick"))',
            '  :in-order-to ((asdf:test-op (asdf:test-op "cl-qt6/quick/tests"))))',
            "",
            '(asdf:defsystem #:cl-qt6/quick/tests',
            '  :depends-on (#:cl-qt6/quick)',
            '  :components ((:file "tests/quick"))',
            '  :perform (asdf:test-op (operation system)',
            '             (uiop:symbol-call :cl-qt6.quick-tests :run-tests)))',
            "",
        ])

    if subpkgs:
        all_deps = ["#:cl-qt6"] + [f"#:cl-qt6/{sp.name}" for sp in subpkgs]
        lines.extend([
            '(asdf:defsystem #:cl-qt6/all',
            '  :description "Umbrella ASDF system loading cl-qt6 and all Qt6 subpackages"',
            f'  :depends-on ({" ".join(all_deps)}))',
            "",
        ])

    with open(out_path, "w", encoding="utf-8") as f:
        f.write("\n".join(lines))


def emit_build_mk(root_pkg: PackageData, subpkgs: List[PackageData], out_dir: str) -> None:
    lines = ["# Auto-generated by cl-qt6/tools/generate.py"]
    lines.append("MIQT_CPP_SRCS := \\")
    for m in root_pkg.modules:
        lines.append(f"  ../qt6/gen_{m}.cpp \\")
    lines.append("  ../qt6/mainthread/mainthread.cpp \\")
    lines.append("  csrc/cl_callbacks.cpp \\")
    lines.append("  csrc/cl_wrappers.cpp")
    lines.append("")

    sub_targets = []
    for sp in subpkgs:
        t = f"lib/libmiqt_qt6_{sp.name}.so"
        sub_targets.append(t)
        varname = f"SUBPKG_{sp.name.upper()}_SRCS"
        objvar = f"SUBPKG_{sp.name.upper()}_OBJS"
        lines.append(f"{varname} := \\")
        for m in sp.modules:
            lines.append(f"  ../qt6/{sp.name}/gen_{m}.cpp \\")
        lines.append(f"  csrc/subpkgs/{sp.name}/cl_callbacks.cpp \\")
        lines.append(f"  csrc/subpkgs/{sp.name}/cl_wrappers.cpp")
        lines.append(f"{objvar} := $(patsubst %.cpp,build/subpkgs/{sp.name}/%.o,$(subst ../,up/, $({varname})))")
        lines.append(f"SUBPKG_{sp.name.upper()}_CFLAGS := {sp.cxxflags} -O2 -fPIC -Wall -Wno-deprecated-declarations $(shell pkg-config --cflags {sp.pkg_config})")
        lines.append(f"SUBPKG_{sp.name.upper()}_LIBS := $(shell pkg-config --libs {sp.pkg_config})")
        lines.append(f"build/subpkgs/{sp.name}/up/%.o: ../%.cpp")
        lines.append("\t@mkdir -p $(dir $@)")
        lines.append(f"\t$(CXX) $(SUBPKG_{sp.name.upper()}_CFLAGS) -I. -I.. -c $< -o $@")
        lines.append(f"build/subpkgs/{sp.name}/%.o: %.cpp")
        lines.append("\t@mkdir -p $(dir $@)")
        lines.append(f"\t$(CXX) $(SUBPKG_{sp.name.upper()}_CFLAGS) -I. -I.. -c $< -o $@")
        lines.append(f"{t}: $({objvar})")
        lines.append("\t@mkdir -p $(dir $@)")
        lines.append(f"\t$(CXX) -shared -o $@ $({objvar}) $(SUBPKG_{sp.name.upper()}_LIBS)")
        lines.append("")

    lines.append("SUBPKG_LIBS := " + " ".join(sub_targets))
    with open(os.path.join(out_dir, "csrc", "sources.mk"), "w", encoding="utf-8") as f:
        f.write("\n".join(lines) + "\n")


def emit_native_targets(
    root_pkg: PackageData, subpkgs: List[PackageData], profile: str, out_dir: str
) -> None:
    def lisp_strings(items: List[str]) -> str:
        quoted = ['"' + item.replace("\\", "\\\\").replace('"', '\\"') + '"' for item in items]
        return "(" + " ".join(quoted) + ")"

    lines = [
        ";; Auto-generated by cl-qt6/tools/generate.py.",
        f'(:profile "{profile}"',
        " :targets",
        " (",
    ]
    for target, pkg in [("base", root_pkg)] + [(sp.name, sp) for sp in subpkgs]:
        lines.append(f'  ("{target}" :qt-packages {lisp_strings(shlex.split(pkg.pkg_config))}')
        lines.append(f"   :cxx-flags {lisp_strings(shlex.split(pkg.cxxflags))}")
        if target == "base" and profile == "core":
            lines.append(f"   :modules {lisp_strings(pkg.modules)}")
        lines[-1] += ")"
    lines.append(" ))")

    native_dir = os.path.join(out_dir, "native")
    os.makedirs(native_dir, exist_ok=True)
    with open(os.path.join(native_dir, "targets.sexp"), "w", encoding="utf-8") as f:
        f.write("\n".join(lines) + "\n")


def main() -> None:
    ap = argparse.ArgumentParser()
    ap.add_argument("--profile", choices=["core", "full"], default="full")
    ap.add_argument("--no-subpackages", action="store_true")
    ap.add_argument("--qt6-dir", default="../qt6")
    ap.add_argument("--out-dir", default=".")
    args = ap.parse_args()

    if args.profile == "core":
        root_modules = list(CORE_MODULES)
    else:
        root_modules = sorted(
            os.path.basename(p)[len("gen_") : -len(".h")]
            for p in glob.glob(os.path.join(args.qt6_dir, "gen_*.h"))
        )

    root_pkg = load_package("qt6", args.qt6_dir, root_modules)

    subpkgs: List[PackageData] = []
    if not args.no_subpackages:
        for d in sorted(glob.glob(os.path.join(args.qt6_dir, "*"))):
            if not os.path.isdir(d):
                continue
            sname = os.path.basename(d)
            if sname == "mainthread":
                continue
            mods = sorted(
                os.path.basename(p)[len("gen_") : -len(".h")]
                for p in glob.glob(os.path.join(d, "gen_*.h"))
            )
            if mods:
                subpkgs.append(load_package(sname, d, mods))

    all_pkgs: Dict[str, PackageData] = {"qt6": root_pkg}
    for sp in subpkgs:
        all_pkgs[sp.lisp_pkg] = sp

    class_to_pkg: Dict[str, str] = {}
    all_bases: Dict[str, List[str]] = {}
    for p in all_pkgs.values():
        for c in p.classes:
            class_to_pkg[c] = p.lisp_pkg
        all_bases.update(p.bases)

    # Detect cross-subpackage ASDF dependencies
    for sp in subpkgs:
        dep_set: Set[str] = set()
        for fn in sp.funcs:
            types_to_check = [fn.ret_type] + [p.ctype for p in fn.params]
            for ct in types_to_check:
                if ct.endswith("*"):
                    b = ct[:-1].strip()
                    if b.startswith("const "):
                        b = b[6:].strip()
                    owner = class_to_pkg.get(b)
                    if owner and owner not in ("qt6", sp.lisp_pkg):
                        dep_set.add(all_pkgs[owner].name)
        for b_list in sp.bases.values():
            for b in b_list:
                owner = class_to_pkg.get(b)
                if owner and owner not in ("qt6", sp.lisp_pkg):
                    dep_set.add(all_pkgs[owner].name)
        sp.deps = sorted(dep_set)

    # Clean old generated Lisp files so profile switching doesn't leave stale chunks
    gen_dir = os.path.join(args.out_dir, "src", "generated")
    os.makedirs(gen_dir, exist_ok=True)
    for old in glob.glob(os.path.join(gen_dir, "*.lisp")):
        os.remove(old)

    # Root qt6 emission
    emit_cl_callbacks(root_pkg.callbacks, os.path.join(args.out_dir, "csrc", "cl_callbacks.cpp"), True, "../..")
    emit_cl_wrappers(
        root_pkg.funcs,
        [f"qt6/gen_{m}.h" for m in root_pkg.modules],
        os.path.join(args.out_dir, "csrc", "cl_wrappers.cpp"),
        True,
        "../..",
        "miqt_cl_",
    )
    root_ffi_files = emit_ffi_chunks(root_pkg, gen_dir)
    emit_enums_lisp(root_pkg, os.path.join(gen_dir, "enums.lisp"))
    root_cls_files = emit_package_lisp_files(root_pkg, all_pkgs, class_to_pkg, all_bases, gen_dir)

    # Subpackages emission
    subpkg_files: Dict[str, Tuple[List[str], List[str]]] = {}
    for sp in subpkgs:
        csrc_dir = os.path.join(args.out_dir, "csrc", "subpkgs", sp.name)
        lisp_dir = os.path.join(args.out_dir, "src", "subpkgs", sp.name)
        emit_cl_callbacks(sp.callbacks, os.path.join(csrc_dir, "cl_callbacks.cpp"), False, "../../../..")
        emit_cl_wrappers(
            sp.funcs,
            [f"qt6/{sp.name}/gen_{m}.h" for m in sp.modules],
            os.path.join(csrc_dir, "cl_wrappers.cpp"),
            False,
            "../../../..",
            f"miqt_cl_{sp.name}_",
        )
        emit_subpkg_package_and_runtime(sp, lisp_dir)
        s_ffi = emit_ffi_chunks(sp, lisp_dir)
        emit_enums_lisp(sp, os.path.join(lisp_dir, "enums.lisp"))
        s_cls = emit_package_lisp_files(sp, all_pkgs, class_to_pkg, all_bases, lisp_dir)
        subpkg_files[sp.name] = (s_ffi, s_cls)

    emit_build_mk(root_pkg, subpkgs, args.out_dir)
    emit_native_targets(root_pkg, subpkgs, args.profile, args.out_dir)
    emit_asdf_system(root_pkg, root_ffi_files, root_cls_files, subpkgs, subpkg_files, os.path.join(args.out_dir, "cl-qt6.asd"))

    total_mods = len(root_pkg.modules) + sum(len(s.modules) for s in subpkgs)
    total_cls = len(root_pkg.classes) + sum(len(s.classes) for s in subpkgs)
    total_fns = len(root_pkg.funcs) + sum(len(s.funcs) for s in subpkgs)
    total_cbs = len(root_pkg.callbacks) + sum(len(s.callbacks) for s in subpkgs)
    total_consts = len(root_pkg.consts) + sum(len(s.consts) for s in subpkgs)
    print(
        f"Generated ({args.profile}, {len(subpkgs)} subpackages): "
        f"{total_mods} modules, {total_cls} classes, {total_fns} functions, "
        f"{total_cbs} callbacks, {total_consts} enum constants"
    )


if __name__ == "__main__":
    main()
