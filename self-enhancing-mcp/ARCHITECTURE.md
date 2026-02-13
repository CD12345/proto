# Self-Enhancing MCP Server — Architecture & Feasibility Plan

## 1. Vision

A **self-evolving MCP platform** where an AI agent (Claude Code) can:
1. Discover what capabilities currently exist
2. Inspect each capability in detail
3. Research a brand-new capability (producing a plan)
4. Implement a researched capability as a new live Azure worker

Each capability is a standalone MCP server running as its own Azure Function.
A **Master MCP Server** (Azure Container App) acts as the gateway, routing
tool calls to workers and orchestrating the self-enhancement loop.

---

## 2. System Architecture

```
┌─────────────────────────────────────────────────────────────┐
│                     Claude Code (Client)                     │
│              Connects via Streamable HTTP / SSE               │
└──────────────────────────┬──────────────────────────────────┘
                           │
                           ▼
┌─────────────────────────────────────────────────────────────┐
│                   MASTER MCP SERVER                          │
│              (Azure Container App — Node.js)                 │
│                                                              │
│  Built-in Tools:                                             │
│  ┌─────────────────────────────────────────────────────────┐ │
│  │ list_capabilities      — Discover all registered workers│ │
│  │ get_capability_details — Deep-dive on one capability    │ │
│  │ research_capability    — AI-driven research + plan      │ │
│  │ implement_capability   — AI-driven code + deploy        │ │
│  │ get_session            — View session state & progress  │ │
│  │ list_sessions          — All sessions & token spend     │ │
│  │ invoke_capability      — Proxy a call to any worker     │ │
│  └─────────────────────────────────────────────────────────┘ │
│                                                              │
│  Internal Components:                                        │
│  ┌──────────────┐ ┌──────────────┐ ┌───────────────────────┐ │
│  │   Registry   │ │  Session Mgr │ │  Deployer (Azure SDK) │ │
│  │ (Table Store)│ │ (Table Store)│ │  + Claude API Client  │ │
│  └──────┬───────┘ └──────┬───────┘ └───────────┬───────────┘ │
└─────────┼────────────────┼─────────────────────┼────────────┘
          │                │                     │
          ▼                ▼                     ▼
┌──────────────────────────────────────────────────────────────┐
│                    AZURE INFRASTRUCTURE                       │
│                                                               │
│  ┌─────────────────────────────────────────────────────────┐  │
│  │              Azure Table Storage                         │  │
│  │  ┌─────────────┐  ┌─────────────┐  ┌─────────────────┐  │  │
│  │  │ Capabilities│  │  Sessions   │  │  Research Plans  │  │  │
│  │  │  Registry   │  │  & Progress │  │  & Token Logs   │  │  │
│  │  └─────────────┘  └─────────────┘  └─────────────────┘  │  │
│  └─────────────────────────────────────────────────────────┘  │
│                                                               │
│  ┌─────────────────────────────────────────────────────────┐  │
│  │           Azure Blob Storage                             │  │
│  │  ┌───────────────────┐  ┌─────────────────────────────┐  │  │
│  │  │ Generated Source  │  │  Deployment Artifacts (zips) │  │  │
│  │  │ Code per Worker   │  │                             │  │  │
│  │  └───────────────────┘  └─────────────────────────────┘  │  │
│  └─────────────────────────────────────────────────────────┘  │
│                                                               │
│  ┌─ Worker Function Apps (one per capability) ─────────────┐  │
│  │                                                          │  │
│  │  ┌────────────┐  ┌────────────┐  ┌────────────┐         │  │
│  │  │ web-search │  │ calculator │  │ (future)   │  ...    │  │
│  │  │  Worker    │  │  Worker    │  │  Worker    │         │  │
│  │  │  (Az Func) │  │  (Az Func) │  │  (Az Func) │         │  │
│  │  └────────────┘  └────────────┘  └────────────┘         │  │
│  │                                                          │  │
│  │  Each worker:                                            │  │
│  │  - Is a standalone Azure Function (HTTP trigger)         │  │
│  │  - Exposes a standard JSON-RPC interface                 │  │
│  │  - Has its own package.json & dependencies               │  │
│  │  - Scales to zero independently                          │  │
│  │  - Registers itself in Table Storage on deploy           │  │
│  └──────────────────────────────────────────────────────────┘  │
└───────────────────────────────────────────────────────────────┘
```

---

## 3. The Seven MCP Tools (Master Server)

### 3.1 `list_capabilities`
```
Input:  (none)
Output: [{ id, name, description, status, endpoint, lastHealthCheck }]
```
- Reads the Capabilities table from Azure Table Storage
- Optionally pings each worker's `/health` endpoint
- Returns a summary of all registered capabilities

