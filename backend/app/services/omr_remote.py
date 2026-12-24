"""OMR on AWS Lambda: one invocation per page.

oemer is the only part of the backend that needs real CPU -- minutes of
it per page -- and it needs it in bursts, a few times a day. Sized for
those bursts, the always-on server sat idle almost all the time; on
Lambda it is paid for by the second while a page runs, and every page of a
sheet runs at once, so a 10-page sheet takes about as long as one page.

Both ends live here:

  * `handler` is the Lambda function (packaged by backend/lambda/Dockerfile).
    It runs exactly the code the server would (oemer_engine.extract_page),
    on a page PNG sent in the request.
  * `extract_remote` is what omr.process_pdf calls per page instead of
    running oemer itself, when OMR_LAMBDA_FUNCTION is set.

Pages go in the invocation payload and results come back in the response;
nothing is staged in S3 or anywhere else, so the zero-server-storage rule
holds -- the Lambda writes the page to a TemporaryDirectory for oemer for
the length of that page, exactly as the server does, and nothing else.
"""

from __future__ import annotations

import base64
import io
import json
import os
import threading
import time
from typing import Any

from app.config import settings
from app.services import omr_log

# Lambda refuses synchronous payloads over 6 MB each way. A page rendered at
# 300 dpi from a digital PDF is 0.4-0.8 MB of PNG (1.1 MB as base64), but a
# page scanned with a phone camera is a photo -- 10-20 MB of PNG, which
# Lambda rejected outright. Those are re-encoded for the trip (see
# _fit_for_transport); a little headroom is left for the JSON around it.
MAX_PAYLOAD_BYTES = 6 * 1024 * 1024
_MAX_IMAGE_BASE64_BYTES = MAX_PAYLOAD_BYTES - 64 * 1024

_PNG_SIGNATURE = b"\x89PNG\r\n\x1a\n"


def _fit_for_transport(png_bytes: bytes) -> bytes:
    """The page as small enough an image to send, losing as little as it can.

    A page that already fits goes as is, so ordinary PDFs are recognised
    from exactly the pixels they always were. Otherwise: greyscale PNG
    (oemer works on brightness anyway), then greyscale JPEG at falling
    quality, then smaller. Bounding boxes are unaffected by any of this:
    oemer_engine scales them to the page size sent alongside, not to the
    image's own.
    """

    def fits(data: bytes) -> bool:
        return (len(data) + 2) // 3 * 4 <= _MAX_IMAGE_BASE64_BYTES

    if fits(png_bytes):
        return png_bytes

    from PIL import Image

    image = Image.open(io.BytesIO(png_bytes)).convert("L")
    out = io.BytesIO()
    image.save(out, "PNG", optimize=True)
    if fits(out.getvalue()):
        return out.getvalue()

    for scale in (1.0, 0.75, 0.5, 0.35):
        scaled = image if scale == 1.0 else image.resize(
            (max(1, round(image.width * scale)), max(1, round(image.height * scale))),
            Image.LANCZOS,
        )
        for quality in (92, 85, 75):
            out = io.BytesIO()
            scaled.save(out, "JPEG", quality=quality)
            if fits(out.getvalue()):
                return out.getvalue()
    return out.getvalue()


def _as_png(image_bytes: bytes) -> bytes:
    """What arrived at the Lambda, as the RGB PNG oemer always gets from
    the server. An RGB PNG -- every page that fitted as rendered -- is
    passed through untouched."""
    # Colour type 2 (truecolour) is byte 25: in IHDR, the first chunk.
    if image_bytes.startswith(_PNG_SIGNATURE) and image_bytes[25:26] in (b"\x02", b""):
        return image_bytes
    from PIL import Image, UnidentifiedImageError

    try:
        image = Image.open(io.BytesIO(image_bytes)).convert("RGB")
    except UnidentifiedImageError:
        return image_bytes  # oemer gets it as it came, as it always did
    out = io.BytesIO()
    image.save(out, "PNG")
    return out.getvalue()


# Longer than any page takes, and than Lambda's own 15-minute ceiling, so a
# slow page fails on the Lambda side with a real error rather than here.
READ_TIMEOUT_SECONDS = 960


