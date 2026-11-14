# Implementation Guide: Minjo Case Resolution Agent

How this project is built, how its parts connect, and how to deploy it again from scratch. All commands are for PowerShell on Windows.

> **To deploy everything, run `.\scripts\deploy-all.ps1` in the repo root.** See [Redeploy from scratch](#redeploy-from-scratch) for what it does and the three rules behind it.

## What this project is

**Minjo** is an AI agent that resolves refund dispute cases. It walks an XML decision tree. At each decision it collects evidence from tools on an MCP server, checks rules against that evidence, and follows the Yes or No branch. It returns a report with one section per decision.

The project has three deployable parts, each its own azd project:

```mermaid
flowchart LR
    user([User in a browser]) -- "Sign in with Microsoft<br/>(Entra ID)" --> web
    subgraph web_rg["rg-minjo-web-dev"]
        web["Minjo web chat<br/>Chainlit on Container Apps"]
    end
    subgraph foundry_rg["rg-minjo-foundry-*"]
        agent["Minjo hosted agent<br/>Foundry Agent Service"]
        model["gpt-5.4-mini<br/>+ minjo-guardrail"]
    end
    subgraph mcp_rg["rg-case-evidence-mcp-dev"]
        mcp["Evidence MCP server<br/>Container Apps"]
    end
    web -- "Responses API<br/>managed identity token" --> agent
    agent -- "model calls" --> model
    agent -- "MCP over HTTPS<br/>x-api-key" --> mcp
```

| Part | Folder | Hosted on | What it does |
|---|---|---|---|
| **Minjo agent** | `src/agent-framework-agent-basic-responses` (root `azure.yaml`) | Foundry hosted agent (code deploy) | The agent, the decision tree engine and the rules |
| **Evidence MCP server** | `src/case-evidence-mcp` | Azure Container Apps | 8 tools that return case evidence (dummy data today) |
| **Web chat** | `src/minjo-web` | Azure Container Apps | Chainlit chat page with Entra sign-in |

### Documents

| Document | Covers |
|---|---|
| This file | Architecture, prerequisites, redeploy, lessons learned |
| [CASE_RESOLUTION_AGENT.md](CASE_RESOLUTION_AGENT.md) | Line-by-line explanation of the agent, engine, rules and decision tree |
| [CASE_RESOLUTION_FLOW.md](CASE_RESOLUTION_FLOW.md) | Sequence diagrams of a request, and where to put breakpoints |
| [src/case-evidence-mcp/README.md](src/case-evidence-mcp/README.md) | The MCP server and its Azure resources |
| [src/minjo-web/README.md](src/minjo-web/README.md) | The web chat and its Azure resources |
| [APPLICATION_INSIGHTS.md](APPLICATION_INSIGHTS.md) | How we connected Application Insights earlier (not part of the current deployment) |
| [scripts/deploy-all.ps1](scripts/deploy-all.ps1) | **Deploys everything** in order, with waits and checks. Start here. |
| [scripts/prepare-foundry-provision.ps1](scripts/prepare-foundry-provision.ps1) | Run before the agent's `azd provision`: picks a new resource group and refuses a Foundry account name used before |
| [scripts/create-guardrail.ps1](scripts/create-guardrail.ps1) | Run after the agent's `azd provision`: creates the guardrail, attaches it to the model, records the account name |
| [scripts/setup-web-signin.ps1](scripts/setup-web-signin.ps1) | Run after the web chat's first `azd provision`: Entra sign-in |
| [scripts/used-foundry-accounts.txt](scripts/used-foundry-accounts.txt) | Every Foundry account name used so far. Never reuse one. |

## How it works

### The agent (`src/agent-framework-agent-basic-responses`)

| File | Role |
|---|---|
| `main.py` | Creates Minjo with Agent Framework: personality and rules in its instructions, request logging middleware, the `resolve_case` tool and the MCP evidence tools. `ResponsesHostServer` serves it on port 8088. |
| `case_engine.py` | `run_case` walks the tree: for each decision it calls the listed MCP tools, checks each rule, combines the results and follows the branch. `render_report` builds the Markdown report. |
| `rules.py` | A safe JSON Logic evaluator for the rules (`==`, `<=`, `and`, `or`, `var`, ...) |
| `decision_tree.xml` | The tree: D1 charged? → D2 delivered? → D3 eligible for return? → D4 reported damaged? (a rule answered by the model) |
| `run_case_demo.py` | Runs the engine without Azure, with a keyword stand-in for the model |

The model decides **which tool** to call, using the tool descriptions and Minjo's instructions. The **tree logic is deterministic Python**: the model never sees the XML, and only `resolve_case` can decide an outcome. Minjo can call the evidence tools directly to answer follow-up questions.

### The MCP server (`src/case-evidence-mcp`)

`server.py` is a FastMCP server with 8 tools: payment status, transaction log, shipment tracking, delivery proof, customer messages, order dates, return policy and customer profile.

- Locally, the agent starts it as a child process over stdio when `CASE_MCP_URL` isn't set.
- In Azure, it runs on Container Apps over HTTPS. Every request needs the `x-api-key` header.
- It runs stateless, so any replica can answer any request.

### The web chat (`src/minjo-web`)

`app.py` is a Chainlit app.

- It sends each message to Minjo's Responses endpoint and streams the reply.
- Tool calls appear as steps with a spinner, under a status line ("Minjo is thinking…", "Running resolve_case…", "Writing the reply…").
- Turns are chained with `previous_response_id`, so Minjo remembers the conversation.
- Users sign in with Microsoft Entra ID (single tenant).
- The app calls Minjo with its own managed identity, so no token reaches the browser.

### Security

| Connection | Protection |
|---|---|
| Browser → web chat | Entra sign-in. In Azure, the app refuses to start without it (`REQUIRE_AUTH=true`). |
| Web chat → Minjo | Managed identity with the **Foundry User** role on the Foundry account |
| Minjo → MCP server | API key in `x-api-key`, stored as a Container Apps secret. The agent gets it from `CASE_MCP_API_KEY`. |
| Minjo → model | `minjo-guardrail` on the model deployment: Microsoft's default filters plus 29 PII and secret filters |
| Tool results in the web chat | Hidden by default (`SHOW_TOOL_OUTPUT`), because Foundry's output filter checks the reply but not tool results |

## Prerequisites

### Tools

| Tool | Version used | Install |
|---|---|---|
| Azure Developer CLI (`azd`) | 1.37.2 | `winget install --id Microsoft.Azd --exact` |
| `azure.ai.agents` azd extension | 1.0.0-beta.23 | `azd extension install azure.ai.agents` |
| Python | 3.13 | `winget install --id Python.Python.3.13 --exact --scope user` |
| uv | 0.13.6 | `winget install --id astral-sh.uv --exact` |
| Git | any | `winget install --id Git.Git --exact` |

**Not needed:** Docker, because container images are built in Azure Container Registry (`remoteBuild`). The Azure CLI (`az`) isn't needed either; the scripts use `azd auth token` with the REST API.

After installing, restart VS Code completely so the new PATH is picked up.

### Azure permissions

| Needed for | Permission |
|---|---|
| Everything | **Owner** on the subscription. Contributor isn't enough, because the projects create role assignments (AcrPull, Foundry User). |
| Web chat sign-in | Permission to create app registrations in Microsoft Entra ID (allowed for users by default) |
| Model | `gpt-5.4-mini` GlobalStandard quota in East US 2 (capacity 10) |

### Local Python environments

Each project has its own `.venv`. Create them once:

```powershell
cd src\agent-framework-agent-basic-responses; uv sync; cd ..\..
cd src\case-evidence-mcp; uv sync; cd ..\..
cd src\minjo-web; uv sync; cd ..\..
```

## Redeploy from scratch

Deploy in this order, because each part needs a value from the one before:

```
1. MCP server   ──► CASE_MCP_URL, MCP_API_KEY ──►  2. Agent  ──► agent URL ──►  3. Web chat
```

Each project keeps its settings in an azd environment (`.azure/<env>/.env`, ignored by Git). The three environments still exist from the last deployment, so the steps below **reuse them and reset the values that are no longer valid**.

> **Keep the root `.azure` folder.** It holds settings that `azd ai agent init` created. If it's deleted, the agent project has to be initialized again.

### The easy way: one script

```powershell
cd D:\repos\myfoundryaiagent
azd auth login
.\scripts\deploy-all.ps1
```

`deploy-all.ps1` runs Steps 1–3 below in the right order and checks each one. It:
- gives a new Foundry account a never-used name,
- copies the MCP and agent settings forward,
- resets stale flags left by `azd down`,
- **waits** for any deployment already running in Azure,
- tests the MCP server (401 without the key) and the agent (resolves CASE-1005, retrying through a cold start),
- prints the web chat URL at the end.

| While it runs | Do this |
|---|---|
| azd asks "Proceed with deployment anyway?" about role assignment permissions | Answer **Yes**. The projects create role assignments, and Owner covers them. |
| It's quiet for up to 15 minutes at "Container Apps Environment" | Wait. Creating that environment is slow. |
| You want to stop it | Don't. A stopped azd command keeps deploying in Azure, and the next run waits for it. If it does stop, run the script again; it continues from where things are. |

It takes 30–45 minutes on a fresh deploy. It's safe to run again at any time. To redeploy only some parts, use `-SkipMcp`, `-SkipAgent` or `-SkipWeb`, for example `.\scripts\deploy-all.ps1 -SkipMcp -SkipAgent` to redeploy only the web chat.

The steps below are what the script does, for reference or for running by hand.

### Before you start: three rules

Every problem we hit on a redeploy came from breaking one of these:

| Rule | Why | What breaks if you skip it |
|---|---|---|
| **1. Never run a plain `azd provision` in the repo root.** Run `.\scripts\prepare-foundry-provision.ps1` first. | After `azd down`, the agent environment still has the old resource group name, so azd re-creates the Foundry account **with its old name**. Foundry keeps the deleted account's agent state. | `azd deploy` fails with 409 "project workspace identity changed". `invoke` fails with 500 `session_creation_failed` or 404 "Subdomain does not map to a resource". |
| **2. Deploy the agent only after the MCP server is up**, and copy its URL and key first. | Every MCP deployment gets a new random domain. | The agent calls an MCP server that no longer exists. |
| **3. Point the web chat at the new agent before provisioning it.** | Its settings still name the old Foundry account. | `azd provision` fails assigning the Foundry User role to an account that doesn't exist. |

Provisioning the agent's infrastructure before the MCP server is fine. Only the agent **deploy** has to wait for it.

### Step 0: Sign in

```powershell
cd D:\repos\myfoundryaiagent
azd auth login
```

### Step 1: MCP server (about 5 minutes)

```powershell
cd src\case-evidence-mcp
azd env select case-evidence-mcp-dev
# The old container app was deleted; this makes the first provision use a placeholder image
azd env set SERVICE_MCP_RESOURCE_EXISTS false
azd up
```

`azd up` creates `rg-case-evidence-mcp-dev`: a registry, an identity, logs, a Container Apps environment and the app. It then builds and deploys `server.py`. The API key (`MCP_API_KEY`) already in the environment is reused.

On a brand-new machine, generate a key first:

```powershell
azd env new case-evidence-mcp-dev --subscription <subscription-id> --location eastus2
$b = New-Object byte[] 32; [Security.Cryptography.RandomNumberGenerator]::Create().GetBytes($b)
azd env set MCP_API_KEY ([Convert]::ToBase64String($b).TrimEnd('=').Replace('+','-').Replace('/','_'))
```

Check it: a request without the key must return 401.

```powershell
curl.exe -s -o NUL -w "%{http_code}`n" -X POST -d "{}" (azd env get-value CASE_MCP_URL)
```

### Step 2: Foundry and the Minjo agent (about 5 minutes)

**2a. Create the Foundry account, project and model.** Always start with the prepare script (rule 1):

```powershell
cd ..\..                                   # repo root
azd env select myfoundryaiagent-dev
.\scripts\prepare-foundry-provision.ps1
```

The script sets a new resource group name (for example `rg-minjo-foundry-20261114-0930`) and runs `azd provision --preview`. It **stops with an error** if:
- the planned account name is listed in `scripts/used-foundry-accounts.txt`, or
- the preview would modify or delete anything.

Continue only when it prints `OK: cog-... is new`:

```powershell
azd provision                    # account, gpt-5.4-mini deployment, Foundry project
.\scripts\create-guardrail.ps1   # guardrail on the model; records the account name
```

`create-guardrail.ps1` adds the new account name to `scripts/used-foundry-accounts.txt`. **Commit that file**, so the name is never reused.

**2b. Connect the agent to the MCP server and deploy it** (rule 2):

```powershell
azd env set CASE_MCP_URL (azd env get-value CASE_MCP_URL --cwd src\case-evidence-mcp)
azd env set CASE_MCP_API_KEY (azd env get-value MCP_API_KEY --cwd src\case-evidence-mcp)
azd deploy                       # deploys the agent "minjo"
```

The warning `AZURE_CONTAINER_REGISTRY_ENDPOINT not set; skipping ACR role check` is expected for code deploys. Ignore it.

Test it:

```powershell
azd ai agent invoke "Please resolve case CASE-1004" --new-session
```

You should get the CASE-1004 report with the outcome "Approve full refund without return". The first call after deploying can take 30 seconds or more while the agent's container starts. A single 500 right after a deploy can be a cold start, so wait a minute and retry. If 500 `session_creation_failed` keeps happening, see rule 1.

### Step 3: Web chat (about 10 minutes)

Point the web chat at the new agent and Foundry account (rule 3). Run this in the repo root:

```powershell
$agentUrl = (azd env get-value AGENT_AGENT_FRAMEWORK_AGENT_BASIC_RESPONSES_RESPONSES_ENDPOINT) -replace '/responses\?api-version=v1$', ''
$account = azd env get-value AZURE_AI_ACCOUNT_NAME
$rg = azd env get-value AZURE_RESOURCE_GROUP

cd src\minjo-web
azd env select minjo-web-dev
azd env set MINJO_AGENT_URL $agentUrl
azd env set FOUNDRY_ACCOUNT_NAME $account
azd env set FOUNDRY_RESOURCE_GROUP $rg
azd env set SERVICE_WEB_RESOURCE_EXISTS false
```

Then create the infrastructure, set up sign-in, and deploy the app:

```powershell
azd provision                          # creates the web URL (placeholder app for now)
..\..\scripts\setup-web-signin.ps1     # Entra app registration + redirect URI + secret
azd up                                 # applies sign-in and deploys the Chainlit app
azd env get-value WEB_URL              # open this in a browser
```

The app refuses to start without sign-in, so it's never exposed without it, even between these steps.

On a brand-new machine, create the environment and the Chainlit secret first:

```powershell
azd env new minjo-web-dev --subscription <subscription-id> --location eastus2
$b = New-Object byte[] 48; [Security.Cryptography.RandomNumberGenerator]::Create().GetBytes($b)
azd env set CHAINLIT_AUTH_SECRET ([Convert]::ToBase64String($b))
```

### Step 4: Check everything

| Check | Expected |
|---|---|
| Open `WEB_URL`, sign in | The Minjo chat page, with your initial in the top right |
| "Please resolve case CASE-1004" | ⏳ status line, a `resolve_case` step, then the report |
| "What's the payment amount for that case?" | A `get_payment_status` step, then "230.0 USD" |

## Run locally

| What | How |
|---|---|
| Engine only, no Azure | `cd src\agent-framework-agent-basic-responses; .venv\Scripts\python.exe run_case_demo.py` |
| Agent | `azd ai agent run` in the repo root (needs the Foundry project from Step 2). Test with `azd ai agent invoke --local "Please resolve case CASE-1004"`. |
| Web chat with the local agent | Start the agent, then `cd src\minjo-web; $env:MINJO_AGENT_URL="http://localhost:8088"; .venv\Scripts\chainlit.exe run app.py --port 8001`, and open http://localhost:8001 |

VS Code has debug configurations for each, in `.vscode/launch.json`:

1. Case engine demo (no Azure)
2. MCP server over HTTP
3. Engine demo using the HTTP MCP server
4. Agent (`main.py`, needs Azure)
5. Web chat (Chainlit, uses the local agent)

Breakpoints are hit only when the code is started from the debugger, not from `azd ai agent run`.

## Making changes

| Change | Then run |
|---|---|
| Agent code, instructions, decision tree or rules | `azd deploy` in the repo root |
| MCP server tools or data | `azd deploy` in `src\case-evidence-mcp` |
| Web chat UI | `azd deploy` in `src\minjo-web` |
| Bicep in either `infra/` folder | `azd provision` in that folder |
| Guardrail filters | Edit and rerun `scripts\create-guardrail.ps1` |

A `.agentignore` keeps `.venv`, `__pycache__` and `.env` out of the agent upload, so you don't have to delete `.venv` before deploying.

## Remove everything

Run in each project, web chat first:

```powershell
cd src\minjo-web;        azd down --force --purge
cd ..\case-evidence-mcp; azd down --force --purge
cd ..\..;                azd down --force --purge
```

`--purge` permanently deletes the Foundry account and Log Analytics workspaces instead of leaving them soft-deleted. `azd down` doesn't delete the web chat's Entra app registration. Delete "Minjo web chat (minjo-web-dev)" in the Entra admin center under **App registrations**.

Even purged, a Foundry account's name **must not be used again**. Check that its name is in `scripts/used-foundry-accounts.txt` and committed. The next redeploy then starts with `prepare-foundry-provision.ps1`, which picks a new name (rule 1).

`azd down` can take 5–40 minutes per project, and creating a Container Apps environment can take up to 15 minutes. Both are normal.

## Lessons learned

These are the problems we hit while building this, and how we fixed them.

| Problem | Cause | Fix |
|---|---|---|
| `azd deploy`: 409 "The project workspace identity changed during version creation" | The Foundry account was re-created under a name it had before (it happened twice: on 2026-11-07 and again on 2026-11-14, when a plain `azd provision` reused `rg-minjo-foundry-dev`). Foundry keeps the old account's agent state. | `azd down --force --purge`, then `.\scripts\prepare-foundry-provision.ps1`, `azd provision`, `.\scripts\create-guardrail.ps1`, `azd deploy`. Rule 1 prevents it. |
| `invoke`: 500 `session_creation_failed`, or 404 "Subdomain does not map to a resource" | Same cause: the call reaches the stale agent from the old account | Same fix |
| Every reply blocked with `content_filter` at the output stage, even "Say hi" | An agent-level guardrail (`policies: - type: rai_policy` in `azure.yaml`). Any user-managed policy there blocked everything, even one identical to `Microsoft.DefaultV2`. | Attach the guardrail to the **model deployment** instead (`scripts\create-guardrail.ps1`). `azure.yaml` has a comment about this. |
| `azd ai agent delete` fails with 409 | The agent has active sessions | `azd ai agent delete <name> --force` |
| MCP container crashes: `No module named 'mcp.server.fastmcp'` | A fresh lock picked up mcp 2.x, which renamed `FastMCP` | Both projects pin `mcp>=1.30,<2` |
| Bicep: "Circular dependency" on re-provision | The step that keeps the deployed image read the app in the same template that updates it | It lives in its own module, `fetch-container-image.bicep` |
| Sign-in fails: AADSTS500113 "No reply address" | The redirect URI wasn't registered on the app registration yet | `scripts\setup-web-signin.ps1` registers it |
| The web chat shows nothing for 10–30 seconds | The first model call, plus the agent container's cold start | The status line and spinners show progress. Cold starts remain. |
| Tool results appear even when the reply is blocked | Foundry's output filter checks the reply, not tool results in the stream | Tool results are hidden by default in the web chat |
| `azd provision` doesn't create a new account after `azd env set AZURE_AI_ACCOUNT_NAME` | The account name comes from the resource group, not from that setting | Change `AZURE_RESOURCE_GROUP`; `prepare-foundry-provision.ps1` does this |
| The web chat's `azd provision` fails on the Foundry User role assignment | `FOUNDRY_ACCOUNT_NAME` still names a deleted account | Set the web settings from the new agent first (rule 3, Step 3) |
| `DeploymentActive: ... would overwrite an existing deployment which is still active` | An earlier `azd provision` was stopped locally, but its deployment kept running in Azure | Wait until it finishes (up to about 15 minutes for a Container Apps environment), then run again. `deploy-all.ps1` waits automatically. Check the time in the message: the same start time means it's still the old deployment. |
| `WEB_REDIRECT_URI is not set` from `setup-web-signin.ps1` | The web chat's `azd provision` didn't finish, so the web URL wasn't saved | Run `azd provision` in `src\minjo-web` until it succeeds, then the script |
| azd asks "Proceed with deployment anyway?" with "Role assignment permissions ... were not verified" | azd's pre-check can't confirm rights in other resource groups | Answer Yes, if you're Owner on the subscription |
| A script fails at its first `azd` line with "Update available" | Windows PowerShell 5.1 treats azd's update notice as an error under `$ErrorActionPreference = 'Stop'` | The scripts route azd through a helper and set `AZD_SKIP_UPDATE_CHECK`. Updating azd also helps: `winget upgrade Microsoft.Azd`. |
| `The term '>>' is not recognized` | Commands were copied from the terminal, including PowerShell's `>>` continuation prompt | Copy commands from this document, not from earlier terminal output |
| A breakpoint isn't hit | The agent was started with `azd ai agent run`, not the debugger | Stop it, then start debug configuration 4 |

## Open items

- **PII masking in the MCP server.** Tool results contain raw data, and the guardrail's PII filter didn't flag the test card `4242 4242 4242 4242`. Masking sensitive values in `server.py` is the reliable fix.
- **The guardrail isn't in `azure.yaml`.** A later `azd provision` of the agent project may reset the model deployment to the default policy. If so, rerun `scripts\create-guardrail.ps1`.
- **Cold starts.** The MCP server and the web chat scale to zero (`minReplicas: 0`). Set `minReplicas: 1` in their `infra/resources.bicep` to avoid the first-request delay, at a small constant cost.
- **API key visibility.** `CASE_MCP_API_KEY` is a plain environment variable on the hosted agent. For production, use Entra authentication between the agent and the MCP server.
- **Application Insights** isn't connected in the current deployment. See [APPLICATION_INSIGHTS.md](APPLICATION_INSIGHTS.md).

## Resource names

Each project reuses its own names on every redeploy, **except the Foundry account, which must be new each time**:

| Project | Resource group | Names reused on redeploy? |
|---|---|---|
| Agent / Foundry | `rg-minjo-foundry-<date-time>`, set by `prepare-foundry-provision.ps1` | **No.** Every Foundry account name ever used is in `scripts/used-foundry-accounts.txt`. |
| MCP server | `rg-case-evidence-mcp-dev` | Yes, safe. The URL still changes, because the Container Apps domain is random. |
| Web chat | `rg-minjo-web-dev` | Yes, safe. Its URL changes the same way, so `setup-web-signin.ps1` updates the redirect URI. |

Region: East US 2.

## References

- [Hosted agents](https://learn.microsoft.com/en-us/azure/foundry/agents/concepts/hosted-agents)
- [Deploy a hosted agent](https://learn.microsoft.com/en-us/azure/foundry/agents/how-to/deploy-hosted-agent)
- [Model region availability](https://learn.microsoft.com/en-us/azure/foundry/foundry-models/concepts/models-sold-directly-by-azure-region-availability)
- [Chainlit](https://docs.chainlit.io)
- [Model Context Protocol Python SDK](https://github.com/modelcontextprotocol/python-sdk)
