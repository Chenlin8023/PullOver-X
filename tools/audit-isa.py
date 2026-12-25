#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""PullOverX 产物终审（纯静态，Windows / macOS / Linux 都能跑）。

每个 Mach-O 自动逐切片输出：架构、UUID、代码签名、链接的 dylib 与 rpath。
arm64e 切片额外断言 isa: auth>0 plain=0——直接扫段内容，不依赖 fixup 链格式：
  __DATA*,__cfstring  每条的 isa
  __DATA*,__objc_data 每个类 / 元类的 isa、superclass（ro 指针只统计）
  __DATA_CONST,__const 全局 block（flags==0x50000000）的 isa
认证指针 = bit63 为 1（auth-bind / auth-rebase 都是），bit63 为 0 即 plain。

用法: python3 -I audit-isa.py <macho> [macho ...] [--fat] [--no-path-check]
  --fat            额外要求 FAT 同时含 arm64 与 arm64e 切片（SpringBoard 只加载 arm64e 切片）
  --no-path-check  跳过「不许写死 /var/mobile、/var/jb 字面量」检查
退出码: 0 全过；1 有 FAIL。
"""
import struct
import sys

FAT_MAGIC = 0xCAFEBABE
FAT_MAGIC_64 = 0xCAFEBABF
THIN_MAGIC = 0xFEEDFACF
CPU_TYPE_ARM64 = 0x0100000C
CPUSUB_ARM64_ALL = 0
CPUSUB_ARM64E = 2

LC_SEGMENT_64 = 0x19
LC_LOAD_DYLIB = 0x0C
LC_ID_DYLIB = 0x0D
LC_LOAD_WEAK_DYLIB = 0x80000018
LC_REEXPORT_DYLIB = 0x8000001F
LC_RPATH = 0x8000001C
LC_ENCRYPTION_INFO_64 = 0x2C
LC_BUILD_VERSION = 0x32
LC_UUID = 0x1B
LC_CODE_SIGNATURE = 0x1D
LC_CHAINED_FIXUPS = 0x80000034

DYLIB_KINDS = {LC_LOAD_DYLIB: "", LC_LOAD_WEAK_DYLIB: "weak ", LC_REEXPORT_DYLIB: "reexport "}

OBJC_CLASS_SIZE = 0x28
BLOCK_GLOBAL_FLAGS = 0x50000000
AUTH_BIT = 1 << 63
BIND_BIT = 1 << 62
FORBIDDEN_PATHS = (b"/var/mobile", b"/var/jb")


def u16(d, o):
    return struct.unpack_from("<H", d, o)[0]


def u32(d, o):
    return struct.unpack_from("<I", d, o)[0]


def u64(d, o):
    return struct.unpack_from("<Q", d, o)[0]


def cstr(d, o):
    return bytes(d[o:d.index(b"\0", o)]).decode("utf-8", "replace")


def slices(d):
    """yield (label, cputype, cpusubtype, offset)"""
    magic = struct.unpack_from(">I", d, 0)[0]
    if magic in (FAT_MAGIC, FAT_MAGIC_64):
        wide = magic == FAT_MAGIC_64
        for i in range(struct.unpack_from(">I", d, 4)[0]):
            if wide:
                cputype, cpusub, off, _sz, _al = struct.unpack_from(">iIQQII", d, 8 + i * 32)[:5]
            else:
                cputype, cpusub, off, _sz, _al = struct.unpack_from(">iIII I", d, 8 + i * 20)
            yield ("fat[%d]" % i, cputype, cpusub, off)
    elif magic == THIN_MAGIC:
        cputype, cpusub = struct.unpack_from("<iI", d, 4)
        yield ("thin", cputype, cpusub, 0)
    else:
        raise ValueError("not a Mach-O (magic 0x%X)" % magic)


def parse_slice(d, off):
    ncmds = u32(d, off + 16)
    q = off + 32
    info = {
        "uuid": None,
        "segments": [],      # (name, vmaddr, vmsize, fileoff, filesize)
        "sections": [],      # (segment, section, fileoff, size, addr)
        "dylibs": [],        # (kind, name)
        "install_name": None,
        "rpaths": [],
        "signature_bytes": 0,
        "chained_fixups": False,
        "platform": None,
        "minos": None,
        "sdk": None,
        "encrypted": False,
    }
    for _ in range(ncmds):
        cmd, csz = u32(d, q), u32(d, q + 4)
        if cmd == LC_SEGMENT_64:
            name = cstr(d, q + 8)
            vmaddr, vmsize, fileoff, filesize = struct.unpack_from("<QQQQ", d, q + 24)
            info["segments"].append((name, vmaddr, vmsize, fileoff, filesize))
            for j in range(u32(d, q + 64)):
                b = q + 72 + j * 80
                # section_64: addr +32 (8) / size +40 (8) / offset +48 (4，切片内绝对偏移，不要再加段 fileoff)
                info["sections"].append((name, cstr(d, b), u32(d, b + 48), u64(d, b + 40), u64(d, b + 32)))
        elif cmd == LC_UUID:
            info["uuid"] = "".join("%02X" % b for b in d[q + 8:q + 24])
        elif cmd == LC_CODE_SIGNATURE:
            info["signature_bytes"] = u32(d, q + 12)
        elif cmd == LC_CHAINED_FIXUPS:
            info["chained_fixups"] = True
        elif cmd in DYLIB_KINDS:
            info["dylibs"].append((DYLIB_KINDS[cmd], cstr(d, q + u32(d, q + 8))))
        elif cmd == LC_ID_DYLIB:
            info["install_name"] = cstr(d, q + u32(d, q + 8))
        elif cmd == LC_RPATH:
            info["rpaths"].append(cstr(d, q + u32(d, q + 8)))
        elif cmd == LC_ENCRYPTION_INFO_64:
            info["encrypted"] = u32(d, q + 16) != 0
        elif cmd == LC_BUILD_VERSION:
            info["platform"] = u32(d, q + 8)
            info["minos"] = u32(d, q + 12)
            info["sdk"] = u32(d, q + 16)
        q += csz
    return info


def section_range(d, off, info, names):
    """合并同名 section 的文件区间（可能跨 __DATA_CONST / __DATA），返回 [(start, end)]"""
    ranges = []
    for segment, section, fileoff, size, _addr in info["sections"]:
        if section in names and size:
            ranges.append((off + fileoff, off + fileoff + size))
    return ranges


def version_str(v):
    if v is None:
        return "-"
    return "%d.%d.%d" % (v >> 16, (v >> 8) & 0xFF, v & 0xFF)


def check_arm64e(d, off, info, label, check_paths):
    """返回 (fail_lines, summary)"""
    fails = []
    parts = []

    cf_total = cf_auth = cf_plain = 0
    for start, end in section_range(d, off, info, {"__cfstring"}):
        for cur in range(start, end - 31, 0x20):
            cf_total += 1
            if u64(d, cur) & AUTH_BIT:
                cf_auth += 1
            else:
                cf_plain += 1
                fails.append("%s __cfstring @file 0x%X isa 未认证" % (label, cur))
    parts.append("cfstring isa: auth=%d plain=%d" % (cf_auth, cf_plain))
    if cf_total == 0:
        fails.append("%s 找不到 __cfstring 条目（断言无意义）" % label)

    cls_auth = cls_plain = ro_auth = ro_plain = cls_total = 0
    for start, end in section_range(d, off, info, {"__objc_data"}):
        for cur in range(start, end - OBJC_CLASS_SIZE + 1, OBJC_CLASS_SIZE):  # 类与元类交替，各 0x28
            cls_total += 1
            for slot, name in ((0, "isa"), (8, "superclass")):
                if u64(d, cur + slot) & AUTH_BIT:
                    cls_auth += 1
                else:
                    cls_plain += 1
                    fails.append("%s __objc_data @file 0x%X %s 未认证" % (label, cur + slot, name))
            if u64(d, cur + 0x20) & AUTH_BIT:
                ro_auth += 1
            else:
                # 上游原包（Xcode 27.2 官方工具链）的 ro 指针同样是认证的，一并卡死
                ro_plain += 1
                fails.append("%s __objc_data @file 0x%X ro 未认证" % (label, cur + 0x20))
    parts.append("objc_data %d 个类/元类: isa+superclass auth=%d plain=%d, ro auth=%d plain=%d"
                 % (cls_total, cls_auth, cls_plain, ro_auth, ro_plain))

    blk_auth = blk_plain = 0
    for segment, section, fileoff, size, _addr in info["sections"]:
        if segment != "__DATA_CONST" or section != "__const":
            continue
        for cur in range(off + fileoff, off + fileoff + size - 23, 8):
            if u32(d, cur + 8) == BLOCK_GLOBAL_FLAGS:
                if u64(d, cur) & AUTH_BIT:
                    blk_auth += 1
                else:
                    blk_plain += 1
                    fails.append("%s 全局 block @file 0x%X isa 未认证" % (label, cur))
    parts.append("block isa: auth=%d plain=%d" % (blk_auth, blk_plain))

    if check_paths:
        body = d[off:off + max(s[4] for s in info["segments"])] if info["segments"] else b""
        found = []
        for needle in FORBIDDEN_PATHS:
            if needle in body:
                found.append(needle.decode())
            utf16 = needle.decode().encode("utf-16-le")
            if utf16 in body:
                found.append(needle.decode() + "(UTF-16)")
        if found:
            fails.append("%s 写死了越狱路径字面量: %s" % (label, ", ".join(found)))
        parts.append("路径字面量: " + ("无 /var/mobile /var/jb" if not found else "有 %s" % ", ".join(found)))

    return fails, "; ".join(parts)


def check_file(path, want_fat, check_paths):
    d = open(path, "rb").read()
    name = path.replace("\\", "/").split("/")[-1]
    fails = []
    seen = {}
    print("FILE %s (%d bytes)" % (name, len(d)))
    for label, cputype, cpusub, off in slices(d):
        if cputype != CPU_TYPE_ARM64:
            print("  %s: 非 arm64 切片 cpu=0x%X，跳过" % (label, cputype))
            continue
        # CPU_SUBTYPE_MASK = 0xFF000000：高位是 capability 位（arm64e 切片带 CPU_SUBTYPE_LIB64 = 0x80000000）
        arch = "arm64e" if (cpusub & 0x00FFFFFF) == CPUSUB_ARM64E else "arm64"
        seen[arch] = True
        info = parse_slice(d, off)
        print("  %s %s uuid=%s platform=%s minos=%s sdk=%s chained_fixups=%s 签名=%d bytes 加密=%s"
              % (label, arch, info["uuid"], info["platform"], version_str(info["minos"]),
                 version_str(info["sdk"]), "yes" if info["chained_fixups"] else "no",
                 info["signature_bytes"], "yes" if info["encrypted"] else "no"))
        if info["signature_bytes"] == 0:
            fails.append("%s %s 没有代码签名" % (name, arch))
        if info["encrypted"]:
            fails.append("%s %s 是加密二进制" % (name, arch))
        if info["install_name"]:
            print("    install_name: %s" % info["install_name"])
        for rpath in info["rpaths"]:
            print("    rpath: %s" % rpath)
        for kind, dylib in info["dylibs"]:
            print("    %s%s" % (kind, dylib))
        if arch == "arm64e":
            sub_fails, summary = check_arm64e(d, off, info, name + "/arm64e", check_paths)
            fails.extend(sub_fails)
            print("    终审: %s" % summary)

    if want_fat and not seen.get("arm64"):
        fails.append("%s 缺 arm64 切片" % name)
    if want_fat and not seen.get("arm64e"):
        fails.append("%s 缺 arm64e 切片（SpringBoard 只加载 arm64e）" % name)
    ok = not fails
    print("  %s %s" % ("PASS" if ok else "FAIL", name))
    return ok, fails


def main():
    args = sys.argv[1:]
    want_fat = "--fat" in args
    check_paths = "--no-path-check" not in args
    paths = [a for a in args if not a.startswith("--")]
    if not paths:
        print(__doc__)
        return 2
    all_fails = []
    for path in paths:
        _ok, fails = check_file(path, want_fat, check_paths)
        all_fails.extend(fails)
    if all_fails:
        print("FAIL x%d:" % len(all_fails))
        for line in all_fails[:40]:
            print("  " + line)
        return 1
    print("AUDIT OK: isa: auth>0 plain=0")
    return 0


if __name__ == "__main__":
    sys.exit(main())
