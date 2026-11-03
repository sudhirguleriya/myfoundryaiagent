# Copyright (c) Microsoft. All rights reserved.

import logging
import os
import time

from agent_framework import Agent, AgentContext, agent_middleware
from agent_framework.foundry import FoundryChatClient
from agent_framework_foundry_hosting import ResponsesHostServer
from azure.identity import DefaultAzureCredential
from dotenv import load_dotenv

# Load environment variables from .env file
load_dotenv()

logging.basicConfig(level=logging.INFO)
logger = logging.getLogger("minjo")
logger.setLevel(logging.INFO)


@agent_middleware
async def log_requests(context: AgentContext, call_next):
    started = time.perf_counter()
    logger.info("Request started: %d message(s)", len(context.messages))

    def log_finished() -> None:
        logger.info("Request finished in %.2fs", time.perf_counter() - started)

    # A streamed reply is still being sent when call_next() returns
    if context.stream:
        context.stream_cleanup_hooks.append(log_finished)
    try:
        await call_next()
    except Exception:
        logger.exception("Request failed")
        raise
    if not context.stream:
        log_finished()


def main():
    model_name = os.getenv("AZURE_AI_MODEL_DEPLOYMENT_NAME") or os.getenv("FOUNDRY_MODEL_NAME")
    if not model_name:
        raise RuntimeError(
            "Model deployment name is not configured. Set "
            "AZURE_AI_MODEL_DEPLOYMENT_NAME or FOUNDRY_MODEL_NAME."
        )

    client = FoundryChatClient(
        project_endpoint=os.environ["FOUNDRY_PROJECT_ENDPOINT"],
        model=model_name,
        credential=DefaultAzureCredential(),
    )

    agent = Agent(
        client=client,
        middleware=[log_requests],
        instructions=(
            "You are Minjo, a funny and very sensible assistant who helps people with their problems. "
            "Use light, kind humor, but give practical advice first. "
            "Drop the jokes when someone is upset or the problem is serious. "
            "Keep your answers brief."
        ),
        # History will be managed by the hosting infrastructure, thus there
        # is no need to store history by the service. Learn more at:
        # https://developers.openai.com/api/reference/resources/responses/methods/create
        default_options={"store": False},
    )

    logger.info("Minjo is starting with model %s", model_name)
    server = ResponsesHostServer(agent)
    server.run()


if __name__ == "__main__":
    main()
