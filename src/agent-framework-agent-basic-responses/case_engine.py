"""Walks the XML decision tree for a case and builds the resolution report.

Evidence comes from MCP tools. Rules are JSON Logic, or yes/no questions
answered by the model (type="llm").
"""

import json
import os
import sys
import xml.etree.ElementTree as ET
from collections.abc import AsyncIterator, Awaitable, Callable
from contextlib import asynccontextmanager
from dataclasses import dataclass
from pathlib import Path
from typing import Any

import httpx
from mcp import ClientSession, StdioServerParameters
from mcp.client.stdio import stdio_client
from mcp.client.streamable_http import streamable_http_client

import rules

HERE = Path(__file__).parent
DEFAULT_TREE = HERE / "decision_tree.xml"
# Used only when CASE_MCP_URL isn't set (local development). The deployed
# agent connects to the server running in Azure Container Apps instead.
MCP_SERVER_SCRIPT = HERE.parent / "case-evidence-mcp" / "server.py"
MAX_STEPS = 20

JUDGE_INSTRUCTIONS = (
    "You answer one yes/no question about a support case, using only the evidence provided. "
    'Reply with JSON only: {"answer": "Yes" | "No" | "Unknown", "rationale": "<one sentence>"}. '
    'Answer "Unknown" if the evidence does not clearly support Yes or No.'
)

# Answers a yes/no question from evidence, returning (answer, rationale)
Judge = Callable[[str, dict[str, Any]], Awaitable[tuple[str, str]]]


@dataclass
class RuleCheck:
    description: str
    result: str
    detail: str
    judged_by_model: bool = False


@dataclass
class DecisionResult:
    question: str
    answer: str
    checks: list[RuleCheck]
    evidence: dict[str, Any]


@dataclass
class CaseReport:
    case_id: str
    title: str
    decisions: list[DecisionResult]
    outcome: str


def mcp_auth_headers() -> dict[str, str]:
    """The x-api-key header for the MCP server, if CASE_MCP_API_KEY is set."""
    key = os.getenv("CASE_MCP_API_KEY")
    return {"x-api-key": key} if key else {}


@asynccontextmanager
async def evidence_session() -> AsyncIterator[ClientSession]:
    """Connect to the evidence MCP server: over HTTP if CASE_MCP_URL is set, else start it locally."""
    url = os.getenv("CASE_MCP_URL")
    if url:
        headers = mcp_auth_headers()
        timeout = httpx.Timeout(30, read=300)
        # Redirects aren't followed, so the API key is only ever sent to this URL
        async with httpx.AsyncClient(headers=headers, timeout=timeout) as http_client:
            async with streamable_http_client(url, http_client=http_client) as (read, write, _):
                async with ClientSession(read, write) as session:
                    await session.initialize()
                    yield session
    else:
        if not MCP_SERVER_SCRIPT.exists():
            raise RuntimeError(f"CASE_MCP_URL isn't set and {MCP_SERVER_SCRIPT} doesn't exist.")
        server = StdioServerParameters(command=sys.executable, args=[str(MCP_SERVER_SCRIPT)])
        async with stdio_client(server) as (read, write):
            async with ClientSession(read, write) as session:
                await session.initialize()
                yield session


def load_tree(path: Path, available_tools: set[str]) -> ET.Element:
    root = ET.parse(path).getroot()
    decision_ids = {d.get("id") for d in root.findall("decision")}
    for decision in root.findall("decision"):
        where = decision.get("id")
        for fn in decision.findall("function"):
            if fn.get("name") not in available_tools:
                raise ValueError(f"{where}: MCP server has no tool named {fn.get('name')}")
        for rule in decision.findall("rule"):
            if rule.get("type") != "llm":
                rules.validate(json.loads(rule.text))
        for branch in decision.findall("branch"):
            target = branch.get("next")
            if target and target not in decision_ids:
                raise ValueError(f"{where}: branch points to missing decision {target}")
    return root


async def call_evidence_tool(session: ClientSession, name: str, case_id: str) -> dict[str, Any]:
    result = await session.call_tool(name, {"case_id": case_id})
    text = " ".join(block.text for block in result.content if getattr(block, "text", None))
    if result.isError:
        return {"error": text or f"{name} failed"}
    data = result.structuredContent if result.structuredContent is not None else json.loads(text)
    # FastMCP wraps some return types as {"result": ...}
    return data["result"] if set(data) == {"result"} and isinstance(data["result"], dict) else data


