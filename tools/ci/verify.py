#!/usr/bin/env python3
"""SpatialRecon 工程契约校验.

在没有任何鸿蒙 SDK 的 GitHub 托管 runner（ubuntu-latest）上，对仓库做静态一致性
校验。目标是拦住"能本地打开 DevEco、但一提交就坏"的那类问题：

  * 资源引用断链（$media/$string/$color/$profile 指向不存在的条目）
  * 页面注册与路由目标不一致（@Entry 页没进 main_pages.json）
  * 原生桥契约漂移（napi 导出 / Index.d.ts / ArkTS 封装三者对不上）
  * 清单一致性（bundleName、版本号、权限、后台模式、ABI）
  * AppStorage 键未声明就被 @StorageLink 绑定
  * 相对 import 指向不存在的文件
  * 行尾/编码/大文件/构建产物/密钥误入库
  * workflow 引用了不存在的脚本

设计原则：零依赖（仅标准库）、零误报优先、失败要说清"哪个文件哪一行该改什么"。

用法:
    python3 tools/ci/verify.py                 # 在仓库根执行
    python3 tools/ci/verify.py --root . --report report.md
    python3 tools/ci/verify.py --github-annotations   # PR 内联注解
    python3 tools/ci/verify.py --strict        # 警告也算失败
退出码: 0 通过（可含警告） / 1 有错误 / 2 运行异常
"""

from __future__ import annotations

import argparse
import json
import os
import re
import subprocess
import sys
from dataclasses import dataclass, field
from typing import Dict, Iterable, List, Optional, Sequence, Tuple

# --------------------------------------------------------------------------- #
# 基础设施
# --------------------------------------------------------------------------- #

ERROR = "error"
WARN = "warn"

TEXT_EXT = {
    ".ets", ".ts", ".js", ".mjs", ".cjs", ".json", ".json5", ".cpp", ".cc", ".c",
    ".h", ".hpp", ".md", ".txt", ".yml", ".yaml", ".cmake", ".sh", ".py", ".gitignore",
}
BINARY_EXT = {
    ".png", ".jpg", ".jpeg", ".webp", ".gif", ".svgz", ".hap", ".hsp", ".har", ".so",
    ".abc", ".dll", ".exe", ".zip", ".jar", ".ttf", ".otf", ".mp4", ".ply",
}
SKIP_DIRS = {
    ".git", ".hvigor", ".idea", "node_modules", "oh_modules", "build", ".cxx",
    "dist", "__pycache__", ".pytest_cache", ".vscode",
}

# 允许存在的二进制资源（仓库里只应该放设计稿导出的图标）
ALLOWED_BINARY = re.compile(r"^entry/src/main/resources/.+\.(png|jpg|webp)$|^AppScope/resources/.+\.(png|jpg|webp)$")

RES_TYPES = ("string", "color", "media", "profile", "float", "plural", "integer", "boolean")


@dataclass
class Finding:
    level: str
    code: str
    message: str
    file: str = ""
    line: int = 0
    hint: str = ""


@dataclass
class Ctx:
    root: str
    files: List[str] = field(default_factory=list)  # 仓库相对路径，posix 分隔
    findings: List[Finding] = field(default_factory=list)
    checks: List[Tuple[str, int]] = field(default_factory=list)  # (名称, 问题数)
    cache: Dict[str, str] = field(default_factory=dict)
    eol: Dict[str, Tuple[str, str]] = field(default_factory=dict)  # rel -> (index_eol, worktree_eol)

    def add(self, level: str, code: str, message: str, file: str = "", line: int = 0, hint: str = "") -> None:
        self.findings.append(Finding(level, code, message, file, line, hint))

    def err(self, code: str, message: str, file: str = "", line: int = 0, hint: str = "") -> None:
        self.add(ERROR, code, message, file, line, hint)

    def warn(self, code: str, message: str, file: str = "", line: int = 0, hint: str = "") -> None:
        self.add(WARN, code, message, file, line, hint)

    def read(self, rel: str) -> str:
        if rel not in self.cache:
            path = os.path.join(self.root, rel)
            try:
                with open(path, "r", encoding="utf-8", errors="replace", newline="") as fh:
                    self.cache[rel] = fh.read()
            except OSError as exc:  # pragma: no cover
                self.cache[rel] = ""
                self.err("IO001", f"无法读取文件: {exc}", rel)
        return self.cache[rel]

    def find(self, pattern: str, exts: Sequence[str] = None) -> List[str]:
        out = []
        for rel in self.files:
            if exts and not rel.endswith(tuple(exts)):
                continue
            if re.search(pattern, self.read(rel), re.MULTILINE):
                out.append(rel)
        return out


