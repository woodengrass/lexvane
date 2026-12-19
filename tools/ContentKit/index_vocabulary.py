"""Extract an offline lexical index once per pinned edition. Run from the repo root."""

import gzip
import hashlib
import json
from pathlib import Path
import re
import zipfile


def digest(path):
    with path.open("rb") as stream:
        return hashlib.file_digest(stream, "sha256").hexdigest()


def spellings(term):
    if " (" in term:
        base, rest = term[:-1].split(" (")
        return [base, *rest.split(", ")]
    if "(" in term:
        base, suffix = term[:-1].split("(")
        return [base, base + suffix]
    return term.split("/")


def wordnet(path, words):
    with zipfile.ZipFile(path) as archive:
        synsets = {}
        entries = []
        for name in archive.namelist():
            if not name.endswith(".json") or name.endswith("/frames.json"):
                continue
            if "/entries-" in name:
                entries.append(name)
            else:
                for key, row in json.loads(archive.read(name)).items():
                    synsets[key] = "; ".join(row["definition"])
        for name in entries:
            for word, parts in json.loads(archive.read(name)).items():
                if word in words:
                    for part, row in parts.items():
                        for sense in row["sense"]:
                            key = sense["synset"]
                            words[word]["evidence"]["S16:" + key] = f"{part}: {synsets[key]}"


def wiktionary(path, words):
    # Stream the English dump; skip unrelated lines before decoding large entries.
    lemma = re.compile(rb'"word":\s*"([^"\\]+)"')
    with gzip.open(path) as stream:
        for line, raw in enumerate(stream, 1):
            if not any(match.decode() in words for match in lemma.findall(raw)):
                continue
            row = json.loads(raw)
            word = row["word"]
            if word not in words or row.get("lang_code") != "en":
                continue
            data = words[word]
            for form in row.get("forms", []):
                tags = form.get("tags", [])
                if form["form"] == "-" or set(tags).intersection({
                    "obsolete", "archaic", "rare", "nonstandard", "error-unrecognized-form",
                    "table-tags", "inflection-template", "dialectal", "pronunciation-spelling"
                }):
                    continue
                text = f'{form["form"]} ({", ".join(tags)})'
                if text not in data["forms"]:
                    data["forms"].append(text)
            for number, sense in enumerate(row.get("senses", []), 1):
                if not sense.get("glosses"):
                    continue
                gloss = " / ".join(sense["glosses"])
                tags = ", ".join([row["pos"], *sense.get("tags", []), *sense.get("topics", [])])
                # Keep usage illustrations for analysis only. Exclude quotations.
                example = next((x["text"] for x in sense.get("examples", [])
                                if x.get("type") == "example" and "ref" not in x and x.get("text")), "")
                data["evidence"][f"S28:{line}.{number}"] = f"{tags}: {gloss}" + (f" | {example}" if example else "")


def main():
    sources = Path("content/sources")
    local = Path("content/coverage/local")
    registry = {r["source_id"]: r for r in map(json.loads, (sources / "registry.jsonl").read_text().splitlines())}
    versions = {}
    for key in ("S01", "S16", "S17", "S28"):
        source = registry[key]
        for operation in ("retain", "local_analysis", "extract"):
            if source["permissions"][operation]["status"] != "allowed":
                raise SystemExit(f"{key}: {operation} not authorized")
        if digest(sources / "originals" / key) != source["content_sha256"]:
            raise SystemExit(f"{key}: original does not match registry")
        versions[key] = source["source_version"]
    coverage = local / "ceec-map.jsonl"
    with coverage.open() as stream:
        header = json.loads(next(stream))
        if not header["complete"] or header["source_version"] != versions["S01"]:
            raise SystemExit("incomplete or outdated coverage")
        items = [r["item"] for r in map(json.loads, stream)
                 if r["record_type"] == "original_item" and r["item"]["level"] == "1"]
    words = {}
    for item in items:
        for word in spellings(item["term"]):
            words[word] = {"forms": [], "evidence": {}}
            if "’" in word:
                words[word.replace("’", "'")] = words[word]
    wordnet(sources / "originals/S16", words)
    wiktionary(sources / "originals/S28", words)
    entries = {}
    reserved = {spellings(item["term"])[0].casefold() for item in items}
    for item in items:
        forms = spellings(item["term"])
        evidence = {}
        usage = []
        for word in forms:
            for key, text in words[word]["evidence"].items():
                evidence.setdefault(key, f"{word} · {text}")
            usage.extend(f"{word}: {text}" for text in words[word]["forms"])
        if not evidence:
            raise SystemExit(f"missing lexical evidence: {item['term']}")
        candidates = forms[1:] + [form.split(": ", 1)[1].split(" (")[0] for form in usage]
        conflicts = sorted({s for s in candidates if s.casefold() in reserved and s.casefold() != forms[0].casefold()})
        entries[item["original_id"]] = dict(lemma=forms[0], variants=forms[1:], pos=item["pos"],
                                            forms=usage, reserved=conflicts, evidence=evidence)
    index = dict(versions=versions, coverageHash=digest(coverage), entries=entries)
    target = local / "lexical.json"
    target.write_text(json.dumps(index, ensure_ascii=False, separators=(",", ":")))
    print(f"{target}: {len(entries)} entries, {sum(len(x['evidence']) for x in entries.values())} senses")


if __name__ == "__main__":
    main()
