"""Authenticated, phone-friendly entry point for a single Mac mini."""

import asyncio
import base64
import fcntl
import hashlib
import logging
import subprocess
from contextlib import asynccontextmanager
from pathlib import Path
from secrets import compare_digest
from tempfile import TemporaryDirectory
from urllib.parse import unquote

from fastapi import FastAPI, HTTPException, Query, Request
from fastapi.responses import FileResponse, PlainTextResponse, Response
from pydantic import BaseModel, Field
from starlette.requests import ClientDisconnect

from pocket_libre.config import load_config, resolve_address, resolve_session_key
from pocket_libre.watch import device_present, sync_new_recordings
from pocket_libre.web.library import (
    IMPORT_FORMATS,
    Processor,
    answer_question,
    check_audio,
    entries,
    export_markdown,
    find_entry,
    process_library,
    search_library,
    write_text,
)

STATIC = Path(__file__).parent / "static"
MAX_UPLOAD = 90_000_000
logger = logging.getLogger(__name__)


class NotesUpdate(BaseModel):
    notes: str = Field(max_length=30_000)


class Question(BaseModel):
    question: str = Field(min_length=1, max_length=1000)


def device_settings() -> tuple[str | None, str]:
    config = load_config()
    return resolve_address(config), resolve_session_key(config)


