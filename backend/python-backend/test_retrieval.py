import json
import math
import unittest
from unittest.mock import patch

import httpx

from embeddings import chunks, embed, SemanticUnavailable
from retrieval import fuse, RRF_K


class RetrievalTests(unittest.IsolatedAsyncioTestCase):
    def test_fusion_uses_one_based_ranks_and_stable_ties(self):
        keyword = {"a": {"external_id": "a", "bm25_rank": 1},
                   "b": {"external_id": "b", "bm25_rank": 2}}
        results = fuse(keyword, [("c", 0.99), ("b", 0.01)])
        self.assertEqual(["b", "a", "c"], [r["external_id"] for r in results])
        self.assertAlmostEqual(results[0]["rrf_score"], 2 / (RRF_K + 2))
        self.assertNotIn("semantic_rank", keyword["b"])

    def test_chunks_preserve_long_unicode_text(self):
        text = "Example 🌍  " * 450 + "界" * 1800
        parts = list(chunks(text))
        self.assertEqual(text, "".join(parts))
        self.assertTrue(all(0 < len(p.encode()) <= 1800 for p in parts))
        self.assertEqual(["a title"], list(chunks("a title")))

    async def test_embedding_dimension_and_normalization(self):
        values = [3, 4] + [0] * 766

        def respond(request):
            self.assertEqual(json.loads(request.content)["taskType"], "RETRIEVAL_QUERY")
            return httpx.Response(200, json={"embedding": {"values": values}})

        with patch.dict("os.environ", GEMINI_API_KEY="test-only"):
            async with httpx.AsyncClient(transport=httpx.MockTransport(respond)) as client:
                vector = json.loads(await embed(client, "q", "RETRIEVAL_QUERY"))
                self.assertAlmostEqual(math.hypot(*vector), 1.0)
                values.pop()
                with self.assertRaises(SemanticUnavailable):
                    await embed(client, "q", "RETRIEVAL_QUERY")
