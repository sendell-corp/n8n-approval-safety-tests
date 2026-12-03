# n8n-approval-safety-tests

Two small, reproducible experiments for human-in-the-loop n8n workflows:

1. **Approval links vs. link scanners.** Can a mail security scanner or link-preview bot that
   opens the approve link (no human click) resume a paused execution?
2. **`versionId` as a "did someone change this workflow?" check.** Which actions change a
   workflow's `versionId`, and does an agent's own save change it too?

Everything runs locally: n8n + [Mailpit](https://mailpit.axllent.org/) (SMTP catcher), ports
bound to `127.0.0.1` only, throwaway owner account and API key created by the script.

## Run

Requirements: Docker with Compose, `curl`, `jq`. About 1 GB of free RAM.

```sh
docker compose up -d
./run-tests.sh
docker compose down -v      # when you are done
```

Use a different n8n version with `N8N_VERSION=x.y.z docker compose up -d`.
Each run writes `results/run-<timestamp>/` (`results.tsv`, `versionid.tsv`, `log.txt`).

## Test 1: approval links vs. scanners

Workflows in `workflows/`:

| File | What it is |
|---|---|
| `A1-send-and-wait-approval.json` | Email node, operation *Send and Wait for Response*, response type *Approval* |
| `A2-wait-webhook-get.json` | Email with `$execution.resumeUrl` + Wait node *On Webhook Call*, method GET |
| `B1-mitigated-post-only.json` | Email links to a confirm page; Wait node *On Webhook Call*, method **POST** |
| `B2-confirm-page.json` | Webhook (GET) + Respond to Webhook: renders a form, changes nothing |

For every probe the script starts a fresh paused execution, reads the email from Mailpit,
requests the link the way a scanner would (nobody clicks), then checks the execution status.

Probes: `HEAD`; `GET` with no User-Agent; `GET` with curl's default UA; `GET` with a crawler UA
(bingbot); `GET` with the Teams/Skype link-preview UA; `GET` with a normal desktop Chrome UA
(what a sandbox that "detonates" links in a real browser looks like). All GETs follow redirects.

A line is `PASS` when the execution is still `waiting` after a scanner probe, and when it is
resumed after the human POST. `FAIL` lines are the findings.

### Results of our run (n8n 3.4.3, Mailpit v1.34.1, 2026-12-03)

| Workflow | HEAD | GET no UA | GET curl UA | GET bot UA | GET Teams preview UA | GET browser UA |
|---|---|---|---|---|---|---|
| A1 Send and Wait (Approval) | waiting | waiting | waiting | waiting | waiting | **resumed, approved=true** |
| A2 Wait node, GET resume URL | waiting (404) | **resumed** | **resumed** | **resumed** | **resumed** | **resumed** |
| B confirm page link | waiting | waiting | waiting | waiting | waiting | waiting |
| B raw resume URL (POST-only Wait) | waiting (404) | – | – | – | – | waiting (404) |
| B human clicks the button (POST) | | | | | | **resumed, decision=approve** |

Raw output: `results/run-20261203T234715Z/`.

What this means:

- The built-in *Send and Wait* approval handler ignores requests whose User-Agent looks like a
  bot or is missing (n8n checks it with the `isbot` package plus a Microsoft preview-service
  rule). Any scanner that sends a normal browser User-Agent **does** approve.
- A Wait node resuming on GET has no such filter: any GET to the link resumes it.
- A GET-only confirm page in front of a POST-only resume URL was not resumed by any probe.

### The mitigation pattern, step by step

1. The approval email links to a **confirm page** (`B2`), not to the resume URL.
2. The confirm page (Webhook GET → Respond to Webhook) only renders an HTML form. A GET never
   changes state. It accepts only resume URLs that start with your own n8n base URL.
3. The form's buttons submit a **POST** to `$execution.resumeUrl` (it already carries n8n's
   `signature` query parameter in this version).
4. The Wait node is set to *On Webhook Call* with **HTTP Method = POST**, so a GET or HEAD to the
   resume URL returns 404 and the execution keeps waiting.
5. Read the decision from `$json.body.decision` after the Wait node.

Optional hardening we did not test here: require the approver to be logged in, add an
expiry (*Limit Wait Time*), and record who approved.

## Test 2: which actions change `versionId`

The script creates a small workflow through the public API and records `versionId` and
`activeVersionId` after each step. Results of our run (n8n 3.4.3):

| Step | `versionId` changed? | Notes |
|---|---|---|
| Create via public API | – | |
| GET | no | |
| PUT with an identical body | no | |
| PUT with a real node change (agent edit) | **yes** | |
| PUT that only renames the workflow | no | name is not part of the version |
| Activate (publish) | no | `activeVersionId` = current `versionId` |
| Production run | no | the execution stores `workflowVersionId` = the published version |
| PUT real change while active (default) | **yes** | **also re-published**: `activeVersionId` moved to the new version |
| PUT real change while active, `?publishIfActive=false` | **yes** | saved as a draft; `activeVersionId` unchanged |
| Production run after that draft edit | no | ran the published version, not the draft |
| Deactivate | no | |
| Editor endpoint `PATCH /rest/workflows/:id`, no change | no | |
| Editor endpoint, real change | **yes** | |
| Editor endpoint with a stale `versionId` in the body | **yes**, accepted | conflict detection in this version uses an `expectedChecksum`, not `versionId` |

What this means: an agent that saves a real change bumps `versionId` itself. If you use
`versionId` to detect "someone else changed this", capture it **at run start, before the agent
writes anything**, and store it with the approval record. Compare against what the execution
actually ran (`workflowVersionId`, or `activeVersionId` for the published version), because
on n8n 3.x the draft `versionId` and the published version can differ.

## Limits

- We did not test real Microsoft Defender for Office 365 Safe Links, Proofpoint, Mimecast or
  similar products; that needs real tenants. The probes only imitate their request shapes.
  Real scanners may use other User-Agents, run JavaScript, or submit forms; a POST-only design
  raises the bar but a scanner that submits forms would still be a risk.
- One n8n version (3.4.3), single instance, SQLite, no queue mode.
- The editor-endpoint calls are internal API and may change between versions.

Background reading: Microsoft's Safe Links documentation
(https://learn.microsoft.com/en-us/defender-office-365/safe-links-about) and n8n's Wait node
documentation (https://docs.n8n.io/integrations/builtin/core-nodes/n8n-nodes-base.wait/).

License: MIT.

by Sendell (sendell.co)
