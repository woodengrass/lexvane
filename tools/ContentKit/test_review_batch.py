import unittest

from review_batch import review_evidence


class ReviewBatchTests(unittest.TestCase):
    def test_review_keeps_word_senses_and_relevant_phrase_sources(self):
        evidence = {
            "a": "little · adj: small",
            "b": "a little · adv: slightly",
            "c": "little by little · adv: gradually",
            "d": "little one · noun: child",
            "e": "little finger · noun: pinkie",
            "f": "little more · adv: slightly more",
            "g": "little · adj: small",
            "h": "little · adj: small",
        }
        entry = {"lemma": "little", "evidence": evidence}
        article = {"senses": [{"refs": ["c", "g", "h"], "usage": {"collocations": [
            {"english": "my Little One"}, {"english": "pinky", "refs": ["e"]},
        ]}}]}
        self.assertEqual(review_evidence(entry, article),
                         {key: evidence[key] for key in "bcdegh"})