### 3.2 `get_capability_details`
```
Input:  { capability_id: string }
Output: { id, name, description, tools: [...], inputSchema, version,
          deployedAt, sourceCodeUrl, healthStatus, invocationCount }
```
- Fetches the worker's MCP tool manifest by calling its `/mcp` endpoint
- Combines with registry metadata (deploy time, invocation count from logs)
- Returns full tool schemas so the caller knows exactly what the worker can do

### 3.3 `research_capability`
```
Input:  { description: string, session_id?: string }
Output: { session_id, status: "researched", plan: { ... }, estimated_tokens }
```
- Creates a new session (or appends to existing one)
- Calls Claude API with a system prompt like:
  > "You are designing an MCP server tool. Given this description,
  >  produce: (1) tool name, (2) input/output schema, (3) dependencies
  >  needed, (4) implementation approach, (5) estimated complexity."
- Stores the research plan in Table Storage under the session
- Tracks tokens used in the Claude API call
- Does NOT implement anything — just produces a reviewable plan

### 3.4 `implement_capability`
```
Input:  { session_id: string, approve_plan?: boolean }
Output: { session_id, status: "implementing"|"deployed"|"failed",
          worker_endpoint, tokens_used }
```
- Reads the research plan from the session
- If `approve_plan` is false/missing, returns the plan for review
- If approved, calls Claude API with a code-generation prompt:
  > "Generate a complete Azure Function (Node.js/TypeScript) that
  >  implements this MCP tool. Include: index.ts, function.json,
  >  package.json, host.json. Follow this template: [template]"
- Writes generated code to Blob Storage
- Calls the Deployer to:
  1. Create a new Azure Function App (or add to existing one)
  2. Zip-deploy the generated code
  3. Wait for health check
  4. Register the new capability in Table Storage
- Updates session with status and token spend

### 3.5 `get_session`
```
Input:  { session_id: string }
Output: { session_id, capability_name, status, created_at, updated_at,
          steps: [{ phase, status, tokens_used, output_summary }],
          total_tokens_used, estimated_cost_usd }
```
- Returns full session state including each step (research, review, implement, deploy)
- Shows token usage per step and running total
- Shows estimated USD cost based on model pricing

### 3.6 `list_sessions`
```
Input:  { status_filter?: "active"|"completed"|"failed"|"all" }
Output: [{ session_id, capability_name, status, total_tokens, created_at }]
```
- Lists all enhancement sessions
- Filterable by status

### 3.7 `invoke_capability`
```
Input:  { capability_id: string, tool_name: string, arguments: object }
Output: { result: any }
```
- Proxies a tool call to a specific worker
- The master translates the call into an HTTP request to the worker's endpoint
- Returns the worker's response
- This is how the AI (or user) actually *uses* deployed capabilities

---

## 4. Worker Contract (Standard Interface)

Every worker Azure Function exposes two HTTP endpoints:

### `GET /health`
Returns `{ status: "ok", capability_id: "...", version: "..." }`

### `POST /invoke`
```json
// Request
{ "tool": "tool_name", "arguments": { ... } }

// Response
{ "result": { ... } }
```

### Worker Template (what gets generated)
```
worker-{capability-id}/
├── src/
│   └── index.ts          # Main handler with tool logic
├── function.json         # Azure Function binding (HTTP trigger)
├── host.json             # Azure Functions host config
├── package.json          # Dependencies
└── manifest.json         # MCP metadata (tools, schemas, description)
```

The `manifest.json` is the key file that the master reads to understand
what tools this worker provides and what their schemas are.

---

## 5. Session Lifecycle (The Self-Enhancement Loop)

```
 Step 1: DISCOVER          Step 2: RESEARCH           Step 3: REVIEW
┌──────────────────┐    ┌──────────────────────┐    ┌────────────────────┐
│ list_capabilities│───▶│ research_capability  │───▶│ get_session        │
│                  │    │ "I need a tool that  │    │ (read the plan,    │
│ "What can I do?" │    │  can fetch weather"  │    │  check token cost) │
└──────────────────┘    └──────────────────────┘    └─────────┬──────────┘
                                                              │
                                                   approve?   │
                                                   ┌──────────┴──────────┐
                                                   │                     │
                                                   ▼                     ▼
                                            ┌─────────────┐    ┌────────────────┐
 Step 4: IMPLEMENT                          │ implement_   │    │ Re-research or │
┌──────────────────────────────────────────▶│ capability   │    │ abandon        │
│ Claude generates code, master deploys     │ (approved)   │    └────────────────┘
│ to Azure, registers in Table Storage      └──────┬──────┘
└───────────────────────────────────────────────────┘
                                                    │
                                                    ▼
                                            ┌──────────────┐
 Step 5: VERIFY                             │ New worker   │
┌──────────────────────────────────────────▶│ is live!     │
│ list_capabilities now shows new tool      │ invoke_cap.. │
│ invoke_capability to test it              └──────────────┘
```

