"""Select headwords from frequency and exam evidence, then compare separately."""

import argparse
from collections import defaultdict
import csv
import gzip
import hashlib
from itertools import islice
import json
from pathlib import Path
import re
import unicodedata
import zipfile


RANK_LIMIT = 25_000
TOKEN = re.compile(r"\w+(?:['-]\w+)*")
ROMAN = re.compile(r"[ivxlcdm]+", re.IGNORECASE)
BRAND_REFERENCE = re.compile(r"\b(?:brand|company|trademark) ([\w'-]+)", re.IGNORECASE)
PUNCTUATION = str.maketrans({"’": "'", "‘": "'", "‐": "-", "‑": "-", "\u00ad": None})
WIKTIONARY_POS = {
    "noun", "verb", "adj", "adv", "pron", "prep", "conj", "det", "article",
    "intj", "num", "particle",
}
WORDNET_POS = {"n": "noun", "v": "verb", "a": "adj", "s": "adj", "r": "adv"}
INFLECTIONS = {
    "plural", "past", "present", "participle", "comparative", "superlative",
    "gerund", "third-person", "second-person", "first-person", "possessive",
}
NONORDINARY = {
    "archaic", "dated", "obsolete", "rare", "nonstandard", "misspelling",
    "dialectal", "eye-dialect", "pronunciation-spelling",
}
NONLEXICAL = {
    "proper-noun", "given-name", "surname", "brand", "brand-name", "trademark",
    "abbreviation", "initialism", "acronym", "letter",
}
NONLEXICAL_GLOSS = re.compile(
    r"^(?:\([^)]*\)\s*)?(?:(?:an?|the|registered)\s+)*"
    r"(?:trade ?mark|trade name|brand name|abbreviation|initialism|acronym|"
    r"given name|surname|\w+(?:-| )letter of the)\b"
    r"|\b(?:abbreviation|initialism|acronym) of\b", re.IGNORECASE
)


def normalize(text):
    return unicodedata.normalize("NFC", text).translate(PUNCTUATION)


def single_word(word):
    return (
        (len(word) > 1 or word in {"a", "I"})
        and word.replace("'", "").replace("-", "").isalpha()
        and TOKEN.fullmatch(word)
    )


def wordnet(path, forms):
    with zipfile.ZipFile(path) as archive:
        ordinary = set()
        numeric = set()
        entries = []
        for name in archive.namelist():
            if not name.endswith(".json") or name.endswith("/frames.json"):
                continue
            if "/entries-" in name:
                entries.append(name)
                continue
            for key, synset in json.loads(archive.read(name)).items():
                if not synset.get("instance_hypernym") and any(
                    not NONLEXICAL_GLOSS.search(gloss) for gloss in synset.get("definition", [])
                ):
                    ordinary.add(key)
                    if any(member.isdecimal() for member in synset.get("members", [])):
                        numeric.add(key)
        for name in entries:
            for title, parts in json.loads(archive.read(name)).items():
                word = normalize(title)
                if not word.islower() or not single_word(word):
                    continue
                excluded = numeric if ROMAN.fullmatch(word) else ()
                for pos, entry in parts.items():
                    keys = (sense["synset"] for sense in entry["sense"])
                    if any(key in ordinary and key not in excluded for key in keys):
                        forms[word, WORDNET_POS[pos.split("-", 1)[0]]].update(
                            map(normalize, entry.get("form", []))
                        )


def wiktionary(path, forms, observed):
    reverse = defaultdict(set)
    with gzip.open(path) as stream:
        for raw in stream:
            entry = json.loads(raw)
            word, pos = normalize(entry["word"]), entry["pos"]
            if entry.get("lang_code") != "en" or pos not in WIKTIONARY_POS or not single_word(word):
                continue
            if pos == "num" and ROMAN.fullmatch(word):
                continue
            ordinary = False
            for sense in entry.get("senses", []):
                tags = set(sense.get("tags", []))
                if tags & (NONORDINARY | NONLEXICAL):
                    continue
                if "form-of" in tags or sense.get("form_of"):
                    if word.casefold() in observed and tags & INFLECTIONS:
                        for base in sense.get("form_of", []):
                            reverse[normalize(base["word"]), pos].add(word)
                elif not ordinary and not sense.get("alt_of") and "alt-of" not in tags:
                    ordinary = any(
                        not NONLEXICAL_GLOSS.search(gloss)
                        and not any(brand.casefold() == word.casefold()
                                    for brand in BRAND_REFERENCE.findall(gloss))
                        for gloss in sense.get("glosses", [])
                    )
            if ordinary:
                attested = forms[word, pos]
                for form in entry.get("forms", []):
                    tags = set(form.get("tags", []))
                    if tags & INFLECTIONS and not tags & (NONORDINARY | NONLEXICAL | {"alternative"}):
                        attested.add(normalize(form["form"]))
    for key, inflected in reverse.items():
        if key in forms:
            forms[key].update(inflected)


