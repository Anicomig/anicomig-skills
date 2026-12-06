---
name: reviewing-ai-written-code
description: Use when AI writes most of a codebase's changes and you must decide which review steps stay human, when an AI review loop keeps surfacing new comments without converging, when self-review by the authoring agent is unreliable, or when designing a release pipeline for mostly AI-generated code.
---

# Reviewing AI-Written Code

## Overview

When an AI agent writes most of the code, the bottleneck becomes "how do we know it is right". This is the four-phase, ten-gate pipeline used by Anthropic's Claude Code team — where **~90% of the code is AI-written**.

**Core principle:** AI executes, humans decide and answer for it.

**The trap:** asked to design AI code review, an agent improvises something plausible — fresh reviewer, triage list, round cap — and silently omits what makes it *measurable*. Improvised review feels rigorous and is unfalsifiable.

## The Ten Gates

Fill this in. **A blank row is an unhandled risk, not a non-applicable one.**

| # | Phase | Gate | Who | Required answer |
|---|---|---|---|---|
| 1 | PR 前 | Product actually runs | AI, or you if the AI cannot | Which command, what proves it |
| 2 | PR 前 | Fresh-context review | AI (new context) | Reviewer context is new |
| 3 | PR 中 | CI | Machine | Which checks ran |
| 4 | PR 中 | AI review | AI | Discover → filter → resolve |
| 5 | PR 中 | Security review | Machine | No unresolved finding |
| 6 | PR 中 | Risk-tier approval | Human | Tier + approver count |
| 7 | 合并时 | Merge queue | System | Re-tested on latest main |
| 8 | 合并后 | Feature flag | System | Who sees it first |
| 9 | 合并后 | Staged rollout | System | Channel progression |
| 10 | 合并后 | Observe & roll back | Human + System | Fastest kill switch |

Per-gate detail and risk tiers: [references/gates.md](references/gates.md).

## Gate 2: The Reviewer Must Not Be the Author

A **new agent, fresh context**, given only the goal and the diff — never the authoring conversation.

The authoring agent reads its own code through its intent and reclassifies defects as design. A fresh context sees what the code says.

That context is still irreplaceable, for two things that are not review: a handoff note (intent, rejected options, known doubts), and answering "why is this written this way". **Where it cannot explain itself is usually where the defect is.**

## Measurement Is Not Optional

| Metric | How it is produced |
|---|---|
| **基准分** | Review set of past incidents: each = real problem + the PR that introduced it. Replay each PR; 1 point if found, else 0. Sum = baseline. |
| **无效意见率** | How authors disposed of comments (fixed = useful; "wrong"/"intentional"/"don't care" = invalid), plus review of PRs known clean. |
| **churn** | Comments raised ÷ distinct defects. Amplification. Baseline above measured 13–15× on a broken loop, 1.0× on a fixed one. |
| **一轮通过率** | Share of PRs passing round one. |

Change one thing, re-score the same set. **Keep it only if baseline rises and invalid-comment rate falls.** More recall with more noise is a regression.

Four metrics are required because any one alone is gameable: churn blocks re-labelling repeats as new, baseline recall blocks under-reporting, invalid rate blocks over-reporting, and a strict `green` definition blocks quitting early.

## Stop the Review Loop

Reviewers always find something; they never self-declare "good enough". **The termination condition must live outside the reviewer.**

Measured on a loop that ran 80 rounds: 948 "new comments" for 65 real defects — a **14.6× amplification**. It was not just slow; it was *less accurate*, because attention was consumed by repeats and one real defect was still missed. Four causes, each needing its own counter:

| Cause | Counter |
|---|---|
| No persistent identity for a comment — each round re-words it as new | Store comments with semantic matching, not string equality |
| Every round re-reviews the whole PR, so first-round issues keep resurfacing | Review the increment after the first rounds |
| No concept of "closed" — comments can only be *raised* | `accepted` (deferred with a reason) is a **legal terminal state** |
| Fixer capacity per round is small, and fixes introduce regressions | Budget by class, not by comment |

**Narrowing scope decides *when*, not *whether*.** Reviewing only the new diff after early rounds, with no backlog, loses ~31% of real defects — an unreported problem never enters the record, so it is never drained. Out-of-scope findings go to a backlog that drains each round; old-code defects do not block this PR but must get an issue.

Rules:

1. **After round 3, stop and question the design** — not another small fix.
2. **After the first rounds, review the increment** — with the backlog still draining.
3. **Report all instances of a class at once.**
4. **Never repeat a comment** already raised.
5. **Every comment reaches a terminal state**: fixed, or closed with a reason, or `accepted` with an owner and a date. **"Accepted" is not a pass** — a `green` result requires every blocking comment to be terminal.

Who may mark `accepted` is the real exit valve for the loop; if anyone can self-accept, the loop terminates by capitulation. Route major deferrals to a tech lead.

Reported: first-round pass rate **65% → 78%**.

## What Stays Human

1. **Which work should exist** — direction, taste, scope.
2. **High-risk code** — billing, auto-update, CI config.
3. **Architecture** — it becomes the template others copy.
4. **Reading the evidence** — test output, commands, screenshots. Judge sufficiency, not every line.
5. **Answering for the outcome.** AI cannot absorb blame.

## Scale the Gates, Do Not Skip Them

A low-risk change gets **cheaper versions of the same gates**, not fewer. An internal page still needs: opened with real data, a fresh-context read, CI on the commit being merged, a named approver, a kill switch you confirmed works. It does not need a percentage canary — "two colleagues click through it before the demo" is a real staged rollout at that scale.

Never scale down **gate 1 with real data**. A reporting change's characteristic failure is not a crash — it is a page that renders perfectly and shows the wrong number.

## Red Flags

- No evaluation set and no invalid-comment metric
- Reviewing AI code with the agent that wrote it
- Reviewing the whole project every round, then wondering why it never converges
- Capping rounds by feel instead of by an external checklist
- Narrowing scope to the new diff **without** a draining backlog — this silently loses ~31% of real defects
- Letting the author mark their own comments `accepted`
- Trusting the reviewer's own severity labels
- A comment marked "later" with no issue filed and no owner
- Any answer to "who reviewed this" that is not a person's name
- "It's internal, only 20 people use it, we can fix it if it breaks" — small blast radius does not shorten **detection time**. Twenty users will not file bugs; they will quietly stop using it and mention it during the demo. And "fix it when someone complains" assumes someone is awake to fix it.

## Quick Reference

| Situation | Action |
|---|---|
| Choosing a reviewer | New context, goal + diff only |
| Reviewer flooding comments | Measure invalid-comment rate before tuning recall |
| Loop will not converge | Give comments identity; add a terminal `accepted` state; drain a backlog |
| Tempted to narrow scope | Narrow *when*, keep a backlog — or lose ~31% of defects |
| Comment feels wrong | Author re-explains, or it is a defect |
| Deciding human vs AI | AI finds, human judges and owns |
| Post-merge | Flag → staged rollout → watch → kill switch |

**REQUIRED BACKGROUND:** Gate 2 and the loop rules only work if the change was verified before review. Use superpowers:verification-before-completion.