---

## 6. Azure Resources Required

| Resource | Purpose | SKU / Tier | Est. Monthly Cost |
|----------|---------|------------|-------------------|
| **Container App** | Master MCP server | Consumption (scale-to-zero) | ~$0-5/mo idle, ~$0.000012/vCPU-s active |
| **Function App (Consumption)** | Per-worker hosting | Consumption plan | First 1M exec free, then $0.20/1M |
| **Storage Account** | Table Storage (registry, sessions) + Blob (code artifacts) | Standard LRS | ~$0.05/GB/mo + $0.00036/10K transactions |
| **Resource Group** | Logical container | N/A | Free |
| **Application Insights** (optional) | Monitoring/logging | Basic | Free tier covers 5GB/mo |

### Claude API Costs (the main expense)
| Model | Input (per 1M tokens) | Output (per 1M tokens) |
|-------|----------------------|----------------------|
| Sonnet 4.5 | $3.00 | $15.00 |
| Haiku 4.5 | $0.80 | $4.00 |
| Opus 4.6 | $15.00 | $75.00 |

**Recommendation**: Use Sonnet for research, Haiku for simple code gen,
and let the user choose when to spend on Opus for complex implementations.

### Total estimated cost for light usage
- Azure infrastructure: **~$1-5/month** (mostly idle)
- Claude API: **$5-50/month** depending on how many capabilities you research/implement
- The system is extremely cheap when idle (everything scales to zero)

---

## 7. Technology Choices

| Component | Choice | Why |
|-----------|--------|-----|
| Master server runtime | **Node.js / TypeScript** | Best MCP SDK support, same language as workers |
| Master hosting | **Azure Container Apps** | Supports long-running HTTP + SSE, scale-to-zero |
| Worker hosting | **Azure Functions (Consumption)** | True pay-per-invocation, independent scaling |
| State store | **Azure Table Storage** | Dirt cheap, schemaless, perfect for registry/sessions |
| Code storage | **Azure Blob Storage** | Store generated source + deployment zips |
| AI backbone | **Anthropic Claude API** | Research + code generation |
| Deployment | **Azure SDK for JS (`@azure/arm-appservice`)** | Programmatic Function App creation + zip deploy |
| MCP protocol | **`@modelcontextprotocol/sdk`** | Official MCP TypeScript SDK |
| IaC (initial setup) | **Azure CLI (`az`) scripts** | Simple bootstrap, no Terraform overhead |

---

## 8. Feasibility Assessment

### Fully Feasible (straightforward)
- **Master MCP server on Container Apps** — well-supported, SSE works
- **Worker Functions with HTTP triggers** — standard pattern
- **Registry in Table Storage** — simple key-value, perfect fit
- **Session tracking + token counting** — Claude API returns usage in every response
- **Claude API for research/planning** — just prompt engineering
- **Capability discovery** — read from registry + call worker manifests

### Feasible but Requires Care
- **Auto-deploying generated Azure Functions** — this works via the Azure SDK's
  `WebSiteManagementClient.webApps.createOrUpdate()` + zip deploy. The tricky part
  is handling:
  - Generating correct `function.json` bindings
  - Installing npm dependencies before zipping
  - Waiting for cold start before health check
  - **Mitigation**: Use a rigid worker template so generated code only fills in
    the tool logic, not the boilerplate

- **Code generation quality** — AI-generated code may have bugs
  - **Mitigation**: The review step (`get_session`) lets the human inspect the plan
    before deploying. Could add a "test in sandbox" step later.

- **Security** — the master has powerful Azure credentials (can create resources)
  - **Mitigation**: Use Managed Identity with scoped RBAC (only Function App
    contributor on one resource group). Workers get no special permissions by default.
  - Generated code runs in Azure Functions sandbox (no outbound network by default
    unless you configure it).

### Stretch Goals (possible but add complexity)
- **Worker-to-worker communication** — let capabilities call each other
- **Auto-testing** — master generates tests, runs them before deploying
- **Rollback** — version workers in blob storage, roll back on failure
- **Cost budgets** — hard cap on Claude API spend per session/month

---

## 9. Project Structure

