#!/usr/bin/env python3
"""Run the isolated HTTPS Mac origin for OfflineQueueTests' iPhone integration."""

import argparse
import base64
import os
from pathlib import Path
from secrets import compare_digest, token_urlsafe

import uvicorn
from fastapi import Request
from fastapi.responses import FileResponse, JSONResponse

from pocket_libre.web.mobile import create_app


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("fixture", type=Path, help="WAV file with two distinct speakers")
    parser.add_argument("directory", type=Path, help="Fresh directory for server.pem and server.key")
    parser.add_argument("--port", type=int, default=18443)
    args = parser.parse_args()
    root = args.directory.resolve()
    fixture = args.fixture.resolve()
    if not fixture.is_file() or not all((root / name).is_file() for name in ("server.pem", "server.key")):
        parser.error("Provide the WAV fixture and the HTTPS certificate and key.")
    library = root / "test-library"
    if library.exists():
        parser.error("Use a fresh test directory to keep this run isolated.")

    os.umask(0o077)
    password = token_urlsafe(32)
    (root / "test-password").write_text(password, encoding="utf-8")
    authorization = "Basic " + base64.b64encode(f"pocket:{password}".encode()).decode()
    app = create_app(library, password, "base", "llama3.2:latest", 0)
    reachable = False

    @app.middleware("http")
    async def simulated_access(request: Request, call_next):
        nonlocal reachable
        path = request.url.path
        if path in {"/test-fixture", "/test-reconnect"}:
            if not compare_digest(request.headers.get("authorization", ""), authorization):
                return JSONResponse({}, status_code=401)
            if path == "/test-fixture":
                return FileResponse(fixture, media_type="audio/wav")
            if request.method == "POST":
                reachable = True
                return JSONResponse({"connected": True})
        if path == "/api/import":
            if not reachable:
                return JSONResponse({"detail": "Test origin unavailable"}, status_code=503)
            if request.cookies.get("CF_Authorization") != "xscribe-simulator-session":
                return JSONResponse({"detail": "Test Access cookie required"}, status_code=403)
        return await call_next(request)

    uvicorn.run(
        app, host="127.0.0.1", port=args.port, ssl_certfile=str(root / "server.pem"),
        ssl_keyfile=str(root / "server.key"), access_log=False,
    )


if __name__ == "__main__":
    main()
