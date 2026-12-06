# -*- coding: utf-8 -*-
"""三端适配：平台探测 + 路径归一化。

三端实测差异（见 30-资源/设备与运维/多端环境/ 下各设备笔记）
------------------------------------------------------------------
| 项            | SZH2467 (Win)                | SzhRedMiK80 / SzhMiPad7 (Android) |
|---------------|------------------------------|-----------------------------------|
| 仓库路径      | F:/.../ObsidianNoteLibrary   | /sdcard/Documents/ObsidianNoteLibrary |
| 路径分隔符    | 反斜杠                        | 正斜杠                             |
| git           | 2.54.0.windows.1   | 2.43.0                            |
| gh            | 2.102.0            | 2.45.0                            |
| python        | 3.14.4             | 3.12.15                           |
| 网络          | 一般               | 手机网络，fetch 慢，需更长超时     |
| zip 命令      | 有（tar -a）        | K80 有 / 平板 2026-11-13 起也有      |
| 7z 命令       | 未核实              | K80 有（7-Zip 23.01）/ 平板有        |
| 无沙箱后端    | —                  | proot，需 danger-full-access      |

设计原则
--------
1. 不靠「猜」平台，用 sys.platform + 路径存在性双判定。
2. 仓库根一律归一化成 POSIX 风格（正斜杠），传给 git 也没问题。
3. 超时按平台给默认值：移动端网络更慢。
4. gh 版本差异只用三端都支持的子集（repo view / api / auth status）。
"""

import os
import sys
import shutil

IS_WINDOWS = sys.platform.startswith("win")
IS_ANDROID_PROOT = (not IS_WINDOWS) and (
    os.path.isdir("/sdcard") or "ANDROID_ROOT" in os.environ or os.path.exists("/system/build.prop")
)

# 三端默认仓库路径（按优先级尝试）
DEFAULT_PATHS = []
if IS_WINDOWS:
    DEFAULT_PATHS = [
        r"F:\Users\Anicomig\Documents\ObsidianNoteLibrary",
        r"C:\Users\Anicomig\Documents\ObsidianNoteLibrary",
    ]
else:
    DEFAULT_PATHS = [
        "/sdcard/Documents/ObsidianNoteLibrary",
        os.path.expanduser("~/ObsidianNoteLibrary"),
    ]

# 移动端网络慢：fetch/push 默认给更长超时
DEFAULT_NET_TIMEOUT = 600 if IS_ANDROID_PROOT else 300


def platform_name():
    if IS_WINDOWS:
        return "windows"
    if IS_ANDROID_PROOT:
        return "android-proot"
    return "linux"


def platform_label():
    return {
        "windows": "Windows (SZH2467)",
        "android-proot": "Android proot (K80 / 平板)",
        "linux": "Linux",
    }[platform_name()]


def norm(p):
    """统一成 POSIX 风格路径：反斜杠转正斜杠、折叠重复斜杠、去掉尾部斜杠。

    注意不能直接折叠 //，因为 UNC 路径 (//server/share) 开头是双斜杠。
    """
    if not p:
        return p
    s = p.replace("\\", "/")
    if s.startswith("//"):
        s = "//" + s[2:].replace("//", "/")
    else:
        s = s.replace("//", "/")
    if len(s) > 1:
        s = s.rstrip("/")
    return s


def candidate_vaults():
    """按平台给出候选仓库路径（去重保序）。"""
    seen, out = set(), []
    env = os.environ.get("VAULT_DIR")
    if env:
        out.append(norm(env))
        seen.add(norm(env))
    for p in DEFAULT_PATHS:
        n = norm(p)
        if n not in seen and os.path.isdir(n):
            out.append(n)
            seen.add(n)
    # 当前目录向上找
    cur = norm(os.getcwd())
    while cur and cur != "/" and cur.count("/") >= 1:
        if os.path.isdir(os.path.join(cur, ".git")) and cur not in seen:
            out.insert(0, cur)
            seen.add(cur)
            break
        parent = os.path.dirname(cur)
        if parent == cur:
            break
        cur = parent
    return out


def capability_report():
    """探测本机能力，供脚本决定可用策略。"""
    caps = {
        "platform": platform_name(),
        "platform_label": platform_label(),
        "is_windows": IS_WINDOWS,
        "is_android": IS_ANDROID_PROOT,
        "has_git": shutil.which("git") is not None,
        "has_gh": shutil.which("gh") is not None,
        "has_python": True,
        "default_net_timeout": DEFAULT_NET_TIMEOUT,
        "candidate_vaults": candidate_vaults(),
    }
    if caps["has_git"]:
        import subprocess
        try:
            p = subprocess.run(["git", "--version"], capture_output=True, text=True, timeout=15)
            caps["git_version"] = (p.stdout or "").strip()
        except Exception:  # noqa: BLE001
            caps["git_version"] = None
    if caps["has_gh"]:
        import subprocess
        try:
            p = subprocess.run(["gh", "--version"], capture_output=True, text=True, timeout=15)
            caps["gh_version"] = (p.stdout or "").strip().split(chr(10))[0]
        except Exception:  # noqa: BLE001
            caps["gh_version"] = None
    return caps
