# Case Resolution Agent: Code Walkthrough

This guide explains how the case resolution agent works, file by file.

The agent resolves a case by walking a decision tree stored in XML. Each decision calls 2–3 **MCP tools** to collect evidence. **Rules** check that evidence to answer the decision with Yes, No or Unknown, and the answer picks the next decision or the final outcome. The agent then shows one section per decision: the question as the title, and the answer, rule checks and evidence as the details.

## Design: who does what

The decision path is walked by **code**, not by the model. Same evidence, same answer, every time, with an exact audit trail. The model is used for two things only: talking to the user, and answering decisions that genuinely need judgement (rules marked `type="llm"`), which the report labels as model-judged.

```mermaid
flowchart LR
    user["User: 'Resolve CASE-1004'"] --> agent["main.py<br/>Minjo agent (model)"]
    agent -- "calls tool resolve_case" --> engine["case_engine.py<br/>walks the tree"]
    engine -- "reads" --> tree["decision_tree.xml<br/>decisions, tools, rules, branches"]
    engine -- "MCP tool calls" --> mcp["case-evidence-mcp/server.py<br/>MCP server (Container Apps)"]
    engine -- "JSON Logic rules" --> rules["rules.py"]
    engine -- "type='llm' rules only" --> judge["Judge (model)"]
    agent -. "follow-up questions" .-> mcp
    engine -- "Markdown report" --> agent --> user
```

| File | Job |
|---|---|
| `decision_tree.xml` | The process: decisions, which tools each calls, rules and branches. Change the process here, without code. |
| `../case-evidence-mcp/server.py` | The MCP server, a separate project deployed to Azure Container Apps. Each tool returns evidence for a case. Dummy data today; your real systems later. |
| `rules.py` | Safely evaluates JSON Logic rules. Rules are data, never executed as code. |
| `case_engine.py` | Connects to the MCP server, walks the tree, checks rules and builds the report. |
| `main.py` | The agent: gives it `resolve_case`, the evidence tools for follow-ups, and the model judge. |
| `run_case_demo.py` | Runs sample cases without Azure, using a keyword stand-in for the model judge. |

All files are in `src/agent-framework-agent-basic-responses/`.

## 1. `decision_tree.xml`

```xml
<decisionTree id="refund-dispute" title="Refund dispute resolution" start="D1">
```

- The root element. `title` becomes the report heading; `start` is the first decision.

```xml
<decision id="D2" question="Was the order delivered to the customer?" match="all">
```

- One decision. `id` lets branches point here, and `question` becomes the section title.
- `match="all"` needs every rule met for Yes. `match="any"` needs one. If it's left out, it's `all`.

```xml
<function name="get_shipment_tracking" />
<function name="get_delivery_proof" />
<function name="get_customer_messages" />
```

- The **MCP tools** to call. `name` must match a tool on the MCP server, and the engine checks this when it loads the tree.
- A tool without a rule is supporting evidence: shown in the report, but not deciding anything.

```xml
<rule description="Carrier shows the parcel as delivered"><![CDATA[
  {"==": [{"var": "get_shipment_tracking.delivered"}, true]}
]]></rule>
```

- A **JSON Logic** rule. `{"var": "tool.field"}` reads evidence: here, the `delivered` field from `get_shipment_tracking`.
- `description` is the readable label shown in the report.
- `<![CDATA[ ... ]]>` lets the rule contain characters like `<`, which XML would otherwise treat as markup.

```xml
<rule description="Within the return window, or the customer is VIP"><![CDATA[
  {"or": [
    {"<=": [{"var": "get_order_dates.days_since_delivery"},
            {"var": "get_return_policy.return_window_days"}]},
    {"==": [{"var": "get_customer_profile.vip"}, true]}
  ]}
]]></rule>
```

- A more complex rule: (days since delivery ≤ return window) **or** (customer is VIP).
- This is how rules grow: nest `and`, `or` and `!` without changing any code.

```xml
<rule type="llm" description="Customer's message describes damage">
  Does the customer's latest message say the item arrived damaged, broken or defective?
</rule>
```

- A **model-judged** rule: the text is a yes/no question the model answers from this decision's evidence.
- Use this only where rules can't work, such as understanding free text.

```xml
<branch when="yes" next="D3" />
<branch when="no" outcome="Approve full refund: delivery could not be confirmed." />
```

- Where to go after the answer: `next` goes to another decision, and `outcome` ends the case.
- No branch is needed for Unknown: the engine always sends Unknown to manual review.

