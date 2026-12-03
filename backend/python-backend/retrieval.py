"""Retrieve keyword and semantic candidates, fuse their ranks and hydrate results."""
import asyncio
import logging
import os
from time import perf_counter

import grpc

import search_pb2 as pb
from embeddings import semantic

CANDIDATES = int(os.getenv("CANDIDATE_LIMIT", "50"))
RRF_K = int(os.getenv("RRF_K", "60"))
if not 1 <= CANDIDATES <= 100 or RRF_K < 1:
    raise ValueError("CANDIDATE_LIMIT must be 1–100 and RRF_K must be positive")


async def keywords(stub, query, limit):
    reply = await stub.KeywordSearch(pb.SearchRequest(query=query, limit=limit), timeout=10)
    hits = {}
    for hit in reply.results:
        if hit.external_id not in hits:
            hits[hit.external_id] = dict(external_id=hit.external_id, title=hit.title, url=hit.url,
                                        snippet=hit.snippet, bm25_score=hit.score, bm25_rank=len(hits)+1)
    return hits


def fuse(keyword, vectors):
    merged = {key: dict(hit) for key, hit in keyword.items()}
    for rank, (key, similarity) in enumerate(vectors, 1):
        hit = merged.setdefault(key, {"external_id": key})
        hit.update(semantic_rank=rank, cosine_similarity=similarity)
    for hit in merged.values():
        hit["rrf_score"] = sum(1 / (RRF_K + hit[r]) for r in ("bm25_rank", "semantic_rank") if r in hit)
    return sorted(merged.values(), key=lambda h: (-h["rrf_score"], h["external_id"]))


async def hydrate(stub, hits, query, k):
    results = []
    for hit in hits:
        if "url" not in hit:
            try:
                doc = await stub.GetDocument(pb.DocumentRequest(
                    external_id=hit["external_id"], query=query), timeout=5)
            except grpc.aio.AioRpcError as err:
                if err.code() == grpc.StatusCode.NOT_FOUND:
                    continue  # A sync after an index replacement will prune this vector.
                raise
            hit.update(url=doc.url, title=doc.title, snippet=doc.snippet)
        results.append(hit)
        if len(results) == k:
            break
    return results


async def hybrid(stub, client, query, k):
    start = perf_counter()
    limit = max(k, CANDIDATES)
    keyword, vectors = await asyncio.gather(keywords(stub, query, limit),
                                            semantic(client, query, limit), return_exceptions=True)
    if isinstance(keyword, BaseException):
        raise keyword
    fallback = isinstance(vectors, Exception)
    if fallback:
        logging.warning("Semantic retrieval unavailable (%s)", type(vectors).__name__)
        results = list(keyword.values())[:k]
    else:
        results = await hydrate(stub, fuse(keyword, vectors), query, k)
    return dict(query=query, results=results, fallback=fallback, time_taken_ms=(perf_counter()-start)*1000)
