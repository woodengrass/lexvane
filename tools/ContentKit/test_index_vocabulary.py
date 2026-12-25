import gzip
import json
from contextlib import chdir
from pathlib import Path
import subprocess
import sys
from tempfile import TemporaryDirectory
import unittest
import zipfile

import index_vocabulary as index


class PhraseEvidenceTests(unittest.TestCase):
    def extract(self, words, rows, synsets=None, additional=None, options=None):
        with TemporaryDirectory() as workspace, chdir(workspace):
            originals = Path("content/sources/originals")
            originals.mkdir(parents=True)
            coverage = Path("content/coverage/local")
            coverage.mkdir(parents=True)
            for key in ("S01", "S17"):
                (originals / key).write_text("fixture")
            with zipfile.ZipFile(originals / "S16", "w") as archive:
                entries, definitions = {}, {}
                for word, key, gloss in synsets or []:
                    entries.setdefault(word, {})[key.split("-")[-1]] = {"sense": [{"synset": key}]}
                    definitions[key] = {"definition": [gloss]}
                archive.writestr("src/entries-fixture.json", json.dumps(entries))
                archive.writestr("src/adv.fixture.json", json.dumps(definitions))
            with gzip.open(originals / "S28", "wt") as stream:
                for row in rows:
                    print(json.dumps({"lang_code": "en", "pos": "adv", **row}), file=stream)
            with (originals.parent / "registry.jsonl").open("w") as stream:
                for source in originals.iterdir():
                    print(json.dumps({"source_id": source.name, "source_version": "fixture",
                                      "content_sha256": index.digest(source),
                                      "permissions": {op: {"status": "allowed"}
                                                      for op in ("extract", "retain", "local_analysis")}}), file=stream)
            with (coverage / "ceec-map.jsonl").open("w") as stream:
                print(json.dumps({"complete": True, "source_version": "fixture"}), file=stream)
                for word in words:
                    print(json.dumps({"record_type": "original_item", "item": {
                        "term": word, "pos": "fixture-pos", "level": "1", "original_id": word}}), file=stream)
            if options is not None:
                result = subprocess.run([sys.executable, index.__file__, *options], capture_output=True, text=True)
                if result.returncode:
                    raise ValueError(result.stderr.strip())
            elif additional is None:
                index.main()
            else:
                index.main(additional)
            return json.loads((coverage / "lexical.json").read_text())

    def test_editorial_headword_keeps_evidence_for_each_requested_pos(self):
        rows = [
            {"word": "French", "pos": "adj", "senses": [{"glosses": ["Of France."]}]},
            {"word": "French", "pos": "name", "senses": [{"glosses": ["The language of France."]}]},
            {"word": "French", "pos": "verb", "senses": [{"glosses": ["To trim a cut of meat."]}]},
        ]
        options = ["--additional", "adjective", "French", "--additional", "noun", "French"]
        entry = self.extract([], rows, options=options)["additional"]["French"]
        self.assertEqual("adjective/noun", entry["pos"])
        self.assertEqual({"S28:1.1": "French · adj: Of France.",
                          "S28:2.1": "French · name: The language of France."}, entry["evidence"])
        with self.assertRaisesRegex(ValueError, r"missing editorial evidence: French \(adverb\)"):
            self.extract([], rows, options=options + ["--additional", "adverb", "French"])

    def test_editorial_word_keeps_named_senses_but_not_other_slang_or_historical(self):
        senses = [{"glosses": ["A slang sense."], "tags": ["slang"]}]
        senses += [{"glosses": ["An obsolete sense."], "tags": ["obsolete"]}] * 5
        senses += [{"glosses": ["Gain unauthorized access to a computer."], "tags": ["slang"]},
                   {"glosses": ["Gain unauthorized access to an account."], "tags": ["slang"]}]
        abolition = [{"glosses": ["The act of abolishing."]},
                     {"glosses": ["An amnesty."], "tags": ["obsolete"]},
                     {"glosses": ["The ending of the slave trade or of slavery."],
                      "tags": ["UK", "US", "capitalized", "historical", "often"]},
                     {"glosses": ["The ending of convict transportation."],
                      "tags": ["Australia", "capitalized", "historical", "often"]}]
        filler = {"word": "filler", "pos": "noun", "senses": [{"glosses": ["Filler."]}]}
        rows = [filler] * 502
        rows.append({"word": "abolition", "pos": "noun", "senses": abolition})
        rows += [filler] * (4139 - len(rows) - 1)
        rows.append({"word": "hack", "pos": "verb", "senses": senses})
        additional = self.extract([], rows, additional={"hack": "verb", "abolition": "noun"})["additional"]
        self.assertEqual({"S28:4139.7", "S28:4139.8"}, set(additional["hack"]["evidence"]))
        self.assertEqual({"S28:503.1", "S28:503.3"}, set(additional["abolition"]["evidence"]))

    def test_editorial_noun_uses_only_selected_pos_evidence_and_forms(self):
        data = self.extract(["light"], [
            {"word": "light", "pos": "noun", "senses": [{"glosses": ["Illumination."]}]},
            {"word": "kindness", "pos": "noun",
             "forms": [{"form": "kindnesses", "tags": ["plural"]}],
             "senses": [{"glosses": ["A kind act."]},
                        {"glosses": ["An old meaning."], "tags": ["obsolete"]}]},
            {"word": "kindness", "pos": "verb", "forms": [{"form": "kindnessed", "tags": ["past"]}],
             "senses": [{"glosses": ["An unrelated verb."]}]},
        ], [("kindness", "1-n", "a kind act")], {"kindness": "noun"})
        self.assertEqual({"light"}, set(data["entries"]))
        entry = data["additional"]["kindness"]
        self.assertEqual("noun", entry["pos"])
        self.assertEqual(["kindness: kindnesses (plural)"], entry["forms"])
        self.assertEqual({"S28:2.1": "kindness · noun: A kind act.", "S16:1-n": "kindness · n: a kind act"},
                         entry["evidence"])

    def test_editorial_abbreviations_keep_source_locators_and_inflected_spellings(self):
        entries = self.extract(["light"], [
            {"word": "light", "pos": "noun", "senses": [{"glosses": ["Illumination."]}]},
            {"word": "US", "pos": "name", "senses": [
                {"glosses": ["Initialism of the United States."], "tags": ["initialism", "alt-of"]},
                {"glosses": ["An obsolete sense."], "tags": ["obsolete", "alt-of"]}]},
            {"word": "B&B", "pos": "noun", "senses": [
                {"glosses": ["Initialism of bed and breakfast."], "tags": ["initialism", "alt-of"]}]},
            {"word": "B&Bs", "pos": "noun", "senses": [
                {"glosses": ["plural of B&B"], "tags": ["form-of", "plural"], "form_of": [{"word": "B&B"}]}]},
        ], [("km", "1-n", "kilometer")], {"US": "noun", "B&B": "noun", "km": "noun"})["additional"]
        self.assertEqual({"S28:2.1"}, set(entries["US"]["evidence"]))
        self.assertEqual("B&B · noun, initialism, alt-of: Initialism of bed and breakfast.",
                         entries["B&B"]["evidence"]["S28:3.1"])
        self.assertIn("B&B: B&Bs (plural)", entries["B&B"]["forms"])
        self.assertEqual("km · n: kilometer", entries["km"]["evidence"]["S16:1-n"])

    def test_editorial_abbreviations_can_start_with_digits_or_expand_to_phrases(self):
        entries = self.extract([], [
            {"word": "3D", "pos": "adj", "senses": [{"glosses": ["Abbreviation of three-dimensional."]}]},
            {"word": "FYI", "pos": "phrase", "senses": [{"glosses": ["Initialism of for your information."]}]},
            {"word": "BTW", "pos": "prep_phrase", "senses": [{"glosses": ["Initialism of by the way."]}]},
            {"word": "TBA", "pos": "phrase", "senses": [{"glosses": ["Initialism of to be announced."]}]},
        ], additional={"3D": "adjective", "FYI": "interjection", "BTW": "adverb", "TBA": "adjective"})["additional"]
        for word, pos, ref in [("3D", "adjective", "S28:1.1"), ("FYI", "interjection", "S28:2.1"),
                               ("BTW", "adverb", "S28:3.1"), ("TBA", "adjective", "S28:4.1")]:
            self.assertEqual(pos, entries[word]["pos"])
            self.assertEqual({ref}, set(entries[word]["evidence"]))

    def test_parentheses_distinguish_full_words_from_suffixes_before_slash_alternatives(self):
        data = self.extract(["debate(debating)", "announce(ment)/notice"], [
            {"word": "debate", "pos": "verb", "senses": [{"glosses": ["Discuss."]}]},
            {"word": "debating", "pos": "noun", "senses": [{"glosses": ["Formal discussion."]}]},
            {"word": "announce", "pos": "verb", "senses": [{"glosses": ["Declare."]}]},
            {"word": "announcement", "pos": "noun", "senses": [{"glosses": ["A declaration."]}]},
            {"word": "notice", "pos": "noun", "senses": [{"glosses": ["A bulletin."]}]},
        ])["entries"]
        self.assertEqual(["debating"], data["debate(debating)"]["variants"])
        self.assertEqual("debating · noun: Formal discussion.", data["debate(debating)"]["evidence"]["S28:2.1"])
        self.assertEqual(["announcement", "notice"], data["announce(ment)/notice"]["variants"])

    def test_form_only_noun_keeps_its_locator_and_gets_the_linked_noun_definition(self):
        plural = {"glosses": ["plural of signal"], "tags": ["form-of", "plural"],
                  "form_of": [{"word": "signal"}]}
        entries = self.extract(["signals", "lights"], [
            {"word": "signals", "pos": "noun", "senses": [plural]},
            {"word": "lights", "pos": "noun", "senses": [
                {"glosses": ["plural of light"], "tags": ["form-of", "plural"],
                 "form_of": [{"word": "light"}]}, {"glosses": ["Lungs."]}]},
        ], [("signal", "1-n", "a sign"), ("signal", "2-v", "give a sign"),
            ("light", "3-n", "illumination")])["entries"]
        self.assertEqual({"S28:1.1": "signals · noun, form-of, plural: plural of signal",
                          "S16:1-n": "signal · n: a sign"}, entries["signals"]["evidence"])
        self.assertEqual(["signal"], entries["signals"]["variants"])
        self.assertNotIn("S16:3-n", entries["lights"]["evidence"])

    def test_phrase_locators_survive_filtering_and_do_not_change_bare_evidence(self):
        data = self.extract(["little", "lot"], [
            {"word": "little", "senses": [{"glosses": ["Hardly."]}]},
            {"word": "lot", "pos": "noun", "senses": [{"glosses": ["A parcel of land."]}]},
            {"word": "a little", "forms": [{"form": "unrelated", "tags": ["plural"]}],
             "senses": [{"glosses": ["Old usage."], "tags": ["archaic"]},
                        {"glosses": ["Slightly."]}]},
            {"word": "a lot", "senses": [{"glosses": ["Very much."]}]},
            {"word": "a lottery", "senses": [{"glosses": ["Unrelated."]}]},
        ], [("a little", "123-r", "somewhat"), ("a lot", "456-r", "very much")])
        self.assertEqual({"S28:1.1": "little · adv: Hardly."}, data["entries"]["little"]["evidence"])
        self.assertEqual([], data["entries"]["little"]["forms"])
        phrases = data.get("phrases", {})
        self.assertEqual({"S16:123-r": "a little · r: somewhat", "S28:3.2": "a little · adv: Slightly."},
                         phrases.get("little"))
        self.assertEqual({"S16:456-r", "S28:4.1"}, set(phrases["lot"]))

    def test_usage_promotes_a_phrasal_verb_within_the_budget(self):
        rows = [{"word": "look", "pos": "verb", "senses": [{"glosses": ["To see."], "examples": [
            {"type": "example", "text": f"Look up the {noun}."} for noun in ("date", "price", "time")]}]}]
        for particle in "abcdefghijklmnopqrstuvwxy":
            rows.append({"word": "look " + particle, "pos": "verb",
                         "senses": [{"glosses": ["Less frequent."], "examples": [
                             {"type": "example", "text": "Look " + particle + " here."}]}]})
        rows.append({"word": "look up", "pos": "verb", "senses": [
            {"glosses": ["To seek information."], "examples": [
                {"type": "quotation", "text": "Do not copy this."}]}]})
        phrases = self.extract(["look"], rows).get("phrases", {}).get("look", {})
        self.assertIn("look up · verb: To seek information.", phrases.values())
        self.assertLessEqual(len(phrases), 24)
        self.assertFalse(any("fixture-pos" in value for value in phrases.values()))
