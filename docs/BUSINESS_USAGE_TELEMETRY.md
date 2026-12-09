# DCP business usage telemetry and Usage Analytics

## Design

Use native Genie **Monitor**, **Weekly digest**, feedback/review and **Analyze Agent Usage** for adoption and conversation review. Extend these with durable, access-controlled records from two distinct sources:

1. **`system.access.audit`** for usage/activity events. These are not transcripts and HTTP success is not proof of a successful DCP estimate.
2. **Genie APIs** for available Chat messages and Agent-mode items. These are an **API-visible archive**, not a guaranteed complete record of every interaction.

This replaces the earlier, uncommitted custom pseudonymous metric collector. It does not add telemetry calls to the calculator or change the Genie prompt. Existing operational monitoring remains responsible for job/warehouse health, latency, availability and errors. Aggregate reporting views and a draft AI/BI Usage Analytics dashboard complement native monitoring. Calculator results, rather than HTTP or message status alone, determine observed estimate outcomes.

## Scheduled job

`resources/business_telemetry.job.yml` defines one paused, disabled-by-default job. An enablement condition gates two independent ingestion tasks:

- `materialize_activity`: SQL warehouse task running `sql/15_genie_activity.sql`.
- `archive_conversations`: notebook running `notebooks/11_business_usage_telemetry.py`, using the API adapter in `scripts/business_telemetry.py`.

A third task, `refresh_usage_analytics`, invokes the resource-managed `usage_analytics` job after both ingestion tasks succeed. That job runs notebook 12 to create aggregate views from `sql/16_genie_usage_views.sql`, then notebook 13 to validate and deploy the configured dashboard.

The audit task is independent of API availability, so API permission or pagination failures do not prevent activity ingestion. A failed branch still appears in Jobs operational monitoring. Each task's writes are idempotent, but the separate tables are not one atomic snapshot.

## Activity table

`<catalog>.<schema>.genie_activity` stores:

- `event_time`, `event_date`, `user_email`, `action_name`, `request_params`, `status_code`.
- `account_id`, `workspace_id`, `request_id`, `agent_id`, stable `audit_event_key`, and `retrieved_at`.

Filters match `service_name='aibiGenie'` and actions `genieStartConversationMessage`, `genieCreateConversationMessage`, `genieCreateAgenticResponse` and `createAgenticResponse`. The Agent-mode action variants and `space_id` parameter were observed in fevm audit metadata; they cover subsequent Agent turns as well as Chat activity. These are activity events, not deduplicated business estimate requests. The source is additionally scoped by **workspace ID and agent ID** because the audit system table can contain multiple workspaces in the region. Events missing the configured `request_params.space_id` are excluded; this is not a complete inventory of all Genie/Agent endpoint actions.

The scheduled SQL job re-reads the retained date window to incorporate late-arriving events and MERGEs by a SHA-256 key built from the selected source event fields, with canonical ordering for request-parameter map entries. No append-only retry duplicates. The hash is an event key, **not pseudonymization** of the stored email/parameters.

Daily activity can be summarized with:

```sql
SELECT event_date, count(DISTINCT user_email) AS active_users,
       count(*) AS conversation_message_activity_events,
       count_if(status_code >= 400) AS http_error_events
FROM <catalog>.<schema>.genie_activity
GROUP BY event_date ORDER BY event_date;
```

These count audited API activity, **not generated cost estimates**, and can include retries. Null identities are excluded from distinct counts; do not replace them with the collector's identity. Use native monitoring for adoption interpretation. Estimate-request and outcome metrics are projected separately from API-visible calculator evidence; HTTP 200 and message counts never prove an estimate succeeded.

## Conversation tables

| Table | Key | Purpose |
| --- | --- | --- |
| `genie_conversation_messages` | `(agent_id, conversation_id, message_id)` | Chat message API representation, including source content/attachments/feedback available to the caller |
| `genie_conversation_items` | `(agent_id, conversation_id, item_id)` | Agent-mode user/assistant messages, tool calls and other items returned by the API |
| `genie_archive_runs` | Collection run records | Last successful archive, row counts and `API_VISIBLE_ONLY` coverage label |

