---
name: dev-flow
description: "Plan, implement, review, and deliver features across Codex and Claude Code. Use for specs and tickets, choosing agents, reviewing a feature or a colleague's branch, independent correctness or simplification reviews, and handing selected findings to Claude Code."
---

# Dev flow

Matt Pocock's main flow, which `/ask-matt` routes, split across two harnesses: Codex plans and Claude Code builds.
The `.scratch/` files defined by `~/.agents/skills/orca-tickets/issue-tracker.md`, or a repository's own tracker,
are the contract between them.

Start each fresh session with `/dev-flow` in Claude Code or `$dev-flow` in Codex, plus whatever I already know. The
prompt carries only the current state (such as "the PR is merged") and that session's limits, never this skill's steps.

## Intake

Before any phase work, fill this table. Infer each input from the working directory, `.task-workspace.json`, Git
(current branch, default branch, remotes), and `.scratch/`; then ask only for what is still missing or ambiguous, in
one numbered round with your inferred or recommended value as the default. When nothing is missing, state the inputs
in one line and start. Without a named phase, propose one from the state: no spec means planning, unresolved tickets
mean execution, all tickets resolved mean review, an open PR means delivery, and a merged PR means close-out.

| Phase | Inputs | Usually inferred from |
|---|---|---|
| planning | goal; repositories in scope; level (initiative, epic, or single session); constraints or deadline | workspace goal and repositories; level from the goal's size |
| execution | spec path; integration branch; target branch | the one `.scratch/<feature>/spec.md`; `feat/<feature>`; the default branch |
| review | spec, repositories, integration and target branches, requested focus | execution inputs per repository, or a named review round for follow-up |
| peer review | repositories, branch, target, spec, requested focus | PR or user scope, current branch, PR base or `dev` when it exists, linked spec |
| delivery | integration branch; target branch; ticket or issue link (optional) | current branch; target from review |
| close-out | merged PR link or merge commit | the remote target branch containing the integration branch |

## Levels

| Level | Artifact | Harness | Skills |
|---|---|---|---|
| Initiative: too big or foggy for one session | `.scratch/<effort>/map.md` and decision tickets | Codex | `/wayfinder` |
| Epic: a buildable feature that spans sessions | `.scratch/<feature>/spec.md` | Codex | `/grill-with-docs`, then `/to-spec` |
| Task | `.scratch/<feature>/issues/NN-<slug>.md` | Codex | `/to-tickets`, then `orca-tickets` |
| Incoming bug or request | a ticket moved to `ready-for-agent` | Codex | `/triage` |
| Execution | one integration branch, one merge per ticket | Claude Code | `/implement-spec`, or `/implement` for one ticket |
| Review | Spec, Standards and Quality, then independent review | Claude Code, then Codex | `/code-review`, `/ponytail-review`, `$dev-flow review` |
| Delivery | a Bitbucket PR | Claude Code | `/pr` for the body |
| Upkeep | fixes to checks, standards, and steering files | either | `/retro`, `/ponytail-debt`, `/ponytail-audit` |

## Planning in Codex

- Codex stops at approved tickets and does not edit code.
- Keep `/grill-with-docs`, `/to-spec`, and `/to-tickets` in one session. Record decisions the spec cannot hold as
  ADRs or `GLOSSARY.md` entries while grilling; the spec and tickets are then the whole handoff, without `/handoff`.
- Grilling ends only when the frontier is empty and I confirm it, never because you have enough to write the spec.
  Before `/to-spec`, show a decision ledger that marks each decision as chosen by me, taken by default, or open, and
  ask whether the scope is closed. Run `/to-spec` only after I say yes with no open items, copy the ledger into the
  spec, and keep the spec at `Status: needs-info` until then.
- Before showing me the spec or the tickets, run a ponytail pass on them and report what it cut:
  - Apply the `ponytail` skill's ladder to every requirement. Each one traces to a ledger decision or to the goal and
    names what it reuses; list each cut under Out of Scope with one line of why.
  - Every acceptance criterion is a check someone can run, with concrete input, expected output or state, and where
    to observe it. Rewrite or cut criteria such as "works correctly", "is robust", "handles errors", or "is fast".
  - Each criterion belongs to exactly one ticket, and each ticket has only the criteria its own change satisfies.
  - A ticket that only prepares for another (an interface, a flag, scaffolding) merges into the ticket that uses it.
- Before `/to-spec`, when the feature crosses components or moves money, spawn the `platform_lens`,
  `security_lens`, and `reliability_lens` agents on the draft and grill me only on their open questions.
- After I approve the tickets, move planning drafts outside `.scratch/` (plans, spec drafts, ticket drafts) into
  `.scratch/<feature>/drafts/`, so the spec and tickets are the only planning files left in the workspace.
- Assign one persona per ticket using the `Persona:` line. Choose from `backend-go`, `fullstack-typescript`,
  `platform-engineer`, `devops`, `security-engineer`, `data-engineer`, `bi-engineer` and `implementer`.
  A ticket that needs two personas is two tickets.
- Choose `fullstack-typescript` for TypeScript application logic on Cloudflare Workers, React frontends,
  or one feature spanning both. This covers the Backoffice API, Panel, Warp and Hub when applicable.
  Route Go services to `backend-go`, deployments, DNS and CI to `devops`, and Terraform or Kubernetes
  configuration to `platform-engineer`.
  Apply this rule to new tickets, missing personas and direct delegation. Preserve explicit assignments.
  Use `implementer` for general work without a matching specialist and for integration merges.
