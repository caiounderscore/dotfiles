# Independent review

Use the scope and mode from `SKILL.md`. One Codex coordinator owns the inputs, the technical verdict and the report.
The same procedure applies to peer review. A peer review ends with comments ready for the author.

## Fix the scope once

- Record the mode, requested focus and repositories. Honor an explicit subset. Otherwise use the delivery's
  repositories in the task workspace, or just the current repository in a standalone checkout. A matching branch
  name elsewhere is insufficient. Trace callers and consumers outside the diff as evidence only.
- Read each repository's instructions. Record the target ref and SHA, merge-base, feature ref and HEAD SHA per
  repository. Review the entire merge-base-to-HEAD diff at those commits. Note empty diffs and excluded local
  changes. Include uncommitted work only on explicit request, identifying exactly what was reviewed.
- Pin the spec, acceptance criteria and relevant decisions by path and revision or content digest. Read private
  Bitbucket documents from the authorized local checkout with `git show <sha>:<path>`. Check what the author had
  when work started. Explain later changes. Only a documented decision supersedes a requirement. Surface unresolved
  conflicts. If an input is unavailable, name the coverage gap rather than guessing or switching branches.
- Keep all reviewed repositories read-only. Use pinned objects or check remote tips without moving refs. No edits,
  commits, pushes, live changes or publishing. Keep disposable checks outside the worktree and verify which
  revision they exercise. Report skipped, failed or unexercised checks separately.

## Run independent analyses

For a combined review, dispatch Spec, Standards and Simplification concurrently in fresh contexts. Give each
the same pinned scope, instructions and its own brief. Keep earlier reports and other reviewers' findings out of
their inputs. Compare notes only after independent results arrive. A single-focus request starts only its reviewers.

For both analyses choose the most capable available Codex model (currently Astra) with `xhigh`, or `max` for a
high-risk diff, data recovery or critical contracts across components. Honor explicit model and effort choices.
Reserve `ultra` for my request. Request the profile where supported and disclose unavailable or unverified settings.

Use available slots in waves if necessary. If clean contexts are unavailable, offer separate fresh sessions with
the same scope. Preserve completed work and mark missing coverage if a reviewer fails. Retry only the missing
part while its inputs remain unchanged. Do not count an unavailable specialist as having run.

### Correctness

- Use the two independent `code-review` briefs. Spec traces requirements to behavior and tests, including state
  transitions, duplicates, idempotency, crash windows, redelivery, event order, cleanup, finalizers and status
  where relevant. Standards checks repository conventions and distinguishes violations from judgement calls.
  Preserve the two reports and their priorities separately.
- Apply the risk rule in `SKILL.md` to the whole diff. Cover security and reliability on high risk and SQL on
  queries, SQLX or migrations. Use the mapped specialists where available, otherwise assign their review briefs
  to independent read-only reviewers and disclose the substitution. Coordinate repository checks once, starting
  small. For a lightweight review use the existing Ponytail quality checklist for reuse and cuts.
- Give the technical verdict in Portuguese (approve, approve with notes or request changes). Map each requirement
  to done, partial, missing or beyond scope. Missing mandatory evidence precludes unconditional approval.
  A material defect or unmet required behavior warrants changes. Report what would fail, where and how to verify it.

### Simplification

- Limit cuts to the delivery. First look for whole responsibilities that can disappear. Trace production callers,
  indirect consumers and contracts. Apply the `codebase-design` deletion test. If complexity merely spreads to
  callers, keep the abstraction. Avoid merging distinct policies behind flags.
- Search for structural duplication even when names or formatting differ. Compare control flow, queries, schemas,
  manifests and test setup. Look beyond the diff for equivalent code, then check platform guarantees, the standard
  library and installed dependencies. Cite symbols and callers. Keep local duplication when sharing adds coupling.
- Check unnecessary state and repeated work. Preserve behavioral coverage. Include tests, comments and efficiency
  only for concrete gains. Quantify runtime savings in their own units, such as queries per batch.
