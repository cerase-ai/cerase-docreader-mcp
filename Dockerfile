# Cerase Docreader MCP — document→text extraction via markitdown.
# TOOLS-2: first-party rebuild (was external kiso-docreader), owned for
# standardization + version-pinning. Makes NO LLM call → unbilled.
#
# Exposes 1 tool: read_document. FastMCP stdio bridged by mcp-proxy —
# same shape as the other cerase-* MCP images.
FROM mirror.gcr.io/library/python:3.13.9-slim@sha256:326df678c20c78d465db501563f3492d17c42a4afe33a1f2bf5406a1d56b0e86 AS runtime

# Some markitdown converters shell out to system tooling for legacy
# formats; ffmpeg/ca-certs keep the common paths working.
#
# The digest-pinned base lags Debian's security feed, so this stage applies the
# published security upgrades before installing anything. The publish job's
# blocking image scan holds the image to that, and it can only do so because its
# scan build rebuilds the stage named `runtime` without the layer cache: a cached
# apt layer keeps the packages of whichever day it was first built.
RUN apt-get update && apt-get -y upgrade \
    && apt-get install -y --no-install-recommends \
        ca-certificates \
    && rm -rf /var/lib/apt/lists/*

COPY requirements.txt requirements.lock /tmp/
RUN pip install --no-cache-dir -r /tmp/requirements.lock \
    && rm /tmp/requirements.txt /tmp/requirements.lock

COPY server.py /app/server.py

# The liveness probe below is a real MCP client, not a socket connect: with the
# stdio child gone mcp-proxy keeps the listener open and answers the handshake
# from what it recorded at its own startup, so the connect went on passing for a
# container with no server left in it. The script's header carries the detail.
COPY scripts/healthcheck.py /app/healthcheck.py

# The gate that owns :3000 and answers only a request carrying this runner's
# token; the bridge listens on 127.0.0.1:3001 behind it. The copy is held equal
# to agent-runtime/mcp-runner/docker/runner-gate.py by tests/unit/runner_gate.bats.
COPY scripts/runner-gate.py /app/runner-gate.py
ENV CERASE_HEALTHCHECK_URL=http://127.0.0.1:3001/mcp

# A PPTX, DOCX or PDF saved from Drive is converted by markitdown, which only
# this image has: the conversion is proven here, and a build where it breaks
# stops before the image ships. The two check files are bind-mounted for this
# one command, so they reach no layer of the image.
RUN --mount=type=bind,source=test_drive_download.py,target=/tmp/check/test_drive_download.py \
    --mount=type=bind,source=image_check_drive_download.py,target=/tmp/check/image_check_drive_download.py \
    cd /tmp/check && PYTHONPATH=/app PYTHONDONTWRITEBYTECODE=1 python -m unittest -v image_check_drive_download

RUN groupadd -r appuser \
 && useradd -r -g appuser -u 1000 -m -d /home/appuser -s /usr/sbin/nologin appuser \
 && chown -R appuser:appuser /app
USER appuser
WORKDIR /home/appuser

EXPOSE 3000

# M-CI-3: image-level liveness — runtime-spawned MCP containers have no
# compose healthcheck, this is the only signal `docker ps`/doctor sees.
#
# It completes the handshake and lists this server's tools, which is the first
# request that has to reach the stdio child. The script keeps itself inside the
# timeout by budget, so the timeout below is its ceiling and not its schedule.
HEALTHCHECK --interval=5m --start-interval=5s --timeout=10s --start-period=60s --retries=2 \
    CMD python3 /app/runner-gate.py --probe && python3 /app/healthcheck.py || exit 1

ENTRYPOINT ["python3", "/app/runner-gate.py", "--", "mcp-proxy", \
    "--port", "3001", "--host", "127.0.0.1", "--pass-environment", "--", \
    "python", "/app/server.py"]
