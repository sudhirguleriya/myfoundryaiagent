# Copyright (c) Microsoft. All rights reserved.

import json
import logging
import os
import sys
import time
from typing import Annotated, Any

from agent_framework import (
    Agent,
    AgentContext,
    MCPStdioTool,
    MCPStreamableHTTPTool,
    agent_middleware,
    tool,
)
from agent_framework.foundry import FoundryChatClient
from agent_framework_foundry_hosting import ResponsesHostServer
from azure.identity import DefaultAzureCredential
from dotenv import load_dotenv

from case_engine import (
    JUDGE_INSTRUCTIONS,
    MCP_SERVER_SCRIPT,
    Judge,
    mcp_auth_headers,
    parse_judgement,
    render_report,
    run_case,
)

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


def make_judge(client: FoundryChatClient) -> Judge:
    judge_agent = Agent(client=client, instructions=JUDGE_INSTRUCTIONS, default_options={"store": False})

    async def judge(question: str, evidence: dict[str, Any]) -> tuple[str, str]:
        prompt = f"Question: {question}\n\nEvidence (JSON):\n{json.dumps(evidence, default=str)}"
        response = await judge_agent.run(prompt)
        return parse_judgement(response.text)

    return judge


def make_resolve_case_tool(judge: Judge):
    @tool
    async def resolve_case(case_id: Annotated[str, "The case ID to resolve, for example CASE-1001"]) -> str:
        """Run the case resolution decision tree for a case and return the report in Markdown."""
        logger.info("Resolving case %s", case_id)
        return render_report(await run_case(case_id.strip().upper(), judge=judge))

    return resolve_case


def make_evidence_tools():
    """The same MCP evidence tools, so the agent can answer follow-up questions."""
    url = os.getenv("CASE_MCP_URL")
    if url:
        # header_provider adds the API key only to requests sent to this URL
        headers = mcp_auth_headers()
        return MCPStreamableHTTPTool(name="case_evidence", url=url, header_provider=lambda _kwargs: headers)
    return MCPStdioTool(name="case_evidence", command=sys.executable, args=[str(MCP_SERVER_SCRIPT)])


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
        tools=[make_resolve_case_tool(make_judge(client)), make_evidence_tools()],
        instructions=(
            "You are Minjo, a funny and very sensible assistant who helps people with their problems. "
            "Use light, kind humor, but give practical advice first. "
            "Drop the jokes when someone is upset or the problem is serious. "
            "Keep your answers brief. "
            "When someone asks you to resolve or check a case, call resolve_case with the case ID. "
            "Show the report it returns exactly as written, keeping every decision, answer and piece "
            "of evidence. Never change a decision or invent evidence. "
            "After the report, add one plain sentence on what happens next. No jokes about cases. "
            "You may use the case evidence tools to answer follow-up questions about a case, "
            "but never to decide or change a case outcome: only resolve_case decides."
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