def load_file_list(root: str) -> List[str]:
    """优先用 git ls-files（CI 与本地表现一致），否则退化为目录遍历。"""
    try:
        raw = subprocess.run(
            ["git", "-C", root, "ls-files", "-z"],
            capture_output=True, check=True, timeout=60,
        ).stdout
        files = [p.decode("utf-8", "replace") for p in raw.split(b"\0") if p]
        if files:
            return sorted(f.replace("\\", "/") for f in files)
    except (OSError, subprocess.SubprocessError):
        pass
    collected = []
    for base, dirs, names in os.walk(root):
        dirs[:] = [d for d in dirs if d not in SKIP_DIRS]
        for name in names:
            rel = os.path.relpath(os.path.join(base, name), root).replace("\\", "/")
            collected.append(rel)
    return sorted(collected)


def load_eol_map(root: str) -> Dict[str, Tuple[str, str]]:
    """git ls-files --eol：能看到"已提交进索引的 CRLF"，比只看工作区可靠。"""
    try:
        raw = subprocess.run(["git", "-C", root, "ls-files", "--eol", "-z"],
                             capture_output=True, check=True, timeout=60).stdout
    except (OSError, subprocess.SubprocessError):
        return {}
    out: Dict[str, Tuple[str, str]] = {}
    for rec in raw.split(b"\0"):
        if not rec:
            continue
        line = rec.decode("utf-8", "replace")
        if "\t" not in line:
            continue
        left, path = line.split("\t", 1)
        parts = left.split()
        if len(parts) < 2:
            continue
        i_eol = parts[0].split("/", 1)[-1]
        w_eol = parts[1].split("/", 1)[-1]
        out[path] = (i_eol, w_eol)
    return out


def iter_lines(text: str) -> Iterable[Tuple[int, str]]:
    for i, line in enumerate(text.splitlines(), 1):
        yield i, line


def line_of(text: str, needle: str) -> int:
    idx = text.find(needle)
    if idx < 0:
        return 0
    return text.count("\n", 0, idx) + 1


# --------------------------------------------------------------------------- #
# 1. 文本规范：UTF-8、LF、BOM、结尾换行
# --------------------------------------------------------------------------- #

def check_text(ctx: Ctx) -> None:
    problems = 0
    for rel in ctx.files:
        ext = os.path.splitext(rel)[1].lower()
        name = os.path.basename(rel)
        if ext in BINARY_EXT:
            continue
        if ext not in TEXT_EXT and name not in (".gitignore", ".gitattributes", "CMakeLists.txt"):
            continue
        raw = open(os.path.join(ctx.root, rel), "rb").read()
        if raw.startswith(b"\xef\xbb\xbf"):
            ctx.err("TXT001", "文件带 UTF-8 BOM，鸿蒙编译链与 git 都会把它当正文", rel, 1,
                    "用 UTF-8 无 BOM 保存")
            problems += 1
        eol = ctx.eol.get(rel)
        crlf = False
        if eol is not None:
            crlf = "crlf" in eol[0] or "crlf" in eol[1]
        else:
            crlf = b"\r\n" in raw
        if crlf:
            ctx.err("TXT002", "文件是 CRLF 行尾（仓库统一 LF），会导致整文件假 diff",
                    rel, 1, "按 .gitattributes 处理：git add --renormalize . 后重新提交")
            problems += 1
        if raw and not raw.endswith(b"\n"):
            if ext not in (".json", ".json5"):
                ctx.warn("TXT003", "文件结尾缺少换行符", rel, raw.count(b"\n") + 1)
        try:
            raw.decode("utf-8")
        except UnicodeDecodeError:
            ctx.err("TXT004", "文件不是合法 UTF-8", rel, 1)
            problems += 1
    ctx.checks.append(("文本规范（UTF-8/LF/结尾换行）", problems))


# --------------------------------------------------------------------------- #
# 2. JSON / JSON5 可解析
# --------------------------------------------------------------------------- #

def strip_json5(text: str) -> str:
    """去掉 // 与 /* */ 注释和尾逗号，保留字符串内容。"""
    out = []
    i, n = 0, len(text)
    in_str = None
    while i < n:
        ch = text[i]
        if in_str:
            out.append(ch)
            if ch == "\\" and i + 1 < n:
                out.append(text[i + 1])
                i += 2
                continue
            if ch == in_str:
                in_str = None
            i += 1
            continue
        if ch in ("'", '"'):
            in_str = ch
            out.append(ch)
            i += 1
            continue
        if ch == "/" and i + 1 < n and text[i + 1] == "/":
            while i < n and text[i] != "\n":
                i += 1
            continue
        if ch == "/" and i + 1 < n and text[i + 1] == "*":
            i += 2
            while i + 1 < n and not (text[i] == "*" and text[i + 1] == "/"):
                i += 1
            i += 2
            continue
        out.append(ch)
        i += 1
    return "".join(out)


