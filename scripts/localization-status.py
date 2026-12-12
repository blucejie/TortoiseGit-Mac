#!/usr/bin/env python3
"""本地化进度与门禁。

默认：进度报告（已迁移 key 数、表格缺口、未迁移的中文字面量按文件排序）。
--check：严格模式，有任何问题退出 1（未迁移字面量、表格缺 key、占位符不一致、
         英文表里有中文、兜底与中文表不一致、重复/空值/无法解析）。

扫描范围：Sources 下的 App / TGitKit / TGitCore / Finder 扩展。
tgitctl 是调试 CLI，输出不在界面范围，不扫。

忽略标记（写在 Swift 注释里）：
  // l10n:ignore          这一行里的中文字面量不算（调试日志、演示数据）
  // l10n:ignore-start    区域开始
  // l10n:ignore-end      区域结束
  // l10n:ignore-file     整个文件里的中文字面量都不算（谨慎使用）

--list 打印全部未迁移位置，便于按窗口逐个迁。
"""

import argparse
import json
import pathlib
import re
import sys

ROOT = pathlib.Path(__file__).resolve().parent.parent
SOURCE_DIRS = [
    ROOT / "Sources" / "TortoiseGitMac",
    ROOT / "Sources" / "TGitKit",
    ROOT / "Sources" / "TGitCore",
    ROOT / "Sources" / "TortoiseGitFinderExt",
]
TABLES = {
    "zh-Hans": ROOT / "Resources" / "zh-Hans.lproj" / "Localizable.strings",
    "en": ROOT / "Resources" / "en.lproj" / "Localizable.strings",
}

CJK = re.compile(r"[\u3400-\u4dbf\u4e00-\u9fff]")
PLACEHOLDER = re.compile(r"%(?:[-+ 0#]*\d*(?:\.\d+)?(?:@|d|i|u|ld|lu|f|lf|s|%))")
L10N_CALL = re.compile(r"L10n\.t\(")
# 只用于「这条字面量是调试输出」的判定，不改变正文检查。
DEBUG_CALLEES = {"NSLog", "print", "os_log", "debugPrint", "trace"}


# ---------------------------------------------------------------- Swift 扫描


class SwiftScanner:
    """把源码切成「字符串字面量」列表，并标出每个字符是否位于字符串内。"""

    def __init__(self, text):
        self.text = text
        self.n = len(text)
        self.in_string = bytearray(self.n)
        self.literals = []  # {start, end, content, depth}
        self._scan()

    # 主扫描：跳过注释，遇到引号进字符串
    def _scan(self):
        i = 0
        n = self.n
        text = self.text
        while i < n:
            c = text[i]
            if text.startswith("//", i):
                nl = text.find("\n", i)
                i = n if nl < 0 else nl
                continue
            if text.startswith("/*", i):
                i = self._skip_block(i)
                continue
            if c == '"':
                i = self._read_string(i, 0)
                continue
            i += 1

    def _skip_block(self, start):
        depth = 1
        i = start + 2
        n = self.n
        text = self.text
        while i < n and depth:
            if text.startswith("/*", i):
                depth += 1
                i += 2
            elif text.startswith("*/", i):
                depth -= 1
                i += 2
            else:
                i += 1
        return i

    def _read_string(self, start, depth):
        i = start + 1
        n = self.n
        text = self.text
        while i < n:
            c = text[i]
            if c == "\\":
                if i + 1 < n and text[i + 1] == "(":
                    i = self._skip_interpolation(i + 2, depth + 1)
                else:
                    i += 2
                continue
            if c == '"':
                end = i + 1
                self.in_string[start:end] = b"\x01" * (end - start)
                self.literals.append({
                    "start": start,
                    "end": end,
                    "content": text[start + 1:i],
                    "depth": depth,
                })
                return end
            i += 1
        # 未闭合：标到文件末尾，避免死循环
        self.in_string[start:n] = b"\x01" * (n - start)
        return n

    # 跳过 \( ... )：里面可能又有字符串
    def _skip_interpolation(self, pos, depth):
        i = pos
        level = 1
        n = self.n
        text = self.text
        while i < n and level:
            c = text[i]
            if c == '"':
                i = self._read_string(i, depth)
                continue
            if c == "(":
                level += 1
            elif c == ")":
                level -= 1
            i += 1
        return i

    def literal_at(self, start):
        for literal in self.literals:
            if literal["start"] == start:
                return literal
        return None


def child_ranges(literals):
    """literal 内部的嵌套字面量区间（插值里的 "..."）。"""
    ordered = sorted(literals, key=lambda item: item["start"])
    for index, literal in enumerate(ordered):
        children = []
        for other in ordered[index + 1:]:
            if other["start"] >= literal["end"]:
                break
            if other["start"] > literal["start"] and other["end"] <= literal["end"]:
                children.append((other["start"], other["end"]))
        yield literal, children


