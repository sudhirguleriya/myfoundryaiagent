# Application Insights Integration for the Minjo Foundry Agent

Nov 2, 2026

> **Status (2026-11-07):** this records a setup we built and later deleted. Application Insights isn't part of the current deployment, and the resource names below no longer exist. To add it again after a redeploy, repeat the steps here against the new Foundry account and project. See [IMPLEMENTATION.md](IMPLEMENTATION.md) for the current architecture.

## Summary

The Minjo agent now sends its traces, logs and errors to Application Insights, using 6 new items and no changes to the agent's code.

The agent is the sample `agent-framework-agent-basic-responses`, running as a hosted agent in Foundry. Its Python code already includes OpenTelemetry through the Foundry hosting library. It only needed somewhere to send the data.

Connecting Application Insights to the Foundry project provided that destination. Foundry then gives each new agent session the connection details, and the agent starts exporting at start-up. We confirmed this in the session logs, which changed from `appinsights_configured=False` to `appinsights_configured=True`.

## Architecture

The project connection links the two sides: Foundry on top holds the agent, and Application Insights below stores what the agent reports.

```mermaid
flowchart TD
    subgraph foundry["Microsoft Foundry account: cog-z4spyirmrh6jg"]
        project["<b>Foundry project</b><br/>myfoundryaiagent-dev<br/>Holds the Application Insights connection<br/>Passes the connection string to containers"]
        agent["<b>Hosted agent: Minjo</b><br/>main.py logs each request<br/>Runtime exports requests, traces and errors<br/>Runs in its own session container"]
        project -- "connection string" --> agent
    end

    appi["<b>Application Insights</b><br/>appi-myfoundryaiagent-dev<br/>Receives telemetry from the agent<br/>Provides search and query views"]
    stream["<b>Session log stream</b><br/>Live console output<br/>Agent Playground<br/>azd ai agent monitor"]
    workspace["<b>Log Analytics workspace</b><br/>log-myfoundryaiagent-dev<br/>Stores the data for 30 days"]
    read["<b>Where you read it</b><br/>Foundry Traces tab<br/>Application Insights Logs"]

    project -- "connection and read roles" --> appi
    agent -- "telemetry, in batches" --> appi
    agent -- "console logs" --> stream
    appi -- "stores data" --> workspace
    workspace -- "queries" --> read
```

The agent sends data along two paths. Console output goes to the live session log stream, and telemetry goes to Application Insights for storage and search.

## Components

We created 2 Azure resources that hold and present the data, and 4 configuration items that link them to Foundry. All of them sit in the resource group `rg-myfoundryaiagent-dev-605b545c`, in East US 2.

| # | Component | Name | Role | How it integrates |
| --- | --- | --- | --- | --- |
| 1 | Log Analytics workspace | `log-myfoundryaiagent-dev` | Stores the telemetry, with 30-day retention | Application Insights is linked to it, so all its data is kept here |
| 2 | Application Insights | `appi-myfoundryaiagent-dev` | Receives telemetry and provides the search and query views | Accepts data from the agent and writes it to the workspace |
| 3 | Foundry account connection | `cog-z4spyirmrh6jg-appinsights` | Links the AI account to Application Insights | Stores the connection string as a key and is shared across the account |
| 4 | Foundry project connection | `appi-myfoundryaiagent-dev` | Links the project to Application Insights | Turns on project monitoring, so Foundry passes the connection string to agent containers |
| 5 | Role assignment | Log Analytics Reader | Lets the project read telemetry | Granted to the project's managed identity on Application Insights |
| 6 | Role assignment | Privileged Monitoring Data Reader | Lets the project read GenAI content | Granted to the project's managed identity on Application Insights |

We did not create an Application Insights setting on the agent itself. `APPLICATIONINSIGHTS_CONNECTION_STRING` is reserved by Foundry, so it can't be set in the agent's configuration. Foundry controls it through project monitoring.

The 6 items follow the pattern in Microsoft's [Application Insights connection template](https://github.com/microsoft-foundry/foundry-samples/blob/main/infrastructure/infrastructure-setup-bicep/01-connections/connection-application-insights.bicep). We created them with Azure REST API calls because the Azure CLI isn't installed on this machine.

## Logging workflow

