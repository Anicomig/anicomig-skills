# -*- coding: utf-8 -*-
"""笔记库同步状态 —— 只读，不改动任何东西。

用法
----
    python sync-status.py                 # 人类可读报告
    python sync-status.py --json          # 机器可读
    python sync-status.py --vault <路径>  # 指定仓库

退出码
------
    0 = 本地与远程一致且工作区干净
    1 = 有需要处理的分歧（未提交 / 未推送 / 待拉取 / 分叉）
    2 = 环境错误（不是 git 仓库 / gh 不可用且 git 也失败）
"""

import argparse
import json
import os
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import sync_common as C


def gather(vault, use_gh=True):
    d = {"vault": vault, "warnings": [], "errors": []}

    info = C.repo_info(vault)
    d["branch"] = info.get("branch")
    d["head"] = info.get("head")
    d["head_subject"] = info.get("head_subject")
    d["head_date"] = info.get("head_date")
    d["head_author"] = info.get("head_author")
    d["remote_url"] = info.get("remote_url")
    d["slug"] = info.get("repo_slug")
    d["errors"].extend(info.get("errors", []))

    if not d["branch"]:
        d["fatal"] = "无法确定当前分支（可能是空仓库或 detached HEAD）"
        return d

    # ---- 工作区
    dirty, has_uncommitted, err = C.working_tree(vault)
    d["working_tree"] = dirty
    d["has_uncommitted"] = has_uncommitted
    if err:
        d["errors"].append("读取工作区失败: %s" % err)

    d["stashes"] = C.stash_list(vault)

    # ---- 本地未推送
    ahead_list, err = C.unpushed(vault, d["branch"])
    d["unpushed_commits"] = ahead_list

    # ---- 远程侧（gh 优先）
    gh_ok, gh_msg = (False, "跳过")
    if use_gh:
        gh_ok, gh_msg = C.gh_available(vault)
    d["gh_available"] = gh_ok
    d["gh_message"] = gh_msg

    d["remote_head"] = None
    d["compare"] = None
    d["ahead"] = None
    d["behind"] = None

    if gh_ok and d.get("slug"):
        rh, err = C.remote_head(d["slug"])
        if rh:
            d["remote_head"] = rh
        else:
            d["warnings"].append("gh 取远程最新提交失败: %s" % err)

        if d.get("head"):
            # compare(base=本地 HEAD, head=远程最新) —— 返回的 ahead 是远程领先量
            cmp, err = C.compare(d["slug"], d["head"], rh["sha"] if rh else d["branch"])
            if cmp:
                d["compare"] = cmp
                # compare(base=head, head=remote): ahead=远程领先(即本地落后)
                d["ahead"] = cmp.get("behind")
                d["behind"] = cmp.get("ahead")
            else:
                d["warnings"].append("gh compare 失败: %s" % err)
    else:
        if not gh_ok:
            d["warnings"].append("gh 不可用（%s），降级用 git 判断" % gh_msg)

    # ---- git 兜底（同时用于校验 gh 结果）
    ab, err = C.local_ahead_behind(vault, d["branch"])
    d["git_ahead"] = ab.get("ahead") if ab else None
    d["git_behind"] = ab.get("behind") if ab else None
    if ab is None and err:
        d["warnings"].append("git 本地/远程对比失败（可能从未 fetch）: %s" % err.split(chr(10))[0])

    # 以 git 为准（它基于本地已有的 remote ref，是真正能 pull 的量）
    if d["git_ahead"] is not None:
        d["ahead"] = d["git_ahead"]
        d["behind"] = d["git_behind"]

    # ---- 结论
    d["state"] = decide(d)
    return d


def decide(d):
    if d.get("fatal"):
        return "fatal"
    ahead = d.get("ahead") or 0
    behind = d.get("behind") or 0
    if ahead and behind:
        return "diverged"
    if behind:
        return "behind"
    if ahead:
        return "ahead"
    if d.get("has_uncommitted"):
        return "dirty"
    return "synced"