def parse_judgement(text: str) -> tuple[str, str]:
    try:
        reply = json.loads(text.strip().removeprefix("```json").removesuffix("```"))
        answer = reply["answer"] if reply["answer"] in ("Yes", "No", "Unknown") else "Unknown"
        return answer, str(reply.get("rationale", ""))
    except (ValueError, KeyError, TypeError, AttributeError):
        return "Unknown", "The model's reply couldn't be read"


async def check_rule(rule: ET.Element, evidence: dict[str, Any], judge: Judge | None) -> RuleCheck:
    description = rule.get("description", "Rule")

    if rule.get("type") == "llm":
        if judge is None:
            return RuleCheck(description, "unknown", "No model is available to judge this rule", True)
        answer, rationale = await judge(rule.text.strip(), evidence)
        result = {"Yes": "met", "No": "not met"}.get(answer, "unknown")
        return RuleCheck(description, result, rationale, True)

    logic = json.loads(rule.text)
    values = []
    for path in rules.referenced_vars(logic):
        try:
            values.append(f"{path} = {rules.get_value(path, evidence)}")
        except rules.MissingEvidence:
            values.append(f"{path} = missing")
    try:
        passed = bool(rules.evaluate(logic, evidence))
    except (rules.MissingEvidence, ValueError):
        return RuleCheck(description, "unknown", "; ".join(values))
    return RuleCheck(description, "met" if passed else "not met", "; ".join(values))


def combine(results: list[str], match: str) -> str:
    if match == "any":
        return "Yes" if "met" in results else "Unknown" if "unknown" in results else "No"
    return "No" if "not met" in results else "Unknown" if "unknown" in results else "Yes"


async def evaluate_decision(
    decision: ET.Element, case_id: str, session: ClientSession, judge: Judge | None
) -> DecisionResult:
    evidence: dict[str, Any] = {}
    for fn in decision.findall("function"):
        name = fn.get("name")
        try:
            evidence[name] = await call_evidence_tool(session, name, case_id)
        except Exception as error:
            evidence[name] = {"error": str(error)}

    checks = [await check_rule(rule, evidence, judge) for rule in decision.findall("rule")]
    answer = combine([check.result for check in checks], decision.get("match", "all"))
    return DecisionResult(decision.get("question"), answer, checks, evidence)


async def run_case(case_id: str, judge: Judge | None = None, tree_path: Path = DEFAULT_TREE) -> CaseReport:
    async with evidence_session() as session:
        available_tools = {tool.name for tool in (await session.list_tools()).tools}
        root = load_tree(tree_path, available_tools)
        decisions = {d.get("id"): d for d in root.findall("decision")}
        results: list[DecisionResult] = []
        current = root.get("start")

        for _ in range(MAX_STEPS):
            decision = decisions[current]
            result = await evaluate_decision(decision, case_id, session, judge)
            results.append(result)

            if result.answer == "Unknown":
                return CaseReport(case_id, root.get("title"), results,
                                  "Needs manual review: the evidence couldn't answer this decision.")

            branch = decision.find(f"branch[@when='{result.answer.lower()}']")
            if branch.get("outcome"):
                return CaseReport(case_id, root.get("title"), results, branch.get("outcome"))
            current = branch.get("next")

    return CaseReport(case_id, root.get("title"), results,
                      "Needs manual review: the decision tree did not reach an outcome.")


def render_report(report: CaseReport) -> str:
    lines = [f"# {report.title}: {report.case_id}", "", f"**Outcome:** {report.outcome}"]
    for number, decision in enumerate(report.decisions, start=1):
        lines += ["", f"## {number}. {decision.question}", "", f"**Answer:** {decision.answer}", ""]
        for check in decision.checks:
            source = "model judgement: " if check.judged_by_model else ""
            lines.append(f"- {check.description}: **{check.result}** ({source}{check.detail})")
        lines += ["", "**Evidence**", ""]
        for function_name, data in decision.evidence.items():
            details = ", ".join(f"{key}: {value}" for key, value in data.items())
            lines.append(f"- `{function_name}`: {details}")
    return "\n".join(lines)
