"""Run an independent Gemini review of one vocabulary batch draft.

Usage (from the repo root):
    python3 tools/ContentKit/review_batch.py BATCH
    python3 tools/ContentKit/review_batch.py BATCH --backend openrouter --model google/gemini-4-hydrogen --effort high
    python3 tools/ContentKit/review_batch.py BATCH --dry-run
    python3 tools/ContentKit/review_batch.py --batch-dir PATH

Reads <batch>/input.json and <batch>/draft.json, builds inline prompt(s)
from content/prompts/vocabulary/reviewer.md plus the policy, per-lemma
forms+evidence and, for revisions, the published article (CEEC list metadata such as raw POS, level and locators
excluded; only relevant phrase evidence included) and the draft,
runs Antigravity (default) or OpenRouter, and writes review.json and receipt.json
into the batch directory. Exits non-zero if the CLI status is not
SUCCESS, the response is not valid JSON, or its draft_hash does not
match the draft file.

The CLI truncates prompt content beyond roughly 191-192 KB regardless
of channel (measured 2026-12-19: a 191,003-byte probe prompt passed
whole, 192,002 bytes was truncated; a 220,230-byte probe truncated
identically via -p argv and via stdin stream-json, input_tokens
45226 vs 45224; --help offers no file-attach channel, and --add-dir
would expose the workspace to tools, breaking the inline-only input
design). Prompts are therefore capped at --max-prompt-bytes (default
180,000, below every observed success). A batch whose single prompt
exceeds the cap is split by lemma into several calls, each still
seeing the full batch lemma/meaning overview for cross-entry
collisions, each in its own conversation (all recorded in
receipt.json), and the partial reviews are merged into one
review.json bound to the same draft_hash. A prompt that cannot fit
even alone, or a merged review missing any draft sense, fails loudly.
"""

import argparse
import collections
import hashlib
import http.client
import json
import subprocess
import sys
import time
import urllib.error
import urllib.request
import uuid
from pathlib import Path

REPO = Path(__file__).resolve().parents[2]
DEFAULT_CLI = REPO / ".agent" / "tools" / "antigravity"
DEFAULT_MODEL = "gemini-4-neon-medium"
OPENROUTER_KEY = REPO / ".agent" / "openrouter.key"
DEFAULT_MAX_PROMPT_BYTES = 180_000


def fail(message):
    print(f"review_batch: error: {message}", file=sys.stderr)
    raise SystemExit(1)


def build_prompt(reviewer_text, policy, evidence_data, draft_text,
                 draft_hash, model, work_id, overview=None, chunk_lemmas=None):
    lines = [
        reviewer_text.rstrip(),
        "",
        "資料以本提示內文提供，不要使用工具或讀取檔案。",
        "只輸出一個 JSON 物件，不要用 Markdown 圍欄或任何額外文字。",
        f'模型名稱填 "{model}"；session 若不知道，填 "{work_id}"。',
        f"draft_hash={draft_hash}",
        f"政策：{policy}",
    ]
    if overview is not None:
        lines += [
            "本次為分批複核的一部分，只審核下列詞條，entries 只輸出這些詞條："
            + "、".join(chunk_lemmas) + "。",
            "全批詞條與義項清單僅供判斷跨詞條別名碰撞，不要審核本次以外的詞條："
            + json.dumps(overview, ensure_ascii=False, separators=(",", ":")),
        ]
    lines += [
        "資料：" + json.dumps(evidence_data, ensure_ascii=False, separators=(",", ":")),
        "稿件：" + draft_text,
        "",
    ]
    return "\n".join(lines)


def review_evidence(entry, article):
    # Match VocabularyBatch.Lexeme.supportsWordSense, including its two exceptions.
    lemma = entry["lemma"]
    heads = {lemma, *entry.get("variants", [])}
    if lemma in ("few", "little"):
        heads.add("a " + lemma)

    refs = set()
    english = []
    for version in (article, entry.get("current_article", {})):
        english.extend(version.get("aliases", []))
        for sense in version.get("senses", []):
            refs.update(sense["refs"])
            usage = sense["usage"]
            for item in usage.get("collocations", []) + usage.get("examples", []):
                refs.update(item.get("refs", []))
                english.append(item["english"])
    context = "\n".join(english).casefold()

    evidence = entry["evidence"]
    # Keep every cited locator, even when two sources have identical text.
    seen = {evidence[key] for key in refs if key in evidence}
    selected = {}
    for key, text in evidence.items():
        title, separator, _ = text.partition(" · ")
        if key not in refs:
            if text in seen:
                continue
            if separator and " " in title and title not in heads and title.casefold() not in context:
                continue
        selected[key] = text
        seen.add(text)
    return selected


