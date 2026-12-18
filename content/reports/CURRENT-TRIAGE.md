# Current human triage

The regenerated packet is pending, not approval. The original 112 MB packet and
raw reviews remain history; no human decision has been overwritten or invented.

## Reproduce

Run from the repository root; use a fresh evidence path for each generation:

```sh
swift run --package-path tools/QuestionQualityAudit QuestionQualityAudit \
  --datasets content/records/pilot-230/merged \
  --reviews content/reviews/pilot-230-current \
  --profile content/policies/pilot-quality-v3.json \
  --out content/reports/question-quality-current.json
swift run --package-path tools/ContentKit contentkit reports current-recheck \
  --dataset content/records/pilot-230/merged \
  --reviews content/reviews/pilot-230-current \
  --out content/reviews/pilot-230-current/triage/current-triage.json \
  --evidence /tmp/lexvane-triage-fresh.json \
  --policy content/reports/question-quality-current.json \
  --quality-profile content/policies/pilot-quality-v3.json
```

Use `audit-current-recheck` with the same inputs to verify byte-identical outputs.
Dataset, review and profile file sets/hashes must all match before quality-audit
items are used; stale data cannot silently enter the current queue.

Canonical collection bootstrap: the `content/reviews/pilot-230-current/`
directory is generated local state (see
`tools/ReviewDisambiguate/README.md` for the private-input prep command,
preflight, and `provenance.json` hash verification).

## Latest packet (2026-12-18)

4,370 subjects; 7,041 unique reviews; 720/720 question bindings current.
8,676 issues: 2,511 machine/author, 1,078 current human judgment, 5,087 historical.

This packet follows the final 2026-12-18 v3 audit: 42 eligible, 241 pending
and 437 rejected questions (including the 4 writing questions) out of 720.
Before that final audit, v3 was re-run at 37 eligible; then the first 20
questions from the then-four-option pending queue were independently reviewed.
Eleven had an author record and were written into v3 (5 passed, 5 failed
distractor plausibility, 1 failed because the correct answer was not unique);
the other 9 remain pending because no original author session could be
determined. The packet is still pending, not approval: every issue has
`human_status=pending` and `release_eligible=false`.

| Action | Issue count |
| --- | ---: |
| Author revision | 427 |
| Excluded from supply (writing; no reauthoring requested) | 4 |
| Independent review needed | 1,568 |
| Machine/evidence fix | 1,590 |
| Historical context | 5,087 |

Action counts and bucket counts are different classifications of the same
issues. They are not unique-subject counts and must not be summed together.
Earlier explicit high-risk MCQ census (pre-2026-12-18, superseded as a current
count): 61 questions, each with concrete adverse review evidence. Missing
assessments alone do not make the entire bank high-risk. Four excluded writing
items are not queued for four-option authoring or semantic assessment.

Historical unresolved findings preserve their severity and source references,
even when the current revision lacks a review. They are context, not proof that
the current revision failed or that a prior defect was fixed. Identical review
copies are deduplicated while all locations remain inspectable.

Current `changes_requested` and `quarantined` verdicts with empty findings do not
disappear: failed checklist items remain actionable, and a non-passed verdict
without a specific reason is marked incomplete evidence. Checklist reasons that
repeat an existing finding share that issue while retaining both review locations.

Read `content/reviews/pilot-230-current/triage/OWNER-RECHECK-CURRENT.md`;
machine tasks can be handled before owner judgments. Generation never changes
`human_review_pending=true` or `release_eligible=false`.