**The tree:**

```mermaid
flowchart TD
    D1{"D1: Was the customer charged?"} -- Yes --> D2{"D2: Was the order delivered?"}
    D1 -- No --> O1["Close case"]
    D2 -- Yes --> D3{"D3: Eligible for a return?<br/>(in window OR VIP)"}
    D2 -- No --> O2["Approve full refund"]
    D3 -- Yes --> D4{"D4: Reported damaged?<br/>(model judgement)"}
    D3 -- No --> O3["Decline refund"]
    D4 -- Yes --> O4["Full refund, no return"]
    D4 -- No --> O5["Approve return"]
```

## 2. `case-evidence-mcp/server.py`

```python
from mcp.server.fastmcp import FastMCP

mcp = FastMCP("case-evidence", log_level="WARNING")
```

- `FastMCP` builds an MCP server from Python functions. `"case-evidence"` is its name.
- `log_level="WARNING"` hides a log line for every request.

```python
_PAYMENTS = {
    "CASE-1001": {"status": "CAPTURED", "amount": 89.99, "currency": "USD"},
    ...
}
```

- Dummy data standing in for your systems. `_SHIPMENTS`, `_ORDERS`, `_CUSTOMERS` and `_MESSAGES` work the same way.

```python
@mcp.tool()
def get_payment_status(case_id: str) -> dict[str, Any]:
    """Get the payment status, amount and currency for a case."""
    payment = _PAYMENTS.get(case_id)
    if payment is None:
        raise LookupError(f"No payment found for {case_id}")
    return payment
```

- `@mcp.tool()` publishes the function as an MCP tool. Its name, parameters and docstring become the tool's definition, which both the engine and the agent can see.
- Every tool takes `case_id` and returns a dictionary of evidence.
- Raising an error sends an error result to the caller. The engine records it as evidence and doesn't crash.

```python
if __name__ == "__main__":
    mcp.run(transport="streamable-http" if "--http" in sys.argv else "stdio")
```

- **stdio** (the default): the engine starts this file as a child process and talks to it through standard input and output. No network or extra hosting is needed, so it also works inside the Foundry container.
- **HTTP** (`--http`): runs as a web server at `http://127.0.0.1:8000/mcp`. Use this when the MCP server is hosted separately.

**Moving to real data:** replace the dictionary lookups inside each tool with calls to your systems. The tool names and the fields they return must stay the same, or you update the XML to match.

## 3. `rules.py`

```python
class MissingEvidence(Exception):
```

- Raised when a rule reads evidence that wasn't collected. The engine turns it into Unknown.

```python
def get_value(path: str, evidence: dict[str, Any]) -> Any:
    value: Any = evidence
    for part in path.split("."):
        if not isinstance(value, dict) or part not in value:
            raise MissingEvidence(path)
        value = value[part]
    return value
```

- Follows a path like `get_order_dates.days_since_delivery` through the evidence, one level per dot.

```python
_COMPARISONS = {
    "==": lambda a, b: a == b,
    ...
    "in": lambda a, b: a in b,
}
```

- The comparison operations allowed in rules. Each `lambda` is a one-line function.

```python
def evaluate(rule: Any, evidence: dict[str, Any]) -> Any:
    if not isinstance(rule, dict):
        return rule
```

- A plain value, such as `"CAPTURED"`, `30` or `true`, is returned as-is.

```python
    op, args = next(iter(rule.items()))
```

- Every JSON Logic rule is an object with one key: the operation. `{"==": [a, b]}` gives `op = "=="` and `args = [a, b]`.

```python
    if op == "var":
        return get_value(args[0] if isinstance(args, list) else args, evidence)
```

- `{"var": "tool.field"}` reads evidence.

```python
    if op == "and":
        return all(evaluate(arg, evidence) for arg in args)
    if op == "or":
        return any(evaluate(arg, evidence) for arg in args)
    if op == "!":
        return not evaluate(args[0], evidence)
```

- The logic operations. Each calls `evaluate` again on its parts, so rules can nest to any depth.

```python
    if op in _COMPARISONS:
        left, right = (evaluate(arg, evidence) for arg in args)
        try:
            return _COMPARISONS[op](left, right)
        except TypeError as error:
            raise ValueError(f"Can't compare {left!r} and {right!r} with {op}") from error
    raise ValueError(f"Unsupported operation: {op}")
```

- Evaluates both sides, then compares them.
- Comparing incompatible values, such as text with a number, raises an error, which the engine turns into Unknown.
- Any operation not on the list is rejected. Nothing in a rule can run code.