Item columns include the requested `agent_id`, `conversation_id`, `item_id`, `item_type`, `role`, `content_json`, `status`, and `retrieved_at`. `content_json` preserves the **whole returned item** to retain tool-call arguments and outputs as well as message content. It is restricted raw data, not a sanitized analytics projection. Additional columns are `source_time`, `source_time_basis`, and `first_seen_at`.

Messages and items remain separate because they can represent the **same user exchange**. Never union and count them as independent conversations/estimates. Item status is its own status; the endpoint's latest-conversation response status is not incorrectly stamped onto every item.

Pagination:

- Conversation/message lists follow `next_page_token` using `page_token`.
- Agent item lists request chronological `order=asc` and `limit=100`; when `has_more=true`, the next request passes the response's **`last_id` as `after`**.
- Repeated/missing cursors or a configured page bound raise an error before returning an archive batch. Repeated item IDs, such as repeated connector entries, are deduplicated by item ID and the latest observed version is retained.
- Collection re-reads retained conversations and updates existing records, including changed statuses and feedback, without resetting `first_seen_at`.

## Coverage limits

The documented Agent endpoint omits some content, including **raw MCP connector outputs and answers to prompts**. An absent item must not be interpreted as evidence that an interaction did not happen. Archived output is evidence availability, not a guarantee of calculator correctness or full observability. Access also depends on preview availability, permissions, sharing settings and source retention. A denied endpoint fails the archive branch; it is not silently interpreted as an empty conversation.

Source times are taken from item creation time or a linked Chat message. If unavailable, the collector conservatively uses conversation creation time and labels `CONVERSATION_CREATED_FALLBACK`. If no safe source time exists, the item is skipped. Consequently newer items with no timestamps/linkage in old conversations can be omitted; retrieval time is never used to extend old content indefinitely. Query archival counts are not a guaranteed complete transcript or population denominator.

The current collector does not propagate source deletions immediately. Archived rows remain until retention or an approved deletion request removes them. No synchronization of native conversation-sharing ACLs to per-row UC grants is implemented: restrict archival access to the designated monitoring custodians, and do not grant all agent managers access by default.

## Privacy, access and retention

This design **intentionally stores user emails, raw request parameters and API-visible conversation content** in the restricted monitoring destination, as requested. These may include sensitive workload facts, SQL, cost results and feedback. It is materially different from the discarded pseudonymous aggregate draft. Do not publish raw tables to stakeholders or enable collection until the destination and monitoring access meet the approved requirements.

No grants are added automatically. Use the user-selected schema, review inherited privileges, and restrict job run/output access. The run identity needs:

- SELECT on `system.access.audit`, plus applicable catalog/schema access.
- Genie conversation/Agent API access for the source agent.
- SQL warehouse access and CREATE TABLE/MODIFY on the restricted monitoring schema.

The default 90-day window is a configurable proposal, not a statement that retention has been approved. Logical DELETE uses source time for audit/transcript rows and completion time for collection-run records. Delta history, cloud backups and original Genie records have independent retention; configure approved Delta VACUUM/log/deleted-file retention separately. Native conversation deletions do not automatically erase the archive.

## Configuration

Set these DAB variables per environment:

| Variable | Meaning |
| --- | --- |
| `space_id` | Source Genie agent ID |
| `warehouse_id` | SQL warehouse for activity materialization |
| `telemetry_workspace_id` | Source workspace ID; required for audit scoping |
| `telemetry_catalog`, `telemetry_schema` | Existing restricted monitoring destination |
| `telemetry_retention_days` | Approved window, 1–365 days; proposal 90 |
| `telemetry_enabled` | Defaults `false`; set `true` only once destination/access/retention are configured |
| `telemetry_schedule_pause_status` | Defaults `PAUSED`; set `UNPAUSED` to enable the daily UTC schedule |

For fevm, both monitoring and reporting destinations are `fevm_catalog_naren.dcp_phase1_dab_validation`, as requested. The catalog has two principals with inherited ALL_PRIVILEGES/MANAGE; `account users` has USE_CATALOG only. No additional raw-data grants are created. Sharing an agent does not automatically grant access to its archive.