def frequency(path):
    ranks = {}
    rank = 0
    with path.open(encoding="utf-8", newline="") as stream:
        rows = csv.DictReader(stream, delimiter="\t")
        for expected, row in enumerate(islice(rows, RANK_LIMIT), 1):
            rank, word = int(row["rank"]), normalize(row["word"])
            if rank != expected:
                raise ValueError(f"Expected frequency rank {expected}, found {rank}")
            ranks.setdefault(word.casefold(), (rank, word))
        if rank < RANK_LIMIT:
            raise ValueError(f"Frequency input must contain at least {RANK_LIMIT:,} rows")
    return ranks


def sha256(path):
    with path.open("rb") as stream:
        return hashlib.file_digest(stream, "sha256").hexdigest()


def exam_occurrences(manifest, texts):
    occurrences = defaultdict(set)
    with manifest.open(encoding="utf-8", newline="") as stream:
        for row in csv.DictReader(stream, delimiter="\t"):
            exam, year = row["exam"], int(row["year"])
            if exam not in {"gsat", "ast", "asdt"}:
                raise ValueError(f"Unrecognized exam: {exam}")
            path = texts / f"{exam}-{year}.txt"
            if sha256(path) != row["text_sha256"]:
                raise ValueError(f"Exam text hash mismatch: {path}")
            text = normalize(unicodedata.normalize("NFKC", path.read_text(encoding="utf-8")))
            for word in set(TOKEN.findall(text)):
                if single_word(word):
                    occurrences[word.casefold()].add((exam, year))
    return occurrences


def write_tsv(path, header, rows):
    with path.open("w", encoding="utf-8", newline="") as stream:
        writer = csv.writer(stream, delimiter="\t", lineterminator="\n")
        writer.writerow(header)
        writer.writerows(rows)


def select(args):
    ranks = frequency(args.frequency)
    exams = exam_occurrences(args.exams, args.exam_texts)
    forms = defaultdict(set)
    wordnet(args.wordnet, forms)
    wiktionary(args.wiktionary, forms, ranks.keys() | exams.keys())
    by_word = defaultdict(set)
    for (word, _), inflected in forms.items():
        by_word[word].update(inflected)
    rows = []
    for word, inflected in sorted(by_word.items()):
        keys = {form.casefold() for form in inflected | {word} if single_word(form)}
        rank, match = min((ranks[key] for key in keys if key in ranks), default=(None, ""))
        papers = {paper for key in keys for paper in exams.get(key, ())}
        if rank is not None or papers:
            rows.append((word, rank, match, ",".join(f"{exam}-{year}" for exam, year in sorted(papers))))
    write_tsv(args.out, ("word", "frequency_rank", "frequency_form", "exams"), rows)
    common = sum(rank is not None for _, rank, _, _ in rows)
    examined = sum(bool(papers) for _, _, _, papers in rows)
    print(f"Selected: {len(rows):,}; frequency: {common:,}; exam: {examined:,}; "
          f"both reasons: {common + examined - len(rows):,}")


def compare(args):
    with args.selection.open(encoding="utf-8", newline="") as stream:
        selected = {row["word"] for row in csv.DictReader(stream, delimiter="\t")}
    with args.dictionary.open(encoding="utf-8") as stream:
        dictionary = [normalize(json.loads(line)["article"]["lemma"]) for line in stream]
    existing = set(dictionary)
    groups = {
        "both": selected & existing,
        "selection only": selected - existing,
        "kept as an editorial choice": existing - selected,
    }
    rows = sorted((word, label) for label, words in groups.items() for word in words)
    write_tsv(args.out, ("word", "comparison"), rows)
    for label, words in groups.items():
        print(f"{label}: {len(words):,}")
    first = dictionary[:6003]
    print(f"First 6,003 dictionary entries selected: {sum(word in selected for word in first):,} of {len(first):,}")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    commands = parser.add_subparsers(required=True)
    selection = commands.add_parser("select", help="select independently of the Lexvane dictionary")
    for flag in ("frequency", "wordnet", "wiktionary", "exams", "exam-texts", "out"):
        selection.add_argument(f"--{flag}", type=Path, required=True)
    selection.set_defaults(run=select)
    comparison = commands.add_parser("compare", help="compare selected headwords with Lexvane")
    for flag in ("selection", "dictionary", "out"):
        comparison.add_argument(f"--{flag}", type=Path, required=True)
    comparison.set_defaults(run=compare)
    args = parser.parse_args()
    args.run(args)


if __name__ == "__main__":
    main()
