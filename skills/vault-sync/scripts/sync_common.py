# -*- coding: utf-8 -*-
"""笔记库同步 —— 共用模块。

被 sync-status.py / sync-pull.py / sync-push.py 复用，避免三份脚本各写一遍
「找仓库根 / 跑 gh / 跑 git / 判定分歧」这类高度重复的逻辑。

设计要点
--------
1. **gh 优先**：远程侧信息（默认分支、最新提交、compare、仓库体积）走 gh API，
   比 git fetch 更轻，而且不依赖本地 fetch 状态。gh 不可用时自动降级到 git。
2. **只读安全**：除 push 之外的所有操作都不改动仓库；push 也先做安全检查。
3. **可跨端**：不硬编码路径，仓库根由 git rev-parse 或 --vault 参数决定。
"""

import json
import os
import shutil
import subprocess
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import sync_platform as P

# ---------------------------------------------------------------- 基础执行

DEFAULT_TIMEOUT = P.DEFAULT_NET_TIMEOUT


def run(cmd, cwd=None, timeout=120):
    """执行命令，返回 (returncode, stdout, stderr)。永不抛异常。"""
    try:
        p = subprocess.run(
            cmd, cwd=cwd, capture_output=True, text=True,
            encoding="utf-8", errors="replace", timeout=timeout,
        )
        return p.returncode, (p.stdout or "").strip(), (p.stderr or "").strip()
    except FileNotFoundError:
        return 127, "", "命令不存在: %s" % cmd[0]
    except subprocess.TimeoutExpired:
        return 124, "", "命令超时(%ss): %s" % (timeout, " ".join(cmd))
    except Exception as e:  # noqa: BLE001
        return 1, "", str(e)


# 让 git 原样输出中文路径，而不是转成 \351\242\206 这种八进制转义
_GIT_SAFE = ["-c", "core.quotepath=false"]


def git(args, cwd, timeout=120):
    return run(["git"] + _GIT_SAFE + args, cwd=cwd, timeout=timeout)


def gh(args, timeout=120):
    return run(["gh"] + args, timeout=timeout)


def have(cmd):
    return shutil.which(cmd) is not None


# ---------------------------------------------------------------- 仓库定位

def find_vault(start=None):
    """定位笔记库根目录。

    优先级: 显式参数 > 环境变量 VAULT_DIR > 从 start(默认 cwd) 向上找 .git
    """
    if start:
        p = os.path.abspath(start)
        if os.path.isdir(os.path.join(p, ".git")):
            return P.norm(p)
        # 允许传入子目录
        rc, out, _ = git(["rev-parse", "--show-toplevel"], cwd=p)
        if rc == 0 and out:
            return P.norm(out)
        return None

    # 无参数：按平台候选路径 + cwd 向上查找
    cands = P.candidate_vaults()
    for c in cands:
        if os.path.isdir(os.path.join(c, ".git")):
            return c
    return None


def platform_caps():
    """本机能力快照（平台、工具版本、默认超时）。"""
    return P.capability_report()


# ---------------------------------------------------------------- 仓库信息

def repo_info(vault):
    """收集本地 + 远程的仓库基本信息。"""
    info = {"vault": vault, "ok": True, "errors": []}

    rc, out, err = git(["rev-parse", "--abbrev-ref", "HEAD"], cwd=vault)
    info["branch"] = out if rc == 0 else None
    if rc != 0:
        info["errors"].append("读取当前分支失败: %s" % err)

    rc, out, err = git(["remote", "get-url", "origin"], cwd=vault)
    info["remote_url"] = out if rc == 0 else None
    if rc != 0:
        info["errors"].append("读取 origin 地址失败: %s" % err)

    # owner/repo —— 从 remote url 解析，供 gh 用
    info["repo_slug"] = parse_slug(info.get("remote_url"))

    rc, out, _ = git(["rev-parse", "--short", "HEAD"], cwd=vault)
    info["head"] = out if rc == 0 else None

    rc, out, _ = git(["log", "-1", "--format=%H%x09%an%x09%ad%x09%s", "--date=iso"], cwd=vault)
    if rc == 0 and out:
        parts = out.split("\t")
        if len(parts) == 4:
            info["head_full"], info["head_author"], info["head_date"], info["head_subject"] = parts

    return info


