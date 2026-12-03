"""Gemini retrieval embeddings and incremental pgvector indexing."""
import hashlib
import json
import math
import os

import psycopg

import search_pb2 as pb

MODEL = "gemini-embedding-001"
ENDPOINT = f"https://generativelanguage.googleapis.com/v1beta/models/{MODEL}:embedContent"
DIMENSIONS = 768


def chunks(text, limit=1800):
    # The byte budget also bounds token count for non-English text. Prefer
    # whitespace boundaries, but allow long unbroken strings to span chunks.
    data = text.encode()
    start = 0
    while start < len(data):
        end = min(start + limit, len(data))
        if end < len(data):
            while data[end] & 0xc0 == 0x80:
                end -= 1
            boundary = data.rfind(b" ", start + limit // 2, end)
            if boundary != -1:
                end = boundary + 1
        yield data[start:end].decode()
        start = end


class SemanticUnavailable(Exception):
    pass


async def embed(client, text, task):
    key = os.getenv("GEMINI_API_KEY")
    if not key:
        raise SemanticUnavailable("Gemini credentials are missing")
    response = await client.post(ENDPOINT, headers={"x-goog-api-key": key}, json={
        "model": f"models/{MODEL}", "content": {"parts": [{"text": text}]},
        "taskType": task, "outputDimensionality": DIMENSIONS,
    })
    response.raise_for_status()
    values = response.json()["embedding"]["values"]
    norm = math.hypot(*values)
    if len(values) != DIMENSIONS or not math.isfinite(norm) or norm == 0:
        raise SemanticUnavailable("Invalid embedding")
    return json.dumps([v / norm for v in values], allow_nan=False)


async def connect():
    dsn = os.getenv("DATABASE_URL")
    if not dsn:
        raise SemanticUnavailable("Vector database is unconfigured")
    return await psycopg.AsyncConnection.connect(dsn, connect_timeout=4, autocommit=True)


async def semantic(client, query, limit):
    if not os.getenv("GEMINI_API_KEY"):
        raise SemanticUnavailable("Gemini credentials are missing")
    async with await connect() as db:
        if not await (await db.execute("SELECT 1 FROM document_chunks LIMIT 1")).fetchone():
            raise SemanticUnavailable("Vector index is empty")
        vector = await embed(client, query, "RETRIEVAL_QUERY")
        rows = await db.execute("""
            SELECT external_id, 1 - min(embedding <=> %s::vector) AS similarity
            FROM document_chunks GROUP BY external_id
            ORDER BY similarity DESC, external_id LIMIT %s
        """, (vector, limit))
        return await rows.fetchall()


async def synchronize(stub, client):
    async with await connect() as db:
        # Also serializes a manual sync with the periodic job. PostgreSQL
        # releases the session lock if this process exits mid-document.
        locked, = await (await db.execute("SELECT pg_try_advisory_lock(172911743)")).fetchone()
        if not locked:
            return
        await db.execute("CREATE EXTENSION IF NOT EXISTS vector")
        await db.execute("""
            CREATE TABLE IF NOT EXISTS document_chunks (
                external_id text NOT NULL, part integer NOT NULL,
                content_hash text NOT NULL, embedding vector(768) NOT NULL,
                PRIMARY KEY (external_id, part)
            )
        """)
        ids = [r.external_id async for r in stub.ListDocuments(pb.Empty(), timeout=60)]
        old = dict(await (await db.execute(
            "SELECT external_id, content_hash FROM document_chunks WHERE part = 0"
        )).fetchall())
        for doc_id in ids:
            doc = await stub.GetDocument(pb.DocumentRequest(
                external_id=doc_id, include_content=True), timeout=15)
            text = (doc.title + "\n" + doc.content).strip()
            digest = hashlib.sha256(text.encode()).hexdigest()
            if old.get(doc_id) == digest:
                continue
            vectors = [await embed(client, part, "RETRIEVAL_DOCUMENT") for part in chunks(text)]
            async with db.transaction():
                await db.execute("DELETE FROM document_chunks WHERE external_id = %s", (doc_id,))
                async with db.cursor() as cur:
                    await cur.executemany("""
                        INSERT INTO document_chunks (external_id,part,content_hash,embedding)
                        VALUES (%s,%s,%s,%s::vector)
                    """, [(doc_id, i, digest, vec) for i, vec in enumerate(vectors)])
        # Reach this point only after the complete listing and all updates succeed.
        removed = list(old.keys() - set(ids))
        if removed:
            await db.execute("DELETE FROM document_chunks WHERE external_id = ANY(%s)", (removed,))
