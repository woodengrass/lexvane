# Current content quality status

Engineering repairs are applied. **The candidate bank is not approved or ready
to serve:** under v3, 42 questions are currently eligible in the quality audit;
none is approved. No human approval, source permission, historical execution
receipt or release eligibility was invented.

## 2026-12-18 update (current)

- v3 was re-run first: 37 eligible. Then the first 20 questions from the
  then-four-option pending queue were independently reviewed. Eleven had an
  author record and were written into v3: 5 passed, 5 failed distractor
  plausibility, and 1 failed because the correct answer was not unique. The
  other 9 had no determinable original author session and remain pending.
- Final audit (`content/reports/question-quality-current.json`): 720 questions
  — 42 eligible, 241 pending, 437 rejected (including the 4 writing
  questions). This is quality-audit eligibility only: `approved_eligible_questions`
  is 0 and `release_eligible` is false.
- Triage was regenerated: 8,676 issues — 2,511 machine, 1,078 human, 5,087
  historical. See `content/reports/CURRENT-TRIAGE.md`.
- Counts below that predate 2026-12-18 are history, not current status.

## 2026-11-07 update (historical)

- Owner decisions D1 (private preview: owner alone approves) and D2 (S01
  `private_pack` allowed for the owner's own devices; distribution pending):
  `content/docs/DECISIONS-OWNER-2026-11-07.md`.
- Why the pass rate was low at that time:
  `content/reports/PASS-RATE-ANALYSIS.md`. 418 of 424 MCQ rejections were
  option count alone (v1 prompts allowed two options).
- Authoring rules v2: `content/prompts/v2/`.
- 20-word slice `content/pilot/slice-20.json`: 40 independent semantic
  assessments added to the v3 policy (37 pass, 3 fail distractor
  plausibility). Owner packet: `content/reviews/slice-20/OWNER-REVIEW.md`.

At that time, `author_session` in the slice assessments named the run receipt
(`receipt:content/jobs/...`), because author session ids live only in the
local receipts, so the evaluator's `self_review` check could not compare real
session ids there.

## Effective inputs

- Content: `content/records/pilot-230/merged/`.
- Reviews: `content/reviews/pilot-230-current/`; original `pilot-230/` is history.
- Policy: `content/policies/pilot-quality-v3.json`.
- Whole-bank scenario: `content/policies/pilot-supply-scenarios-v3.json`.
- Current question census: `content/reports/question-quality-current.json`.
- Owner triage: `content/reviews/pilot-230-current/triage/OWNER-RECHECK-CURRENT.md`.

Frozen v1/v2 policies and trial scenarios remain historical inputs. In v3,
`eligible_questions` in the scenario retains its legacy field name but means
offered candidate bindings, not a quality grant. The actual supply evaluator
filters them through current quality and family evidence.

## Applied outcomes

- All 2,756 required identities resolve. The 2,466 appended registrations preserve
  the original 290-event ledger prefix byte-for-byte; exact retries append nothing.
- 13,773 raw review occurrences are represented by 7,041 unique canonical reviews.
  All variants of 548 conflicting old IDs and all 112 verdict disagreements are
  preserved. Naming repair is not adjudication; current negative reviews block.
- 460 provenance records separate external citations from internal work evidence
  and unverified claims. All 82 unregistered identifiers and 4,634 occurrences
  survive explicitly as unverified evidence; registered source rights are unchanged.
- Writing is inactive/excluded in both pilots. Four writing questions and two
  teachings per pilot are quarantined. Both affected senses no longer depend on
  those teachings; original bytes and revision histories remain available.
- The hospital, fire and night examples were substantively revised to four
  choices and separately reviewed for linguistic suitability. Their IDs persist,
  revisions/hashes changed, and old reviews are not reused. Full current-review,
  execution and family gates still apply.
- Check requires four choices and one correct option. Train defaults to four;
  two-choice contrast requires current independent justification. Three-choice
  questions, stale/incomplete/self reviews and unresolved findings cannot qualify.
- Query padding and repeated whitespace are normalized without changing persisted
  index bytes, hyphen distinctions or phrase boundaries.

## Current counts, not approval

The 720 questions comprise 716 MCQs and four excluded writing questions.
Under the final 2026-12-18 v3 audit: 42 eligible, 241 pending and 437 rejected
(the rejected total includes the 4 writing questions); **zero are approved**.
427 need author work and 674 still need review work; these worklists overlap.
Only three linguistic revisions were made earlier, not a claim that all 716
questions have been rewritten. No filler options were bulk-added.

Earlier explicit high-risk MCQ census (pre-2026-12-18, superseded as a current
count): 61 of 716, selected from adverse review evidence, not from absence of
an assessment. See `content/reports/v3-human-risk-selection.json` for per-ID
reasons and hashes.
The broader current triage contains 2,511 machine/author issues, 1,078 current
judgment issues and 5,087 historical-context issues (8,676 total). These are
issue counts, not distinct people's review assignments; history retains its
original severity separately.

## Verification and remaining gates (pre-2026-12-18; not re-run for this update)

- ContentKit: 314 tests pass in an isolated checkout with the current fixes and
  without the private review archive; ProvenanceRepair's prior run passed three tests.
- Native candidate decoding passes both pilots (666 / 4,370 records).
- Native graph reports zero identity-binding, duplicate-ID, unregistered-source,
  quarantine-dependency, dangling-reference and profile-decoding defects.
- Full private-pack validation remains blocked by 19,572 defect observations:
  missing/stale review and execution evidence, unresolved provenance, field
  coverage and target/sense issues. These are not distinct faulty-record counts.
- This total includes 358 family-supply shortages now propagated by the validation
  entrypoint. A returned `valid=false` family audit also stops package creation.
- Earlier v3 simulation offered 358 targets but supplied no qualified question
  families; positive minimums and shortages remained visible. (Not re-run for
  the 2026-12-18 update.)
- Earlier triage audit reproduced output bytes with fresh dataset/review/profile
  bindings. It does not sign for the owner.

Details: `content/reports/CONTENT-QUALITY-VERIFICATION.md`,
`content/reports/PROVENANCE-REPAIR.md`,
`content/reports/REVIEW-RECONCILIATION.md`, and
`content/reports/CURRENT-TRIAGE.md`.