def direct_text(literal, children):
    """字面量自身文本，去掉插值里嵌套字面量的部分。"""
    content = literal["content"]
    if not children:
        return content
    start = literal["start"] + 1
    pieces = []
    cursor = start
    for child_start, child_end in children:
        pieces.append(content[cursor - start:child_start - start])
        cursor = child_end
    pieces.append(content[cursor - start:])
    return "".join(pieces)


# ---------------------------------------------------------------- .strings


def unescape(value):
    out = []
    i = 0
    while i < len(value):
        c = value[i]
        if c == "\\" and i + 1 < len(value):
            nxt = value[i + 1]
            out.append({"n": "\n", "t": "\t", '"': '"', "\\": "\\"}.get(nxt, nxt))
            i += 2
            continue
        out.append(c)
        i += 1
    return "".join(out)


def parse_table(path):
    if not path.exists():
        return {}, [f"表不存在：{path}"]
    text = path.read_text(encoding="utf-8")
    text = re.sub(r"/\*.*?\*/", lambda m: "\n" * m.group(0).count("\n"), text, flags=re.S)
    entries = {}
    problems = []
    pattern = re.compile(r'"((?:[^"\\]|\\.)*)"\s*=\s*"((?:[^"\\]|\\.)*)"\s*;')
    for match in pattern.finditer(text):
        key = unescape(match.group(1))
        value = unescape(match.group(2))
        if key in entries:
            problems.append(f"重复 key：{key}")
        entries[key] = value
    for lineno, line in enumerate(text.splitlines(), 1):
        stripped = line.strip()
        if not stripped or stripped.startswith("//"):
            continue
        if '"' in stripped and "=" in stripped and not pattern.match(stripped):
            if re.match(r'^"[^"]+"\s*=', stripped) and not stripped.endswith(";"):
                problems.append(f"无法解析（值必须单行、以分号结尾）：第 {lineno} 行")
            elif re.match(r'^"[^"]+"\s*=', stripped) and stripped.endswith(";"):
                problems.append(f"无法解析：第 {lineno} 行")
    return entries, problems


def placeholders(value):
    found = []
    for match in PLACEHOLDER.finditer(value):
        token = match.group(0)
        if token == "%%":
            continue
        found.append(token)
    return sorted(found)


# ---------------------------------------------------------------- 扫描源码


def line_of(line_starts, offset):
    low, high = 0, len(line_starts) - 1
    while low < high:
        mid = (low + high + 1) // 2
        if line_starts[mid] <= offset:
            low = mid
        else:
            high = mid - 1
    return low + 1