No HMAC secret is needed in this native archive design. The job creates its tables only when enabled; it never modifies calculator functions, rates or Genie instructions.

```sh
databricks bundle validate --strict -t fevm_validation --profile fevm-naren
# After configuration and deployment:
databricks bundle run business_telemetry -t fevm_validation --profile fevm-naren
```

## Business requirements and outcome semantics

| Requirement | Implementation |
| --- | --- |
| Unique users | `dcp_usage_adoption` counts distinct non-null audit user emails across the retained window; daily uniques are not summed. |
| Failed/incomplete requests | `dcp_estimate_usage_events` stores one record per observed user turn, categorical outcome/reason and recovered-error evidence. |
| Workload demand | Allowlisted processing workloads and SQL, DataSync, S3/KMS, recurring/one-time Model API patterns in `dcp_usage_workloads`. Multi-pattern request counts overlap. |
| Stakeholder dashboard | Adoption, request volume/outcomes, input quality, workload demand, reliability, native Genie status and archive freshness. Datasets use only aggregate views. |
| Genie observability | Native status is reported separately from calculator completion; collection failures remain visible in Jobs monitoring. |
| Quality review | Separate raw Chat messages/Agent items preserve API-returned content and available feedback under UC access controls. API omissions still apply. |

`scripts/usage_outcomes.py` uses deterministic evidence extraction, not an LLM judge:

- **SUCCESS:** the latest visible totals output is nonempty, with every row reporting `request_status=OK` and `status=COMPLETE`.
- **INCOMPLETE:** pending totals, missing/invalid inputs, unconfirmed scope, or an explicitly incomplete Genie response.
- **FAILURE:** calculator rejection, unrecovered failed SQL tool call, or failed/cancelled Genie execution.
- **IN_PROGRESS:** the source response has not reached a terminal state.
- **UNVERIFIED:** an estimate request is visible but sufficient calculator-result evidence is unavailable. This is not automatically a failure.
- **NOT_ESTIMATE:** no calculator invocation or estimate-intent keyword was observed.

Known-outcome success rate is SUCCESS / (SUCCESS + INCOMPLETE + FAILURE). Unverified and in-progress counts appear alongside it; neither belongs in that denominator. Recovery can yield SUCCESS while retaining earlier errors in `observed_errors`. Scenario/chart re-queries within the same user turn do not add request volume. Follow-up user turns are separate observations, not guaranteed distinct business estimates.

The `INTENT_KEYWORD` detection basis is explicitly heuristic and may include informational cost questions. Confirmed calculator-call volume and keyword-detected volume should be interpreted separately. Workload patterns come from supported canonical calculator arguments, not arbitrary prompt labels; requests without extractable patterns are UNCLASSIFIED. Query results missing the required status columns remain UNVERIFIED. No raw text, user names, SQL, quantities, model names or cost amounts are projected into stakeholder views.

## Dashboard and deployment

`dashboards/dcp_usage_analytics.lvdash.json` is generated by `scripts/build_usage_dashboard.py`. Its nine datasets read portable bare aggregate view names. `scripts/deploy_usage_dashboard.py` validates each query through the CLI before creating/updating an unpublished draft. Deploy with `databricks lakeview create` (or update) and explicitly pass `--dataset-catalog` and `--dataset-schema`; test all dataset SQL first. Publication and stakeholder grants are separate deployment decisions. The dashboard covers the configured retention window; daily trend charts provide temporal detail.

Additional variables: `telemetry_reporting_catalog` and `telemetry_reporting_schema` select the aggregate destination. Same-schema placement does not itself restrict raw-table access; review inherited privileges before granting stakeholder permissions. Grant SELECT on specific aggregate views only.

Example draft deployment (provide `--dashboard-id` to update an existing draft):

```sh
python3 scripts/deploy_usage_dashboard.py --profile fevm-naren \
  --catalog fevm_catalog_naren --schema dcp_phase1_dab_validation \
  --warehouse-id 2b169603bdabc084 \
  --dashboard-id 01f1f33fb4ac116495b81a56edc06ea7
```