LABEL = {
    "synced": "已同步 —— 本地与远程一致，工作区干净",
    "dirty": "有未提交改动 —— 需要 commit",
    "ahead": "有未推送提交 —— 需要 push",
    "behind": "远程有新提交 —— 需要 pull",
    "diverged": "已分叉 —— 本地和远程各有新提交，需要人工处理",
    "fatal": "无法判定 —— 仓库状态异常",
}

HINT = {
    "synced": "无需操作。",
    "dirty": "检查改动后提交：git add -A && git commit -m \"<说明>\"",
    "ahead": "推送：python sync-push.py",
    "behind": "拉取：python sync-pull.py",
    "diverged": "先 pull --rebase 或人工合并，不要直接 push。",
    "fatal": "确认当前目录是笔记库，且不是 detached HEAD。",
}


def render(d):
    print(C.hr())
    print("笔记库同步状态")
    print(C.hr())
    print("仓库      : %s" % d["vault"])
    print("分支      : %s" % (d.get("branch") or "?"))
    print("HEAD      : %s  %s" % (d.get("head") or "?", (d.get("head_subject") or "")[:60]))
    if d.get("head_date"):
        print("提交时间  : %s  (%s)" % (d["head_date"], d.get("head_author") or ""))
    print("平台      : %s" % C.platform_caps().get("platform_label"))
    print("远程      : %s" % (d.get("remote_url") or "?"))
    print("gh        : %s" % ("可用" if d.get("gh_available") else "不可用（%s）" % d.get("gh_message")))
    print()

    if d.get("remote_head"):
        rh = d["remote_head"]
        print("远程 HEAD : %s  %s" % (rh["short"], rh["subject"][:60]))
        print("远程时间  : %s" % rh["date"])
        print()

    a, b = d.get("ahead"), d.get("behind")
    print("领先远程  : %s 个提交" % (a if a is not None else "?"))
    print("落后远程  : %s 个提交" % (b if b is not None else "?"))
    if d.get("compare"):
        c = d["compare"]
        print("gh compare: status=%s ahead_by=%s behind_by=%s" % (c.get("status"), c.get("ahead"), c.get("behind")))
    print()

    if d.get("unpushed_commits"):
        print("未推送提交:")
        for l in d["unpushed_commits"][:10]:
            print("  " + l)
        print()

    if d.get("working_tree"):
        print("工作区改动 (%d):" % len(d["working_tree"]))
        for l in d["working_tree"][:20]:
            print("  " + l)
        if len(d["working_tree"]) > 20:
            print("  ... 另有 %d 项" % (len(d["working_tree"]) - 20))
        print()
    else:
        print("工作区    : 干净")
        print()

    if d.get("stashes"):
        print("stash     : %d 条" % len(d["stashes"]))

    for w in d.get("warnings", []):
        print("[警告] " + w)
    for e in d.get("errors", []):
        print("[错误] " + e)
    if d.get("warnings") or d.get("errors"):
        print()

    st = d["state"]
    print(C.hr("-"))
    print("结论: %s" % LABEL.get(st, st))
    print("建议: %s" % HINT.get(st, ""))
    print(C.hr("-"))
    return st


def main():
    ap = argparse.ArgumentParser(description="笔记库同步状态（只读）")
    ap.add_argument("--json", action="store_true", help="输出 JSON")
    ap.add_argument("--vault", default=None, help="仓库路径，默认自动定位")
    ap.add_argument("--no-gh", action="store_true", help="不调用 gh，纯用 git")
    ap.add_argument("--platform", action="store_true", help="只打印本机平台能力，不查仓库")
    a = ap.parse_args()

    if a.platform:
        caps = C.platform_caps()
        print(C.hr())
        print("本机平台能力")
        print(C.hr())
        for k, v in caps.items():
            print("%-22s %s" % (k, v))
        return 0

    vault = C.find_vault(a.vault)
    if not vault:
        print("错误: 找不到 git 仓库。用 --vault 指定，或设置 VAULT_DIR。", file=sys.stderr)
        return 2

    d = gather(vault, use_gh=not a.no_gh)

    if a.json:
        print(json.dumps(d, ensure_ascii=False, indent=2, default=str))
    else:
        st = render(d)

    if d.get("fatal"):
        return 2
    return 0 if d["state"] == "synced" else 1


if __name__ == "__main__":
    sys.exit(main())
