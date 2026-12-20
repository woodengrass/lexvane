import hashlib
import io
import json
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

import review_batch
from review_batch import review_evidence


class ReviewBatchTests(unittest.TestCase):
    @patch("urllib.request.urlopen")
    def test_openrouter_records_review_and_usage_without_credentials(self, send):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            key = root / "key"
            key.write_text("test-secret\n")
            (root / "input.json").write_text(json.dumps({"policy": "policy", "entries": [
                {"lemma": "red", "forms": [], "evidence": {"a": "red · adj: color"}}]}))
            draft = root / "draft.json"
            draft.write_text(json.dumps({"entries": [{"lemma": "red", "senses": [
                {"pos": "adj", "meaning": "紅色", "refs": ["a"], "usage": {}}]}]}))
            model = "google/gemini-4-hydrogen"
            review = {"draft_hash": hashlib.sha256(draft.read_bytes()).hexdigest(),
                      "model": f"openrouter/{model}-high", "session": "independent",
                      "entries": [{"lemma": "red", "senses": [{"verdict": "passed"}]}]}
            usage = {"prompt_tokens": 123, "completion_tokens": 45, "cost": 0.012,
                     "completion_tokens_details": {"reasoning_tokens": 12}}
            send.return_value = io.BytesIO(json.dumps({
                "id": "gen-123", "model": model, "usage": usage,
                "choices": [{"finish_reason": "stop", "message": {"content": json.dumps(review)}}]
            }).encode())
            with patch.object(review_batch, "OPENROUTER_KEY", key), patch(
                    "sys.argv", ["review_batch", "--batch-dir", directory, "--backend",
                                 "openrouter", "--model", model, "--effort", "high"]):
                self.assertEqual(review_batch.main(), 0)
            request = send.call_args.args[0]
            self.assertEqual(request.get_header("Authorization"), "Bearer test-secret")
            body = json.loads(request.data)
            self.assertEqual(body["model"], model)
            self.assertEqual(body["reasoning"]["effort"], "high")
            self.assertEqual(body["response_format"]["type"], "json_object")
            self.assertIn(review["model"], body["messages"][0]["content"])
            self.assertEqual(json.loads((root / "review.json").read_text()), review)
            receipt = (root / "receipt.json").read_text()
            self.assertNotIn("test-secret", receipt)
            call, = json.loads(receipt)["calls"]
            self.assertEqual((call["conversation_id"], call["model"], call["effort"], call["usage"]),
                             ("gen-123", review["model"], "high", usage))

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