```python
def referenced_vars(rule: Any) -> list[str]:
```

- Lists every evidence path a rule reads, so the report can show the actual values used.

```python
def validate(rule: Any) -> None:
```

- Checks that a rule only uses supported operations. The engine calls it when loading the tree, so a typo is caught before any case runs.

## 4. `case_engine.py`

### Settings

```python
HERE = Path(__file__).parent
DEFAULT_TREE = HERE / "decision_tree.xml"
MCP_SERVER_SCRIPT = HERE.parent / "case-evidence-mcp" / "server.py"
MAX_STEPS = 20
```

- Paths are relative to this file, so they work whichever folder the code runs from.
- `MCP_SERVER_SCRIPT` points into the separate MCP project. It's only used locally; the deployed agent connects over HTTP.
- `MAX_STEPS` stops a tree with an accidental loop from running forever.

```python
JUDGE_INSTRUCTIONS = (
    "You answer one yes/no question about a support case, using only the evidence provided. "
    'Reply with JSON only: {"answer": "Yes" | "No" | "Unknown", "rationale": "<one sentence>"}. '
    ...
)
```

- The instructions for the model judge. It must answer in a fixed JSON format, and only from the evidence.

```python
Judge = Callable[[str, dict[str, Any]], Awaitable[tuple[str, str]]]
```

- Describes a judge: an async function taking a question and evidence, returning `(answer, rationale)`.
- The engine accepts any judge: the real model in `main.py`, or the keyword stand-in in the demo.

### Data containers

```python
@dataclass
class RuleCheck:
    description: str
    result: str
    detail: str
    judged_by_model: bool = False
```

- One rule's result. `result` is `met`, `not met` or `unknown`. `detail` holds the values used or the model's rationale.

`DecisionResult` (question, answer, checks, evidence) is one report section. `CaseReport` (case ID, title, decisions, outcome) is the whole result.

### `evidence_session`: connect to the MCP server

```python
@asynccontextmanager
async def evidence_session() -> AsyncIterator[ClientSession]:
    url = os.getenv("CASE_MCP_URL")
    if url:
        headers = mcp_auth_headers()
        timeout = httpx.Timeout(30, read=300)
        async with httpx.AsyncClient(headers=headers, timeout=timeout) as http_client:
            async with streamable_http_client(url, http_client=http_client) as (read, write, _):
                async with ClientSession(read, write) as session:
                    await session.initialize()
                    yield session
```

- If `CASE_MCP_URL` is set, connect over HTTP to an MCP server running elsewhere, such as Azure Container Apps.
- `mcp_auth_headers()` returns `{"x-api-key": ...}` from `CASE_MCP_API_KEY`. The HTTP client doesn't follow redirects, so the key only goes to that URL.
- `ClientSession` is the MCP client, and `initialize()` performs the MCP handshake.
- `yield session` hands the open connection to the caller. It closes when the caller finishes.

```python
    else:
        server = StdioServerParameters(command=sys.executable, args=[str(MCP_SERVER_SCRIPT)])
        async with stdio_client(server) as (read, write):
            ...
```

- Otherwise, start `case-evidence-mcp/server.py` as a child process with the same Python, and talk to it over stdio.
- Switching from local to hosted MCP is one environment variable, with no code change.

### `load_tree`: read and validate

```python
def load_tree(path: Path, available_tools: set[str]) -> ET.Element:
```

- Reads the XML and checks it before any case runs:
  - every `<function>` names a tool the MCP server actually has;
  - every JSON Logic rule is valid (`rules.validate`);
  - every `next` points to a decision that exists.

### `call_evidence_tool`: one MCP call

```python
async def call_evidence_tool(session: ClientSession, name: str, case_id: str) -> dict[str, Any]:
    result = await session.call_tool(name, {"case_id": case_id})
```

- Calls the MCP tool by name, passing the case ID.

```python
    text = " ".join(block.text for block in result.content if getattr(block, "text", None))
    if result.isError:
        return {"error": text or f"{name} failed"}
```

- If the tool failed, its message becomes the evidence, so the report shows what went wrong.

```python
    data = result.structuredContent if result.structuredContent is not None else json.loads(text)
    return data["result"] if set(data) == {"result"} and isinstance(data["result"], dict) else data
```

- Uses the tool's structured JSON result, or parses its text if there isn't one.
- The last line removes a `{"result": ...}` wrapper, which some MCP servers add.

### `parse_judgement`: read the model's answer

