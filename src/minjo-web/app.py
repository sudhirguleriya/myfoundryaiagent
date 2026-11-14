"""Chainlit web chat for Minjo, the case resolution agent hosted in Foundry.

The page is only a client: every message is sent to Minjo's Responses
endpoint, and the reply is streamed back. Tool calls (resolve_case and the
evidence tools) are shown as collapsible steps above the answer.

Settings, from environment variables:
  MINJO_AGENT_URL   Responses base URL. Locally http://localhost:8088; in Azure
                    https://<account>.services.ai.azure.com/api/projects/<project>/agents/<agent>/endpoint/protocols/openai
  AZURE_CLIENT_ID   Managed identity to use in Azure (DefaultAzureCredential reads it)
  REQUIRE_AUTH      "true" in Azure: refuse to start unless Entra sign-in is configured
  SHOW_TOOL_OUTPUT  "true" to show each tool's raw result in its step. Off by default:
                    Foundry's output guardrail checks Minjo's reply, not the tool
                    results in the stream, so raw results would skip the PII filters.
  OAUTH_AZURE_AD_*  Entra sign-in settings, read by Chainlit
"""

import json
import logging
import os
from typing import Any

import chainlit as cl
from azure.identity.aio import DefaultAzureCredential, get_bearer_token_provider
from chainlit.utils import utc_now
from openai import APIStatusError, AsyncOpenAI

logging.basicConfig(level=logging.INFO)
logger = logging.getLogger("minjo-web")

AGENT_URL = os.environ.get("MINJO_AGENT_URL", "http://localhost:8088").rstrip("/")
IS_LOCAL = AGENT_URL.startswith(("http://localhost", "http://127.0.0.1"))
SIGN_IN_ENABLED = bool(os.getenv("OAUTH_AZURE_AD_CLIENT_ID"))
SHOW_TOOL_OUTPUT = os.getenv("SHOW_TOOL_OUTPUT", "").lower() == "true"

BLOCKED_MESSAGE = "Minjo's reply was blocked by the content safety policy, so it can't be shown."
FAILED_MESSAGE = "Sorry, Minjo couldn't finish that reply. Please try again."

if os.getenv("REQUIRE_AUTH", "").lower() == "true" and not SIGN_IN_ENABLED:
    raise RuntimeError("REQUIRE_AUTH is set but Entra sign-in (OAUTH_AZURE_AD_CLIENT_ID) isn't configured.")


def make_client() -> AsyncOpenAI:
    if IS_LOCAL:
        # The local agent (azd ai agent run) doesn't check credentials
        return AsyncOpenAI(base_url=AGENT_URL, api_key="local")
    # Hosted agents only accept Microsoft Entra tokens. The token provider
    # caches and refreshes them, and the SDK calls it before each request.
    token_provider = get_bearer_token_provider(DefaultAzureCredential(), "https://ai.azure.com/.default")
    return AsyncOpenAI(base_url=AGENT_URL, api_key=token_provider, default_query={"api-version": "v1"})


client = make_client()


if SIGN_IN_ENABLED:

    @cl.oauth_callback
    async def oauth_callback(
        provider_id: str,
        token: str,
        raw_user_data: dict[str, str],
        default_user: cl.User,
        id_token: str | None = None,
    ) -> cl.User | None:
        # Entra has already checked the user belongs to this tenant (single-tenant app)
        return default_user if provider_id == "azure-ad" else None


@cl.set_starters
async def set_starters() -> list[cl.Starter]:
    return [
        cl.Starter(label="Resolve CASE-1004", message="Please resolve case CASE-1004"),
        cl.Starter(label="Resolve CASE-1005", message="Please resolve case CASE-1005"),
        cl.Starter(label="Tracking number", message="What's the tracking number for CASE-1001?"),
        cl.Starter(label="Say hello", message="Hi Minjo, what can you help me with?"),
    ]


@cl.on_chat_start
async def on_chat_start() -> None:
    # Each browser chat chains its turns with previous_response_id, so Minjo
    # sees the earlier messages (for example "that case").
    cl.user_session.set("previous_response_id", None)


def tool_input(arguments: str) -> str:
    try:
        return json.dumps(json.loads(arguments), indent=2)
    except (TypeError, ValueError):
        return arguments or ""


@cl.on_message
async def on_message(message: cl.Message) -> None:
    previous_id = cl.user_session.get("previous_response_id")
    kwargs: dict[str, Any] = {"previous_response_id": previous_id} if previous_id else {}

    # Shown straight away, updated while Minjo works, removed when the reply starts
    status: cl.Message | None = cl.Message(content="⏳ Minjo is thinking…")
    await status.send()

    async def set_status(text: str) -> None:
        if status is not None:
            status.content = text
            await status.update()

    # Created on the first text token, so it appears below the tool steps
    answer: cl.Message | None = None
    error_text: str | None = None
    steps: dict[str, cl.Step] = {}  # tool call ID -> step shown in the UI

    try:
        stream = await client.responses.create(input=message.content, stream=True, **kwargs)
        async for event in stream:
            if event.type == "response.output_item.added" and event.item.type == "function_call":
                # Minjo started a tool call: show the step right away, with a spinner
                step = cl.Step(name=event.item.name, type="tool")
                step.start = utc_now()  # start without end = running
                await step.send()
                steps[event.item.call_id] = step
                await set_status(f"⏳ Running {event.item.name}…")
            elif event.type == "response.output_item.done" and event.item.type == "function_call":
                step = steps.get(event.item.call_id)
                if step:
                    step.input = tool_input(event.item.arguments)
                    step.language = "json"
                    await step.update()
            elif event.type == "response.output_item.done" and event.item.type == "function_call_output":
                step = steps.get(event.item.call_id)
                if step:
                    step.output = str(event.item.output) if SHOW_TOOL_OUTPUT else "(tool result hidden)"
                    step.language = "markdown"
                    step.end = utc_now()  # stops the spinner
                    await step.update()
                await set_status("⏳ Writing the reply…")
            elif event.type == "response.output_text.delta":
                if answer is None:
                    # The reply is arriving: the status line is no longer needed
                    if status is not None:
                        await status.remove()
                        status = None
                    answer = cl.Message(content="")
                await answer.stream_token(event.delta)
            elif event.type == "response.completed":
                cl.user_session.set("previous_response_id", event.response.id)
            elif event.type == "response.failed":
                code = getattr(getattr(event.response, "error", None), "code", None)
                logger.error("Agent response failed: %s", code)
                error_text = BLOCKED_MESSAGE if code == "content_filter" else FAILED_MESSAGE
            elif event.type == "error":
                code = getattr(event, "code", None)
                logger.error("Agent stream error: %s", code)
                error_text = BLOCKED_MESSAGE if code == "content_filter" else FAILED_MESSAGE
    except APIStatusError as e:
        logger.warning("Agent call failed: HTTP %s", e.status_code)
        if e.status_code == 400 and "content_filter" in str(e.body):
            error_text = "That message was blocked by the content safety policy. Please rephrase it."
        else:
            error_text = f"Sorry, the agent returned an error (HTTP {e.status_code}). Please try again."

    if status is not None:
        await status.remove()
    for step in steps.values():
        if step.end is None:  # a tool that never reported back: stop its spinner
            step.end = utc_now()
            await step.update()

    if error_text:
        # Don't leave a half-streamed reply that the policy then blocked
        if answer is not None:
            await answer.remove()
        await cl.Message(content=error_text).send()
    elif answer is not None:
        await answer.send()