Draft: https://fevm-classic-stable-naren.cloud.databricks.com/sql/dashboardsv3/01f1f33fb4ac116495b81a56edc06ea7

## Validation

Local suite: **113 tests pass**, including pagination/retention, deduplication, categorical privacy, success/incomplete/failure/recovery semantics, Chat/Agent turn reconciliation and dashboard field/version contracts. Strict fevm bundle validation passes. Running plain pytest from the repository root also discovers ignored historical backup tests; use `python3 -m pytest tests -q` for the maintained suite.

The initial fevm ingestion and all nine aggregate dataset queries passed. The draft dashboard was created and its dataset outputs were validated. Browser visual verification requires workspace sign-in. Job: `969366966625852`; first run `6732359561308` succeeded after correcting unsupported DISTINCT-over-MAP audit deduplication. The second full run (`459171322057926`) also completed SUCCESS, validating replay, expanded Agent-mode event coverage and reporting-view refresh. The daily collection schedule remains PAUSED. The configurable 90-day retention default is a proposal, not governance-policy certification.

## References

- [Native Genie monitoring](https://docs.databricks.com/aws/en/genie-agents/monitor#history)
- [Genie audit events](https://docs.databricks.com/aws/en/ai-bi/admin/audit)
- [Agent list-items API and omissions](https://docs.databricks.com/api/genie/v1/agent-mode-list-conversation-items)

### Read-only fevm checks

Conversation listing, message listing and two Agent-item pages using `last_id` as `after` were validated against the live agent. A workspace/agent-scoped audit query succeeded and returned **zero matching activity events in the last day**. This establishes access/query compatibility, not populated Agent-mode audit coverage. No raw conversation content or user identities were printed or persisted by these checks.

### Initial business metric validation

The initial API projection contained 75 user turns: 62 detected estimate-request turns, 17 verified successful, 2 incomplete, 1 failed and 42 unverified. Fifteen requests used keyword-only detection. These are observed user turns, not a count of distinct business projects. The known-outcome success rate was 85%; it excludes the 42 unverified requests and must be read with that coverage limitation.

Databricks SQL assertions verified period distinct users differ from summed daily uniques, unverified/in-progress requests are excluded from the known-outcome denominator, and live event keys are unique. Aggregate workload and input-quality queries returned populated results. Initial audit coverage using only the two Chat actions was empty for this Agent-mode agent; a scoped check including the observed Agent response action variants found 75 matching events. The job now includes those variants.

A second archive pass retained exactly 75 messages, 477 Agent items and 75 user-turn usage events, with unique keys in every table. This validates MERGE replay behavior against the live history.

The expanded audit ingestion completed successfully: **1 unique user, 75 activity events, zero unattributed events**, with unique audit keys. The initial zero reflected missing Agent-mode action coverage, not zero agent adoption. Of the 42 unverified estimate-request turns, 27 had visible calculator invocations without sufficient result-status evidence and 15 were keyword-only intent detections. None are automatically counted as failed estimates.

## Notebook and deployment parameterization

Environment-specific values belong in bundle target variables or deployment overrides, not notebook source. Telemetry catalog/schema inherit `catalog`/`schema`; reporting catalog/schema inherit the telemetry destination unless overridden. fevm-specific IDs and destinations are confined to the `fevm_validation` target.

| Setting | Configuration |
| --- | --- |
| Source agent | `space_id` → `source_space_id` / `source_agent_id` |
| Source workspace | `telemetry_workspace_id` |
| Warehouse | `warehouse_id` |
| Archive location | `telemetry_catalog`, `telemetry_schema` |
| Aggregate view location | `telemetry_reporting_catalog`, `telemetry_reporting_schema` |
| Archive retention | `telemetry_retention_days` → `retention_days`; required for an enabled manual notebook run |
| Collection schedule | `telemetry_schedule_cron`, `telemetry_schedule_timezone`, `telemetry_schedule_pause_status` |
| Rate-refresh schedule | `rate_refresh_schedule_cron`, `rate_refresh_schedule_timezone`, `schedule_pause_status` |
| GEPA experiment/model/budget | `gepa_experiment_path`, `gepa_prompt_name`, `gepa_reflection_model`, `gepa_max_metric_calls` |

An enabled standalone archive notebook run requires the widgets to be filled. A standalone optimization run requires all five of its widgets. DAB supplies their values automatically. Notebook 12 requires its four catalog/schema widgets. Existing setup/rate-refresh widgets already expose the pricing source, region/SKU suffix, source pricing table, destination and agent settings.

Stable table/view names, API routes, supported statuses, calculator formulas and input schemas remain application contracts. Reference rates and preset workload data are calculator artifacts; this parameterization change does not change them or make new compute regions supported.

Portability validation resolved an alternate catalog/schema, agent/workspace/warehouse IDs, 30-day retention, a different cron/timezone and GEPA settings; assertions confirmed all task parameters and inherited destinations followed the overrides. This was configuration validation only. No live setup, optimization or pricing refresh was run as part of this parameterization change.

## Resource-managed dashboard automation

`resources/usage_analytics.job.yml` defines the `usage_analytics` job. It runs notebook 12 to refresh the configured aggregate views, then notebook 13 to validate every dataset and create/update the dashboard through the workspace SDK. The business telemetry job invokes this job after both ingestion branches succeed. The analytics job can also run independently against existing telemetry tables without recollecting conversations.

The deployment notebook uses workspace runtime authentication, not a local CLI profile. It generates the dashboard from the shared builder and binds all datasets to `telemetry_reporting_catalog`, `telemetry_reporting_schema` and `warehouse_id`. No workspace URL, user, agent ID, catalog, schema or warehouse is embedded in that notebook or helper.

| Variable | Behavior |
| --- | --- |
| `usage_analytics_job_name` | Defaults to bundle/target-specific name |
| `usage_dashboard_name` | Display name and dashboard heading |
| `usage_dashboard_parent_path` | Existing workspace folder; defaults to the bundle root |
| `usage_dashboard_id` | Optional existing dashboard ID; blank discovers by name/folder or creates |
| `usage_dashboard_query_timeout_seconds` | Dataset-validation timeout |

The fevm target explicitly reuses its existing dashboard. Other targets default to an empty ID. On rerun, a matching name/folder is updated; multiple matches fail with a request to configure an explicit ID. Explicit IDs are authoritative and do not move an existing dashboard. Keep one owning job per destination to avoid concurrent creation races. The job validates all nine aggregate queries before any dashboard mutation, and returns the dashboard ID/URL as task values and notebook output. It does not publish or add sharing grants.

```sh
databricks bundle run usage_analytics -t fevm_validation --profile fevm-naren \
  --var space_id=01f1dec23c071fe68b29cab8c42f3fe8
```

This supports the estimator's defined telemetry table/view contracts in any configured catalog/schema; it is not an automatic visualization builder for arbitrary unrelated table schemas. Source and view names remain stable application contracts. Calculator setup, rate refresh, prompt optimization, telemetry ingestion and analytics/dashboard deployment are all represented by jobs under `resources/`.

### Dashboard job validation

Local suite: 113 tests pass. Added lifecycle coverage verifies configured dataset context and title, explicit-ID updates, create/discover/update behavior, ambiguous matches, omitted folder metadata from BASIC listings, and validation failure preventing dashboard changes. Strict bundle validation and alternate-environment parameter propagation passed.

Live SDK validation created an isolated temporary dashboard, reran deployment without an ID, confirmed the same dashboard was UPDATED, and removed the test draft. Both calls validated all nine queries. The existing user dashboard was preserved. The resource-managed fevm analytics job is `767004174437842` (validation run `313704848103307`).

The resource-managed analytics run `313704848103307` completed **SUCCESS**: both `refresh_usage_views` and `deploy_usage_dashboard` succeeded. The dashboard task validated nine datasets and returned UPDATED for the existing fevm dashboard `01f1f33fb4ac116495b81a56edc06ea7`. No publication or grants were added.