def relax_trailing_commas(text: str) -> str:
    return re.sub(r",(\s*[}\]])", r"\1", text)


def check_json(ctx: Ctx) -> None:
    problems = 0
    for rel in ctx.files:
        ext = os.path.splitext(rel)[1].lower()
        if ext not in (".json", ".json5"):
            continue
        text = ctx.read(rel)
        candidate = text
        if ext == ".json5":
            candidate = relax_trailing_commas(strip_json5(text))
        try:
            json.loads(candidate)
        except json.JSONDecodeError as exc:
            ctx.err("JSON001", f"解析失败: {exc.msg}（第 {exc.lineno} 行第 {exc.colno} 列）", rel, exc.lineno)
            problems += 1
    ctx.checks.append(("JSON/JSON5 可解析", problems))


# --------------------------------------------------------------------------- #
# 3. 资源引用完整性
# --------------------------------------------------------------------------- #

def collect_resources(ctx: Ctx, prefix: str) -> Dict[str, set]:
    """prefix 形如 'entry/src/main/resources' 或 'AppScope/resources'。"""
    table: Dict[str, set] = {t: set() for t in RES_TYPES}
    root = os.path.join(ctx.root, prefix)
    if not os.path.isdir(root):
        return table
    for base, dirs, names in os.walk(root):
        kind = os.path.basename(base)
        for name in names:
            if kind in ("media", "profile", "rawfile"):
                table.setdefault(kind, set()).add(name)
                table[kind].add(os.path.splitext(name)[0])
                continue
            if not name.endswith(".json"):
                continue
            try:
                with open(os.path.join(base, name), encoding="utf-8") as fh:
                    data = json.loads(relax_trailing_commas(strip_json5(fh.read())))
            except (OSError, json.JSONDecodeError):
                continue
            if not isinstance(data, dict):
                continue
            for key, arr in data.items():
                if key in RES_TYPES and isinstance(arr, list):
                    for entry in arr:
                        if isinstance(entry, dict) and "name" in entry:
                            table[key].add(entry["name"])
    return table


def check_resources(ctx: Ctx) -> None:
    mod = collect_resources(ctx, "entry/src/main/resources")
    app = collect_resources(ctx, "AppScope/resources")
    problems = 0

    def resolve(rtype: str, name: str) -> bool:
        return name in mod.get(rtype, set()) or name in app.get(rtype, set())

    # $type:name —— 出现在 module.json5 / app.json5
    colon_ref = re.compile(r"\$(" + "|".join(RES_TYPES) + r"):([A-Za-z0-9_.]+)")
    # $r('app.type.name') / $r('sys....') —— 出现在 .ets
    r_ref = re.compile(r"\$r\(\s*'([a-zA-Z0-9_.]+)'\s*\)")

    for rel in ctx.files:
        if not rel.endswith((".ets", ".json", ".json5")):
            continue
        text = ctx.read(rel)
        for m in colon_ref.finditer(text):
            rtype, name = m.group(1), m.group(2)
            if rtype in ("profile",):  # $profile:main_pages → main_pages.json
                if not resolve("profile", name):
                    ctx.err("RES001", f"资源引用断链：$profile:{name} 在 resources/**/profile 下不存在",
                            rel, line_of(text, m.group(0)), f"补 entry/src/main/resources/base/profile/{name}.json")
                    problems += 1
                continue
            if name.startswith("sys."):
                continue
            if not resolve(rtype, name):
                ctx.err("RES002", f"资源引用断链：${rtype}:{name} 未在 entry/src/main/resources 或 AppScope/resources 中定义",
                        rel, line_of(text, m.group(0)), f"补 {rtype} 资源或在清单里改用已存在的名字")
                problems += 1
        for m in r_ref.finditer(text):
            ref = m.group(1)
            if ref.startswith("sys."):
                continue
            parts = ref.split(".")
            if len(parts) < 2:
                continue
            if parts[0] == "app":
                parts = parts[1:]
            rtype, name = parts[0], ".".join(parts[1:])
            if rtype not in RES_TYPES:
                continue
            if not resolve(rtype, name):
                ctx.err("RES003", f"资源引用断链：$r('{ref}') 未找到",
                        rel, line_of(text, m.group(0)), f"补 {rtype}/{name} 资源")
                problems += 1
    # 反向：media 里放了东西但没被引用（只提示）
    for name in sorted(mod.get("media", set())):
        if not name.endswith((".png", ".jpg", ".webp", ".svg")):
            continue
        stem = os.path.splitext(name)[0]
        used = any(stem in ctx.read(r) for r in ctx.files if r.endswith((".ets", ".json", ".json5")))
        if not used:
            ctx.warn("RES010", f"模块 media/{name} 没有被任何清单或代码引用", "", 0)
            problems += 0
    ctx.checks.append(("资源引用完整性", problems))