def handler(event: dict[str, Any], context: Any = None) -> dict[str, Any]:
    """Lambda entry point. `{"ping": true}` imports and loads everything
    without running a page, which is how a deploy checks the image works."""
    from app.services import oemer_engine

    omr_log.configure()
    if event.get("ping"):
        oemer_engine.prepare_models()
        return {"ok": True, "cpus": os.cpu_count()}

    started = time.perf_counter()
    boxes, music_xml = oemer_engine.extract_page(
        _as_png(base64.b64decode(event["png_base64"])),
        event["page_index"],
        event["width"],
        event["height"],
    )
    return {
        "page_index": event["page_index"],
        "boxes": [box.model_dump() for box in boxes],
        "music_xml": music_xml,
        "seconds": round(time.perf_counter() - started, 1),
        "cpus": os.cpu_count(),
    }


# Lambda answers TooManyRequests while the account's concurrency limit (10
# on a new account) is all in use, e.g. by another sheet's pages. A slot
# frees up when some page finishes, minutes later, so wait for one -- up to
# this long -- rather than fail the page after boto's few quick retries.
THROTTLE_WAIT_SECONDS = 20 * 60
_THROTTLE_CODES = {"TooManyRequestsException", "ThrottlingException"}


def _invoke(client, payload: bytes, index: int, sleep=time.sleep, clock=time.monotonic):
    from botocore.exceptions import ClientError

    deadline = clock() + THROTTLE_WAIT_SECONDS
    delay = 5.0
    while True:
        try:
            return client.invoke(
                FunctionName=settings.omr_lambda_function,
                InvocationType="RequestResponse",
                Payload=payload,
            )
        except ClientError as error:
            if error.response.get("Error", {}).get("Code") not in _THROTTLE_CODES or clock() >= deadline:
                raise
            omr_log.logger.info("page %d: Lambda is busy, retrying in %.0fs", index + 1, delay)
            sleep(delay)
            delay = min(delay * 1.5, 30.0)


_client = None
_client_lock = threading.Lock()


def _lambda_client():
    global _client
    with _client_lock:
        if _client is None:
            import boto3
            from botocore.config import Config

            _client = boto3.client(
                "lambda",
                region_name=settings.omr_lambda_region or None,
                config=Config(
                    connect_timeout=10,
                    read_timeout=READ_TIMEOUT_SECONDS,
                    # Retries throttling (more pages at once than the
                    # account's concurrency allows) with backoff.
                    retries={"mode": "standard", "max_attempts": 5},
                    max_pool_connections=max(10, settings.omr_lambda_concurrency),
                ),
            )
        return _client


def extract_remote(item: tuple[int, bytes, int, int], client=None) -> tuple[int, list[dict], str]:
    """Same contract as omr._extract_one, with the page run on Lambda."""
    index, png_bytes, width, height = item
    png_bytes = _fit_for_transport(png_bytes)
    payload = json.dumps(
        {
            # Named for what it used to always be; may now be a JPEG.
            "png_base64": base64.b64encode(png_bytes).decode("ascii"),
            "page_index": index,
            "width": width,
            "height": height,
        }
    ).encode()
    if len(payload) > MAX_PAYLOAD_BYTES:
        raise ValueError(
            f"Page {index + 1} is too large to send for recognition "
            f"({len(payload) / 1024**2:.1f} MB; the limit is 6 MB)"
        )

    response = _invoke(client or _lambda_client(), payload, index)
    body = json.loads(response["Payload"].read() or b"null")
    if response.get("FunctionError"):
        error = body if isinstance(body, dict) else {}
        raise RuntimeError(
            f"Recognition failed on page {index + 1}: "
            f"{error.get('errorType', 'error')}: {error.get('errorMessage', body)}"
        )
    omr_log.logger.info(
        "page %d: %.0fs on Lambda (%s vCPUs), %d notes",
        index + 1,
        body.get("seconds", 0),
        body.get("cpus", "?"),
        len(body["boxes"]),
    )
    return body["page_index"], body["boxes"], body["music_xml"]
