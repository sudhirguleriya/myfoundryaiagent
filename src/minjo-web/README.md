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

1. `on_message` sends the text to `client.responses.create(..., stream=True)`, passing the previous reply's ID so Minjo keeps the conversation.
2. For each streamed event:
   - a `function_call` item → a new tool step showing the arguments
   - a `function_call_output` item → the tool's result, shown inside that step
   - `response.output_text.delta` → appended to the answer as it arrives
   - `response.completed` → its ID is saved for the next turn
3. Content-filter blocks (HTTP 400 `content_filter`) are shown as a polite message.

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

```powershell
cd src\minjo-web
azd up
```

The azd environment holds `MINJO_AGENT_URL`, `FOUNDRY_ACCOUNT_NAME`, `FOUNDRY_RESOURCE_GROUP`, `CHAINLIT_AUTH_SECRET` and the `OAUTH_AZURE_AD_*` sign-in values. The app registration's redirect URI must be `<WEB_URL>/auth/oauth/azure-ad/callback` (`azd env get-value WEB_REDIRECT_URI`).

## Things to know

- **Cold starts:** `minReplicas: 0` means the first visit after a quiet period waits for the container to start. Set `minReplicas: 1` in `infra/resources.bicep` to avoid it, at the cost of paying for one replica all the time.
- **One replica:** Chainlit keeps each chat in memory, so `maxReplicas` is 1. To scale out, keep sticky sessions on and add a Chainlit data layer.
- **No saved chat history:** chats are lost when the browser tab closes. Chainlit can save history with a data layer, such as a database, if you need it.
- **Secret expiry:** the sign-in secret expires after 6 months. Add a new one to the app registration, `azd env set OAUTH_AZURE_AD_CLIENT_SECRET ...`, then `azd provision`.
