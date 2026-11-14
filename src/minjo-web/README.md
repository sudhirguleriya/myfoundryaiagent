# Minjo web chat (Chainlit)

A web chat page for Minjo, built with [Chainlit](https://docs.chainlit.io). It's only a client: each message goes to Minjo's Responses endpoint in Foundry, and the reply streams back. Tool calls (`resolve_case`, `get_payment_status`, …) appear as collapsible steps above the answer.

It's a separate azd project, deployed to Azure Container Apps in its own resource group.

```
Browser ──"Sign in with Microsoft"──► Chainlit app (Container App)
                                        │ managed identity → Entra token (never sent to the browser)
                                        ▼
                             Minjo hosted agent (Foundry Responses endpoint)
                                        │
                                        ▼
                             Evidence MCP server (Container App)
```

## Files

| File | Purpose |
|---|---|
| `app.py` | The chat logic: streams Minjo's reply, shows tool calls as steps, chains turns with `previous_response_id` |
| `chainlit.md` | Welcome text in the readme panel |
| `.chainlit/config.toml` | UI settings: name, layout, tool-call display. Cross-origin access and file upload are turned off. |
| `Dockerfile` | The container image |
| `azure.yaml`, `infra/` | azd project and Bicep for the Azure resources |

## How a message flows

1. `on_message` immediately shows a status line, "⏳ Minjo is thinking…".
2. It sends the text to `client.responses.create(..., stream=True)`, passing the previous reply's ID so Minjo keeps the conversation.
3. For each streamed event:

   | Event | What the page shows |
   |---|---|
   | `function_call` item added | A new tool step with a spinner. The status changes to "⏳ Running `<tool>`…". |
   | `function_call` item done | The tool's arguments in the step |
   | `function_call_output` item done | The step's spinner stops, and the status changes to "⏳ Writing the reply…". The result is shown only if `SHOW_TOOL_OUTPUT=true`. |
   | `response.output_text.delta` | The status line is removed, and the reply streams in below the steps |
   | `response.completed` | Its ID is saved for the next turn |
   | `response.failed` or `error` with `content_filter` | "Minjo's reply was blocked by the content safety policy" |

4. HTTP errors are shown as a short message. A half-streamed reply that's then blocked is removed.

Tool results are hidden by default because Foundry's output guardrail checks Minjo's reply, but not tool results in the stream. Showing raw results would bypass the PII filters.

## Authentication

| Hop | How it's secured |
|---|---|
| Browser → web app | Chainlit's Microsoft Entra sign-in, single tenant: only accounts in your directory can sign in. The app refuses to start in Azure without it (`REQUIRE_AUTH=true`). |
| Web app → Minjo | The app's managed identity gets a token for `https://ai.azure.com/.default`. It has the **Foundry User** role on the Foundry account. |
| Minjo → MCP server | API key, as before |

## Azure resources (resource group `rg-minjo-web-dev`)

| Resource | Purpose |
|---|---|
| Container Registry (Basic) | Stores the image; azd builds it there (`remoteBuild`) |
| User-assigned managed identity | Pulls the image (AcrPull) and calls Minjo (Foundry User on the Foundry account) |
| Log Analytics workspace | Container logs |
| Container Apps environment + Container App | Runs Chainlit. 0.5 CPU, 1 GiB, 0–1 replicas, sticky sessions |
| Entra app registration "Minjo web chat (minjo-web-dev)" | The sign-in. Delegated `User.Read` only. Its client secret is a Container Apps secret and expires after 6 months. |

## Run it locally

```powershell
# Terminal 1: the agent
cd src\agent-framework-agent-basic-responses
azd ai agent run

# Terminal 2: the web chat
cd src\minjo-web
uv sync
$env:MINJO_AGENT_URL = "http://localhost:8088"
.venv\Scripts\chainlit.exe run app.py --port 8001
```

Open http://localhost:8001. Sign-in is off locally. To debug, use the **5. Web chat** configuration in VS Code.

To use the deployed Minjo from your machine instead, set `MINJO_AGENT_URL` to the agent's `.../endpoint/protocols/openai` URL (see `azd env get-value MINJO_AGENT_URL`). Your own `azd auth login` / Azure sign-in is used for the token.

## Deploy

Deploy the MCP server and the agent first. The full order is in [IMPLEMENTATION.md](../../IMPLEMENTATION.md#redeploy-from-scratch). Then:

```powershell
cd src\minjo-web
azd env set MINJO_AGENT_URL <agent .../endpoint/protocols/openai URL>
azd env set FOUNDRY_ACCOUNT_NAME <Foundry account>
azd env set FOUNDRY_RESOURCE_GROUP <its resource group>
azd env set SERVICE_WEB_RESOURCE_EXISTS false   # only after the app was deleted
azd provision                                   # creates the web URL
..\..\scripts\setup-web-signin.ps1              # app registration, redirect URI, client secret
azd up                                          # applies sign-in, deploys the app
```

| azd env value | Set by |
|---|---|
| `MINJO_AGENT_URL`, `FOUNDRY_ACCOUNT_NAME`, `FOUNDRY_RESOURCE_GROUP` | You, from the agent project |
| `CHAINLIT_AUTH_SECRET` | You, once: a random value that signs sign-in tokens |
| `OAUTH_AZURE_AD_CLIENT_ID`, `OAUTH_AZURE_AD_CLIENT_SECRET` | `setup-web-signin.ps1` |
| `WEB_URL`, `WEB_REDIRECT_URI`, `AZURE_CONTAINER_REGISTRY_ENDPOINT` | `azd provision` (Bicep outputs) |

After changing `app.py` only, `azd deploy` is enough.

**Permissions:** `azd provision` assigns the Foundry User role on the Foundry account, in a different resource group, so it needs Owner (or User Access Administrator) rights there.

## Things to know

- **Cold starts:** `minReplicas: 0` means the first visit after a quiet period waits for the container to start. Set `minReplicas: 1` in `infra/resources.bicep` to avoid it, at the cost of paying for one replica all the time.
- **One replica:** Chainlit keeps each chat in memory, so `maxReplicas` is 1. To scale out, keep sticky sessions on and add a Chainlit data layer.
- **No saved chat history:** chats are lost when the browser tab closes. Chainlit can save history with a data layer, such as a database, if you need it.
- **Secret expiry:** the sign-in secret expires after 6 months. Add a new one to the app registration, `azd env set OAUTH_AZURE_AD_CLIENT_SECRET ...`, then `azd provision`.