# --------------------------------------------------------------------------- #
# 4. 页面注册与路由
# --------------------------------------------------------------------------- #

def check_pages(ctx: Ctx) -> None:
    problems = 0
    pages_dir = "entry/src/main/ets/pages"
    entry_pages = []
    for rel in ctx.files:
        if rel.startswith(pages_dir) and rel.endswith(".ets"):
            if re.search(r"^\s*@Entry\b", ctx.read(rel), re.MULTILINE):
                entry_pages.append(os.path.splitext(os.path.basename(rel))[0])

    profile_rel = "entry/src/main/resources/base/profile/main_pages.json"
    declared: List[str] = []
    if profile_rel in ctx.files:
        try:
            declared = json.loads(ctx.read(profile_rel)).get("src", [])
        except json.JSONDecodeError:
            pass  # JSON 检查已报过
    declared_names = {p.split("/")[-1] for p in declared}

    for name in entry_pages:
        if name not in declared_names:
            ctx.err("PAGE001", f"页面 {name} 带 @Entry 但没注册到 main_pages.json",
                    profile_rel, 1, f'在 src 数组里加上 "pages/{name}"')
            problems += 1
    for entry in declared:
        path = f"entry/src/main/ets/{entry}.ets"
        if path not in ctx.files:
            ctx.err("PAGE002", f"main_pages.json 注册了 {entry}，但 {path} 不存在", profile_rel, 1)
            problems += 1

    for rel in ctx.files:
        if not rel.endswith(".ets"):
            continue
        text = ctx.read(rel)
        for m in re.finditer(r"""url:\s*['"](pages/[A-Za-z0-9_]+)['"]""", text):
            target = m.group(1)
            if target not in declared:
                ctx.err("PAGE003", f"路由目标 {target} 未在 main_pages.json 注册（运行时会跳转失败）",
                        rel, line_of(text, m.group(0)), f'在 main_pages.json 的 src 中加入 "{target}"')
                problems += 1
    ctx.checks.append(("页面注册与路由目标", problems))


# --------------------------------------------------------------------------- #
# 5. 原生桥三方契约：cpp 导出 / Index.d.ts / ArkTS 封装
# --------------------------------------------------------------------------- #

def check_native(ctx: Ctx) -> None:
    problems = 0
    cpp_rel = "entry/src/main/cpp/napi_init.cpp"
    dts_rel = "entry/src/main/cpp/types/librecon/Index.d.ts"
    cmake_rel = "entry/src/main/cpp/CMakeLists.txt"
    if cpp_rel not in ctx.files or dts_rel not in ctx.files:
        ctx.err("NAPI001", f"缺少原生桥文件（{cpp_rel} 或 {dts_rel}）")
        ctx.checks.append(("原生桥契约", 1))
        return

    cpp = ctx.read(cpp_rel)
    dts = ctx.read(dts_rel)

    exported = set(re.findall(r'\{"([A-Za-z_][A-Za-z0-9_]*)",\s*nullptr\s*,', cpp))
    declared = set(re.findall(r"export\s+const\s+([A-Za-z_][A-Za-z0-9_]*)\s*:", dts))

    for name in sorted(exported - declared):
        ctx.err("NAPI002", f"原生导出了 {name}()，但 Index.d.ts 没有声明",
                dts_rel, 1, f"补 `export const {name}: (...) => ...;`")
        problems += 1
    for name in sorted(declared - exported):
        ctx.err("NAPI003", f"Index.d.ts 声明了 {name}，但 napi_init.cpp 的 desc[] 没有导出",
                cpp_rel, 1, "检查 Init() 的 napi_property_descriptor 是否漏了注册")
        problems += 1

    # ArkTS 侧调用的 recon.xxx 必须在 d.ts 里
    for rel in ctx.files:
        if not rel.endswith(".ets"):
            continue
        text = ctx.read(rel)
        for m in re.finditer(r"\brecon\.([A-Za-z_][A-Za-z0-9_]*)\s*\(", text):
            fn = m.group(1)
            if fn not in declared:
                ctx.err("NAPI004", f"ArkTS 调用了 recon.{fn}()，但 Index.d.ts 未声明（编译期即报错）",
                        rel, line_of(text, m.group(0)), f"在 Index.d.ts 补 {fn} 的声明")
                problems += 1

    # XComponent 的 libraryname 必须等于 CMake 的 add_library 名
    cmake = ctx.read(cmake_rel) if cmake_rel in ctx.files else ""
    lib_match = re.search(r"add_library\(\s*([A-Za-z0-9_]+)", cmake)
    lib_name = lib_match.group(1) if lib_match else ""
    for rel in ctx.files:
        if not rel.endswith(".ets"):
            continue
        text = ctx.read(rel)
        for m in re.finditer(r"libraryname:\s*'([A-Za-z0-9_]+)'", text):
            if lib_name and m.group(1) != lib_name:
                ctx.err("NAPI005", f"XComponent libraryname='{m.group(1)}' 与 CMake add_library({lib_name}) 不一致，"
                                   f"运行时会加载不到 .so", rel, line_of(text, m.group(0)))
                problems += 1

    # 用到的 HMS API 族必须链接了对应 NDK 库
    required = [
        (r"HMS_SpatialRecon_", "libspatial_recon_ndk.z.so"),
        (r"HMS_AREngine_", "libarengine_ndk.z.so"),
        (r"OH_LOG_\w+", "libhilog_ndk.z.so"),
        (r"\bnapi_\w+\(", "libace_napi.z.so"),
        (r"OH_NativeXComponent_\w+", "libace_ndk.z.so"),
        (r"\bgl[A-Z]\w+\(", "GLESv3"),
        (r"\begl[A-Z]\w+\(", "EGL"),
    ]
    link_block = ""
    if cmake:
        m = re.search(r"target_link_libraries\([^)]*\)", cmake, re.DOTALL)
        link_block = m.group(0) if m else ""
    for api_pat, lib in required:
        if re.search(api_pat, cpp) and lib not in link_block:
            ctx.err("NAPI006", f"napi_init.cpp 用到了 {api_pat} 系列 API，但 CMakeLists 没链接 {lib}",
                    cmake_rel, 1, f"在 target_link_libraries 里加 {lib}")
            problems += 1

    # 头文件目录：include "spatial/..." 需要能被找到
    for inc in sorted(set(re.findall(r'#include\s+"([^"]+)"', cpp))):
        if inc.startswith(("spatial/", "ar/", "napi/")):
            continue  # 来自 SDK sysroot
        if not os.path.exists(os.path.join(ctx.root, "entry/src/main/cpp", inc)):
            ctx.err("NAPI007", f'#include "{inc}" 在 entry/src/main/cpp 下找不到', cpp_rel, 1)
            problems += 1

    ctx.checks.append(("原生桥三方契约（cpp/d.ts/ArkTS/CMake）", problems))


