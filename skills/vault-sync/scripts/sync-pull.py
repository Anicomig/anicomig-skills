# -*- coding: utf-8 -*-
"""笔记库拉取 —— 安全快进合并，绝不制造冲突。

流程（对齐手机端实测可用的顺序）
--------------------------------
1. 检查工作区是否干净 —— 脏工作区默认拒绝拉取，避免覆盖本地改动
2. git fetch --prune（带超时，手机网络慢）
3. 用 gh compare / git log 列出**将要拉下来的提交**
4. 用 git diff --name-status 列出**将要变动的文件**
5. 判定是否可快进：落后且未分叉才 pull --ff-only
6. 拉完汇报结果

用法
----
    python sync-pull.py                  # 预演：只看会发生什么
    python sync-pull.py --apply          # 真正拉取
    python sync-pull.py --apply --stash  # 工作区脏时先 stash 再拉，拉完尝试恢复
    python sync-pull.py --timeout 300    # 网络慢时加大超时（秒）

退出码
------
    0 = 已是最新 / 拉取成功
    1 = 拒绝执行（脏工作区 / 已分叉 / 快进失败）
    2 = 环境错误
"""

import argparse
import os
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import sync_common as C


def main():
    ap = argparse.ArgumentParser(description="笔记库安全拉取")
    ap.add_argument("--apply", action="store_true", help="真正执行（默认只预演）")
    ap.add_argument("--stash", action="store_true", help="工作区脏时先 stash")
    ap.add_argument("--vault", default=None, help="仓库路径")
    ap.add_argument("--timeout", type=int, default=C.DEFAULT_TIMEOUT,
                    help="网络操作超时秒数，默认 Windows 300 / 移动端 600")
    ap.add_argument("--no-gh", action="store_true", help="不调用 gh")
    a = ap.parse_args()

    vault = C.find_vault(a.vault)
    if not vault:
        print("错误: 找不到 git 仓库。", file=sys.stderr)
        return 2

    info = C.repo_info(vault)
    branch = info.get("branch")
    if not branch:
        print("错误: 无法确定当前分支。", file=sys.stderr)
        return 2

    C.print_header("笔记库拉取  [%s]  分支 %s" % ("执行" if a.apply else "预演", branch))
    print("仓库: %s" % vault)
    print()

    # ---------- 1. 工作区检查
    dirty, has_dirty, err = C.working_tree(vault)
    stashed = False
    if err:
        print("错误: 读取工作区失败: %s" % err, file=sys.stderr)
        return 2
    if has_dirty:
        print("工作区有 %d 项改动:" % len(dirty))
        for l in dirty[:20]:
            print("  " + l)
        if len(dirty) > 20:
            print("  ... 另有 %d 项" % (len(dirty) - 20))
        print()
        if not a.stash:
            print("拒绝拉取: 工作区不干净。先提交，或加 --stash 让我暂存后拉取。")
            return 1
        if a.apply:
            rc, out, e = C.git(["stash", "push", "-u", "-m", "vault-sync auto-stash before pull"], cwd=vault)
            if rc != 0:
                print("错误: stash 失败: %s" % e, file=sys.stderr)
                return 1
            stashed = True
            print("已暂存本地改动（stash）。")
        else:
            print("[预演] 将暂存本地改动。")
        print()

    # ---------- 2. fetch
    print("== fetch origin --prune （超时 %ss）" % a.timeout)
    rc, out, err = C.git(["fetch", "origin", "--prune"], cwd=vault, timeout=a.timeout)
    if rc != 0:
        print("错误: fetch 失败: %s" % (err or out), file=sys.stderr)
        return 1
    print("   ok")
    print()

    # ---------- 3. 将要拉取的提交
    rc, out, _ = C.git(["log", "--oneline", "%s..origin/%s" % (branch, branch)], cwd=vault)
    incoming = [l for l in out.split("\n") if l.strip()] if rc == 0 else []

    # ---------- 4. 将要变动的文件
    rc, out, _ = C.git(["diff", "--name-status", "%s..origin/%s" % (branch, branch)], cwd=vault)
    changes = [l for l in out.split("\n") if l.strip()] if rc == 0 else []

    # ---------- 5. 领先/落后
    ab, _ = C.local_ahead_behind(vault, branch)
    ahead = ab.get("ahead", 0) if ab else 0
    behind = ab.get("behind", 0) if ab else 0

    print("== 对比")
    print("   本地领先 %d / 落后 %d" % (ahead, behind))
    print()

    if behind == 0 and ahead == 0:
        print("已是最新，无需拉取。")
        if stashed and a.apply:
            _restore(vault)
        return 0

    if behind == 0:
        print("远程没有新提交（本地领先 %d 个，需要的是 push 不是 pull）。" % ahead)
        if stashed and a.apply:
            _restore(vault)
        return 0

    print("== 将拉取 %d 个提交:" % len(incoming))
    for l in incoming[:15]:
        print("   " + l)
    if len(incoming) > 15:
        print("   ... 另有 %d 个" % (len(incoming) - 15))
    print()

    if changes:
        print("== 将变动 %d 个文件:" % len(changes))
        for l in changes[:30]:
            print("   " + l)
        if len(changes) > 30:
            print("   ... 另有 %d 个" % (len(changes) - 30))
        print()

    # ---------- 分叉保护
    if ahead > 0:
        print("拒绝拉取: 本地有 %d 个未推送提交，直接 pull 会造成分叉。" % ahead)
        print("建议: 先 python sync-push.py 推送，或人工 rebase 后再拉。")
        if stashed and a.apply:
            _restore(vault)
        return 1

    if not a.apply:
        print("以上为预演。加 --apply 执行实际拉取。")
        return 0

    # ---------- 6. pull --ff-only
    print("== pull --ff-only origin %s （超时 %ss）" % (branch, a.timeout))
    rc, out, err = C.git(["pull", "--ff-only", "origin", branch], cwd=vault, timeout=a.timeout)
    if rc != 0:
        print("错误: 快进失败: %s" % (err or out), file=sys.stderr)
        if stashed:
            _restore(vault)
        return 1
    for l in (out or "").split("\n")[-8:]:
        if l.strip():
            print("   " + l)
    print()

    # ---------- 结果
    rc, out, _ = C.git(["log", "--oneline", "-3"], cwd=vault)
    print("== 拉取完成，当前最近 3 个提交:")
    for l in out.split("\n"):
        if l.strip():
            print("   " + l)

    if stashed:
        _restore(vault)
    return 0


def _restore(vault):
    print()
    print("== 恢复暂存的本地改动")
    rc, out, err = C.git(["stash", "pop"], cwd=vault)
    if rc != 0:
        print("   注意: stash pop 有冲突，改动仍在 stash 里，请手动处理: %s" % (err or out)[:200])
        print("   查看: git stash list / git stash show -p stash@{0}")
    else:
        print("   已恢复")


if __name__ == "__main__":
    sys.exit(main())
