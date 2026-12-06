# The Ten Gates in Detail

Part of reviewing-ai-written-code. Each gate names the failure it catches, so you can tell whether skipping it is a real risk for this change.

## Phase 1 — PR 前 (before the PR exists)

### Gate 1 · AI runs the product

**Failure caught:** code that compiles, passes unit tests, and does not actually work.

The AI must be able to start the product and check it itself. Give it the tools: run the program, open the page, take screenshots, drive the UI. The point of this gate is not the check — it is that the AI can check at all.

A gate-1 answer that only says "tests pass" has not answered this gate. Tests passing is gate 3.

If the AI cannot run the product (no tools, no access, or it is 11pm and you are the one awake), **run it yourself**. The gate requires that the product was actually exercised and that the evidence is inspectable — not that an AI did the exercising. Running it yourself is slower, never optional.

### Gate 2 · Fresh-context quality review

**Failure caught:** the authoring agent rationalising its own defects.

Reviewer gets the goal and the diff. Not the authoring conversation, not the plan, not the intermediate reasoning.

Why: an agent re-reading its own code does not see the code, it sees its intent. When it finds a defect it recognises "I meant to do that" and reclassifies the defect as a design decision. A fresh context has no intent to defend.

Two things the authoring agent is still good for:
- **Handoff note** — original requirement, what was explicitly out of scope, rejected alternatives and why, known uncertainties.
- **Answering questions** — when the new reviewer asks "why is this written this way". **An answer that does not hold up is a finding.**

## Phase 2 — PR 中 (between PR and merge)

### Gate 3 · CI

**Failure caught:** mechanical breakage.

Lint, type check, multi-platform tests, build. The rule for what belongs here: **anything that does not need AI and can run automatically.** Do not spend review attention on what a machine can settle.

### Gate 4 · AI review

**Failure caught:** semantic defects — wrong goal, poor fit with the existing system, collateral damage.

Three steps, in order:

1. **Discover** — check three angles: does it meet the goal, does it fit the existing system, does it affect anything else.
2. **Filter** — drop noise by rule, not by feel: style inconsistency, redundant code, anything most developers would not ask to change. Encode the decision as a filter rule so it is dropped automatically instead of argued every time.
3. **Resolve** — every surviving comment is answered.

**Every comment must reach a terminal state: fixed, closed with a stated reason, or `accepted` (deferred with an owner and a date). One comment in no terminal state blocks the PR.** This is the gate's hard rule; it is what makes the loop terminate honestly rather than by exhaustion.

`accepted` is a legitimate terminal state and the loop cannot converge without it — a fixer only has capacity for a few comments per round, so "must be fixed" degenerates into "must be fixed eventually", and the loop runs forever. But `accepted` is **not** a pass: it defers the defect, it does not resolve it, and a `green` result requires every blocking comment to be terminal (not merely deferred). Who may grant `accepted` on a major finding is the loop's real exit valve — if the author can self-accept, the loop terminates by capitulation rather than by judgment.

### Gate 5 · Security review

**Failure caught:** vulnerabilities that pass functional review.

A separate automated pass, its own scope. Same blocking rule as gate 4: any unresolved finding blocks the merge.

### Gate 6 · Risk-tier approval

**Failure caught:** uniform review effort — a typo fix gets the same scrutiny as a billing change.

Tier by **the change's risk**, not by the reviewer's opinion of individual comments:

| Tier | Typical change | Approval |
|---|---|---|
| Low | docs, copy, internal-only tooling | none — automated gates suffice |
| Medium | ordinary product change, caching, auto-update | one person |
| High | core logic, billing, anything whose failure is expensive | two people |

Do not confuse this with comment severity. A comment's severity is about the comment; the tier is about the change. Conflating them is a common improvised-process error.

## Phase 3 — 合并时 (at merge)

### Gate 7 · Merge queue

**Failure caught:** changes that pass alone and break together.

The PR is not merged directly. It enters a queue; when its turn comes the system merges it with the **latest** main, re-runs tests, and only then merges for real. The next PR is then tested against a main that already contains the previous one.

This catches the class of failure where a PR is green in isolation but red once combined with what landed before it.

## Phase 4 — 合并后 (after merge)

### Gate 8 · Feature flag

**Failure caught:** a defect that only shows up under real usage.

Ship the code behind a flag. Open it to internal daily users first — they hit the product hardest, so problems surface before customers see them. Open to everyone only after that soaks.

### Gate 9 · Staged rollout

**Failure caught:** a bad build reaching the whole user base at once.

Two channels: **latest** (early adopters) and **stable**. New versions go to latest first; after a soak (in the reported practice, about a weekend) the team promotes to stable.

### Gate 10 · Observe and roll back

**Failure caught:** a defect that slipped through every gate.

Two responses, in order of speed:
1. **Turn the flag off** — remote, immediate, no rebuild. This is why gate 8 exists.
2. **Re-release** — when the flag cannot fix it, build a clean version and ship it.

## Using the table

Fill in all ten rows for the change at hand. A blank row is not "not applicable" by default — it is a decision you have not made.

For a genuinely small change, the honest answer may be "gates 3–7 automated, gate 6 = low tier, gates 8–9 not needed because there is no user-visible behaviour". That is fine. What is not fine is leaving the row blank and calling the review complete.
