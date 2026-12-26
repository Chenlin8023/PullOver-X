#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""从新格式工程文件（project.xcproj，JSON）列出某个 target 成员关系的文件。
xcodebuild 之外拿文件表的唯一来源——manual-build.sh 用。

用法: project-files.py <project.xcproj> <membership>
  membership 例: PullOverX/compile-sources  PullOverXPreferences/resources
     或 --dirs：只列顶层源码目录（xcodebuild 靠 headermap 让各目录的头文件互相可见，
                直接调 clang 时要给每个目录加 -I）
输出: 仓库相对路径，每行一个。
"""
import json
import os
import sys


def walk(node, base, want, out):
    if isinstance(node, list):
        for child in node:
            walk(child, base, want, out)
        return
    if not isinstance(node, dict):
        return
    path = node.get("path", "")
    if "<" in path:            # <SDK> / <PROJECT> / <PRODUCTS> 占位，不是工程内文件
        return
    full = base + [path] if path else base
    if want in node.get("target-membership", []):
        out.append("/".join(full))
    walk(node.get("children", []), full, want, out)


def main():
    if len(sys.argv) != 3:
        print(__doc__)
        return 2
    with open(sys.argv[1], encoding="utf-8") as handle:
        project = json.load(handle)
    if sys.argv[2] == "--dirs":
        project_dir = os.path.dirname(os.path.dirname(os.path.abspath(sys.argv[1])))  # 工程目录的上一级 = 仓库根
        out = []
        for node in project.get("files", []):
            path = node.get("path", "")
            if node.get("kind") == "group" and "<" not in path \
                    and os.path.isdir(os.path.join(project_dir, path)):
                out.append(path)
    else:
        out = []
        walk(project.get("files", []), [], sys.argv[2], out)
    for path in out:
        print(path)
    return 0 if out else 1


if __name__ == "__main__":
    sys.exit(main())
