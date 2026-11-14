# Case evidence MCP server

The MCP server that gives the case resolution agent (Minjo) its evidence tools. It's a separate azd project, deployed to **Azure Container Apps** in its own resource group, so it can be deployed, scaled and torn down independently of the agent.

```
src/
├── agent-framework-agent-basic-responses/   Minjo: Foundry hosted agent (root azure.yaml)
└── case-evidence-mcp/                       This project: Container App (its own azure.yaml)
    ├── server.py                            The MCP server and its 8 tools
    ├── pyproject.toml, uv.lock              Dependencies (mcp 1.x)
    ├── Dockerfile                           The container image
    ├── azure.yaml                           azd project: one containerapp service, built in ACR
    └── infra/                               Bicep for the Azure resources
```

## How the agent connects

```mermaid
flowchart LR
    agent["Minjo<br/>Foundry hosted agent"] -- "HTTPS POST /mcp<br/>x-api-key header" --> app["Container App<br/>server.py"]
    app -- "image pulled with<br/>managed identity" --- acr["Container Registry"]
    app -- "console logs" --> logs["Log Analytics"]
```

- The agent reads `CASE_MCP_URL` and `CASE_MCP_API_KEY`. Both are set in the root `azure.yaml` under `env:`.
- Without `CASE_MCP_URL`, the agent starts `server.py` locally over stdio instead, which is handy for debugging.
- The server runs stateless, so any replica can answer any request when the app scales out.

## Azure resources (resource group `rg-case-evidence-mcp-dev`)

| Resource | Purpose |
|---|---|
| Container Registry (Basic) | Stores the image. azd builds it there (`remoteBuild`), so Docker isn't needed locally. |
| User-assigned managed identity | Has AcrPull on the registry, so the app pulls the image without a password. |
| Log Analytics workspace | Container console and system logs. |
| Container Apps environment | The hosting environment for the app. |
| Container App | Runs the server. External HTTPS ingress to port 8000, 0.25 CPU, 0.5 GiB, 0 to 3 replicas. The API key is stored as a Container Apps secret. |

## Commands

First time:

```powershell
cd src\case-evidence-mcp
azd env new case-evidence-mcp-dev --subscription <subscription-id> --location eastus2
# Generate a random key and store it in the azd environment (it is not printed)
$b = New-Object byte[] 32; [Security.Cryptography.RandomNumberGenerator]::Create().GetBytes($b)
azd env set MCP_API_KEY ([Convert]::ToBase64String($b).TrimEnd('=').Replace('+','-').Replace('/','_'))
azd up
```

Then give the agent the URL and key, and redeploy it:

```powershell
$url = azd env get-value CASE_MCP_URL
$key = azd env get-value MCP_API_KEY
cd ..\..
azd env set CASE_MCP_URL $url
azd env set CASE_MCP_API_KEY $key
azd deploy
```

After changing `server.py`, run `azd deploy` from `src\case-evidence-mcp`. To delete everything in this project, run `azd down --purge` from the same folder.

**Redeploying after `azd down`:** the azd environment still says the container app exists, so reset that flag first. Otherwise the first provision looks for an image in an app that's gone:

```powershell
azd env set SERVICE_MCP_RESOURCE_EXISTS false
azd up
```

The order for all three projects is in [IMPLEMENTATION.md](../../IMPLEMENTATION.md#redeploy-from-scratch).

## Testing

```powershell
# Locally, with the key check on
cd src\case-evidence-mcp
uv sync
$env:MCP_API_KEY = "local-test-key"; .venv\Scripts\python.exe server.py --http

# In another terminal: run the cases against it
cd src\agent-framework-agent-basic-responses
$env:CASE_MCP_URL = "http://127.0.0.1:8000/mcp"; $env:CASE_MCP_API_KEY = "local-test-key"
.venv\Scripts\python.exe run_case_demo.py
```

A request without the right `x-api-key` header gets HTTP 401.

## Things to know

- **Cold starts.** `minReplicas: 0` keeps the cost near zero when idle, but the first request after a quiet period waits while a replica starts. Set `minReplicas: 1` in `infra/resources.bicep` to avoid this, at the cost of paying for one replica all the time.
- **Pin mcp below 2.** mcp 2.x renamed `FastMCP` and changed other APIs. Without the pin, a fresh lock picks up 2.x and the container fails to start.
- **The API key is visible to anyone who can read the agent's definition in Foundry**, because hosted agent environment variables are plain values. That's fine for development. For production, use Microsoft Entra authentication (Container Apps built-in auth, with the agent's managed identity) instead of a shared key.