- Mark a ticket `Risk: high`, followed by a one-line reason, only when its own change moves money or changes
  concurrency, data migrations, or auth; otherwise write `Risk: normal`. Documentation-only tickets are never high.
- Plan at `xhigh` effort; use `ultra` only to fan out parallel research.

## Building in Claude Code

- Start with `/implement-spec .scratch/<feature>/spec.md`, in a fresh session.
- The orchestrator reads only the spec, the tickets, and the `AGENTS.md` or `CLAUDE.md` files. Drafts, research
  notes, and code exploration go to an `Explore` subagent that returns pointers.
- When a ticket has no `Persona:` line, choose one from the code it touches, write it into the ticket, and say so in
  the report; add `Risk: high` the same way when the ticket meets that rule.
- Single-session work stays in Claude Code: `/grill-with-docs`, then `/implement`. If it outgrows the session, run
  `/to-spec` and `/to-tickets` there while the grilling is still in context, then continue in fresh sessions.
- Hard bugs go to `/diagnosing-bugs`; pipeline failures go to the `devops` persona.

| Role | Agent | Model |
|---|---|---|
| Orchestrator: frontier, merges, decisions | main session | Opus |
| Exploration notes for the tickets | `Explore` | its default |
| One ticket, by its `Persona:` line | `backend-go`, `fullstack-typescript`, `platform-engineer`, `devops`, `security-engineer`, `data-engineer`, `bi-engineer`, or `implementer` | Sonnet |
| Merger into the integration branch | `implementer` | Sonnet |
| Spec and Standards axes of `/code-review` | `validator`, one per axis | Sonnet |
| Quality axis, the `/ponytail-review` checklist | `validator` | Sonnet |
| Try to refute each selected finding | `verifier`, one per finding | Haiku for local facts, Sonnet for multi-step behavior, concurrency, authorization, recovery or cross-component contracts |
| Fix lean and smell findings | `simplifier` | Sonnet |
| Fix bug findings | the ticket's persona | Sonnet |
| Extra review on `Risk: high` | `security-reviewer` and `reliability-reviewer` | Opus and Sonnet |
| Extra review when the diff touches SQL, SQLX, migrations, or embedded queries | `sql-reviewer` | Sonnet |
| Escalation | the same agent with `model: fable` | Fable |

- Escalate to Fable only for a ticket whose implementer failed twice, or for the security review of a `Risk: high`
  diff. Fable bills to usage credits at about 2.5 times the Opus price, so it is never a default.
- Run implementers with `isolation: worktree`. Those worktrees start from the default branch, so each implementer
  resets onto the integration branch first, as `/implement-spec` requires.
- Keep subagent reports to pointers (commits, files, ticket paths) so the orchestrator stays in its smart zone.
- Keep one session per phase or feature and `/clear` between unrelated work; the auto-compact window caps a session
  as a backstop, not a plan.
- Keep a workflow under 20 agents, and use ultracode only when I ask for it.
- When the `orca` CLI is on `PATH`, mirror the feature's stage on its worktrees with
  `orca worktree set --worktree path:<worktree> --workspace-status <in-progress|in-review|completed>` and the open
  frontier in `--comment`. Skip this silently when the CLI is missing or a call fails; `.scratch/` stays the source
  of truth.
- Use Orca workers through the `orca-tickets` skill instead of subagents when tickets are long or I want to watch
  each one in its own pane.

## Review and delivery

Read [references/review.md](references/review.md) for review, peer review, applying findings or final verification.
Keep planning and implementation independent of the review procedure until those steps.

- On my own delivery, Claude Code runs Spec, Standards and Quality first. Once those pass, Codex independently
  reviews the integration branch. For a colleague's branch, go directly to read-only peer review.
- Both `review` and `peer review` cover correctness. Add independent simplification by default for ticketed epics
  or changes spanning repositories, except documentation-only or generated-only diffs.
  An explicit full review (`review completo`) requests both analyses even for one repository.
  `correctness review` and `simplification review` each select just that analysis, regardless of size.
- Only correctness determines the technical verdict. I select the findings to address on my own delivery.
  Claude Code verifies and applies that selection. Codex checks the resulting changes before delivery.
- The local tracker closes work with `Status: resolved`, so `/implement-spec` opens no PR. Push the integration
  branch, write the body with `/pr`, and open the PR in Bitbucket. Do not install `gh` for this.
- At delivery, append a `## Flow metrics` section to the spec: dates of the first grilling and the PR, Codex and
  Claude sessions used, questions or fixes about already-decided items, and review findings raised versus those that
  survived the `verifier`. For dedicated simplification reviews include the counts and gains defined in the review reference.
- After the merge, close out in a fresh session: confirm every workspace commit is on the remote source branch and
  every ticket is `Status: resolved`, write the flow metrics, run `/retro`, then report whether the workspace can go
  to `task-workspace-archive` without archiving it, since archiving moves `.scratch/` out of the worktree.
- In `/retro`, also run `/ponytail-debt` and turn shortcuts with no upgrade trigger into `needs-triage` tickets.
- My gates: scope after grilling, seams in `/to-spec`, the breakdown in `/to-tickets`, review findings, and the merge.
