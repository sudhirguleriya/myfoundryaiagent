# Case Resolution Flow

This page shows, in order, how a message like "Please resolve case CASE-1004" moves through the code: which function calls which, and what each one returns.

For a line-by-line explanation of the code, see [CASE_RESOLUTION_AGENT.md](CASE_RESOLUTION_AGENT.md).

In Azure, two things differ from the diagrams below:
- The message usually comes from the **web chat** (`src/minjo-web`), which calls Minjo's Responses endpoint for the signed-in user.
- The **MCP server** runs on Azure Container Apps, so the engine connects to it over HTTPS with an API key instead of starting it locally. See [IMPLEMENTATION.md](IMPLEMENTATION.md) for the full architecture.

## 1. The whole request, end to end

The model is called twice for a normal case: once to choose the tool, and once to write the reply. For a case that reaches a model-judged rule, such as D4, the judge agent makes one more model call.

```mermaid
sequenceDiagram
    autonumber
    actor User
    participant Host as ResponsesHostServer<br/>(main.py)
    participant Minjo as Minjo agent<br/>(main.py)
    participant Model as Foundry model<br/>gpt-5.4-mini
    participant Tool as resolve_case<br/>(main.py)
    participant Engine as run_case<br/>(case_engine.py)
    participant MCP as Evidence MCP server<br/>(case-evidence-mcp/server.py)

    User->>Host: POST /responses "Please resolve case CASE-1004"
    Host->>Minjo: run the agent (log_requests logs "Request started")
    Minjo->>Model: instructions + message + tool definitions
    Model-->>Minjo: call resolve_case(case_id="CASE-1004")
    Minjo->>Tool: resolve_case("CASE-1004")
    Tool->>Engine: run_case("CASE-1004", judge)
    Engine->>MCP: start server, initialize, list_tools
    MCP-->>Engine: 8 tool names
    Note over Engine: load_tree checks the XML against the tools
    loop each decision, D1 to D4 (detail in section 2)
        Engine->>MCP: call_tool(name, case_id) for each function
        MCP-->>Engine: evidence
        Note over Engine: check rules, combine, choose branch
    end
    Engine-->>Tool: CaseReport (decisions + outcome)
    Note over Engine,MCP: MCP session closes; the server process ends
    Tool->>Tool: render_report(report) builds the Markdown
    Tool-->>Minjo: Markdown report
    Minjo->>Model: the tool result
    Model-->>Minjo: report unchanged + one "what happens next" sentence
    Minjo-->>Host: reply (log_requests logs "Request finished")
    Host-->>User: streamed reply
```

| Step | Code | Returns |
|---|---|---|
| 1–2 | `ResponsesHostServer`, `log_requests` middleware | — |
| 3–4 | `Agent.run` → model | A request to call `resolve_case` |
| 5 | Agent Framework runs the `@tool` function | — |
| 6 | `resolve_case` → `run_case(case_id.strip().upper(), judge=judge)` | `CaseReport` |
| 7–8 | `evidence_session()` → `session.initialize()`, `session.list_tools()` | Available tool names |
| 9–11 | `evaluate_decision` for each decision | `DecisionResult` |
| 13 | `render_report(report)` | Markdown text |
| 15–17 | Model writes the final reply | Reply text |

## 2. Inside one decision

`run_case` repeats this for each decision until it reaches an outcome. For CASE-1004 it runs four times: D1, D2, D3 and D4.

```mermaid
sequenceDiagram
    autonumber
    participant Run as run_case
    participant Eval as evaluate_decision
    participant Call as call_evidence_tool
    participant MCP as MCP server tool
    participant Check as check_rule
    participant Rules as rules.evaluate
    participant Judge as judge<br/>(model)

    Run->>Eval: evaluate_decision(decision, case_id, session, judge)
    loop each function element in the decision
        Eval->>Call: call_evidence_tool(session, name, case_id)
        Call->>MCP: session.call_tool(name, {"case_id": ...})
        alt tool succeeds
            MCP-->>Call: structuredContent, e.g. {"status": "CAPTURED", ...}
            Call-->>Eval: evidence dict
        else tool raises (e.g. no payment found)
            MCP-->>Call: isError = true + message
            Call-->>Eval: {"error": "..."}
        end
    end
    Note over Eval: evidence = {"get_payment_status": {...}, "get_transaction_log": {...}}

    loop each rule element in the decision
        Eval->>Check: check_rule(rule, evidence, judge)
        alt JSON Logic rule
            Check->>Rules: evaluate(logic, evidence)
            Rules-->>Check: True / False, or MissingEvidence
            Check-->>Eval: RuleCheck met / not met / unknown, with the values used
        else type="llm" rule
            Check->>Judge: judge(question, evidence)
            Judge-->>Check: ("Yes" | "No" | "Unknown", rationale)
            Check-->>Eval: RuleCheck met / not met / unknown, marked model-judged
        end
    end

    Eval->>Eval: combine(results, match) gives Yes / No / Unknown
    Eval-->>Run: DecisionResult(question, answer, checks, evidence)

    alt answer is Unknown
        Run-->>Run: stop with "Needs manual review"
    else branch has an outcome
        Run-->>Run: stop with that outcome
    else branch has next
        Run-->>Run: move to the next decision
    end
```