# --------------------------------------------------------------------------- #
# 6. 清单一致性（app.json5 / module.json5 / build-profile / 代码硬编码）
# --------------------------------------------------------------------------- #

def read_json5(ctx: Ctx, rel: str) -> dict:
    if rel not in ctx.files:
        return {}
    try:
        return json.loads(relax_trailing_commas(strip_json5(ctx.read(rel))))
    except json.JSONDecodeError:
        return {}


def check_manifest(ctx: Ctx) -> None:
    problems = 0
    app_rel = "AppScope/app.json5"
    mod_rel = "entry/src/main/module.json5"
    bp_rel = "build-profile.json5"
    ep_rel = "entry/build-profile.json5"

    app = read_json5(ctx, app_rel).get("app", {})
    module = read_json5(ctx, mod_rel).get("module", {})
    bp = read_json5(ctx, bp_rel)
    ep = read_json5(ctx, ep_rel)

    bundle = app.get("bundleName", "")
    if not bundle:
        ctx.err("MAN001", "AppScope/app.json5 缺少 bundleName", app_rel, 1)
        problems += 1

    # 代码里硬编码的 bundleName（BackgroundRunService 的 Want）必须与清单一致
    for rel in ctx.files:
        if not rel.endswith(".ets"):
            continue
        text = ctx.read(rel)
        for m in re.finditer(r"bundleName:\s*'([A-Za-z0-9_.]+)'", text):
            if bundle and m.group(1) != bundle:
                ctx.err("MAN002", f"代码硬编码 bundleName='{m.group(1)}' 与 app.json5 的 '{bundle}' 不一致"
                                   f"（后台任务通知点不回来）", rel, line_of(text, m.group(0)))
                problems += 1

    # 版本号：app.json5 versionName vs MineView 展示的版本
    version = app.get("versionName", "")
    for rel in ctx.files:
        if not rel.endswith(".ets"):
            continue
        text = ctx.read(rel)
        for m in re.finditer(r"InfoRow\(\s*'版本'\s*,\s*'([0-9.]+)'\s*\)", text):
            if version and m.group(1) != version:
                ctx.err("MAN003", f"「我的」页显示版本 {m.group(1)}，与 app.json5 的 {version} 不一致",
                        rel, line_of(text, m.group(0)))
                problems += 1

    # srcEntry 文件必须存在
    for ability in module.get("abilities", []):
        src = ability.get("srcEntry", "")
        if src:
            rel = "entry/src/main/" + src.lstrip("./")
            rel = rel.replace("//", "/")
            if rel not in ctx.files:
                ctx.err("MAN004", f"ability {ability.get('name')} 的 srcEntry {src} 不存在", mod_rel, 1)
                problems += 1
        if ability.get("name") != module.get("mainElement"):
            ctx.warn("MAN005", f"ability {ability.get('name')} 不是 mainElement({module.get('mainElement')})",
                     mod_rel, 1)

    # 页面 profile 必须存在
    pages_ref = module.get("pages", "")
    if pages_ref.startswith("$profile:"):
        prof = pages_ref.split(":", 1)[1]
        if f"entry/src/main/resources/base/profile/{prof}.json" not in ctx.files:
            ctx.err("MAN006", f"module.json5 的 pages 指向 $profile:{prof}，但对应 json 不存在", mod_rel, 1)
            problems += 1

    # 模块名三方一致：module.json5 name / build-profile modules / entry/oh-package.json5
    mod_name = module.get("name", "")
    names = [m.get("name") for m in bp.get("modules", []) if isinstance(m, dict)]
    entry_pkg = read_json5(ctx, "entry/oh-package.json5")
    if mod_name and names and mod_name not in names:
        ctx.err("MAN007", f"module.json5 name='{mod_name}' 不在 build-profile.json5 的 modules {names} 中",
                bp_rel, 1)
        problems += 1
    if mod_name and entry_pkg.get("name") and entry_pkg.get("name") != mod_name:
        ctx.err("MAN008", f"entry/oh-package.json5 name='{entry_pkg.get('name')}' 与模块名 '{mod_name}' 不一致",
                "entry/oh-package.json5", 1)
        problems += 1

    # 后台长时任务：用了 startBackgroundRunning 就必须有权限 + backgroundModes
    uses_bg = any("startBackgroundRunning" in ctx.read(r) for r in ctx.files if r.endswith(".ets"))
    if uses_bg:
        perms = {p.get("name") for p in module.get("requestPermissions", []) if isinstance(p, dict)}
        if "ohos.permission.KEEP_BACKGROUND_RUNNING" not in perms:
            ctx.err("MAN009", "代码使用了 startBackgroundRunning，但 module.json5 没申请 "
                               "ohos.permission.KEEP_BACKGROUND_RUNNING", mod_rel, 1)
            problems += 1
        if not any("backgroundModes" in a for a in module.get("abilities", [])):
            ctx.err("MAN010", "代码使用了后台长时任务，但 ability 没有声明 backgroundModes", mod_rel, 1)
            problems += 1

    # ABI：build-profile 里声明的 abiFilters 必须非空且是合法值
    abis = (ep.get("buildOption", {}).get("externalNativeOptions", {}) or {}).get("abiFilters", [])
    valid_abi = {"arm64-v8a", "armeabi-v7a", "x86_64", "x86"}
    if not abis:
        ctx.warn("MAN011", "entry/build-profile.json5 未声明 abiFilters", ep_rel, 1)
    for abi in abis:
        if abi not in valid_abi:
            ctx.err("MAN012", f"未知 ABI '{abi}'", ep_rel, 1)
            problems += 1

    # SDK 版本锁定：compileSdkVersion 一钉，换个 DevEco 就 00303313 编不过
    for product in bp.get("app", {}).get("products", []):
        if isinstance(product, dict) and "compileSdkVersion" in product:
            ctx.warn("MAN014",
                     f"产品 {product.get('name')} 钉了 compileSdkVersion={product.get('compileSdkVersion')}；"
                     f"DevEco 版本一变就会报 00303313（官方模板已不再设置该字段）",
                     bp_rel, 1, "删掉 compileSdkVersion，改用 IDE 内置 SDK")
            problems += 0

    # 设备类型非空
    if not module.get("deviceTypes"):
        ctx.err("MAN013", "module.json5 缺少 deviceTypes", mod_rel, 1)
        problems += 1

    ctx.checks.append(("清单一致性（bundle/版本/权限/ABI）", problems))


