"""Extract an offline lexical index once per pinned edition. Run from the repo root."""

import argparse
from collections import Counter, defaultdict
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
    forms = []
    for part in term.split("/"):
        base, marker, rest = part.partition("(")
        forms.append(base.rstrip())
        if marker:
            # The pinned edition uses both suffixes and complete spellings.
            for variant in rest.removesuffix(")").split(", "):
                suffix = not base.endswith(" ") and variant in {"s", "ment", "ism"}
                forms.append(base + variant if suffix else variant)
    return forms


def phrase_heads(title, words):
    # Match whole words; avoid filling "the" or "up" with unrelated compounds.
    if not re.fullmatch(r"[a-z]+(?: [a-z]+){1,3}", title):
        return set()
    tokens = set(title.split())
    content = tokens - PARTICLES
    return {word for word in (content or tokens) if word in words}


PARTICLES = set("a an the be of to for on off up in at by from into with over out about down through away".split())
SKIP = set("archaic dated obsolete rare dialectal slang vulgar derogatory offensive euphemistic "
           "form-of alt-of nonstandard historical UK regional sexuality video-games".split())
EDITORIAL_POS = {
    "noun": {"n", "noun"}, "verb": {"v", "verb"}, "adjective": {"a", "s", "adj"},
    "adverb": {"r", "adv"}, "pronoun": {"pron"}, "preposition": {"prep"},
    "conjunction": {"conj"}, "determiner": {"det", "article"}, "interjection": {"intj"},
}
EDITORIAL_SPELLING = re.compile(r"(?=[A-Za-z0-9.&/-]*[A-Za-z])[A-Za-z0-9]+(?:[.&/-][A-Za-z0-9]+)*\.?")
EDITORIAL_PHRASE_POS = {
    "etc.": ("phrase", "adverb"),
    "FYI": ("phrase", "interjection"),
    "BTW": ("prep_phrase", "adverb"),
    "TBA": ("phrase", "adjective"),
}
# Named editorial senses whose SKIP tags are ignored for --additional words only,
# whatever the labels (school vocabulary Wiktionary labels slang, historical, ...);
# keys are from the locked S28 snapshot. CEEC entries are never affected.
EDITORIAL_ACCEPTED_EVIDENCE = {"S28:4139.7", "S28:4139.8", "S28:55934.1",
                               "S28:40010.1", "S28:503.3", "S28:37635.3", "S28:64273.1",
                               "S28:126844.1", "S28:29683.5", "S28:91566.6", "S28:91566.8"}


def abbreviation(word):
    return not re.fullmatch(r"[a-z]+", word)


def editorial_pos(source_pos, pos, word):
    # Wiktionary labels organization names and unit symbols separately.
    return (source_pos in EDITORIAL_POS[pos]
            or (pos == "noun" and (source_pos == "symbol" or source_pos == "name" and abbreviation(word)))
            or EDITORIAL_PHRASE_POS.get(word) == (source_pos, pos))


# A frequent spelling can have many unrelated definitions. Prefer these learner
# uses when the pinned sense actually exists under that title (e.g. quit an
# activity, leave a bus, hang up the phone).
LEARNER_SENSES = {
    "break out": "S28:56595.6", "call off": "S28:119625.1", "catch up": "S28:61384.6",
    "come across": "S28:67303.4", "come up with": "S28:123594.1", "get along": "S28:57854.1",
    "get off": "S28:24653.7", "get on": "S28:56120.1", "get up": "S28:23320.2",
    "give up": "S28:49789.5", "go on": "S28:107947.2", "hang up": "S28:84710.2",
    "kind of": "S28:107308.1", "look after": "S28:66847.3", "look forward to": "S28:122554.1",
    "look up": "S28:95234.3", "run into": "S28:158714.4", "take off": "S28:23178.2",
    "turn on": "S28:15295.2",
}


def wordnet(path, words, phrases, noun_bases):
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
                if word in noun_bases:
                    for sense in parts.get("n", {}).get("sense", []):
                        key = sense["synset"]
                        noun_bases[word]["S16:" + key] = f"{word} · n: {synsets[key]}"
                if word in words:
                    evidence = words[word]["evidence"]
                elif phrase_heads(word, words):
                    evidence = phrases[word]
                else:
                    continue
                for part, row in parts.items():
                    for sense in row["sense"]:
                        key = sense["synset"]
                        evidence["S16:" + key] = f"{part}: {synsets[key]}"


