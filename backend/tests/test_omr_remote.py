import io
import json
import re
from pathlib import Path

import fitz
import pytest

from app.services import jobs, oemer_engine, omr, omr_remote
from app.models import NoteBoundingBox

BACKEND = Path(__file__).resolve().parent.parent


def _box(page_index: int) -> NoteBoundingBox:
    return NoteBoundingBox(
        x=1, y=2, width=3, height=4, note="C4", pitch="C4", measureIndex=0, pageIndex=page_index
    )


class LocalLambda:
    """A Lambda client that runs the handler in-process, through the same
    JSON round trip the real one does."""

    def __init__(self):
        self.calls = []

    def invoke(self, FunctionName, InvocationType, Payload):
        self.calls.append(FunctionName)
        try:
            body = omr_remote.handler(json.loads(Payload))
            return {"StatusCode": 200, "Payload": io.BytesIO(json.dumps(body).encode())}
        except Exception as error:
            body = {"errorType": type(error).__name__, "errorMessage": str(error)}
            return {
                "StatusCode": 200,
                "FunctionError": "Unhandled",
                "Payload": io.BytesIO(json.dumps(body).encode()),
            }


@pytest.fixture
def fake_oemer(monkeypatch):
    seen = []

    def extract_page(png_bytes, page_index, width, height):
        seen.append((png_bytes, page_index, width, height))
        return [_box(page_index)], f"<score page='{page_index}'/>"

    monkeypatch.setattr(oemer_engine, "extract_page", extract_page)
    return seen


def test_a_page_round_trips_through_the_handler(fake_oemer, monkeypatch):
    monkeypatch.setattr(omr_remote.settings, "omr_lambda_function", "music-omr")
    client = LocalLambda()

    index, boxes, xml = omr_remote.extract_remote((2, b"\x89PNG page", 100, 200), client)

    assert fake_oemer == [(b"\x89PNG page", 2, 100, 200)]
    assert client.calls == ["music-omr"]
    assert (index, xml) == (2, "<score page='2'/>")
    assert [NoteBoundingBox(**b) for b in boxes] == [_box(2)]


def test_the_real_lambda_client_can_be_built(monkeypatch):
    pytest.importorskip("boto3")
    monkeypatch.setattr(omr_remote.settings, "omr_lambda_region", "us-east-1")
    monkeypatch.setattr(omr_remote, "_client", None)

    client = omr_remote._lambda_client()

    assert client.meta.config.read_timeout == omr_remote.READ_TIMEOUT_SECONDS
    monkeypatch.setattr(omr_remote, "_client", None)


def test_a_failed_page_says_which_page_and_why(monkeypatch):
    def broken(*args):
        raise IndexError("list index out of range")

    monkeypatch.setattr(oemer_engine, "extract_page", broken)
    with pytest.raises(RuntimeError, match=r"page 4: IndexError: list index out of range"):
        omr_remote.extract_remote((3, b"png", 1, 1), LocalLambda())


def _photo_png(width=2550, height=3300) -> bytes:
    """A page as a phone camera scan renders: noise everywhere, so PNG can't
    compress it -- well over Lambda's 6 MB."""
    import numpy as np
    from PIL import Image

    pixels = np.random.default_rng(0).normal(225, 12, (height, width, 3)).clip(0, 255).astype("uint8")
    pixels[::60] = 30
    out = io.BytesIO()
    Image.fromarray(pixels).save(out, "PNG")
    return out.getvalue()


def test_a_page_that_fits_is_sent_untouched():
    page = _photo_png(200, 300)
    assert omr_remote._fit_for_transport(page) is page


def test_a_photo_scanned_page_is_shrunk_to_fit_and_reaches_oemer_as_rgb_png(fake_oemer, monkeypatch):
    from PIL import Image

    monkeypatch.setattr(omr_remote.settings, "omr_lambda_function", "music-omr")
    page = _photo_png()
    assert len(page) > omr_remote.MAX_PAYLOAD_BYTES

    sent = []

    class Recording(LocalLambda):
        def invoke(self, FunctionName, InvocationType, Payload):
            sent.append(len(Payload))
            return super().invoke(FunctionName, InvocationType, Payload)

    index, boxes, _ = omr_remote.extract_remote((0, page, 2550, 3300), Recording())

    assert sent[0] <= omr_remote.MAX_PAYLOAD_BYTES
    received, _, width, height = fake_oemer[0]
    assert (width, height) == (2550, 3300)  # boxes still scale to the page
    image = Image.open(io.BytesIO(received))
    assert (image.format, image.mode) == ("PNG", "RGB")


