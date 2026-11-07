FROM ghcr.io/astral-sh/uv:0.11.7 AS uv
FROM python:3.13-slim

ENV PYTHONNOUSERSITE=1 \
    PYTHONUNBUFFERED=1

COPY --from=uv /uv /uvx /bin/

WORKDIR /app
COPY pyproject.toml uv.lock ./
RUN uv sync --frozen --no-dev --no-install-project

COPY app.py chainlit.md ./
COPY .chainlit ./.chainlit

# Run as a non-root user that can write Chainlit's working files
RUN useradd --create-home --uid 10001 web && chown -R web /app
USER web

EXPOSE 8000

CMD ["/app/.venv/bin/chainlit", "run", "app.py", "--host", "0.0.0.0", "--port", "8000", "--headless"]