def wiktionary(path, words, phrases, additional):
    # Gather example text once for ranking, including examples under other titles.
    examples = []
    noun_links = {}
    abbreviations = {word: pos for word, pos in additional.items() if abbreviation(word)}
    with gzip.open(path) as stream:
        for line, raw in enumerate(stream, 1):
            row = json.loads(raw)
            word = row["word"]
            if row.get("lang_code") != "en":
                continue
            illustrations = [[x["text"] for x in sense.get("examples", [])
                              if x.get("type") == "example" and "ref" not in x and x.get("text")]
                             for sense in row.get("senses", [])]
            for texts in illustrations:
                examples.extend(texts)
            bare = word in words
            if abbreviations:
                for sense in row.get("senses", []):
                    for link in sense.get("form_of", []) + sense.get("alt_of", []):
                        base = link["word"]
                        if base not in abbreviations or word == base or not EDITORIAL_SPELLING.fullmatch(word):
                            continue
                        if not any(editorial_pos(row["pos"], pos, base) for pos in abbreviations[base]):
                            continue
                        tags = set(sense.get("tags", []))
                        if tags & {"archaic", "dated", "obsolete", "rare", "nonstandard"}:
                            continue
                        kind = "plural" if "plural" in tags else "alternative" if "alternative" in tags else None
                        if kind:
                            form = f"{word} ({kind})"
                            if form not in words[base]["forms"]:
                                words[base]["forms"].append(form)
            if word in additional and not any(editorial_pos(row["pos"], pos, word) for pos in additional[word]):
                continue
            if not bare and (row["pos"] in {"name", "proverb"} or not phrase_heads(word, words)):
                continue
            forms = row.get("forms", []) if bare else []
            for form in forms:
                tags = form.get("tags", [])
                if form["form"] == "-" or set(tags).intersection({
                    "obsolete", "archaic", "rare", "nonstandard", "error-unrecognized-form",
                    "table-tags", "inflection-template", "dialectal", "pronunciation-spelling"
                }):
                    continue
                text = f'{form["form"]} ({", ".join(tags)})'
                if text not in words[word]["forms"]:
                    words[word]["forms"].append(text)
            for number, sense in enumerate(row.get("senses", []), 1):
                if not sense.get("glosses"):
                    continue
                gloss = " / ".join(sense["glosses"])
                tags = ", ".join([row["pos"], *sense.get("tags", []), *sense.get("topics", [])])
                key = f"S28:{line}.{number}"
                if bare:
                    links = sense.get("form_of", []) + sense.get("alt_of", [])
                    if row["pos"] == "noun" and len(links) == 1:
                        base = links[0]["word"]
                        if re.fullmatch(r"[a-z]+", base) and ("plural" in sense.get("tags", []) or "alt_of" in sense):
                            noun_links[key] = base
                    example = next(iter(illustrations[number - 1]), "")
                    words[word]["evidence"][key] = f"{tags}: {gloss}" + (f" | {example}" if example else "")
                elif (not SKIP.intersection(tags.split(", "))
                      and not gloss.startswith("Used other than figuratively")):
                    phrases[word][key] = f"{tags}: {gloss}"
    return examples, noun_links


