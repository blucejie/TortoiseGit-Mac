#!/usr/bin/env python3
"""本地化进度统计。

两条数字：
- 已迁移：代码里出现过的 L10n key 数（去重），以及 zh-Hans 表里有没有对应条目
- 未迁移：仍然直接写在界面上的中文字面量，按文件排序

只看主 App 目标：TGitCore / TGitKit 里的中文是日志与诊断文案，不进界面。
"""

import pathlib
import re
import sys

ROOT = pathlib.Path(__file__).resolve().parent.parent
APP = ROOT / "Sources" / "TortoiseGitMac"
TABLES = {
    "zh-Hans": ROOT / "Resources" / "zh-Hans.lproj" / "Localizable.strings",
    "en": ROOT / "Resources" / "en.lproj" / "Localizable.strings",
}

CJK = re.compile(r"[\u4e00-\u9fa5]")
LITERAL = re.compile(r'"((?:[^"\\]|\\.)*)"')
KEY_CALL = re.compile(r'L10n\.t\(\s*"([^"]+)"')


def read_table(path):
    if not path.exists():
        return set()
    text = path.read_text(encoding="utf-8")
    return set(re.findall(r'^\s*"([^"]+)"\s*=', text, re.MULTILINE))


def main():
    used_keys = set()
    unlocalized = {}
    localized_literals = 0

    for path in sorted(APP.rglob("*.swift")):
        text = path.read_text(encoding="utf-8")
        rel = str(path.relative_to(APP))
        used_keys.update(KEY_CALL.findall(text))

        count = 0
        for line in text.splitlines():
            if line.lstrip().startswith("//"):
                continue
            for literal in LITERAL.findall(line):
                if not CJK.search(literal):
                    continue
                # L10n.t("key", "中文兜底") 里的兜底不算未迁移
                if "L10n.t(" in line:
                    localized_literals += 1
                    continue
                count += 1
        if count:
            unlocalized[rel] = count

    print("== 已迁移 ==")
    for name, path in TABLES.items():
        table = read_table(path)
        missing = sorted(used_keys - table)
        print(f"  {name:<8} 表内 {len(table):>3} 条 · 代码用到 {len(used_keys)} 条 · 缺 {len(missing)}")
        for key in missing:
            print(f"           缺 key: {key}")

    total_left = sum(unlocalized.values())
    print(f"\n== 未迁移 == 共 {total_left} 处中文字面量（含兜底 {localized_literals} 处已接 L10n）")
    for rel, count in sorted(unlocalized.items(), key=lambda item: -item[1])[:20]:
        print(f"  {count:>4}  {rel}")

    # 有 key 但代码里没用到的，多半是删文案时忘了清表
    for name, path in TABLES.items():
        unused = sorted(read_table(path) - used_keys)
        if unused:
            print(f"\n== {name} 表里未使用的 key（{len(unused)}）==")
            for key in unused:
                print(f"  {key}")

    return 0 if total_left >= 0 else 1


if __name__ == "__main__":
    sys.exit(main())