def openrouter_call(prompt, model, effort):
    try:
        key = OPENROUTER_KEY.read_text(encoding="utf-8").strip()
    except (OSError, UnicodeError):
        raise RuntimeError(f"cannot read {OPENROUTER_KEY}") from None
    if not key or not key.isascii() or not key.isprintable():
        raise RuntimeError(f"invalid key in {OPENROUTER_KEY}")
    request = urllib.request.Request(
        "https://openrouter.ai/api/v1/chat/completions",
        headers={"Authorization": f"Bearer {key}", "Content-Type": "application/json"},
        data=json.dumps({
            "model": model, "reasoning": {"effort": effort},
            "messages": [{"role": "user", "content": prompt}],
            "response_format": {"type": "json_object"}, "max_tokens": 65536,
        }, ensure_ascii=False).encode("utf-8"))
    for attempt in range(3):
        try:
            with urllib.request.urlopen(request, timeout=600) as response:
                result = json.load(response)
            break
        except urllib.error.HTTPError as exc:
            if attempt < 2 and (exc.code == 429 or 500 <= exc.code < 600):
                time.sleep(2 ** (attempt + 1))
                continue
            reason = "insufficient credit" if exc.code == 402 else http.client.responses.get(exc.code, "request failed")
            raise RuntimeError(f"HTTP {exc.code}: {reason}") from None
        except (OSError, http.client.HTTPException, ValueError) as exc:
            raise RuntimeError(f"request or JSON decoding failed ({type(exc).__name__})") from None
    try:
        if "error" in result:
            code = result["error"]["code"]
            reason = "insufficient credit" if str(code) == "402" else "API error"
            raise RuntimeError(f"{reason} ({int(code)})")
        choice = result["choices"][0]
        finish = choice["finish_reason"]
        return {"conversation_id": result["id"], "provider_model": result["model"],
                "effort": effort, "usage": result["usage"],
                "status": "SUCCESS" if finish == "stop" else f"finish_reason={finish}",
                "response": choice["message"]["content"]}
    except (KeyError, IndexError, TypeError, ValueError):
        raise RuntimeError("malformed chat completion") from None