def test_process_pdf_sends_every_page_to_lambda_when_configured(fake_oemer, monkeypatch):
    monkeypatch.setattr(omr.settings, "omr_lambda_function", "music-omr")
    monkeypatch.setattr(omr.settings, "render_dpi", 20)
    client = LocalLambda()
    monkeypatch.setattr(omr_remote, "_lambda_client", lambda: client)
    monkeypatch.setattr(omr, "_extract_one", lambda *a: pytest.fail("ran OMR locally"))

    doc = fitz.open()
    for _ in range(3):
        doc.new_page()
    progress = []
    result = omr.process_pdf(doc.tobytes(), lambda done, total: progress.append((done, total)))

    assert len(client.calls) == 3
    assert [box.pageIndex for box in result.bounding_boxes] == [0, 1, 2]
    assert progress == [(0, 3), (1, 3), (2, 3), (3, 3)]
    assert "<!-- page 2 -->" in result.music_xml


def test_a_waiting_worker_is_not_stalled_when_omr_runs_on_lambda(monkeypatch):
    monkeypatch.setattr(jobs.settings, "omr_lambda_function", "music-omr")
    cpu = iter([10.0, 10.1, 10.2])
    monkeypatch.setattr(jobs, "_cpu_seconds", lambda pid: next(cpu))
    job = jobs.Job(id="remote", status="running", worker_pid=1)

    for now in (0.0, 60.0, 130.0):
        jobs.store._sample(job, now)
    assert not job.stalled


def _pins(path: Path) -> dict[str, str]:
    pins = {}
    for line in path.read_text().splitlines():
        match = re.match(r"^([A-Za-z0-9_.\-\[\]]+)==(\S+)", line.strip())
        if match:
            pins[match.group(1).lower()] = match.group(2)
    return pins


def test_the_lambda_runs_the_same_library_versions_as_the_server():
    server = _pins(BACKEND / "requirements.txt")
    lam = _pins(BACKEND / "lambda" / "requirements.txt")

    assert lam.pop("onnxruntime") == server["onnxruntime-gpu"]
    for name, version in lam.items():
        assert server.get(name) == version, name
    oemer_pin = re.search(r"oemer==(\S+)", (BACKEND / "lambda" / "Dockerfile").read_text())
    assert oemer_pin and oemer_pin.group(1) == server["oemer"]


def test_a_busy_lambda_is_waited_for_not_failed(monkeypatch):
    from botocore.exceptions import ClientError

    monkeypatch.setattr(omr_remote.settings, "omr_lambda_function", "music-omr")
    throttled = ClientError({"Error": {"Code": "TooManyRequestsException"}}, "Invoke")

    class Busy:
        attempts = 0

        def invoke(self, **kwargs):
            self.attempts += 1
            if self.attempts < 4:
                raise throttled
            return "ok"

    waits = []
    client = Busy()
    assert omr_remote._invoke(client, b"{}", 0, sleep=waits.append, clock=lambda: 0.0) == "ok"
    assert client.attempts == 4 and len(waits) == 3


def test_a_busy_lambda_is_given_up_on_eventually_and_other_errors_at_once(monkeypatch):
    from botocore.exceptions import ClientError

    def failing(code):
        class Client:
            attempts = 0

            def invoke(self, **kwargs):
                self.attempts += 1
                raise ClientError({"Error": {"Code": code}}, "Invoke")

        return Client()

    now = iter([0.0] + [omr_remote.THROTTLE_WAIT_SECONDS + 1] * 5)
    busy = failing("TooManyRequestsException")
    with pytest.raises(ClientError):
        omr_remote._invoke(busy, b"{}", 0, sleep=lambda s: None, clock=lambda: next(now))
    assert busy.attempts == 1

    denied = failing("AccessDeniedException")
    with pytest.raises(ClientError):
        omr_remote._invoke(denied, b"{}", 0, sleep=lambda s: None, clock=lambda: 0.0)
    assert denied.attempts == 1


def test_on_lambda_several_sheets_run_at_once(monkeypatch):
    monkeypatch.setattr(jobs.settings, "omr_lambda_function", "music-omr")
    monkeypatch.setattr(jobs.settings, "omr_lambda_jobs", 2)
    store = jobs.JobStore()
    for job_id, status in [("a", "running"), ("b", "running"), ("c", "queued"), ("d", "queued")]:
        store._jobs[job_id] = jobs.Job(id=job_id, status=status)
        store._order.append(job_id)

    assert [store.queue_position(j) for j in "abcd"] == [0, 0, 1, 2]


def test_off_lambda_sheets_still_run_one_at_a_time(monkeypatch):
    monkeypatch.setattr(jobs.settings, "omr_lambda_function", "")
    store = jobs.JobStore()
    for job_id, status in [("a", "running"), ("b", "queued")]:
        store._jobs[job_id] = jobs.Job(id=job_id, status=status)
        store._order.append(job_id)

    assert store._slots == 1
    assert [store.queue_position(j) for j in "ab"] == [0, 1]