```python
def parse_judgement(text: str) -> tuple[str, str]:
    try:
        reply = json.loads(text.strip().removeprefix("```json").removesuffix("```"))
        answer = reply["answer"] if reply["answer"] in ("Yes", "No", "Unknown") else "Unknown"
        return answer, str(reply.get("rationale", ""))
    except (ValueError, KeyError, TypeError, AttributeError):
        return "Unknown", "The model's reply couldn't be read"
```

- Reads the model's JSON reply, ignoring a code fence if the model added one.
- Anything other than exactly Yes, No or Unknown, or a reply that isn't valid JSON, becomes Unknown. A muddled model reply can never decide a case.

### `check_rule`: check one rule

```python
    if rule.get("type") == "llm":
        if judge is None:
            return RuleCheck(description, "unknown", "No model is available to judge this rule", True)
        answer, rationale = await judge(rule.text.strip(), evidence)
        result = {"Yes": "met", "No": "not met"}.get(answer, "unknown")
        return RuleCheck(description, result, rationale, True)
```

- Model-judged rule: asks the judge the question with this decision's evidence. The last `True` marks the check as model-judged in the report.

```python
    logic = json.loads(rule.text)
    values = []
    for path in rules.referenced_vars(logic):
        try:
            values.append(f"{path} = {rules.get_value(path, evidence)}")
        except rules.MissingEvidence:
            values.append(f"{path} = missing")
```

- JSON Logic rule: first records the actual value of every evidence field the rule reads, for the audit trail.

```python
    try:
        passed = bool(rules.evaluate(logic, evidence))
    except (rules.MissingEvidence, ValueError):
        return RuleCheck(description, "unknown", "; ".join(values))
    return RuleCheck(description, "met" if passed else "not met", "; ".join(values))
```

- Evaluates the rule. Missing or invalid evidence gives `unknown`. The engine never guesses.

### `combine`: one answer from several rules

```python
def combine(results: list[str], match: str) -> str:
    if match == "any":
        return "Yes" if "met" in results else "Unknown" if "unknown" in results else "No"
    return "No" if "not met" in results else "Unknown" if "unknown" in results else "Yes"
```

- **all:** one failed rule means No. Otherwise any unknown means Unknown. Otherwise Yes.
- **any:** one met rule means Yes. Otherwise any unknown means Unknown. Otherwise No.
- An unknown result can't hide a certain answer, and it can't produce a Yes on its own.

### `evaluate_decision` and `run_case`

```python
    for fn in decision.findall("function"):
        name = fn.get("name")
        try:
            evidence[name] = await call_evidence_tool(session, name, case_id)
        except Exception as error:
            evidence[name] = {"error": str(error)}
```

- Calls every MCP tool for the decision. Even a connection failure is recorded as evidence.

```python
    checks = [await check_rule(rule, evidence, judge) for rule in decision.findall("rule")]
    answer = combine([check.result for check in checks], decision.get("match", "all"))
```

- Checks every rule, then combines the results into the decision's answer.

```python
async def run_case(case_id: str, judge: Judge | None = None, tree_path: Path = DEFAULT_TREE) -> CaseReport:
    async with evidence_session() as session:
        available_tools = {tool.name for tool in (await session.list_tools()).tools}
        root = load_tree(tree_path, available_tools)
```

- Opens one MCP connection for the whole case, asks the server which tools it has, and validates the tree against them.

```python
        for _ in range(MAX_STEPS):
            decision = decisions[current]
            result = await evaluate_decision(decision, case_id, session, judge)
            results.append(result)

            if result.answer == "Unknown":
                return CaseReport(..., "Needs manual review: the evidence couldn't answer this decision.")

            branch = decision.find(f"branch[@when='{result.answer.lower()}']")
            if branch.get("outcome"):
                return CaseReport(case_id, root.get("title"), results, branch.get("outcome"))
            current = branch.get("next")
```

- Evaluate the current decision, then:
  - Unknown stops the case and sends it to a person;
  - otherwise find the branch for Yes or No: an `outcome` ends the case, and `next` moves on.

### `render_report`

```python
            source = "model judgement: " if check.judged_by_model else ""
            lines.append(f"- {check.description}: **{check.result}** ({source}{check.detail})")
```

- One bullet per rule: its description, the result, and either the values used or the model's rationale, marked as model judgement.
- The rest builds the outcome line, one `##` section per decision (the question as the title), and the evidence bullets.

## 5. `main.py`

