import asyncio
from contextlib import asynccontextmanager, suppress
import logging
import os

import grpc
import httpx
from fastapi import FastAPI, HTTPException, Query, Request

from embeddings import synchronize
from retrieval import hybrid
from search_pb2_grpc import SearchEngineStub


@asynccontextmanager
async def resources():
    target = os.getenv("GO_GRPC_TARGET", "127.0.0.1:50051")
    async with grpc.aio.insecure_channel(target, options=[
        ("grpc.max_receive_message_length", 32 * 1024 * 1024)
    ]) as channel, httpx.AsyncClient(timeout=10) as client:
        yield SearchEngineStub(channel), client


async def sync_loop(stub, client, interval):
    while True:
        try:
            await synchronize(stub, client)
        except Exception as exc:
            logging.warning("Vector synchronization failed (%s). Retrying in %ds.", type(exc).__name__, interval)
        await asyncio.sleep(interval)


@asynccontextmanager
async def lifespan(app):
    async with resources() as (stub, client):
        interval = int(os.getenv("SYNC_INTERVAL_SECONDS", "300"))
        task = None
        if interval > 0 and os.getenv("GEMINI_API_KEY") and os.getenv("DATABASE_URL"):
            task = asyncio.create_task(sync_loop(stub, client, interval))
        try:
            yield {"stub": stub, "client": client}
        finally:
            if task:
                task.cancel()
                with suppress(asyncio.CancelledError):
                    await task


app = FastAPI(title="GoSearch hybrid retrieval", lifespan=lifespan)


@app.get("/search")
async def search(request: Request, q: str = Query(min_length=1, max_length=512), k: int = Query(10, ge=1, le=100)):
    if not q.strip() or len(q.encode()) > 512:
        raise HTTPException(400, "Enter a non-empty query of up to 512 bytes.")
    try:
        return await hybrid(request.state.stub, request.state.client, q.strip(), k)
    except grpc.aio.AioRpcError as err:
        if err.code() == grpc.StatusCode.INVALID_ARGUMENT:
            raise HTTPException(400, err.details()) from err
        raise HTTPException(503, "GoSearch is unavailable.") from err


async def sync_once():
    async with resources() as (stub, client):
        await synchronize(stub, client)


if __name__ == "__main__":
    asyncio.run(sync_once())
