"""Evaluate real ranked URLs against binary relevance judgments on the local index."""
import argparse
import asyncio
import json
import math
from pathlib import Path
from statistics import mean
from time import perf_counter

from app import resources
from embeddings import semantic
from retrieval import CANDIDATES, hybrid, hydrate, keywords


def metrics(urls, relevant, k):
    seen = set()
    gains = []
    for url in urls[:k]:
        gains.append(int(url in relevant and url not in seen))
        seen.add(url)
    dcg = sum(gain / math.log2(rank + 2) for rank, gain in enumerate(gains))
    ideal = sum(1 / math.log2(i + 2) for i in range(min(k, len(relevant))))
    return sum(gains) / k, dcg / ideal


async def evaluate(args):
    queries = json.loads(args.judgments.read_text())
    async with resources() as (stub, client):
        for mode in args.modes:
            scores = []
            for row in queries:
                query = row["query"]
                start = perf_counter()
                if mode == "classic":
                    hits = list((await keywords(stub, query, max(CANDIDATES, args.k))).values())
                elif mode == "semantic":
                    vectors = await semantic(client, query, max(CANDIDATES, args.k))
                    hits = await hydrate(stub, [{"external_id": id_} for id_, _ in vectors], query, args.k)
                else:
                    response = await hybrid(stub, client, query, args.k)
                    if response["fallback"]:
                        raise RuntimeError("Hybrid fell back to BM25. Sync vectors before evaluating.")
                    hits = response["results"]
                elapsed = (perf_counter() - start) * 1000
                scores.append((*metrics([h["url"] for h in hits], set(row["urls"]), args.k), elapsed))
            precision, ndcg, latency = map(mean, zip(*scores))
            print(f"{mode}: queries={len(scores)} P@{args.k}={precision:.4f} "
                  f"NDCG@{args.k}={ndcg:.4f} mean_latency_ms={latency:.2f}", flush=True)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--judgments", type=Path, default=Path(__file__).with_name("judgments.json"))
    parser.add_argument("--modes", nargs="+", choices=["classic", "semantic", "hybrid"],
                        default=["classic", "semantic", "hybrid"])
    parser.add_argument("--k", type=int, choices=range(1, 101), default=5, metavar="1..100")
    asyncio.run(evaluate(parser.parse_args()))