def parse_slug(url):
    """从 git remote url 解析 owner/repo。"""
    if not url:
        return None
    u = url.strip()
    if u.endswith(".git"):
        u = u[:-4]
    if u.startswith("git@"):
        # git@github.com:owner/repo
        tail = u.split(":", 1)[-1]
    elif "://" in u:
        tail = u.split("://", 1)[1]
        tail = tail.split("/", 1)[1] if "/" in tail else ""
    else:
        tail = u
    tail = tail.strip("/")
    return tail if tail.count("/") == 1 else None


# ---------------------------------------------------------------- 状态对比

def gh_available(vault=None):
    """gh 是否可用且已登录。"""
    if not have("gh"):
        return False, "gh 未安装"
    rc, out, err = gh(["auth", "status"], timeout=30)
    if rc != 0:
        return False, "gh 未登录: %s" % (err or out)[:120]
    return True, "ok"


def remote_head(slug):
    """用 gh 取远程默认分支的最新提交。"""
    rc, out, err = gh([
        "api", "repos/%s/commits?per_page=1" % slug,
        "--jq", '.[0] | .sha + "\t" + .commit.author.date + "\t" + (.commit.message | split("\n")[0])',
    ])
    if rc != 0 or not out:
        return None, err
    parts = out.split("\t")
    if len(parts) < 3:
        return None, "解析失败: %s" % out[:80]
    return {"sha": parts[0], "short": parts[0][:7], "date": parts[1], "subject": parts[2]}, None


def compare(slug, base, head):
    """用 gh compare API 比较两个 ref。返回 ahead/behind/status。"""
    rc, out, err = gh([
        "api", "repos/%s/compare/%s...%s" % (slug, base, head),
        "--jq", '{status:.status, ahead:.ahead_by, behind:.behind_by, total:.total_commits}',
    ])
    if rc != 0 or not out:
        return None, err
    try:
        return json.loads(out), None
    except json.JSONDecodeError:
        return None, "compare 返回非 JSON: %s" % out[:120]


def local_ahead_behind(vault, branch, remote_ref=None):
    """用 git 算本地与远程的领先/落后（依赖已 fetch 的 remote ref）。"""
    remote_ref = remote_ref or ("origin/%s" % branch)
    rc, out, err = git(["rev-list", "--left-right", "--count", "HEAD...%s" % remote_ref], cwd=vault)
    if rc != 0:
        return None, err
    parts = out.split()
    if len(parts) != 2:
        return None, "解析失败: %s" % out
    return {"ahead": int(parts[0]), "behind": int(parts[1])}, None


def working_tree(vault):
    """工作区改动清单。返回 (dirty_list, has_uncommitted)。"""
    rc, out, err = git(["status", "--porcelain"], cwd=vault)
    if rc != 0:
        return [], False, err
    lines = [l for l in out.split("\n") if l.strip()]
    return lines, bool(lines), None


def unpushed(vault, branch):
    """本地未推送的提交列表。"""
    rc, out, err = git(["log", "--oneline", "origin/%s..HEAD" % branch], cwd=vault)
    if rc != 0:
        return [], err
    return [l for l in out.split("\n") if l.strip()], None


def stash_list(vault):
    rc, out, _ = git(["stash", "list"], cwd=vault)
    return [l for l in out.split("\n") if l.strip()] if rc == 0 else []


# ---------------------------------------------------------------- 输出

def hr(char="=", n=58):
    return char * n


def print_header(title):
    print(hr())
    print(title)
    print(hr())


def rel(path, vault):
    try:
        return os.path.relpath(path, vault)
    except Exception:  # noqa: BLE001
        return path


def human_size(num_bytes):
    if num_bytes is None:
        return "n/a"
    for unit in ("B", "KB", "MB", "GB"):
        if num_bytes < 1024:
            return "%.1f %s" % (num_bytes, unit)
        num_bytes /= 1024.0
    return "%.1f TB" % num_bytes