# --------------------------------------------------------------------------- #
# 7. AppStorage 键
# --------------------------------------------------------------------------- #

def check_storage_keys(ctx: Ctx) -> None:
    problems = 0
    declared = set()
    used: List[Tuple[str, str, int]] = []
    for rel in ctx.files:
        if not rel.endswith(".ets"):
            continue
        text = ctx.read(rel)
        for m in re.finditer(r"AppStorage\.setOrCreate\(\s*'([A-Za-z0-9_]+)'", text):
            declared.add(m.group(1))
        for m in re.finditer(r"@Storage(?:Link|Prop)\(\s*'([A-Za-z0-9_]+)'\s*\)", text):
            used.append((rel, m.group(1), line_of(text, m.group(0))))
    for rel, key, line in used:
        if key not in declared:
            ctx.err("STO001", f"@StorageLink('{key}') 没有任何 AppStorage.setOrCreate('{key}') 初始化，"
                               f"首次进入读到的是默认值（跨页不同步）", rel, line,
                    f"在 EntryAbility/Index 里 AppStorage.setOrCreate('{key}', <初始值>)")
            problems += 1
    ctx.checks.append(("AppStorage 键声明", problems))


# --------------------------------------------------------------------------- #
# 8. 相对 import 可解析
# --------------------------------------------------------------------------- #

