# Implementation Guide: Foundry Hosted Agent

How to build, test and deploy this agent on Microsoft Foundry from a new Windows machine.
Run the steps in order. Every command is for PowerShell.

The agent is Microsoft's basic Agent Framework sample. It is a Python chat agent that uses the `gpt-5.4-mini` model and is deployed as code (ZIP upload), so Docker is not needed.

## Quick reference

If everything is already installed, this is the full sequence:

```powershell
azd auth login
azd ai agent init --template "https://github.com/microsoft-foundry/foundry-samples/blob/main/samples/python/hosted-agents/agent-framework/responses/01-basic/azure.yaml" --deploy-mode code --src .
azd env set AZURE_SUBSCRIPTION_ID <subscription-id>
azd env set AZURE_LOCATION eastus2
azd provision --preview
azd provision
azd ai agent run                          # Terminal 1: leave running
azd ai agent invoke --local "Hi"          # Terminal 2
# Stop the local agent with Ctrl+C, then delete .venv (see step 8)
azd deploy
azd ai agent invoke agent-framework-agent-basic-responses "Hi"
azd ai agent show agent-framework-agent-basic-responses
```

## Prerequisites

### Azure account

- An Azure account with an **Enabled** subscription.
- **Owner** or **Contributor** access on that subscription.
- Quota for `gpt-5.4-mini` (GlobalStandard) in your region. The sample needs 10 and our limit was 1000.

To check the subscription and role, go to the Azure portal, open **Subscriptions**, choose your subscription, then open **Access control (IAM)** > **View my access**.

### Tools

| Tool | Version we used | Required for | Install |
|---|---|---|---|
| Azure Developer CLI (`azd`) | 1.37.2 | All steps | `winget install --id Microsoft.Azd --exact` |
| `azure.ai.agents` azd extension | 1.0.0-beta.23 | `azd ai agent` commands | `azd extension install azure.ai.agents` |
| Python | 3.13.17 | `azd provision`, including `--preview`, and running locally | `winget install --id Python.Python.3.13 --exact --scope user` |
| uv | 0.13.6 | Running the agent locally | `winget install --id astral-sh.uv --exact` |
| Git | Already installed | `azd ai agent init` creates a Git repository | `winget install --id Git.Git --exact` |

The `azure.ai.agents` extension also installed these dependencies:

- `azure.ai.inspector`
- `azure.ai.projects`
- `azure.ai.connections`
- `azure.ai.toolboxes`

**Not required:** Docker and the Azure CLI (`az`). Neither was installed when we completed this deployment.

**Optional:** Agent Inspector in VS Code gives you a chat window for testing the local agent.

## Steps

### 1. Install the tools

Run the install commands from the table above, then close and reopen VS Code completely. A new terminal tab is not enough, because it inherits the old PATH.

Confirm that everything is available:

```powershell
azd version
python --version
uv --version
git --version
```

### 2. Sign in to Azure

```powershell
azd auth login
azd auth login --check-status
```

The second command should print `Logged in to Azure as <your account>`.

Use `azd auth login --use-device-code` if no browser page opens.

### 3. Create the project

Run this in an empty folder:

```powershell
azd ai agent init --template "https://github.com/microsoft-foundry/foundry-samples/blob/main/samples/python/hosted-agents/agent-framework/responses/01-basic/azure.yaml" --deploy-mode code --src .
```

| Part | Meaning |
|---|---|
| `azd ai agent init` | Sets up a new Foundry agent project |
| `--template` | The sample's `azure.yaml` to start from |
| `--deploy-mode code` | Uploads the code as a ZIP file, with no Docker image |
| `--src .` | Puts the project in the current folder |

This step only creates local files and costs nothing. The azd environment is named after the folder, for example `myfoundryaiagent-dev`.

### 4. Set the subscription and region

Find your subscription ID in the Azure portal under **Subscriptions**, then run:

```powershell
azd env set AZURE_SUBSCRIPTION_ID <subscription-id>
azd env set AZURE_LOCATION eastus2
```

We chose East US 2 because Microsoft lists it for hosted agents and our subscription offered `gpt-5.4-mini` there. Central India did not offer this model version when we checked. Region and model availability change, so check the current lists if you use a different region.

### 5. Preview the Azure changes

```powershell
azd provision --preview
```

This creates nothing. You should see four resources to be created:

- Resource group
- Azure AI Services account
- `gpt-5.4-mini` model deployment
- Foundry project

### 6. Create the Azure resources

**Azure charges can start from this step.**

```powershell
azd provision
```

