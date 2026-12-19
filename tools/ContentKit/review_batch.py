"""Run an independent Gemini review of one vocabulary batch draft.

Usage (from the repo root):
    python3 tools/ContentKit/review_batch.py BATCH
    python3 tools/ContentKit/review_batch.py --batch-dir PATH

Reads <batch>/input.json and <batch>/draft.json, builds one inline
prompt from content/prompts/vocabulary/reviewer.md plus the policy,
per-lemma forms+evidence (CEEC list metadata such as raw POS, level
and locators excluded; evidence itself is passed through unfiltered)
and the draft, runs the local Antigravity CLI, and writes review.json
and receipt.json into the batch directory. Exits non-zero if the CLI
status is not SUCCESS, the response is not valid JSON, or its
draft_hash does not match the draft file.
"""

import argparse
import collections
import hashlib
import json
import subprocess
import sys
import uuid
from pathlib import Path

REPO = Path(__file__).resolve().parents[2]
DEFAULT_CLI = REPO / ".agent" / "tools" / "antigravity"
DEFAULT_MODEL = "gemini-4-neon-medium"


def fail(message):
    print(f"review_batch: error: {message}", file=sys.stderr)
    raise SystemExit(1)


def main():
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("batch", nargs="?", help="batch name under content/jobs/vocabulary/")
    parser.add_argument("--batch-dir", help="explicit batch directory (overrides BATCH)")
    parser.add_argument("--cli", default=str(DEFAULT_CLI))
    parser.add_argument("--model", default=DEFAULT_MODEL)
    parser.add_argument("--work-id", help="session id to cite if the reviewer session is unknown")
    args = parser.parse_args()

    if args.batch_dir:
        batch_dir = Path(args.batch_dir)
    elif args.batch and Path(args.batch).is_dir():
        batch_dir = Path(args.batch)
    elif args.batch:
        batch_dir = REPO / "content" / "jobs" / "vocabulary" / args.batch
    else:
        parser.error("a batch name or --batch-dir is required")

    cli = Path(args.cli)
    if not cli.is_file():
        fail(f"CLI not found: {cli} (install it into .agent/tools/ first; see AGENTS.md)")
    input_path = batch_dir / "input.json"
    draft_path = batch_dir / "draft.json"
    prompt_path = REPO / "content" / "prompts" / "vocabulary" / "reviewer.md"
    for path in (input_path, draft_path, prompt_path):
        if not path.is_file():
            fail(f"missing file: {path}")

    batch_name = args.batch or batch_dir.name
    work_id = args.work_id or f"agy-{batch_name}-{uuid.uuid4().hex[:8]}"
    draft_bytes = draft_path.read_bytes()
    draft_hash = hashlib.sha256(draft_bytes).hexdigest()
    data = json.loads(input_path.read_text(encoding="utf-8"))
    # Allowlist only: lemma + forms + evidence. Everything else in the
    # input entry (raw CEEC POS, level/locators, reserved, variants)
    # is list metadata and stays out; evidence values pass through whole.
    evidence_data = [
        {"lemma": e["lemma"], "forms": e["forms"], "evidence": e["evidence"]}
        for e in data["entries"]
    ]
    prompt = "\n".join([
        prompt_path.read_text(encoding="utf-8").rstrip(),
        "",
        "資料以本提示內文提供，不要使用工具或讀取檔案。",
        "只輸出一個 JSON 物件，不要用 Markdown 圍欄或任何額外文字。",
        f'模型名稱填 "{args.model}"；session 若不知道，填 "{work_id}"。',
        f"draft_hash={draft_hash}",
        f"政策：{data['policy']}",
        "資料：" + json.dumps(evidence_data, ensure_ascii=False, separators=(",", ":")),
        "稿件：" + draft_bytes.decode("utf-8"),
        "",
    ])

    result = subprocess.run(
        [str(cli), "--no-server", "--model", args.model,
         "--output-format", "json", "-p", prompt],
        cwd=REPO, capture_output=True, text=True,
    )
    if result.returncode != 0:
        fail(f"CLI exited {result.returncode}: {(result.stderr or result.stdout).strip()[:500]}")
    try:
        receipt = json.loads(result.stdout)
    except json.JSONDecodeError as exc:
        fail(f"CLI stdout is not the JSON receipt: {exc}; head: {result.stdout[:200]!r}")

    receipt_path = batch_dir / "receipt.json"
    receipt_path.write_text(
        json.dumps(receipt, ensure_ascii=False, indent=2) + "\n", encoding="utf-8")

    if receipt.get("status") != "SUCCESS":
        fail(f"CLI status {receipt.get('status')!r} != SUCCESS "
             f"(conversation_id={receipt.get('conversation_id')}, receipt saved to {receipt_path})")
    try:
        review = json.loads(receipt["response"])
    except (KeyError, TypeError, json.JSONDecodeError) as exc:
        fail(f"response is not valid JSON: {exc} (receipt saved to {receipt_path})")
    if not isinstance(review, dict):
        fail(f"response JSON is not an object (receipt saved to {receipt_path})")
    if review.get("draft_hash") != draft_hash:
        fail(f"draft_hash mismatch: reviewer returned {review.get('draft_hash')!r}, "
             f"expected {draft_hash} (receipt saved to {receipt_path}; review.json not written)")

    review_path = batch_dir / "review.json"
    review_path.write_text(
        json.dumps(review, ensure_ascii=False, indent=2) + "\n", encoding="utf-8")

    counts = collections.Counter()
    non_passed = []
    try:
        for entry in review["entries"]:
            for index, sense in enumerate(entry["senses"], 1):
                verdict = sense["verdict"]
                counts[verdict] += 1
                if verdict != "passed":
                    non_passed.append(f"{entry['lemma']} sense {index}: {verdict}")
    except (KeyError, TypeError) as exc:
        fail(f"review.json written but entries/senses structure is malformed: {exc}")

    print(f"review: {review_path}")
    print(f"receipt: {receipt_path} (conversation_id={receipt.get('conversation_id')})")
    print("verdicts: " + ", ".join(f"{k}={counts[k]}" for k in sorted(counts)))
    if non_passed:
        print("non-passed senses:")
        print("\n".join(f"  {item}" for item in non_passed))
    else:
        print("non-passed senses: none")
    return 0


if __name__ == "__main__":
    sys.exit(main())