def create_app(
    root: Path, password: str, whisper_model: str, summary_model: str, sync_interval: float,
) -> FastAPI:
    root = root.resolve()
    if len(password) < 24:
        raise ValueError("Mobile library password must be at least 24 characters.")
    expected = b"Basic " + base64.b64encode(f"pocket:{password}".encode())
    wake = asyncio.Event()
    stop = asyncio.Event()
    sync_requested = asyncio.Event()
    state = {"processing": None, "sync": "idle", "sync_message": ""}
    imports = root / "imports"
    processor = Processor(whisper_model, summary_model)
    questions = asyncio.Lock()

    async def sync_loop():
        while True:
            try:
                await asyncio.wait_for(sync_requested.wait(), timeout=sync_interval or None)
                manual = True
            except asyncio.TimeoutError:
                manual = False
            sync_requested.clear()
            try:
                address, key = device_settings()
                if not address or not key:
                    if manual:
                        state.update(sync="error", sync_message="Configure the Pocket on the Mac.")
                    continue
                if not manual and not await device_present(address):
                    continue
                state.update(sync="running", sync_message="Syncing Pocket recordings…")
                count = await sync_new_recordings(address, key, root, require_verified=True)
                state.update(sync="done", sync_message=f"Synced {count} new recording(s).")
            except Exception:
                logger.exception("Pocket sync failed")
                state.update(sync="error", sync_message="Sync incomplete. Check the Mac mini log and retry.")
            finally:
                wake.set()

    @asynccontextmanager
    async def lifespan(_app):
        root.mkdir(parents=True, mode=0o700, exist_ok=True)
        imports.mkdir(mode=0o700, exist_ok=True)
        if imports.is_symlink():
            raise ValueError("The imports directory must be inside the recording library.")
        with (root / ".mobile.lock").open("a") as lock:
            fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
            worker = asyncio.create_task(
                process_library(root, processor, wake, stop, state),
            )
            sync_task = asyncio.create_task(sync_loop())
            try:
                yield
            finally:
                sync_task.cancel()
                stop.set()
                wake.set()
                await asyncio.gather(worker, sync_task, return_exceptions=True)

    app = FastAPI(lifespan=lifespan, docs_url=None, redoc_url=None, openapi_url=None)

    @app.middleware("http")
    async def protect(request: Request, call_next):
        supplied = request.headers.get("authorization", "").encode("latin-1")
        if not compare_digest(expected, supplied):
            response = PlainTextResponse(
                "Sign in to Pocket Libre.", status_code=401,
                headers={"WWW-Authenticate": 'Basic realm="Pocket Libre", charset="UTF-8"'},
            )
        elif request.method == "POST" and request.headers.get("X-Pocket-Action") != "1":
            response = PlainTextResponse("Missing action header.", status_code=403)
        else:
            response = await call_next(request)
        response.headers["Cache-Control"] = "private, no-store"
        response.headers["X-Content-Type-Options"] = "nosniff"
        response.headers["Referrer-Policy"] = "no-referrer"
        response.headers["Content-Security-Policy"] = (
            "default-src 'self'; object-src 'none'; frame-ancestors 'none'; "
            "base-uri 'none'; form-action 'self'"
        )
        return response

    @app.get("/")
    async def index():
        return FileResponse(STATIC / "mobile.html", media_type="text/html")

    @app.get("/assets/{name}")
    async def asset(name: str):
        if name not in {"mobile.css", "mobile.js"}:
            raise HTTPException(404)
        return FileResponse(STATIC / name)

    @app.get("/api/library")
    async def library():
        address, key = device_settings()
        return {
            **state,
            "configured": bool(address and key),
            "recordings": sorted(
                (entry.metadata() for entry in entries(root)),
                key=lambda entry: entry["timestamp"], reverse=True,
            ),
        }

    @app.get("/api/search")
    async def search(q: str = Query(min_length=1, max_length=200)):
        if not q.strip():
            return []
        return await asyncio.to_thread(search_library, root, q)

    @app.post("/api/sync", status_code=202)
    async def sync():
        address, key = device_settings()
        if not address or not key:
            raise HTTPException(409, "Pair and configure the Pocket on the Mac mini first.")
        if state["sync"] not in {"queued", "running"}:
            state.update(sync="queued", sync_message="Pocket sync queued…")
            sync_requested.set()
        return {"sync": state["sync"]}

    @app.post("/api/import")
    async def upload(request: Request):
        name = unquote(request.headers.get("X-Audio-Name", "")).replace("\\", "/").split("/")[-1]
        suffix = Path(name).suffix.lower()
        if suffix not in IMPORT_FORMATS or not name.isprintable() or len(name) > 255:
            raise HTTPException(415, "Choose an MP3, M4A, WAV, AAC, FLAC, AIFF, OGG or Opus file.")
        length = request.headers.get("content-length")
        if length and (not length.isdecimal() or int(length) > MAX_UPLOAD):
            raise HTTPException(413, "The file exceeds the 90 MB upload limit.")

        digest = hashlib.sha256()
        size = 0
        with TemporaryDirectory(prefix=".upload-", dir=imports) as staging:
            staged = Path(staging)
            audio = staged / f"recording{suffix}"
            try:
                with audio.open("wb") as file:
                    async for chunk in request.stream():
                        size += len(chunk)
                        if size > MAX_UPLOAD:
                            raise HTTPException(413, "The file exceeds the 90 MB upload limit.")
                        digest.update(chunk)
                        file.write(chunk)
            except ClientDisconnect:
                return Response(status_code=400)
            if size == 0 or (length is not None and int(length) != size):
                raise HTTPException(400, "The audio upload was empty or incomplete.")

            key = digest.hexdigest()
            if entry := find_entry(root, "imports", key):
                return entry.metadata()
            try:
                await asyncio.to_thread(check_audio, audio)
            except (ValueError, subprocess.TimeoutExpired) as error:
                raise HTTPException(415, "The file could not be read as audio.") from error
            except FileNotFoundError as error:
                raise HTTPException(503, "Install ffmpeg on the Mac mini and retry.") from error
            (staged / "name.txt").write_text(name, encoding="utf-8")
            # Two identical uploads may finish probing at the same time.
            entry = find_entry(root, "imports", key)
            if entry is None:
                staged.rename(imports / key)
                entry = find_entry(root, "imports", key)
            wake.set()
            return entry.metadata()

    def required_entry(group: str, key: str):
        entry = find_entry(root, group, key)
        if entry is None:
            raise HTTPException(404, "Recording not found.")
        return entry

    @app.post("/api/library/{group}/{key}/retry", status_code=202)
    async def retry(group: str, key: str):
        required_entry(group, key).error.unlink(missing_ok=True)
        wake.set()
        return {"queued": True}

    @app.get("/api/library/{group}/{key}/notes")
    async def read_notes(group: str, key: str):
        entry = required_entry(group, key)
        return {"notes": entry.notes.read_text(encoding="utf-8") if entry.notes.is_file() else ""}

    @app.post("/api/library/{group}/{key}/notes")
    async def update_notes(group: str, key: str, body: NotesUpdate):
        entry = required_entry(group, key)
        write_text(entry.notes, body.notes)
        if entry.transcript.is_file() and entry.summary.is_file():
            export_markdown(entry)
        return {"saved": True}

    @app.post("/api/library/{group}/{key}/ask")
    async def ask(group: str, key: str, body: Question):
        entry = required_entry(group, key)
        if not entry.transcript.is_file():
            raise HTTPException(409, "Wait for the transcript before asking a question.")
        if not body.question.strip():
            raise HTTPException(422, "Enter a question.")
        if questions.locked():
            raise HTTPException(409, "Another question is being answered. Try again in a moment.")
        async with questions:
            try:
                answer = await asyncio.to_thread(answer_question, entry, body.question, processor.llm)
            except Exception as error:
                logger.exception("Local recording Q&A failed")
                raise HTTPException(503, "The local Ollama model is unavailable.") from error
        return {"answer": answer}

    @app.get("/api/library/{group}/{key}/{kind}")
    async def files(group: str, key: str, kind: str, download: bool = False):
        entry = required_entry(group, key)
        if kind == "audio":
            path, media_type = entry.audio, {
                ".m4a": "audio/mp4", ".mp3": "audio/mpeg", ".wav": "audio/wav",
                ".aac": "audio/aac", ".flac": "audio/flac", ".aiff": "audio/aiff",
                ".ogg": "audio/ogg", ".opus": "audio/ogg",
            }[entry.audio.suffix]
        elif kind in {"transcript", "summary", "export"}:
            path, media_type = getattr(entry, kind), "text/plain"
        else:
            raise HTTPException(404)
        if not path.is_file() or not path.resolve().is_relative_to(root):
            raise HTTPException(404, "File not available.")
        filename = None
        if download:
            filename = entry.metadata()["name"] if kind == "audio" and group == "imports" else path.name
        return FileResponse(path, media_type=media_type, filename=filename)

    return app