Choose these options when prompted:

| Prompt | Answer |
|---|---|
| AI model | `gpt-5.4-mini` |
| Version | `2026-03-17` (default) |
| SKU | `GlobalStandard` |

This took about 2 minutes.

### 7. Test on your PC

In the first terminal:

```powershell
azd ai agent run
```

Wait for `Running on http://0.0.0.0:8088`, and leave this terminal open.

In a second terminal:

```powershell
azd ai agent invoke --local "Hi"
```

You should get a reply from the agent, such as `Hi! How can I help?`. This call uses your Azure model, so it is billed. Our first local reply took about 23 seconds.

Press `Ctrl+C` in the first terminal when you finish.

To use Agent Inspector, start `azd ai agent run` first, then press the refresh button in Inspector.

### 8. Delete the local virtual environment

`azd ai agent run` creates a Windows-only `.venv` in the agent folder, and no ignore file in the sample excludes it. We deleted it before deploying as a precaution so it could not be uploaded. It rebuilds on the next local run.

```powershell
Remove-Item -Recurse -Force ".\src\agent-framework-agent-basic-responses\.venv"
```

### 9. Deploy to Foundry

```powershell
azd deploy
```

This took about 2 minutes. When it finishes, it prints the Agent playground link and the agent's endpoint.

### 10. Test the live agent

```powershell
azd ai agent invoke agent-framework-agent-basic-responses "Hi"
azd ai agent show agent-framework-agent-basic-responses
```

The first command should return a reply from the agent. The second should show `Status: active`. A call after the agent has been idle can be slower: ours took about 11 seconds.

You can also chat with the agent in the browser using the Agent playground link from step 9.

## Making changes

To change how the agent behaves, edit `instructions` in `src/agent-framework-agent-basic-responses/main.py`.

1. Test the change with step 7.
2. Delete `.venv` as in step 8.
3. Run `azd deploy`. This publishes a new agent version.

Run `azd provision` again only if the Azure resources in `azure.yaml` change.

## Removing everything

The resources stay in your subscription until you delete them. When you finish, run:

```powershell
azd down
```

**This permanently deletes the resources this project created, including the agent.** Your local files are kept.

## Troubleshooting

| What you see | Cause | Fix |
|---|---|---|
| `azd : The term 'azd' is not recognized` | The terminal was opened before `azd` was installed | Restart VS Code completely, or run the PATH refresh below |
| `Python was not found` from `azd provision` | Only the Windows Store placeholder is installed | Install Python 3.13, then restart VS Code |
| `Missing Azure environment values: AZURE_SUBSCRIPTION_ID, AZURE_LOCATION` | `azd` ran without prompts and skipped these questions | Follow step 4 |
| Agent Inspector shows "Connected" but the local agent is not running | The badge may be out of date | Run `azd ai agent run`, then refresh Inspector |
| `404` for `GET /` in the local agent log | That address has no page | Ignore it, because the agent itself is fine |
| `AZURE_CONTAINER_REGISTRY_ENDPOINT not set` during `azd deploy` | The container registry check was skipped | Ignore it for code deploys, because our deployment still succeeded |

To refresh PATH in the current terminal:

```powershell
$env:Path = [Environment]::GetEnvironmentVariable('Path','Machine') + ';' + [Environment]::GetEnvironmentVariable('Path','User')
```

## This deployment

| Item | Value |
|---|---|
| azd environment | `myfoundryaiagent-dev` |
| Subscription | Azure subscription 1 |
| Region | East US 2 |
| Resource group | `rg-myfoundryaiagent-dev-17e8c0fd` |
| Azure AI Services account | `cog-4rtmsmfobl2rk` |
| Foundry project | `myfoundryaiagent-dev` |
| Model deployment | `gpt-5.4-mini` |
| Agent | `agent-framework-agent-basic-responses`, version 1 |

The `azd` extensions are in beta, so commands and prompts may change. Run `azd ai agent init --help` if a command here no longer works.

## References

- [Hosted agents](https://learn.microsoft.com/en-us/azure/foundry/agents/concepts/hosted-agents)
- [Quotas and supported regions](https://learn.microsoft.com/en-us/azure/foundry/agents/concepts/limits-quotas-regions)
- [Model region availability](https://learn.microsoft.com/en-us/azure/foundry/foundry-models/concepts/models-sold-directly-by-azure-region-availability)
- [Sample source](https://github.com/microsoft-foundry/foundry-samples/tree/main/samples/python/hosted-agents/agent-framework/responses/01-basic)