def main():
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("batch", nargs="?", help="batch name under content/jobs/vocabulary/")
    parser.add_argument("--batch-dir", help="explicit batch directory (overrides BATCH)")
    parser.add_argument("--cli", default=str(DEFAULT_CLI))
    parser.add_argument("--dry-run", action="store_true",
                        help="report planned prompt sizes as JSON without running the CLI or writing files")
    parser.add_argument("--backend", choices=("antigravity", "openrouter"), default="antigravity")
    parser.add_argument("--model")
    parser.add_argument("--effort", choices=("low", "medium", "high"), help="OpenRouter only (default high)")
    parser.add_argument("--work-id", help="session id to cite if the reviewer session is unknown")
    parser.add_argument("--max-prompt-bytes", type=int, default=DEFAULT_MAX_PROMPT_BYTES,
                        help="per-call prompt cap in bytes (default %(default)s)")
    args = parser.parse_args()
    router = args.backend == "openrouter"
    if not router and args.effort:
        parser.error("--effort requires --backend openrouter")
    args.model = args.model or ("google/gemini-4-hydrogen" if router else DEFAULT_MODEL)
    effort = args.effort or "high"
    reviewer_model = f"openrouter/{args.model}-{effort}" if router else args.model

    if args.batch_dir:
        batch_dir = Path(args.batch_dir)
    elif args.batch and Path(args.batch).is_dir():
        batch_dir = Path(args.batch)
    elif args.batch:
        batch_dir = REPO / "content" / "jobs" / "vocabulary" / args.batch
    else:
        parser.error("a batch name or --batch-dir is required")

    cli = Path(args.cli)
    if not router and not args.dry_run and not cli.is_file():
        fail(f"CLI not found: {cli} (install it into .agent/tools/ first; see AGENTS.md)")
    input_path = batch_dir / "input.json"
    draft_path = batch_dir / "draft.json"
    prompt_path = REPO / "content" / "prompts" / "vocabulary" / "reviewer.md"
    for path in (input_path, draft_path, prompt_path):
        if not path.is_file():
            fail(f"missing file: {path}")

    batch_name = args.batch or batch_dir.name
    prefix = "openrouter" if router else "agy"
    work_id = args.work_id or f"{prefix}-{batch_name}-{uuid.uuid4().hex[:8]}"
    draft_bytes = draft_path.read_bytes()
    draft_hash = hashlib.sha256(draft_bytes).hexdigest()
    data = json.loads(input_path.read_text(encoding="utf-8"))
    draft = json.loads(draft_bytes.decode("utf-8"))
    reviewer_text = prompt_path.read_text(encoding="utf-8")
    receipt_path = batch_dir / "receipt.json"
    calls = []

    def write_receipt(status):
        receipt = {
            "status": status,
            "draft_hash": draft_hash,
            "conversation_id": calls[0]["conversation_id"] if calls else None,
            "conversation_ids": [c["conversation_id"] for c in calls],
            "calls": calls,
        }
        receipt_path.write_text(
            json.dumps(receipt, ensure_ascii=False, indent=2) + "\n", encoding="utf-8")

    def fail_with_receipt(message, status="FAILED"):
        if args.dry_run:
            fail(message)
        write_receipt(status)
        fail(f"{message} (receipt saved to {receipt_path})")

    draft_by_lemma = {e["lemma"]: e for e in draft["entries"]}
    lemmas = [e["lemma"] for e in data["entries"]]
    if [e["lemma"] for e in draft["entries"]] != lemmas:
        fail_with_receipt("draft lemmas do not match input lemmas in order")
    # Allowlist only: keep CEEC list metadata out of the prompt.
    evidence_by_lemma = {
        e["lemma"]: {"lemma": e["lemma"], "forms": e["forms"],
                     "evidence": review_evidence(e, draft_by_lemma[e["lemma"]]),
                     **({"current_article": e["current_article"]} if "current_article" in e else {})}
        for e in data["entries"]
    }
    overview = [
        {"lemma": e["lemma"],
         "senses": [{k: s[k] for k in ("pos", "additional_pos", "noun_form", "meaning") if k in s}
                    for s in e["senses"]]}
        for e in draft["entries"]
    ]

    def chunk_prompt(chunk_lemmas):
        return build_prompt(
            reviewer_text, data["policy"],
            [evidence_by_lemma[l] for l in chunk_lemmas],
            json.dumps({**draft, "entries": [draft_by_lemma[l] for l in chunk_lemmas]},
                       ensure_ascii=False, separators=(",", ":")),
            draft_hash, reviewer_model, work_id,
            overview=overview if len(chunk_lemmas) < len(lemmas) else None,
            chunk_lemmas=chunk_lemmas)

    full_prompt = chunk_prompt(lemmas)
    prompts = []  # (lemmas, prompt text)
    if len(full_prompt.encode("utf-8")) <= args.max_prompt_bytes:
        prompts.append((lemmas, full_prompt))
    else:
        chunk = []
        for lemma in lemmas:
            if chunk:
                trial = chunk_prompt(chunk + [lemma])
                if len(trial.encode("utf-8")) <= args.max_prompt_bytes:
                    chunk.append(lemma)
                    continue
                prompts.append((chunk, chunk_prompt(chunk)))
                chunk = [lemma]
            else:
                chunk = [lemma]
            alone = len(chunk_prompt(chunk).encode("utf-8"))
            if alone > args.max_prompt_bytes:
                fail_with_receipt(
                    f"prompt for single lemma {lemma!r} is {alone} bytes, "
                    f"over the {args.max_prompt_bytes}-byte cap; refusing to drop evidence")
        if chunk:
            prompts.append((chunk, chunk_prompt(chunk)))

    if args.dry_run:
        sizes = [len(prompt.encode("utf-8")) for _, prompt in prompts]
        print(json.dumps({"batch": batch_dir.name, "full_prompt_bytes": len(full_prompt.encode("utf-8")),
                          "chunks": len(sizes), "chunk_bytes": sizes, "total_bytes": sum(sizes)}))
        return 0

    partials = []
    for index, (chunk_lemmas, prompt) in enumerate(prompts, 1):
        _nbytes = len(prompt.encode("utf-8"))
        if _nbytes > args.max_prompt_bytes:  # defensive; checked during planning
            fail_with_receipt(f"chunk {index} prompt is {_nbytes} bytes, over cap")
        if router:
            try:
                call = openrouter_call(prompt, args.model, effort)
            except RuntimeError as exc:
                fail_with_receipt(f"chunk {index}/{len(prompts)}: OpenRouter: {exc}")
            call["model"] = reviewer_model
        else:
            result = subprocess.run(
                [str(cli), "--no-server", "--model", args.model,
                 "--output-format", "json", "-p", prompt],
                cwd=REPO, capture_output=True, text=True,
            )
            if result.returncode != 0:
                fail_with_receipt(
                    f"chunk {index}/{len(prompts)}: CLI exited {result.returncode}: "
                    f"{(result.stderr or result.stdout).strip()[:500]}")
            try:
                wrapper = json.loads(result.stdout)
            except json.JSONDecodeError as exc:
                fail_with_receipt(f"chunk {index}/{len(prompts)}: CLI stdout is not the "
                                  f"JSON receipt: {exc}; head: {result.stdout[:200]!r}")
            call = {k: wrapper.get(k) for k in
                    ("conversation_id", "status", "duration_seconds", "num_turns", "usage", "response")}
        call.update({"prompt_bytes": _nbytes, "lemmas": chunk_lemmas})
        calls.append(call)
        write_receipt("IN_PROGRESS")
        where = f"chunk {index}/{len(prompts)} (conversation_id={call['conversation_id']})"
        if call["status"] != "SUCCESS":
            fail_with_receipt(f"{where}: {args.backend} status {call['status']!r} != SUCCESS")
        response = call["response"] or ""
        if "<truncated" in response:
            fail_with_receipt(f"{where}: response reports truncation: {response[:200]!r}")
        try:
            review = json.loads(response)
        except (TypeError, json.JSONDecodeError) as exc:
            fail_with_receipt(f"{where}: response is not valid JSON: {exc}")
        if not isinstance(review, dict):
            fail_with_receipt(f"{where}: response JSON is not an object")
        if review.get("draft_hash") != draft_hash:
            fail_with_receipt(f"{where}: draft_hash mismatch: reviewer returned "
                              f"{review.get('draft_hash')!r}, expected {draft_hash}; "
                              f"review.json not written")
        call["session"] = review.get("session")
        if not router:
            call["model"] = review.get("model")
        entries = review.get("entries")
        if not isinstance(entries, list) or [e.get("lemma") for e in entries] != chunk_lemmas:
            fail_with_receipt(f"{where}: entries lemmas "
                              f"{[e.get('lemma') for e in entries] if isinstance(entries, list) else entries!r} "
                              f"!= chunk {chunk_lemmas}; possible truncation, review.json not written")
        for entry in entries:
            expected = len(draft_by_lemma[entry["lemma"]]["senses"])
            senses = entry.get("senses")
            if not isinstance(senses, list) or len(senses) != expected or \
                    any(not isinstance(s, dict) or "verdict" not in s for s in senses):
                fail_with_receipt(f"{where}: lemma {entry['lemma']!r} has "
                                  f"{len(senses) if isinstance(senses, list) else senses!r} senses, "
                                  f"draft has {expected}; possible truncation, review.json not written")
        partials.append(review)
        print(f"chunk {index}/{len(prompts)}: {len(chunk_lemmas)} lemmas, "
              f"prompt {len(prompt.encode('utf-8'))} bytes, "
              f"conversation_id={call['conversation_id']}")

    merged_entries = [entry for part in partials for entry in part["entries"]]
    if [e["lemma"] for e in merged_entries] != lemmas or any(
            len(e["senses"]) != len(draft_by_lemma[e["lemma"]]["senses"])
            for e in merged_entries):
        fail_with_receipt("merged review does not cover every draft sense; "
                          "possible truncation, review.json not written")
    merged = {
        "draft_hash": draft_hash,
        "session": partials[0].get("session") or work_id,
        "model": calls[0]["model"] or reviewer_model,
        "entries": merged_entries,
    }
    review_path = batch_dir / "review.json"
    review_path.write_text(
        json.dumps(merged, ensure_ascii=False, indent=2) + "\n", encoding="utf-8")
    write_receipt("SUCCESS")

    counts = collections.Counter()
    non_passed = []
    for entry in merged_entries:
        for index, sense in enumerate(entry["senses"], 1):
            counts[sense["verdict"]] += 1
            if sense["verdict"] != "passed":
                reason = " | ".join(str(v) for v in (sense.get("checks") or {}).values())
                non_passed.append(f"{entry['lemma']} sense {index}: {sense['verdict']}: {reason[:240]}")
    print(f"review: {review_path}")
    print(f"receipt: {receipt_path} (conversation_ids={', '.join(str(c['conversation_id']) for c in calls)})")
    print("verdicts: " + ", ".join(f"{k}={counts[k]}" for k in sorted(counts)))
    if non_passed:
        print("non-passed senses:")
        print("\n".join(f"  {item}" for item in non_passed))
    else:
        print("non-passed senses: none")
    return 0


if __name__ == "__main__":
    sys.exit(main())