def scan_file(path, rel):
    text = path.read_text(encoding="utf-8")
    scanner = SwiftScanner(text)
    line_starts = [0]
    for index, char in enumerate(text):
        if char == "\n":
            line_starts.append(index + 1)

    ignored_file = any("l10n:ignore-file" in line for line in text.splitlines()[:5])
    ignore_ranges = []
    region_start = None
    for lineno, line in enumerate(text.splitlines(), 1):
        if "l10n:ignore-start" in line:
            region_start = lineno
        if "l10n:ignore-end" in line and region_start is not None:
            ignore_ranges.append((region_start, lineno))
            region_start = None

    def ignored(offset):
        if ignored_file:
            return True
        lineno = line_of(line_starts, offset)
        if "l10n:ignore" in text[line_starts[lineno - 1]:line_starts[lineno] if lineno < len(line_starts) else len(text)]:
            return True
        return any(start <= lineno <= end for start, end in ignore_ranges)

    # L10n.t("key", "兜底") 调用
    calls = []
    seen_starts = set()
    for match in L10N_CALL.finditer(text):
        if scanner.in_string[match.start()]:
            continue
        pos = match.end()
        while pos < len(text) and text[pos] in " \t\r\n":
            pos += 1
        # MenuEntry.title 的包装调用：key 是变量，不算漏配
        if text.startswith("titleKey", pos):
            continue
        key_literal = scanner.literal_at(pos)
        if not key_literal:
            calls.append({"problem": f"第 {line_of(line_starts, match.start())} 行：L10n.t 的 key 不是字面量"})
            continue
        pos = key_literal["end"]
        while pos < len(text) and text[pos] in " \t\r\n":
            pos += 1
        if pos >= len(text) or text[pos] != ",":
            calls.append({"problem": f"第 {line_of(line_starts, match.start())} 行：L10n.t 缺少兜底参数"})
            continue
        pos += 1
        while pos < len(text) and text[pos] in " \t\r\n":
            pos += 1
        fallback = scanner.literal_at(pos)
        if not fallback:
            calls.append({"problem": f"第 {line_of(line_starts, match.start())} 行：L10n.t 的兜底不是字面量"})
            continue
        calls.append({
            "key": unescape(key_literal["content"]),
            "fallback": unescape(fallback["content"]),
            "fallback_raw": fallback["content"],
            "fallback_span": (fallback["start"], fallback["end"]),
            "line": line_of(line_starts, match.start()),
        })
        seen_starts.add(fallback["start"])

    # MenuEntry(.verb, "key", "中文兜底")：兜底在结构体里经 L10n.t 取值，也要算已迁移
    menu_pattern = re.compile(
        r'MenuEntry\(\.\w+,\s*"((?:[^"\\]|\\.)*)",\s*"((?:[^"\\]|\\.)*)"')
    for match in menu_pattern.finditer(text):
        if scanner.in_string[match.start()]:
            continue
        literal = scanner.literal_at(match.start(2) - 1)
        if not literal:
            continue
        calls.append({
            "key": unescape(match.group(1)),
            "fallback": unescape(match.group(2)),
            "fallback_raw": match.group(2),
            "fallback_span": (literal["start"], literal["end"]),
            "line": line_of(line_starts, match.start()),
        })

    # 被忽略的区间整段跳过
    fallback_spans = [call["fallback_span"] for call in calls if "fallback_span" in call]

    def in_fallback(span):
        return any(start <= span[0] and span[1] <= end for start, end in fallback_spans)

    # 调试输出：形如 DispatchJournal.append("...") / NSLog("...") / 扩展里的 log("...")
    text_before = text
    is_extension = "TortoiseGitFinderExt" in rel

    unlocalized = []
    fallbacks = 0
    literals = scanner.literals
    for literal, children in child_ranges(literals):
        if CJK.search(literal["content"]) is None:
            continue
        if in_fallback((literal["start"], literal["end"])):
            fallbacks += 1
            continue
        if literal["depth"] > 0 and any(
            other["start"] <= literal["start"] and literal["end"] <= other["end"]
            for other in literals
            if other is not literal
        ):
            # 插值里的嵌套字符串：照常检查，但避免和外层重复计数（外层去掉子串后再判断）
            pass
        direct = direct_text(literal, children)
        if CJK.search(direct) is None and children:
            continue
        if ignored(literal["start"]):
            continue
        prefix = text_before[max(0, literal["start"] - 120):literal["start"]]
        callee = re.search(r"([A-Za-z_][\w.]*)\s*\(\s*$", prefix)
        name = callee.group(1) if callee else ""
        if name in DEBUG_CALLEES or name.endswith("DispatchJournal.append"):
            continue
        if name == "log" and is_extension:
            continue
        snippet = " ".join(text_before[literal["start"]:literal["end"]].split())
        unlocalized.append({
            "file": rel,
            "line": literal["start"] and line_of(line_starts, literal["start"]),
            "snippet": snippet[:160],
        })

    return {
        "path": rel,
        "calls": calls,
        "used_keys": {call["key"] for call in calls if "key" in call},
        "fallbacks": calls,
        "fallback_count": fallbacks,
        "unlocalized": unlocalized,
        "ignored_file": ignored_file,
    }


def scan_all(files=None):
    results = []
    for directory in SOURCE_DIRS:
        if not directory.exists():
            continue
        for path in sorted(directory.rglob("*.swift")):
            rel = str(path.relative_to(ROOT))
            if files and not any(rel.endswith(item) or item in rel for item in files):
                continue
            results.append(scan_file(path, rel))
    return results


# ---------------------------------------------------------------- 汇总