```python
def make_judge(client: FoundryChatClient) -> Judge:
    judge_agent = Agent(client=client, instructions=JUDGE_INSTRUCTIONS, default_options={"store": False})

    async def judge(question: str, evidence: dict[str, Any]) -> tuple[str, str]:
        prompt = f"Question: {question}\n\nEvidence (JSON):\n{json.dumps(evidence, default=str)}"
        response = await judge_agent.run(prompt)
        return parse_judgement(response.text)

    return judge
```

- Creates a small, separate agent whose only job is answering one yes/no question in JSON.
- It's separate from Minjo, so Minjo's personality and conversation history can't affect a judgement.

```python
def make_resolve_case_tool(judge: Judge):
    @tool
    async def resolve_case(case_id: Annotated[str, "The case ID to resolve, for example CASE-1001"]) -> str:
        """Run the case resolution decision tree for a case and return the report in Markdown."""
        logger.info("Resolving case %s", case_id)
        return render_report(await run_case(case_id.strip().upper(), judge=judge))

    return resolve_case
```

- `@tool` publishes `resolve_case` to the model, which sees its name, docstring and `case_id` parameter.
- It's built inside a function so it can use the judge created from the Foundry client.
- `.strip().upper()` tidies the ID, so `" case-1001 "` becomes `"CASE-1001"`.

```python
def make_evidence_tools():
    url = os.getenv("CASE_MCP_URL")
    if url:
        return MCPStreamableHTTPTool(name="case_evidence", url=url)
    return MCPStdioTool(name="case_evidence", command=sys.executable, args=[str(MCP_SERVER_SCRIPT)])
```

- Gives Minjo the same MCP tools directly, for follow-up questions like "what's the tracking number?".
- It uses the same HTTP-or-local choice as the engine. The agent connects to them automatically on first use.

```python
        tools=[make_resolve_case_tool(make_judge(client)), make_evidence_tools()],
```

- The agent's two kinds of tool: `resolve_case` decides cases, and the evidence tools answer questions.

```python
            "You may use the case evidence tools to answer follow-up questions about a case, "
            "but never to decide or change a case outcome: only resolve_case decides."
```

- Keeps the decision with the engine, even though the model can now see the raw evidence.

## 6. Running it

**Without Azure** (keyword stand-in for the model judge):

```powershell
cd src\agent-framework-agent-basic-responses
.venv\Scripts\python.exe run_case_demo.py
.venv\Scripts\python.exe run_case_demo.py CASE-1004
```

**Against a separately running MCP server:**

```powershell
.venv\Scripts\python.exe ..\case-evidence-mcp\server.py --http   # terminal 1
$env:CASE_MCP_URL = "http://127.0.0.1:8000/mcp"              # terminal 2
.venv\Scripts\python.exe run_case_demo.py CASE-1004
```

**With the agent**, after `azd provision`:

```powershell
azd ai agent run
azd ai agent invoke --local "Please resolve case CASE-1004" --new-session
```

**Deploy:** the MCP server is a separate azd project in `src/case-evidence-mcp`, running on Azure Container Apps. See [src/case-evidence-mcp/README.md](src/case-evidence-mcp/README.md). The agent's `azure.yaml` passes `CASE_MCP_URL` and `CASE_MCP_API_KEY` to the hosted agent, so it connects over HTTPS.

## 7. Results for the sample cases

| Case | Path | Outcome |
|---|---|---|
| CASE-1001 | D1 Yes → D2 Yes → D3 Yes (14 ≤ 30) → D4 No | Approve return |
| CASE-1002 | D1 Yes → D2 No | Approve full refund |
| CASE-1003 | D1 No | Close case |
| CASE-1004 | D1 Yes → D2 Yes → D3 Yes (45 days, but VIP) → D4 Yes ("cracked") | Full refund, no return |
| CASE-1005 | D1 Yes → D2 Yes → D3 No (45 days, not VIP) | Decline refund |
| CASE-9999 | D1 Unknown (no payment found) | Needs manual review |

## 8. Changing it

- **New decision:** add a `<decision>` and point a branch's `next` at it.
- **New evidence:** add an `@mcp.tool()` to the MCP server (or to your real MCP server), then name it in a `<function>`.
- **More complex rule:** nest `and`, `or`, `!` and comparisons in JSON Logic. To add a new operation, add it to `rules.py`.
- **A judgement step:** add `<rule type="llm" description="...">question</rule>`. Keep these few: each one is a model call and is less predictable than a rule.
- **Untrusted XML:** if the XML ever comes from outside your team, parse it with the `defusedxml` package.
