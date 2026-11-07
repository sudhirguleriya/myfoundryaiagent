FROM ghcr.io/astral-sh/uv:0.11.7 AS uv
FROM python:3.13-slim

ENV PYTHONNOUSERSITE=1 \
    PYTHONUNBUFFERED=1 \
    MCP_HOST=0.0.0.0 \
    PORT=8000

COPY --from=uv /uv /uvx /bin/

WORKDIR /app
COPY pyproject.toml uv.lock ./
RUN uv sync --frozen --no-dev --no-install-project

COPY server.py ./

# Run as a non-root user
RUN useradd --create-home --uid 10001 mcp
USER mcp

EXPOSE 8000

CMD ["/app/.venv/bin/python", "server.py", "--http"]