def collect():
    scans = scan_all()
    zh, zh_problems = parse_table(TABLES["zh-Hans"])
    en, en_problems = parse_table(TABLES["en"])

    used_keys = set()
    fallback_by_key = {}
    call_problems = []
    unlocalized = []
    fallback_count = 0
    for scan in scans:
        used_keys |= scan["used_keys"]
        fallback_count += scan["fallback_count"]
        unlocalized.extend(scan["unlocalized"])
        for call in scan["calls"]:
            if "problem" in call:
                call_problems.append(f"{scan['path']}: {call['problem']}")
                continue
            key = call["key"]
            if key in fallback_by_key and fallback_by_key[key] != call["fallback_raw"]:
                call_problems.append(
                    f"{scan['path']}:{call['line']}：同一个 key 的兜底不一致：{key}")
            fallback_by_key.setdefault(key, call["fallback_raw"])

    errors = list(zh_problems) + list(en_problems) + call_problems
    warnings = []

    missing_zh = sorted(used_keys - set(zh))
    missing_en = sorted(used_keys - set(en))
    for key in missing_zh:
        errors.append(f"zh-Hans 表缺 key：{key}")
    for key in missing_en:
        errors.append(f"en 表缺 key：{key}")

    for key in sorted(set(zh) & set(en)):
        if not zh[key].strip():
            errors.append(f"zh-Hans 表空值：{key}")
        if not en[key].strip():
            errors.append(f"en 表空值：{key}")
        if CJK.search(en[key]):
            errors.append(f"en 表含中文：{key} = {en[key]}")
        zh_ph = placeholders(zh[key])
        en_ph = placeholders(en[key])
        if zh_ph != en_ph:
            errors.append(f"占位符不一致：{key}（zh {zh_ph} / en {en_ph}）")
        fallback = fallback_by_key.get(key)
        if fallback is not None:
            if unescape(fallback) != zh[key]:
                errors.append(f"兜底与 zh-Hans 表不一致：{key}")
            if placeholders(unescape(fallback)) != zh_ph:
                errors.append(f"兜底占位符与 zh-Hans 表不一致：{key}")

    for key in sorted(set(zh) - used_keys):
        warnings.append(f"zh-Hans 表里未使用的 key：{key}")
    for key in sorted(set(en) - used_keys):
        if key not in set(zh) - used_keys:
            warnings.append(f"en 表里未使用的 key：{key}")

    unlocalized.sort(key=lambda item: (item["file"], item["line"]))
    by_file = {}
    for item in unlocalized:
        by_file[item["file"]] = by_file.get(item["file"], 0) + 1

    return {
        "used_keys": used_keys,
        "fallback_by_key": fallback_by_key,
        "fallback_count": fallback_count,
        "tables": {"zh-Hans": zh, "en": en},
        "missing_zh": missing_zh,
        "missing_en": missing_en,
        "unlocalized": unlocalized,
        "by_file": by_file,
        "errors": errors,
        "warnings": warnings,
        "call_problems": call_problems,
    }


def report(result):
    zh = result["tables"]["zh-Hans"]
    en = result["tables"]["en"]
    print("== 已迁移 ==")
    for name, table in (("zh-Hans", zh), ("en", en)):
        print(f"  {name:<8} 表内 {len(table):>4} 条 · 代码用到 {len(result['used_keys'])} 条 · "
              f"缺 {len(result['missing_zh'] if name == 'zh-Hans' else result['missing_en'])}")
        for key in result["missing_zh"] if name == "zh-Hans" else result["missing_en"]:
            print(f"           缺 key: {key}")

    total = len(result["unlocalized"])
    print(f"\n== 未迁移 == 共 {total} 处中文字面量"
          f"（另有 {result['fallback_count']} 处 L10n 兜底）")
    for path, count in sorted(result["by_file"].items(), key=lambda item: -item[1])[:20]:
        print(f"  {count:>4}  {path}")

    if result["warnings"]:
        print(f"\n== 警告（{len(result['warnings'])}）==")
        for warning in result["warnings"][:20]:
            print(f"  {warning}")

    if result["errors"]:
        print(f"\n== 错误（{len(result['errors'])}）==")
        for error in result["errors"]:
            print(f"  {error}")
    else:
        print("\n== 表格校验 == 通过")


def main():
    parser = argparse.ArgumentParser(description="本地化进度与门禁")
    parser.add_argument("--check", action="store_true", help="严格模式：有问题退出 1")
    parser.add_argument("--list", action="store_true", help="列出所有未迁移位置")
    parser.add_argument("--json", action="store_true", help="输出 JSON")
    args = parser.parse_args()

    result = collect()

    if args.json:
        payload = {
            "used_keys": len(result["used_keys"]),
            "tables": {name: len(table) for name, table in result["tables"].items()},
            "missing": {"zh-Hans": result["missing_zh"], "en": result["missing_en"]},
            "unlocalized": result["unlocalized"],
            "by_file": result["by_file"],
            "errors": result["errors"],
            "warnings": result["warnings"],
        }
        print(json.dumps(payload, ensure_ascii=False, indent=2))
        return 0 if not result["errors"] else 1

    if args.list:
        for item in result["unlocalized"]:
            print(f"{item['file']}:{item['line']}: {item['snippet']}")
        if result["errors"] or result["warnings"]:
            print()
        for error in result["errors"]:
            print(f"错误: {error}")

    if args.list or args.check:
        if not args.list:
            report(result)
    else:
        report(result)

    if args.check:
        if result["errors"] or result["unlocalized"]:
            if not args.list:
                print(f"\n未迁移 {len(result['unlocalized'])} 处；错误 {len(result['errors'])} 条",
                      file=sys.stderr)
            return 1
        print("\n检查通过：未迁移 0 处，表格一致。")
        return 0

    return 0


if __name__ == "__main__":
    sys.exit(main())