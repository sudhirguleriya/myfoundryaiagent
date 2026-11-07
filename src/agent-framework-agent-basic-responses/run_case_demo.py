"""Runs the decision tree for sample cases, without the agent or Azure.

Model-judged rules use a keyword stand-in here, so results are labelled
"(demo judge)". The real agent uses the Foundry model instead.
"""

import asyncio
import sys
from typing import Any

from case_engine import render_report, run_case

DAMAGE_WORDS = ("damaged", "broken", "cracked", "defective")


async def demo_judge(question: str, evidence: dict[str, Any]) -> tuple[str, str]:
    message = str(evidence.get("get_customer_messages", {}).get("latest_message", "")).lower()
    found = [word for word in DAMAGE_WORDS if word in message]
    if found:
        return "Yes", f"(demo judge) message mentions: {', '.join(found)}"
    return "No", "(demo judge) message mentions no damage words"


async def main() -> None:
    case_ids = sys.argv[1:] or ["CASE-1001", "CASE-1002", "CASE-1003", "CASE-1004", "CASE-1005", "CASE-9999"]
    for case_id in case_ids:
        print(render_report(await run_case(case_id, judge=demo_judge)))
        print("\n" + "=" * 60 + "\n")


asyncio.run(main())