def phrase_evidence(words, phrases, examples):
    # Example occurrences are an editorial ranking signal, not exam frequencies.
    hits = Counter()
    for example in examples:
        tokens = re.findall(r"[a-z]+(?:'[a-z]+)?", example.lower())
        for size in (2, 3, 4):
            for start in range(len(tokens) - size + 1):
                title = " ".join(tokens[start:start + size])
                if title in phrases:
                    hits[title] += 1

    candidates = defaultdict(list)
    for title, evidence in phrases.items():
        evidence = {key: text for key, text in evidence.items()
                    if not re.search(r"\b(?:sex|sexual\w*|vulgar\w*|pornograph\w*)\b", text, re.I)}
        if not evidence:
            continue
        priority = LEARNER_SENSES.get(title) in evidence
        both = len({key[:3] for key in evidence}) == 2
        functional = any(text.split(":")[0].split(",")[0] in {
            "r", "adv", "v", "verb", "prep_phrase", "prep", "conj", "det", "pron", "phrase"
        } for text in evidence.values())
        # Require more usage evidence for ordinary noun compounds.
        if not priority and hits[title] + 2 * both < (1 if functional else 5):
            continue
        score = hits[title] + 6 * both + 5 * functional
        for head in phrase_heads(title, words):
            candidates[head].append((not priority, -score, title, evidence))

    result = {}
    for head, titles in candidates.items():
        selected = {}
        titles = sorted(titles)[:8]
        limit = min(5, 24 // len(titles))
        for _, _, title, rows in titles:
            # Reserve a place for a synset and prioritize usage glosses. Keep
            # locators after filtering and never displace a bare synset.
            keys = [key for key in rows if key not in words[head]["evidence"] and key not in selected]
            synsets = [key for key in keys if key.startswith("S16:")]
            senses = [key for key in keys if key.startswith("S28:")]
            senses.sort(key=lambda key: (key != LEARNER_SENSES.get(title), not rows[key].startswith("adv")))
            for key in (synsets[:1] + senses + synsets[1:])[:limit]:
                selected[key] = f"{title} · {rows[key]}"
        result[head] = selected
    return result


def main(additional=None, variants=None):
    additional = {word: pos.split("/") for word, pos in (additional or {}).items()}
    variants = variants or {}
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
                 if r["record_type"] == "original_item"]
    words = {}
    for item in items:
        for word in spellings(item["term"]):
            words[word] = {"forms": [], "evidence": {}}
            if "’" in word:
                words[word.replace("’", "'")] = words[word]
    editorial = additional | {variant: additional[word] for word, alternatives in variants.items() for variant in alternatives}
    for word, parts in editorial.items():
        if (not EDITORIAL_SPELLING.fullmatch(word) or word in words or len(set(parts)) != len(parts)
                or any(pos not in EDITORIAL_POS for pos in parts)):
            raise SystemExit(f"invalid editorial headword or part of speech: {word} ({'/'.join(parts)})")
        words[word] = {"forms": [], "evidence": {}}
    phrases = defaultdict(dict)
    examples, noun_links = wiktionary(sources / "originals/S28", words, phrases, editorial)
    noun_bases = {base: {} for base in noun_links.values()}
    wordnet(sources / "originals/S16", words, phrases, noun_bases)
    by_head = phrase_evidence(words, phrases, examples)
    entries = {}
    reserved = {spellings(item["term"])[0].casefold() for item in items}
    # Level-one drafts are pinned to the original reservation set.
    first_level = {spellings(item["term"])[0].casefold() for item in items if item["level"] == "1"}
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
        # Only follow unanimous noun links when no spelling has a definition.
        # The importer requires the actual source title as a listed variant.
        bases = {noun_links.get(key) for key in evidence}
        if len(bases) == 1:
            base = bases.pop()
            if noun_bases.get(base) and base not in forms:
                forms.append(base)
                evidence.update(noun_bases[base])
        candidates = forms[1:] + [form.split(": ", 1)[1].split(" (")[0] for form in usage]
        heads = first_level if item["level"] == "1" else reserved
        conflicts = sorted({s for s in candidates if s.casefold() in heads and s.casefold() != forms[0].casefold()})
        entries[item["original_id"]] = dict(lemma=forms[0], variants=forms[1:], pos=item["pos"],
                                            forms=usage, reserved=conflicts, evidence=evidence)
    index = dict(versions=versions, coverageHash=digest(coverage), entries=entries, phrases=by_head)
    if additional:
        index["additional"] = {}
    for word, parts in sorted(additional.items()):
        evidence = {}
        supported = set()
        forms = []
        alternatives = variants.get(word, [])
        ignored = {"alt-of", "UK"} if abbreviation(word) else set()
        for spelling in [word, *alternatives]:
            for key, text in words[spelling]["evidence"].items():
                part, *tags = text.split(":", 1)[0].split(", ")
                if key not in EDITORIAL_ACCEPTED_EVIDENCE and (SKIP - ignored).intersection(tags):
                    continue
                matches = {pos for pos in parts if editorial_pos(part, pos, spelling)}
                if matches:
                    evidence[key] = f"{spelling} · {text}"
                    supported.update(matches)
            forms.extend(f"{spelling}: {form}" for form in words[spelling]["forms"])
        for pos in parts:
            if pos not in supported:
                raise SystemExit(f"missing editorial evidence: {word} ({pos})")
        index["additional"][word] = dict(lemma=word, variants=alternatives, pos="/".join(parts), forms=forms,
                                         reserved=[], evidence=evidence)
    target = local / "lexical.json"
    temporary = target.with_suffix(".tmp")
    temporary.write_text(json.dumps(index, ensure_ascii=False, separators=(",", ":")))
    temporary.replace(target)
    print(f"{target}: {len(entries)} entries, {sum(len(x['evidence']) for x in entries.values())} senses, "
          f"{sum(map(len, by_head.values()))} phrase references")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--additional", metavar=("POS", "WORD"), nargs="+", action="append", default=[],
                        help="editorial headwords, optionally WORD,VARIANT; repeat a word under each requested POS")
    additional = {}
    variants = {}
    for pos, *words in parser.parse_args().additional:
        if pos not in EDITORIAL_POS or not words:
            parser.error("--additional needs a part of speech (" + ", ".join(EDITORIAL_POS) + ") and at least one word")
        for term in words:
            word, *alternatives = term.split(",")
            parts = additional.setdefault(word, [])
            if pos in parts:
                parser.error(f"duplicate editorial part of speech: {word} ({pos})")
            parts.append(pos)
            if alternatives:
                if word in variants and variants[word] != alternatives:
                    parser.error(f"conflicting editorial variants: {word}")
                variants[word] = alternatives
    main({word: "/".join(parts) for word, parts in additional.items()}, variants)