```
self-enhancing-mcp/
├── ARCHITECTURE.md              # This document
├── package.json                 # Monorepo root (workspaces)
├── tsconfig.base.json           # Shared TypeScript config
│
├── master/                      # The Master MCP Server
│   ├── package.json
│   ├── Dockerfile               # For Azure Container App
│   ├── src/
│   │   ├── index.ts             # Entry point — MCP server setup
│   │   ├── tools/               # One file per MCP tool
│   │   │   ├── list-capabilities.ts
│   │   │   ├── get-capability-details.ts
│   │   │   ├── research-capability.ts
│   │   │   ├── implement-capability.ts
│   │   │   ├── get-session.ts
│   │   │   ├── list-sessions.ts
│   │   │   └── invoke-capability.ts
│   │   ├── services/
│   │   │   ├── registry.ts      # Azure Table Storage — capability registry
│   │   │   ├── sessions.ts      # Azure Table Storage — session management
│   │   │   ├── deployer.ts      # Azure SDK — create/deploy Function Apps
│   │   │   ├── claude-client.ts # Anthropic SDK — research & code gen
│   │   │   └── worker-client.ts # HTTP client to call workers
│   │   └── templates/
│   │       └── worker-template/ # Boilerplate files for generated workers
│   │           ├── host.json
│   │           ├── function.json.tmpl
│   │           └── package.json.tmpl
│   └── test/
│
├── workers/                     # Pre-built seed capabilities
│   ├── echo/                    # Simplest possible worker (for testing)
│   │   ├── src/index.ts
│   │   ├── manifest.json
│   │   ├── function.json
│   │   └── package.json
│   └── system-info/             # Reports system info (another seed)
│       └── ...
│
├── infra/                       # Infrastructure bootstrap scripts
│   ├── setup.sh                 # One-time: create resource group, storage, etc.
│   ├── deploy-master.sh         # Build & deploy master to Container App
│   └── deploy-worker.sh         # Deploy a worker to Azure Functions
│
└── shared/                      # Shared types and utilities
    ├── package.json
    └── src/
        ├── types.ts             # Capability, Session, Plan interfaces
        └── protocol.ts          # Worker invoke/health request/response types
```

---

## 10. Implementation Phases

### Phase 1: Foundation (MVP)
- [ ] Master MCP server with `list_capabilities` and `invoke_capability`
- [ ] Azure Table Storage registry
- [ ] Worker template + 2 seed workers (echo, system-info)
- [ ] Infrastructure bootstrap script
- [ ] Deploy master to Container App, workers to Functions
- **Result**: A working multi-worker MCP server you can connect Claude Code to

### Phase 2: Self-Enhancement
- [ ] `research_capability` tool (Claude API integration)
- [ ] `implement_capability` tool (code gen + Azure SDK deploy)
- [ ] Session management (`get_session`, `list_sessions`)
- [ ] Token tracking and cost estimation
- **Result**: The system can research and deploy new capabilities

### Phase 3: Polish
- [ ] Health checking and auto-deregistration of dead workers
- [ ] Worker versioning and rollback
- [ ] Plan review/approval workflow improvements
- [ ] Cost budgets and alerts
- [ ] Auto-generated tests before deploy
- **Result**: Production-ready self-enhancing platform

---

## 11. How to Connect Claude Code to This

Once deployed, add to your Claude Code MCP config (`~/.claude/mcp.json`):

```json
{
  "mcpServers": {
    "self-enhancing": {
      "type": "streamable-http",
      "url": "https://your-master-app.azurecontainerapps.io/mcp"
    }
  }
}
```

Then in Claude Code you can say:
- "List my capabilities" → calls `list_capabilities`
- "Research a web scraping tool" → calls `research_capability`
- "Show me the plan for session X" → calls `get_session`
- "Implement it" → calls `implement_capability`
- "Now use the web scraper to fetch ..." → calls `invoke_capability`

---

## 12. Key Risks & Mitigations

| Risk | Impact | Mitigation |
|------|--------|------------|
| Generated code has bugs | Worker crashes | Review step + health check before registering |
| Generated code is insecure | Security breach | Azure Functions sandbox + no network by default + RBAC |
| Claude API costs spiral | $$$ | Token tracking per session + configurable model choice + budget caps |
| Azure deploy fails | Capability not created | Retry logic + clear error in session status |
| Worker cold starts are slow | Bad UX | Azure Functions Premium plan (optional) or keep-warm pings |
| Master goes down | All capabilities unavailable | Container App auto-restart + health probes |

---

## 13. Verdict

**This is fully feasible.** The hardest part is the auto-deploy pipeline (Phase 2),
but Azure's SDK and zip-deploy make it tractable. The rest is standard MCP server
development + Claude API calls.

The architecture is designed so Phase 1 is useful on its own (a pluggable multi-worker
MCP server), and Phase 2 adds the self-enhancement magic on top.

Estimated implementation time for a working Phase 1+2: the core logic is roughly
~2,000 lines of TypeScript across master + shared + workers + infra scripts.