def check_imports(ctx: Ctx) -> None:
    problems = 0
    known = set(ctx.files)
    for rel in ctx.files:
        if not rel.endswith((".ets", ".ts")):
            continue
        text = ctx.read(rel)
        base_dir = os.path.dirname(rel)
        for m in re.finditer(r"""\bfrom\s+['"](\.[^'"]+)['"]""", text):
            target = m.group(1)
            cand = os.path.normpath(os.path.join(base_dir, target)).replace("\\", "/")
            if any(cand + ext in known for ext in ("", ".ets", ".ts", ".d.ts", "/index.ets", "/index.ts")):
                continue
            ctx.err("IMP001", f"import '{target}' 解析不到文件（找过 {cand}.ets/.ts）",
                    rel, line_of(text, m.group(0)))
            problems += 1
    ctx.checks.append(("相对 import 可解析", problems))


# --------------------------------------------------------------------------- #
# 9. 仓库卫生：构建产物、密钥、超大文件、系统垃圾
# --------------------------------------------------------------------------- #

SECRET_PATTERNS = [
    ("SEC001", re.compile(r"ghp_[A-Za-z0-9]{20,}"), "GitHub Personal Access Token"),
    ("SEC002", re.compile(r"github_pat_[A-Za-z0-9_]{20,}"), "GitHub fine-grained token"),
    ("SEC003", re.compile(r"AKIA[0-9A-Z]{16}"), "AWS Access Key"),
    ("SEC004", re.compile(r"-----BEGIN (?:RSA |EC |OPENSSH |PGP )?PRIVATE KEY-----"), "私钥"),
    ("SEC005", re.compile(r"xox[baprs]-[A-Za-z0-9-]{10,}"), "Slack token"),
]


def check_hygiene(ctx: Ctx) -> None:
    problems = 0
    forbidden = re.compile(r"\.(hap|hsp|har|so|abc|dll|exe)$")
    for rel in ctx.files:
        if forbidden.search(rel) and not ALLOWED_BINARY.search(rel):
            ctx.err("HYG001", "构建产物/二进制不该入库（.hap/.so/.abc 等）", rel, 1,
                    "加到 .gitignore 并 git rm --cached")
            problems += 1
        if os.path.basename(rel) in (".DS_Store", "Thumbs.db", "desktop.ini"):
            ctx.err("HYG002", "系统垃圾文件入库", rel, 1)
            problems += 1
        ext = os.path.splitext(rel)[1].lower()
        if ext in TEXT_EXT or os.path.basename(rel) in (".gitignore", ".gitattributes"):
            text = ctx.read(rel)
            for code, pat, label in SECRET_PATTERNS:
                m = pat.search(text)
                if m:
                    ctx.err(code, f"疑似{label}泄露（已隐去内容）", rel, line_of(text, m.group(0)),
                            "立即撤销该凭据并从历史中移除")
                    problems += 1
        try:
            size = os.path.getsize(os.path.join(ctx.root, rel))
            if size > 5 * 1024 * 1024:
                ctx.warn("HYG003", f"文件 {size/1024/1024:.1f}MB，超过 5MB，考虑用 LFS", rel, 1)
        except OSError:
            pass
    ctx.checks.append(("仓库卫生（产物/密钥/大文件）", problems))


# --------------------------------------------------------------------------- #
# 10. workflow 引用的脚本必须存在
# --------------------------------------------------------------------------- #

def check_workflows(ctx: Ctx) -> None:
    problems = 0
    wf = [r for r in ctx.files if re.match(r"^\.github/workflows/[^/]+\.ya?ml$", r)]
    if not wf:
        ctx.err("WF001", "没有任何 workflow 文件，PR 检查形同虚设", ".github/workflows", 1)
        problems += 1
    known = set(ctx.files)
    for rel in wf:
        text = ctx.read(rel)
        for i, line in iter_lines(text):
            m = re.search(r"\b(?:python3?|bash|sh)\s+((?:tools|scripts)/[A-Za-z0-9_./-]+)", line)
            if m and m.group(1) not in known:
                ctx.err("WF002", f"workflow 引用的脚本 {m.group(1)} 不存在", rel, i)
                problems += 1
        # runners 合理性与 node 缓存误用（历史事故：cache: npm 但无 lockfile）
        if "cache:" in text and "npm" in text and "package-lock.json" not in known:
            ctx.err("WF003", "workflow 用了 setup-node 的 npm 缓存，但仓库没有 package-lock.json，"
                             "会在 Setup Node.js 步骤直接失败（这正是历史上的红叉原因）", rel,
                    line_of(text, "cache:"))
            problems += 1
        for i, line in iter_lines(text):
            if re.match(r"^\s*on:\s*$", line) or re.match(r"^\s*on:\s*\[", line):
                break
        if not re.search(r"^\s*on:", text, re.MULTILINE):
            ctx.err("WF004", "workflow 缺少 on: 触发条件", rel, 1)
            problems += 1
    ctx.checks.append(("workflow 脚本引用", problems))


