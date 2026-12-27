import csv
import gzip
import hashlib
import json
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import unittest
import zipfile


class SelectionTest(unittest.TestCase):
    def test_only_source_attested_words_qualify_before_dictionary_comparison(self):
        with tempfile.TemporaryDirectory() as temp:
            root = Path(temp)
            script = root / "select_vocabulary.py"
            shutil.copyfile(Path(__file__).with_name(script.name), script)
            ranked = ["went", "read", "Alice", "Acme", "42", "un", "jump", "glowzz",
                      "BadGear", "iii", "three", "TE"]
            ranked.extend(f"noise{number}" for number in range(len(ranked) + 1, 25000))
            ranked.extend(["brisk", "lantern"])
            (root / "frequency.tsv").write_text(
                "rank\tword\tband_cb\n" + "".join(
                    f"{rank}\t{word}\t500\n" for rank, word in enumerate(ranked, 1)
                ), encoding="utf-8"
            )
            words = {
                "go": {"v-1": {"form": ["went"], "sense": [{"synset": "1-v"}]}},
                "jump": {"v": {"sense": [{"synset": "1-v"}]}},
                "Alice": {"n": {"sense": [{"synset": "2-n"}]}},
                "acme": {"n": {"sense": [{"synset": "3-n"}]}},
                "iii": {"a": {"sense": [{"synset": "4-s"}]}},
                "three": {"a": {"sense": [{"synset": "4-s"}]}},
            }
            synsets = {
                "1-v": {"definition": ["Move."], "members": ["go", "jump"]},
                "2-n": {"definition": ["A person."], "instance_hypernym": ["4-n"]},
                "3-n": {"definition": ["A trademark for a product."], "members": ["acme"]},
                "4-s": {"definition": ["Being one more than two."], "members": ["three", "3", "iii"]},
            }
            with zipfile.ZipFile(root / "S16", "w") as wordnet:
                wordnet.writestr("src/yaml/entries-a.json", json.dumps(words))
                wordnet.writestr("src/yaml/test.json", json.dumps(synsets))
            items = [
                ("read", "verb", {"glosses": ["Interpret text."]}),
                ("read", "noun", {"glosses": ["An act of reading."]}),
                ("reads", "verb", {"tags": ["form-of", "present"], "form_of": [{"word": "read"}]}),
                ("lantern", "noun", {"glosses": ["A light."]}),
                ("brisk", "adj", {"glosses": ["Quick."]}),
                ("leaf", "noun", {"glosses": ["Part of a plant."]}),
                ("leaves", "noun", {"tags": ["form-of", "plural"], "form_of": [{"word": "leaf"}]}),
                ("un", "prefix", {"glosses": ["Indicates negation."]}),
                ("Alice", "name", {"glosses": ["A given name."]}),
                ("Acme", "noun", {"glosses": ["A product."], "tags": ["trademark"]}),
                ("BadGear", "noun", {"glosses": ["A shoe made by the brand BadGear."]}),
                ("TE", "noun", {"glosses": ["French initialism of a foreign organization."]}),
                ("42", "num", {"glosses": ["A number."]}),
            ]
            with gzip.open(root / "S28", "wt", encoding="utf-8") as wiktionary:
                for word, pos, sense in items:
                    wiktionary.write(json.dumps({
                        "word": word, "lang_code": "en", "pos": pos, "senses": [sense],
                    }) + "\n")
            papers = root / "papers"
            papers.mkdir()
            exam_index = "exam\tyear\turl\tpdf_sha256\ttext_sha256\n"
            for key, text in {"gsat-115": "READS leaves 42 Alice leaves2", "ast-110": "Go; leaves."}.items():
                (papers / f"{key}.txt").write_text(text, encoding="utf-8")
                exam, year = key.split("-")
                digest = hashlib.sha256(text.encode()).hexdigest()
                exam_index += f"{exam}\t{year}\thttps://www.ceec.edu.tw/test.pdf\t{'0' * 64}\t{digest}\n"
            (root / "exams.tsv").write_text(exam_index, encoding="utf-8")

            def run(*args):
                return subprocess.run(
                    [sys.executable, "-I", script.name, *args], cwd=root, text=True, capture_output=True
                )

            select = ("select", "--frequency", "frequency.tsv", "--wordnet", "S16", "--wiktionary", "S28",
                      "--exams", "exams.tsv", "--exam-texts", "papers")
            expected = (
                "word\tfrequency_rank\tfrequency_form\texams\n"
                "brisk\t25000\tbrisk\t\n"
                "go\t1\twent\tast-110\n"
                "jump\t7\tjump\t\n"
                "leaf\t\t\tast-110,gsat-115\n"
                "read\t2\tread\tgsat-115\n"
                "three\t11\tthree\t\n"
            )
            for output in ("selected.tsv", "repeated.tsv"):
                result = run(*select, "--out", output)
                self.assertEqual(result.returncode, 0, result.stderr)
                self.assertEqual((root / output).read_bytes(), expected.encode())

            dictionary = root / "dictionary.jsonl"
            dictionary.write_text("".join(
                json.dumps({"article": {"lemma": word, "aliases": ["jump"]}}) + "\n"
                for word in ["go", "Read", "read"]
            ), encoding="utf-8")
            result = run("compare", "--selection", "selected.tsv", "--dictionary", dictionary.name,
                         "--out", "comparison.tsv")
            self.assertEqual(result.returncode, 0, result.stderr)
            with (root / "comparison.tsv").open(encoding="utf-8") as stream:
                comparison = list(csv.reader(stream, delimiter="\t"))
            self.assertEqual(comparison, [
                ["word", "comparison"],
                ["Read", "kept as an editorial choice"],
                ["brisk", "selection only"],
                ["go", "both"],
                ["jump", "selection only"],
                ["leaf", "selection only"],
                ["read", "both"],
                ["three", "selection only"],
            ])
            self.assertIn("First 6,003 dictionary entries selected: 2 of 3", result.stdout)