## 3. Inside a model-judged rule

Only rules marked `type="llm"` take this path. In the sample tree, that's D4: "Does the customer report the item as damaged?".

```mermaid
sequenceDiagram
    autonumber
    participant Check as check_rule
    participant Judge as judge (main.py)
    participant JA as judge_agent<br/>(separate Agent)
    participant Model as Foundry model
    participant Parse as parse_judgement

    Check->>Judge: judge("Does the customer's latest message say...", evidence)
    Judge->>JA: run("Question: ...\n\nEvidence (JSON): {...}")
    JA->>Model: JUDGE_INSTRUCTIONS + prompt
    Model-->>JA: {"answer": "Yes", "rationale": "...cracked in two places..."}
    JA-->>Judge: response.text
    Judge->>Parse: parse_judgement(text)
    alt valid JSON with Yes, No or Unknown
        Parse-->>Judge: ("Yes", rationale)
    else anything else
        Parse-->>Judge: ("Unknown", "The model's reply couldn't be read")
    end
    Judge-->>Check: (answer, rationale)
```

`run_case_demo.py` replaces `judge` with `demo_judge`, a keyword check, so this path runs without Azure.

## 4. The decision path for CASE-1004

This is the actual path the engine took, with the evidence and rule results from the run.

```mermaid
flowchart TD
    start([resolve_case CASE-1004]) --> D1
    D1{"D1: Was the customer charged?<br/>get_payment_status, get_transaction_log"}
    D1 -- "Yes: status = CAPTURED" --> D2
    D2{"D2: Was the order delivered?<br/>get_shipment_tracking, get_delivery_proof,<br/>get_customer_messages"}
    D2 -- "Yes: delivered = True AND proof_available = True" --> D3
    D3{"D3: Eligible for a return?<br/>get_order_dates, get_return_policy,<br/>get_customer_profile"}
    D3 -- "Yes: 45 ≤ 30 is false, OR vip = True" --> D4
    D4{"D4: Reported damaged?<br/>get_customer_messages, get_delivery_proof<br/>(model judgement)"}
    D4 -- "Yes: 'arrived cracked in two places'" --> out
    out([Approve full refund without return])
    D1 -. No .-> c1([Close case])
    D2 -. No .-> c2([Approve full refund])
    D3 -. No .-> c3([Decline refund])
    D4 -. No .-> c4([Approve return])
```

Solid arrows are the path taken. Dotted arrows are the branches not taken.

| Decision | MCP tools called | Rule | Answer |
|---|---|---|---|
| D1 | `get_payment_status`, `get_transaction_log` | `status == "CAPTURED"` | Yes |
| D2 | `get_shipment_tracking`, `get_delivery_proof`, `get_customer_messages` | `delivered == true`, `proof_available == true` (all) | Yes |
| D3 | `get_order_dates`, `get_return_policy`, `get_customer_profile` | `days_since_delivery <= return_window_days` OR `vip == true` | Yes |
| D4 | `get_customer_messages`, `get_delivery_proof` | Model: does the message describe damage? | Yes |

That's 10 MCP tool calls and 3 model calls in total: choosing the tool, the D4 judgement, and writing the reply.

## 5. Follow-up questions

Minjo also has the evidence tools directly, through `MCPStdioTool` (or `MCPStreamableHTTPTool` when `CASE_MCP_URL` is set). This is a separate connection from the engine's, opened the first time the agent uses it.

```mermaid
sequenceDiagram
    autonumber
    actor User
    participant Minjo as Minjo agent
    participant Model as Foundry model
    participant MCP as Evidence MCP server<br/>(agent's own connection)

    User->>Minjo: "What's the tracking number for CASE-1004?"
    Minjo->>Model: message + tool definitions
    Model-->>Minjo: call get_shipment_tracking(case_id="CASE-1004")
    Minjo->>MCP: call_tool
    MCP-->>Minjo: {"carrier": "DHL", "tracking_id": "JD014600006281", ...}
    Minjo->>Model: the tool result
    Model-->>Minjo: "It's DHL tracking number JD014600006281."
    Minjo-->>User: reply
```

These tools only answer questions. Minjo's instructions say only `resolve_case` decides a case outcome.

## 6. Where to put breakpoints to follow this flow

| To see | Breakpoint |
|---|---|
| The model's tool call arriving | `resolve_case` in `main.py` |
| The case starting | `run_case` in `case_engine.py` |
| Each decision | `result = await evaluate_decision(...)` in `run_case` |
| Each MCP tool call and its result | `call_evidence_tool` in `case_engine.py` |
| A JSON Logic rule being checked | `passed = bool(rules.evaluate(...))` in `check_rule` |
| A model judgement | `judge` in `main.py`, or `answer, rationale = await judge(...)` in `check_rule` |
| The branch being chosen | `branch = decision.find(...)` in `run_case` |

Start the agent with the **4. Agent (main.py, needs Azure)** debug configuration for these to be hit. Breakpoints inside `case-evidence-mcp/server.py` need configurations 2 and 3, because that server runs as a separate process.