The logging workflow turns each user message into one traceable record, so you can see what happened, how long it took and where it failed.

### What happens to one message

The steps below happen for every message. The example timings come from a real request with Trace ID `df7669390f7a31370214860b0817cdbc`.

1. **Message arrives.** Foundry routes it to the agent container, and the agent server logs `Inbound POST /responses started`.
2. **Tracking starts.** The runtime records a request called `invoke_agent` and gives it an ID. Every related record carries that ID as `operation_Id`.
3. **Agent signs in and loads history.** These calls appear as dependencies, such as `GET /msi/token` and `GET .../storage/history/item_ids`.
4. **Your code logs the start.** The `log_requests` middleware in `main.py` writes `Request started: 1 message(s)`.
5. **The model answers.** The call appears as `chat gpt-5.4-mini-2026-03-17`.
6. **Your code logs the finish.** The middleware writes `Request finished in 1.88s`.
7. **The reply is saved.** The agent writes it to Foundry storage, and the request ends. Its total time was about 3 seconds.
8. **Telemetry is exported.** The runtime sends records to Application Insights in batches, and the data is stored in the workspace.

### What each type of record tells you

| Record type | Application Insights table | What it answers | Example |
| --- | --- | --- | --- |
| Request | `requests` | How long did the whole message take? | `invoke_agent` |
| Dependency | `dependencies` | Which outside call was slow or failed? | Model, sign-in and storage calls |
| Trace | `traces` | What did the code and platform report? | `Request finished in 1.88s` |
| Exception | `exceptions` | What error occurred? | Error type and message |

### Two places to read logs

The session log stream and Application Insights do different jobs, and you need both.

|  | Session log stream | Application Insights |
| --- | --- | --- |
| Best for | Watching one session live | Searching across all sessions |
| Where | Agent Playground or `azd ai agent monitor --follow` | Foundry Traces tab or Application Insights Logs |
| Delay | Live | About 2–3 minutes in our test |
| Contains | Console output from one container | Requests, dependencies, traces and exceptions |
| History | Current session, up to 300 trailing lines per fetch in the CLI | 30-day workspace retention |

## Using it

In the Azure portal, open `appi-myfoundryaiagent-dev` and select **Logs** to run these queries. The agent's **Traces** tab in Foundry is the documented portal view, but our testing used these queries, not that tab.

To find failures from the last 24 hours:

```kusto
union requests, dependencies, exceptions
| where timestamp > ago(24h)
| where itemType == "exception" or tostring(success) == "False"
| project timestamp, itemType, name, type, outerMessage, operation_Id
| order by timestamp desc
```

To follow one request from start to finish, use the Trace ID that `azd ai agent invoke` prints:

```kusto
union requests, dependencies, traces, exceptions
| where operation_Id == "<trace-id>"
| order by timestamp asc
```

## Limits and operating notes

The integration works, but real agent failures are untested and message text is being stored.

- **Failure capture:** start-up errors reached the `exceptions` table, but we have not forced a failed message. An error partway through a streamed reply may not produce a `Request failed` log, although the trace should record it.
- **Known start-up exceptions:** a missing optional `agents` module and an Azure metadata check are recorded for new sessions. Neither stopped a message from working.
- **Privacy:** our test message text appeared in the telemetry. Avoid personal data while testing, and restrict access to these resources.
- **Cost:** retention is 30 days and no daily cap is set. Billing follows the Application Insights and Log Analytics configuration, and we have not priced it.
- **Rebuilds:** these items aren't in `azure.yaml`. `azd down` removes them with the resource group, but `azd provision` won't recreate them, so reconnect through **Traces > Connect**.
- **Open warning:** logs show `GenAI tracing is not enabled`, with an experimental setting to change it. Model calls are already traced, so we left it off.

## Sources

- [Export hosted agent telemetry](https://learn.microsoft.com/en-us/azure/foundry/agents/how-to/configure-hosted-agent-telemetry)
- [Set up tracing for AI agents](https://learn.microsoft.com/en-us/azure/foundry/observability/how-to/trace-agent-setup)
- [Application Insights connection template](https://github.com/microsoft-foundry/foundry-samples/blob/main/infrastructure/infrastructure-setup-bicep/01-connections/connection-application-insights.bicep)
