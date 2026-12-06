# -*- coding: utf-8 -*-
"""笔记库推送 —— 带安全检查的提交与推送。

流程
----
1. 检查 gh 登录状态（push 前确认凭据可用）
2. 检查是否落后远程 —— 落后时拒绝推送，避免被拒或制造分叉
3. 列出工作区改动，确认要提交什么
4. git add -A + commit
5. git push
6. 用 gh 复核远程 HEAD 是否已更新到本地提交

用法
----
    python sync-push.py                              # 预演：只看会提交什么
    python sync-push.py --apply -m "docs: 更新笔记"   # 真正提交并推送
    python sync-push.py --apply -m "msg" --no-pull-check  # 跳过落后检查（不推荐）
    python sync-push.py --apply -m "msg" --timeout 300

退出码
------
    0 = 推送成功 / 无需推送
    1 = 拒绝执行（落后远程 / 提交失败 / 推送失败）
    2 = 环境错误
"""

import argparse
import os
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import sync_common as C


def main():
    ap = argparse.ArgumentParser(description="笔记库提交与推送")
    ap.add_argument("--apply", action="store_true", help="真正执行（默认只预演）")
    ap.add_argument("-m", "--message", default=None, help="提交信息")
    ap.add_argument("--vault", default=None, help="仓库路径")
    ap.add_argument("--timeout", type=int, default=C.DEFAULT_TIMEOUT,
                    help="网络操作超时秒数，默认 Windows 300 / 移动端 600")
    ap.add_argument("--no-pull-check", action="store_true", help="跳过落后远程检查")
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

    C.print_header("笔记库推送  [%s]  分支 %s" % ("执行" if a.apply else "预演", branch))
    print("仓库: %s" % vault)
    print()

    # ---------- 1. gh 凭据
    if not a.no_gh:
        ok, msg = C.gh_available(vault)
        print("== gh 凭据: %s" % ("可用" if ok else "不可用（%s）" % msg))
        if not ok and a.apply:
            print("   注意: gh 不可用不影响 git push（走 Git Credential Manager），继续。")
        print()

    # ---------- 2. 落后检查
    if not a.no_pull_check:
        print("== fetch 并检查远程是否有新提交")
        rc, out, err = C.git(["fetch", "origin", "--prune"], cwd=vault, timeout=a.timeout)
        if rc != 0:
            print("   警告: fetch 失败（%s），跳过落后检查" % (err or out)[:120])
        else:
            ab, _ = C.local_ahead_behind(vault, branch)
            behind = ab.get("behind", 0) if ab else 0
            ahead = ab.get("ahead", 0) if ab else 0
            print("   领先 %d / 落后 %d" % (ahead, behind))
            if behind > 0:
                print()
                print("拒绝推送: 远程有 %d 个新提交，先拉取再推送。" % behind)
                print("建议: python sync-pull.py --apply")
                return 1
        print()

    # ---------- 3. 工作区
    dirty, has_dirty, err = C.working_tree(vault)
    if err:
        print("错误: 读取工作区失败: %s" % err, file=sys.stderr)
        return 2

    if has_dirty:
        print("== 工作区改动 (%d 项):" % len(dirty))
        for l in dirty[:30]:
            print("   " + l)
        if len(dirty) > 30:
            print("   ... 另有 %d 项" % (len(dirty) - 30))
        print()
    else:
        print("工作区干净，没有需要提交的内容。")
        # 可能还有未推送的历史提交
        pending, _ = C.unpushed(vault, branch)
        if pending:
            print()
            print("但有 %d 个已提交未推送:" % len(pending))
            for l in pending[:10]:
                print("   " + l)
            if not a.apply:
                print()
                print("以上为预演。加 --apply 执行推送。")
                return 0
            return do_push(vault, branch, a)
        return 0

    # ---------- 4. 提交信息
    msg = a.message
    if not msg:
        if a.apply:
            print("错误: 执行推送必须提供提交信息 -m。", file=sys.stderr)
            return 1
        msg = "<需要 -m 指定>"
    print("== 提交信息")
    print("   " + msg)
    print()

    if not a.apply:
        print("以上为预演。加 --apply -m \"<说明>\" 执行实际提交与推送。")
        return 0

    # ---------- 5. add + commit
    print("== git add -A")
    rc, out, err = C.git(["add", "-A"], cwd=vault)
    if rc != 0:
        print("错误: add 失败: %s" % (err or out), file=sys.stderr)
        return 1
    print("   ok")
    print()

    print("== git commit")
    rc, out, err = C.git(["commit", "-m", msg], cwd=vault)
    if rc != 0:
        print("错误: commit 失败: %s" % (err or out), file=sys.stderr)
        return 1
    for l in (out or "").split("\n")[:6]:
        if l.strip():
            print("   " + l)
    print()

    return do_push(vault, branch, a)


def do_push(vault, branch, a):
    print("== git push origin %s （超时 %ss）" % (branch, a.timeout))
    rc, out, err = C.git(["push", "origin", branch], cwd=vault, timeout=a.timeout)
    combined = (out or "") + (err or "")
    if rc != 0:
        print("错误: push 失败: %s" % combined[:400], file=sys.stderr)
        return 1
    for l in combined.split("\n"):
        if l.strip():
            print("   " + l)
    print()

    # ---------- 6. gh 复核
    rc, out, _ = C.git(["rev-parse", "--short", "HEAD"], cwd=vault)
    local_head = out
    print("== 复核")
    print("   本地 HEAD: %s" % local_head)

    slug = C.parse_slug(_remote_url(vault))
    if slug and not a.no_gh:
        rh, err = C.remote_head(slug)
        if rh:
            print("   远程 HEAD: %s" % rh["short"])
            if rh["sha"].startswith(local_head) or local_head.startswith(rh["short"]):
                print("   ✓ 远程已更新到本地提交")
            else:
                print("   ! 远程 HEAD 与本地不一致，可能有延迟或推送未生效")
        else:
            print("   远程 HEAD: 查询失败 (%s)" % err)
    print()
    print(C.hr("-"))
    print("推送完成。")
    return 0


def _remote_url(vault):
    rc, out, _ = C.git(["remote", "get-url", "origin"], cwd=vault)
    return out if rc == 0 else None


if __name__ == "__main__":
    sys.exit(main())