- Estimate net handwritten lines saved per suggestion (removed minus added, including helpers and caller changes).
  Show the basis, use a range if needed, split out tests and explain any unknowns. Count a canonical source once
  and exclude generated files and mirrors. Distinguish estimates from measured diffs.
- For each candidate show location, evidence, smallest change, reuse, maintenance gain, risk and an equivalence
  check. Compare outputs, errors, ordering, side effects and operational guarantees, including isolation, retries
  and observability. Run focused comparisons when feasible without competing for fixtures or services.
  Distinguish observed equivalence from proposed tests. Record tempting cuts rejected and the guarantee each protects.
- Rank by benefit, confidence and risk. Zero findings is valid. No merge verdict or line quota. Route defects
  to correctness and flag contract, behavior or product decisions separately. Do not apply them as refactors.

## One report per round

The coordinator writes one local Markdown report in Portuguese. For my delivery use the Git-ignored
`.scratch/<feature>/reviews/` beside the spec. For peer review or when no ignored spec directory exists, use
`~/.agents/state/dev-flow/<project>/` outside the repositories. Use a unique round filename and return its path.
With a no-write request, keep the review entirely in chat, including the handoff, and skip checks that write.

- Before reporting, on resume and at handoff, compare scope, base, HEAD and spec with the pinned inputs. Preserve
  the original assessment. Revalidate affected findings and acceptance criteria. Identify the revisions checked
  and keep different scopes separate. A commit alone cannot close a finding.
- Lead both the report and the chat response with the same short summary of the analyses performed, scope and gaps.
  For correctness, give the verdict, acceptance criteria totals by status and open findings by severity. If inputs
  changed, separate the original counts from the latest verified status. Identify closed, residual, reclassified
  and unverified findings by ID. Flag incomplete counts and missing evidence explicitly.
  For simplification, name the best opportunities and subtotal only non-overlapping net estimates, noting omissions.
- Record exact source revisions. Keep the applicable Spec, Standards and Simplification sections visible.
  Deduplicate by cause after review, retaining cross-references and distinct evidence.
  Use one `C01`, `C02` sequence across all correctness findings, including Standards and specialists, and a separate
  `S01`, `S02` sequence for optional simplifications. Keep IDs on retry and honor existing IDs in older reports.
- After independent analysis, reconcile earlier reports supplied or available in the same project's review folder
  for this feature, unless instructed to skip them. Match by cause within the shared scope. For each previous
  blocker cite current evidence for keeping, reclassifying or closing it, or mark it unverified. Silence is not
  evidence of a fix. Summarize new findings and omitted or reclassified blockers in the handoff.
- Include severity or priority, `file:line`, evidence, consequence, concrete recommendation and tests. Separate
  rejected cuts and open decisions. For peer review include paste-ready Bitbucket comments in a colleague's tone.
  Stop there. For my delivery give a short Claude Code prompt with the actual report path and my selected IDs or
  batch when known. A report alone does not authorize changes.

## Apply and verify my selection

1. Claude Code resolves the named round and my selected IDs or batch. Clarify ambiguity. Use the `verifier`
   mapping in `SKILL.md` per selected finding, overriding the default model on complex cases where supported.
   Record refutations and missing evidence. Apply only confirmed, authorized items.
2. The responsible persona fixes correctness first. Get a green baseline for the affected checks. Recheck selected
   simplifications against the resulting code. The `simplifier` handles surviving behavior-preserving cuts one
   commit at a time where commits are authorized, repeating the same tests after each. Respect repository rules.
3. Append dispositions, reasons, changed files or commits and actual test results to the same report without
   overwriting the original review. In chat-only mode return the same information inline.
4. Codex compares the reviewed and resulting HEADs, verifies each fix and reopens affected acceptance criteria.
   Repeat the full review on material changes to scope, base or contract, or on request. Carry forward unresolved
   blockers and coverage gaps. The merge decision stays with me.
5. At delivery extend `Flow metrics` with unique simplifications absent from the other reviews, confirmed, applied
   and rejected counts, rejection reasons and maintenance gains. Count each cause once. Report measured net
   handwritten lines saved by applied changes separately from estimates when available.
