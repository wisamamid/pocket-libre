import asyncio
import base64
from threading import Event

from fastapi.testclient import TestClient

from pocket_libre.web import mobile

PASSWORD = "test-only-password-long-enough"
HEADERS = {
    "Authorization": "Basic " + base64.b64encode(f"pocket:{PASSWORD}".encode()).decode(),
    "X-Pocket-Action": "1",
}


def client_for(root):
    return TestClient(mobile.create_app(root, PASSWORD, "base", "llama3.2:latest", 0))


def test_mobile_upload_permissions_deduplication_and_playback(tmp_path, monkeypatch):
    monkeypatch.setattr(mobile, "check_audio", lambda path: None)
    monkeypatch.setattr(mobile, "MAX_UPLOAD", 12)
    monkeypatch.setattr(mobile.Processor, "process", lambda self, entry: None)
    payload = b"audio bytes"
    headers = {**HEADERS, "X-Audio-Name": "Voice%20Memo.m4a"}

    with client_for(tmp_path) as client:
        assert client.get("/api/library").status_code == 401
        assert client.get("/", headers=HEADERS).headers["Cache-Control"] == "private, no-store"
        assert client.post("/api/sync", headers={"Authorization": HEADERS["Authorization"]}).status_code == 403
        assert client.post("/api/import", headers=headers, content=b"").status_code == 400
        assert client.post("/api/import", headers=headers, content=payload * 2).status_code == 413
        assert client.post("/api/import", headers=headers, content=iter([payload, payload])).status_code == 413

        first = client.post("/api/import", headers=headers, content=payload)
        assert first.status_code == 200
        assert first.json()["name"] == "Voice Memo.m4a"
        assert client.post("/api/import", headers=headers, content=payload).json() == first.json()
        key = first.json()["key"]
        audio = f"/api/library/imports/{key}/audio"
        assert client.get(audio).status_code == 401
        response = client.get(audio, headers={**HEADERS, "Range": "bytes=0-4"})
        assert response.status_code == 206
        assert response.content == payload[:5]
        assert client.get(f"{audio}?download=true", headers=HEADERS).headers[
            "Content-Disposition"
        ].startswith("attachment;")
        assert client.get("/api/library/%2e%2e/outside/audio", headers=HEADERS).status_code == 404

    assert len(list((tmp_path / "imports").iterdir())) == 1


def test_queued_sync_survives_request_and_processes_audio(tmp_path, monkeypatch):
    monkeypatch.setattr(mobile, "device_settings", lambda: ("address", "key"))
    allow_download = Event()
    processed = Event()

    async def sync(address, key, root, require_verified):
        assert require_verified
        assert await asyncio.to_thread(allow_download.wait, 5)
        audio = root / "2026-12-24" / "20261224120000.mp3"
        audio.parent.mkdir()
        audio.write_bytes(b"test audio")
        return 1

    def process(self, entry):
        entry.transcript.write_text("Test transcript")
        entry.summary.write_text("Test summary")
        processed.set()

    monkeypatch.setattr(mobile, "sync_new_recordings", sync)
    monkeypatch.setattr(mobile.Processor, "process", process)

    with client_for(tmp_path) as client:
        assert client.post("/api/sync", headers=HEADERS).status_code == 202
        assert client.get("/api/library", headers=HEADERS).json()["sync"] in {"queued", "running"}
        allow_download.set()
        assert processed.wait(5)
        library = client.get("/api/library", headers=HEADERS).json()
        assert library["sync"] == "done"
        assert library["recordings"][0]["summary"]

    with client_for(tmp_path) as client:
        files = "/api/library/2026-12-24/20261224120000"
        assert client.get(f"{files}/transcript", headers=HEADERS).text == "Test transcript"
        assert client.get(f"{files}/summary", headers=HEADERS).text == "Test summary"


def test_search_notes_and_markdown_export(tmp_path, monkeypatch):
    from pocket_libre.web.library import entries, export_markdown

    audio = tmp_path / "2026-12-24" / "20261224120000.mp3"
    audio.parent.mkdir()
    audio.write_bytes(b"test audio")
    entry = next(entries(tmp_path))
    entry.transcript.write_text("[00:05] Speaker 1: Review the renewal next week.")
    entry.summary.write_text("Review renewal.")
    export_markdown(entry)

    monkeypatch.setattr(mobile, "answer_question", lambda entry, question, model: "Next week [00:05].")
    with client_for(tmp_path) as client:
        base = "/api/library/2026-12-24/20261224120000"
        assert client.get("/api/search?q=renewal", headers=HEADERS).json()[0]["match"].startswith("[00:05]")
        assert client.get("/api/search?q=unrelated", headers=HEADERS).json() == []
        assert client.post(f"{base}/notes", headers=HEADERS, json={"notes": "Email Finance"}).status_code == 200
        assert client.get(f"{base}/notes", headers=HEADERS).json()["notes"] == "Email Finance"
        markdown = client.get(f"{base}/export", headers=HEADERS).text
        assert "Email Finance" in markdown and "Speaker 1" in markdown
        response = client.post(f"{base}/ask", headers=HEADERS, json={"question": "When?"})
        assert response.json()["answer"] == "Next week [00:05]."


def test_processing_adds_speaker_labels_to_an_existing_transcript(tmp_path, monkeypatch):
    from pocket_libre.diarize import SpeakerSegment
    from pocket_libre.web import library

    audio = tmp_path / "2026-12-24" / "20261224120000.mp3"
    audio.parent.mkdir()
    audio.write_bytes(b"test audio")
    entry = next(library.entries(tmp_path))
    entry.transcript.write_text("Previous transcript")
    monkeypatch.setenv("HUGGINGFACE_TOKEN", "test-token")

    class Whisper:
        def transcribe(self, path, **options):
            assert options["word_timestamps"]
            return {"segments": [
                {"start": 0, "end": 3, "text": "Hello Goodbye", "words": [
                    {"start": 0, "end": 1, "word": " Hello"},
                    {"start": 2, "end": 3, "word": " Goodbye"},
                ]},
            ]}

    monkeypatch.setattr(library, "CommunityDiarizer", lambda token: lambda path: [
        SpeakerSegment(0, 1, "Speaker 1"), SpeakerSegment(2, 3, "Speaker 2"),
    ])
    monkeypatch.setattr(library, "summarize_transcript", lambda *args, **kwargs: "Two speakers")
    processor = library.Processor("base", "local-model")
    processor.whisper = Whisper()
    assert processor.needs_speaker_labels(entry)
    processor.process(entry)
    assert entry.transcript.read_text().splitlines() == [
        "[00:00] Speaker 1: Hello", "[00:02] Speaker 2: Goodbye",
    ]
    assert "Two speakers" in entry.export.read_text()
    assert not processor.needs_speaker_labels(entry)