# --------------------------------------------------------------------------- #
# 主流程
# --------------------------------------------------------------------------- #

CHECKS = [
    ("文本规范", check_text),
    ("JSON/JSON5", check_json),
    ("资源引用", check_resources),
    ("页面/路由", check_pages),
    ("原生桥契约", check_native),
    ("清单一致性", check_manifest),
    ("AppStorage 键", check_storage_keys),
    ("import 解析", check_imports),
    ("仓库卫生", check_hygiene),
    ("workflow", check_workflows),
]


def render_report(ctx: Ctx, title: str = "SpatialRecon 工程契约校验") -> str:
    errors = [f for f in ctx.findings if f.level == ERROR]
    warns = [f for f in ctx.findings if f.level == WARN]
    out = [f"# {title}", ""]
    out.append(f"- 扫描文件：**{len(ctx.files)}** 个")
    out.append(f"- 检查项：**{len(ctx.checks)}** 组")
    out.append(f"- 结果：**{len(errors)} 错误 / {len(warns)} 警告**")
    out.append("")
    out.append("| 检查项 | 问题数 |")
    out.append("|---|---|")
    for name, count in ctx.checks:
        out.append(f"| {name} | {count} |")
    if ctx.findings:
        out.append("")
        for f in ctx.findings:
            loc = f" `{f.file}:{f.line}`" if f.file else ""
            icon = "❌" if f.level == ERROR else "⚠️"
            out.append(f"- {icon} **{f.code}**{loc} {f.message}")
            if f.hint:
                out.append(f"  - 修复：{f.hint}")
    else:
        out.append("")
        out.append("✅ 全部通过。")
    return "\n".join(out) + "\n"


def main(argv: Optional[Sequence[str]] = None) -> int:
    ap = argparse.ArgumentParser(description="SpatialRecon 工程契约校验")
    ap.add_argument("--root", default=".", help="仓库根目录")
    ap.add_argument("--report", default="", help="把 Markdown 报告写到该路径")
    ap.add_argument("--github-annotations", action="store_true", help="输出 GitHub Actions 注解")
    ap.add_argument("--strict", action="store_true", help="警告视为失败")
    ap.add_argument("--list-checks", action="store_true")
    args = ap.parse_args(argv)

    if args.list_checks:
        for name, _ in CHECKS:
            print(name)
        return 0

    root = os.path.abspath(args.root)
    ctx = Ctx(root=root, files=load_file_list(root), eol=load_eol_map(root))
    if not ctx.files:
        print(f"没有找到任何文件，root={root}", file=sys.stderr)
        return 2

    for name, fn in CHECKS:
        try:
            fn(ctx)
        except Exception as exc:  # 单个检查崩了不该吞掉其它检查
            ctx.err("INT001", f"检查项「{name}」内部异常: {exc!r}")

    errors = [f for f in ctx.findings if f.level == ERROR]
    warns = [f for f in ctx.findings if f.level == WARN]

    for f in ctx.findings:
        icon = "ERROR" if f.level == ERROR else "WARN "
        loc = f"{f.file}:{f.line}: " if f.file else ""
        print(f"[{icon}] {f.code} {loc}{f.message}")
        if f.hint:
            print(f"         → {f.hint}")
        if args.github_annotations:
            kind = "error" if f.level == ERROR else "warning"
            safe = f.message.replace("%", "%25").replace("\n", " ")
            prop = f"file={f.file}," if f.file else ""
            if f.line:
                prop += f"line={f.line}"
            print(f"::{kind} {prop}::{f.code} {safe}")

    print()
    for name, count in ctx.checks:
        print(f"  {'OK  ' if count == 0 else 'FAIL'} {name}（{count}）")
    print(f"\n共 {len(ctx.checks)} 组检查：{len(errors)} 错误 / {len(warns)} 警告")

    if args.report:
        report = render_report(ctx)
        with open(args.report, "w", encoding="utf-8") as fh:
            fh.write(report)
        print(f"报告已写入 {args.report}")

    if errors or (args.strict and warns):
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
