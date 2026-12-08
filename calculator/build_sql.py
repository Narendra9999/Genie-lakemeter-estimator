"""Generate sql/06_dcp_calculator.sql and calculator/rate_registry_seed.json.

The Unity Catalog Python function embeds every source in calculator/bundle_manifest.json. Keep modules in dependency
order; add helper modules there so their source is included in the UC runtime and cache key.
To upgrade the calculator, run calculator/build_all.py, review generated files, then deploy the setup job when approved.
Statements are separated by '-- @@'; __FQ__ becomes <catalog>.<schema> at deploy time.
"""
import dataclasses, os, sys
ROOT = os.path.join(os.path.dirname(os.path.abspath(__file__)), "..")
sys.path.insert(0, os.path.join(ROOT, "calculator"))
from python_bundle import build_loader, cache_key, load_bundle, load_local_modules
BUNDLE = load_bundle(os.path.join(ROOT, "calculator", "bundle_manifest.json"), ROOT)
KEY = cache_key(BUNDLE)
MODULES = load_local_modules(BUNDLE, KEY)
m = MODULES["dcp_estimator"]
adapter_module = MODULES["dcp_adapter"]
VERSION = m.CALCULATOR_VERSION

N = lambda p: f"CASE WHEN upper(trim({p})) IN ('', 'NULL', 'NONE', 'N/A') THEN NULL ELSE {p} END"   # Genie sometimes passes the text 'NULL'
# comma list of area names -> array of (area, state) entries for the request's _areas map
AREA_LIST = lambda p, state: (f"transform(filter(split(lower(coalesce({N(p)}, '')), '[ ,;]+'), x -> x <> ''), "
                              f"x -> struct(x AS key, '{state}' AS value))")
TOTALS = ("array<struct<scenario:string,label:string,recurring_monthly_usd:double,core_monthly_usd:double,annual_usd:double,"
          "one_time_usd:double,first_year_usd:double,databricks_dbu:double,databricks_usd:double,aws_usd:double,pending_items:int,status:string>>")
LINES = ("array<struct<scenario:string,component_id:string,engine:string,description:string,quantity:double,unit:string,rate:double,"
         "rate_status:string,rate_source:string,cost_usd:double,recurrence:string,treatment:string,evidence:string,basis:string,"
         "formula:string,warnings:string>>")
DECISIONS = ("array<struct<component_id:string,selected:string,alternative:string,score:int,confidence:string,status:string,"
             "sku:string,eligible:string,streaming_decision:string>>")
RESULT = (f"struct<status:string,errors:array<string>,header:struct<calculator_version:string,use_case_id:string,use_case_name:string,"
          f"generated_at:string,rate_card_source:string,rate_card_as_of:string>,totals:{TOTALS},line_items:{LINES},"
          f"compute_decisions:{DECISIONS},confidence:struct<rating:string,reference_scenario:string,planning_assumption_share:double,"
          f"range_derived_share:double,reason:string>,pending:array<struct<component_id:string,reason:string>>,"
          f"assumptions:array<string>,warnings:array<string>,scope:struct<included:array<string>,excluded:array<string>,rates_used:array<string>>,"
          f"areas:array<struct<area:string,state:string>>,next_step:string,notes:array<string>,summary:string,disclaimer:string>")
ARGS = "p_use_case STRING DEFAULT NULL, p_request STRING DEFAULT NULL, p_overrides STRING DEFAULT NULL"
CALL = "__FQ__.dcp_calc_run(p_use_case, p_request, p_overrides)"
WHO = ("Input: EITHER p_use_case (a loaded use case id or business name, case-insensitive) OR p_request (canonical request JSON; for spreadsheet/prose include _first_estimate=true). "
       "Optional p_overrides = JSON what-if map, e.g. ''{\"migration_gb\": 8000, \"retained_storage_tb\": 8}'' for a preset use case "
       "or dotted paths such as ''{\"transfer.daily_gb_high\": 12}''.")
# Shared by dcp_calc and dcp_check: loads all manifest modules once per Python worker.
LOADER = build_loader(BUNDLE, KEY)
# Resolve the request: ad-hoc p_request, else a named use case by exact id/name or a UNIQUE prefix ("SEND" -> SEND_US01).
RESOLVE = f"""p AS (SELECT {N('p_use_case')} AS uc, {N('p_request')} AS rq, {N('p_overrides')} AS ov),
  req AS (
    SELECT coalesce(get_json_object(p.rq, '$.use_case_id'), 'ADHOC') AS use_case_id, p.rq AS r, p.ov, false AS named FROM p WHERE p.rq IS NOT NULL
    UNION ALL
    SELECT use_case_id, request_json, ov, true FROM (
      SELECT q.use_case_id, q.request_json, p.ov, m.rnk, count(*) OVER (PARTITION BY m.rnk) AS n_at_rank, min(m.rnk) OVER () AS best
      FROM __FQ__.dcp_requests q JOIN p ON p.rq IS NULL
      LATERAL VIEW explode(array(
        CASE WHEN upper(trim(q.use_case_id)) = upper(trim(p.uc)) OR upper(trim(q.use_case_name)) = upper(trim(p.uc)) THEN 1
             WHEN startswith(upper(q.use_case_id), upper(trim(p.uc))) OR startswith(upper(q.use_case_name), upper(trim(p.uc))) THEN 2 END)) m AS rnk
      WHERE m.rnk IS NOT NULL)
    WHERE rnk = best AND n_at_rank = 1)"""   # ambiguous prefix -> no match

stmts = []
stmts.append("""CREATE OR REPLACE TABLE __FQ__.dcp_rate_card (
  provider STRING, service STRING, sku STRING, unit STRING, region STRING, rate DOUBLE, status STRING, source STRING,
  effective_start STRING, effective_end STRING, observed_rate DOUBLE, notes STRING, billing_sku STRING, refreshed_at TIMESTAMP)
COMMENT 'The only rates the DCP calculator uses (one row per calculator RateRecord: provider, sku, unit, region). Databricks DBU rows are loaded from system.billing.account_prices (active regional: GOVERNED; generic or expired fallback: REFERENCE_ONLY) or system.billing.list_prices (REFERENCE_ONLY) by the rate refresh; AWS rows are the calculator reference registry. A missing or PENDING rate makes the line PENDING - the agent never substitutes a rate.'""")
stmts.append("""CREATE TABLE IF NOT EXISTS __FQ__.dcp_requests (
  use_case_id STRING, use_case_name STRING, request_json STRING, source STRING, loaded_at TIMESTAMP)
COMMENT 'One DCP calculator request per named use case: either {"preset": "<name>"} for a calculator preset (e.g. SEND_US01) or a full EstimateRequest JSON built from the intake. dcp_calc_* functions look use cases up here by id or business name.'""")
stmts.append(f"""CREATE OR REPLACE FUNCTION __FQ__.dcp_calc(request STRING, rates STRING, overrides STRING, named BOOLEAN)
RETURNS STRING
LANGUAGE PYTHON
COMMENT 'DCP Smart Estimation Calculator v{VERSION} (notebooks/dcp_estimator.py, embedded verbatim) as a Unity Catalog function. Runs the input check first (named = true: named use case, validate only; false: ad-hoc or pasted JSON, every required input; NULL: no check) and returns status NEEDS_INPUT with one question per missing or invalid input instead of pricing. Otherwise builds the request (preset or JSON, plus what-if overrides), prices it only with the supplied rate card, and returns the full result JSON or status REJECTED with the calculator validation errors. Internal: call through dcp_calc_totals / dcp_calc_line_items / dcp_calc_details.'
AS $$
{LOADER}
return sys.modules["dcp_adapter_" + KEY].run(sys.modules["dcp_estimator_" + KEY], request, rates, overrides, named)
$$""")
stmts.append(f"""CREATE OR REPLACE FUNCTION __FQ__.dcp_check(request STRING, overrides STRING, named BOOLEAN)
RETURNS STRING
LANGUAGE PYTHON
COMMENT 'DCP input check (calculator v{VERSION}, calculator/dcp_adapter.py check): lists every required input that is missing (no calculator default, so the cost would be PENDING), every value of the wrong type or out of range, and anything the calculator would reject. Returns status READY or NEEDS_INPUT. Internal: call through dcp_check_inputs.'
AS $$
{LOADER}
return sys.modules["dcp_adapter_" + KEY].run_check(sys.modules["dcp_estimator_" + KEY], request, overrides, named)
$$""")
stmts.append(f"""CREATE OR REPLACE FUNCTION __FQ__.dcp_request(
  p_workload_type STRING DEFAULT NULL, p_quantity INT DEFAULT NULL,
  p_runtime_hours_low DOUBLE DEFAULT NULL, p_runtime_hours_expected DOUBLE DEFAULT NULL, p_runtime_hours_high DOUBLE DEFAULT NULL,
  p_runs_per_month DOUBLE DEFAULT NULL, p_dbu_per_hour DOUBLE DEFAULT NULL,
  p_latency_requirement STRING DEFAULT NULL, p_streaming_mode STRING DEFAULT NULL,
  p_requires_gpu BOOLEAN DEFAULT NULL, p_requires_custom_runtime BOOLEAN DEFAULT NULL, p_requires_custom_networking BOOLEAN DEFAULT NULL,
  p_concurrent_users INT DEFAULT NULL, p_total_users INT DEFAULT NULL, p_working_days_per_month INT DEFAULT NULL,
  p_daily_gb_low DOUBLE DEFAULT NULL, p_daily_gb_expected DOUBLE DEFAULT NULL, p_daily_gb_high DOUBLE DEFAULT NULL,
  p_transfer_days_per_month INT DEFAULT NULL, p_initial_transfer_gb DOUBLE DEFAULT NULL,
  p_retained_tb DOUBLE DEFAULT NULL, p_files_per_day DOUBLE DEFAULT NULL, p_encrypted_files_per_day DOUBLE DEFAULT NULL,
  p_kms_keys DOUBLE DEFAULT NULL, p_s3_read_requests_per_file DOUBLE DEFAULT NULL,
  p_model STRING DEFAULT NULL, p_calls_per_day DOUBLE DEFAULT NULL,
  p_input_tokens_low DOUBLE DEFAULT NULL, p_input_tokens_expected DOUBLE DEFAULT NULL, p_input_tokens_high DOUBLE DEFAULT NULL,
  p_output_tokens_low DOUBLE DEFAULT NULL, p_output_tokens_expected DOUBLE DEFAULT NULL, p_output_tokens_high DOUBLE DEFAULT NULL,
  p_region STRING DEFAULT 'US_EAST_1', p_use_case_id STRING DEFAULT 'ADHOC', p_use_case_name STRING DEFAULT 'Ad-hoc estimate',
  p_scenarios STRING DEFAULT NULL, p_component_id STRING DEFAULT NULL, p_pattern STRING DEFAULT NULL,
  p_storage_days_per_month INT DEFAULT NULL, p_s3_write_requests_per_file DOUBLE DEFAULT NULL,
  p_kms_requests_per_encrypted_file DOUBLE DEFAULT NULL, p_serving_mode STRING DEFAULT 'PAY_PER_TOKEN', p_model_days_per_month INT DEFAULT 30,
  p_included_areas STRING DEFAULT NULL, p_excluded_areas STRING DEFAULT NULL, p_unknown_areas STRING DEFAULT NULL,
  p_not_applicable_areas STRING DEFAULT NULL,
  p_one_time_model STRING DEFAULT NULL, p_one_time_component_id STRING DEFAULT NULL, p_one_time_description STRING DEFAULT NULL,
  p_one_time_input_tokens_low DOUBLE DEFAULT NULL, p_one_time_input_tokens_high DOUBLE DEFAULT NULL,
  p_one_time_output_tokens_low DOUBLE DEFAULT NULL, p_one_time_output_tokens_high DOUBLE DEFAULT NULL,
  p_one_time_api_calls DOUBLE DEFAULT NULL, p_one_time_serving_mode STRING DEFAULT NULL,
  p_sql_component_id STRING DEFAULT NULL, p_model_component_id STRING DEFAULT NULL,
  p_request_assumptions_confirmed BOOLEAN DEFAULT NULL)
RETURNS STRING
COMMENT 'Legacy compatibility builder. Do not use for spreadsheet/prose first estimates: prepare canonical JSON with _first_estimate=true instead, preserving omitted quantities for audited defaults and generated identities. This legacy builder materializes defaults and does not track their provenance. Use only these named arguments; never invent aliases. Processing: p_workload_type, p_runtime_hours_low/expected/high, p_runs_per_month, p_component_id. SQL: p_concurrent_users, p_total_users, p_working_days_per_month, p_sql_component_id. Transfer: p_daily_gb_low/expected/high, p_transfer_days_per_month, p_initial_transfer_gb. Storage: p_retained_tb, p_files_per_day, p_s3_read_requests_per_file, optional S3/KMS fields. Recurring model: p_model, p_calls_per_day, p_input_tokens_low/expected/high, p_output_tokens_low/expected/high, p_model_component_id. One-time job: p_one_time_model, p_one_time_input_tokens_low/high, p_one_time_output_tokens_low/high, p_one_time_api_calls, p_one_time_component_id. Missing required inputs are returned by dcp_calc_* validation; never fill them. Defaults: US_EAST_1, 22 SQL/transfer days, 30 storage/model days, 1 S3 write request/file, 1 KMS request/encrypted file. Daily frequency is not a runs/month value; only EVENT_DRIVEN_BATCH has a planning default. One runtime per run applies to all scenarios. For the standard four-scenario estimate explicitly request LOW,EXPECTED,HIGH,STRESS; label STRESS operating sensitivity, not a forecast. Confirm each area using INCLUDED, EXCLUDED, UNKNOWN, NOT_APPLICABLE parameters.'
RETURN to_json(named_struct(
  'use_case_id', p_use_case_id, 'use_case_name', p_use_case_name,
  'scenarios', transform(split(coalesce({N('p_scenarios')}, 'LOW,EXPECTED,HIGH'), ','), x -> upper(trim(x))),
  'model_days_per_month', coalesce(p_model_days_per_month, 30),
  '_areas', map_from_entries(concat({AREA_LIST('p_included_areas', 'INCLUDED')}, {AREA_LIST('p_excluded_areas', 'EXCLUDED')},
                                    {AREA_LIST('p_unknown_areas', 'UNKNOWN')}, {AREA_LIST('p_not_applicable_areas', 'NOT_APPLICABLE')})),
  'region', coalesce(upper(replace({N('p_region')}, '-', '_')), 'US_EAST_1'),
  'processing', CASE WHEN {N('p_workload_type')} IS NOT NULL OR {N('p_component_id')} IS NOT NULL OR p_quantity IS NOT NULL
        OR p_runtime_hours_low IS NOT NULL OR p_runtime_hours_expected IS NOT NULL OR p_runtime_hours_high IS NOT NULL
        OR p_runs_per_month IS NOT NULL OR p_dbu_per_hour IS NOT NULL OR {N('p_latency_requirement')} IS NOT NULL
        OR {N('p_streaming_mode')} IS NOT NULL OR p_requires_gpu IS NOT NULL OR p_requires_custom_runtime IS NOT NULL
        OR p_requires_custom_networking IS NOT NULL OR {N('p_pattern')} IS NOT NULL THEN array(named_struct(
      'component_id', coalesce({N('p_component_id')}, 'ADHOC-C01'), 'name', coalesce(initcap(replace(lower(p_workload_type), '_', ' ')), 'Workload'), 'workload_type', upper(p_workload_type),
      'pattern', upper({N('p_pattern')}),
      'quantity', p_quantity,
      'runtime_hours_low', coalesce(p_runtime_hours_low, p_runtime_hours_expected),
      'runtime_hours_expected', coalesce(p_runtime_hours_expected, p_runtime_hours_low, p_runtime_hours_high),
      'runtime_hours_high', coalesce(p_runtime_hours_high, p_runtime_hours_expected),
      'runs_per_month', p_runs_per_month,
      'dbu_per_hour', CASE WHEN p_dbu_per_hour IS NOT NULL THEN map('LOW', p_dbu_per_hour, 'EXPECTED', p_dbu_per_hour, 'HIGH', p_dbu_per_hour, 'STRESS', p_dbu_per_hour) END,
      'dbu_per_hour_basis', CASE WHEN p_dbu_per_hour IS NOT NULL THEN 'TEAM_SUPPLIED_DBU_PER_HOUR' END,
      'latency_requirement', upper({N('p_latency_requirement')}), 'streaming_mode', upper({N('p_streaming_mode')}),
      'requires_gpu', p_requires_gpu, 'requires_custom_runtime', p_requires_custom_runtime,
      'requires_custom_networking', p_requires_custom_networking)) END,
  'sql', CASE WHEN p_concurrent_users IS NOT NULL OR p_total_users IS NOT NULL OR p_working_days_per_month IS NOT NULL OR {N('p_sql_component_id')} IS NOT NULL THEN named_struct(
      'component_id', coalesce({N('p_sql_component_id')}, 'ADHOC-SQL'), 'name', 'SQL reporting', 'concurrent_users', p_concurrent_users,
      'total_users', p_total_users, 'working_days_per_month', coalesce(p_working_days_per_month, 22)) END,
  'transfer', CASE WHEN coalesce(p_daily_gb_low, p_daily_gb_expected, p_daily_gb_high, p_initial_transfer_gb, p_transfer_days_per_month) IS NOT NULL THEN named_struct(
      'daily_gb_low', coalesce(p_daily_gb_low, p_daily_gb_expected), 'daily_gb_expected', p_daily_gb_expected,
      'daily_gb_high', coalesce(p_daily_gb_high, p_daily_gb_expected),
      'transfer_days_per_month', coalesce(p_transfer_days_per_month, 22), 'initial_transfer_gb', p_initial_transfer_gb) END,
  'storage', CASE WHEN coalesce(p_retained_tb, p_files_per_day, p_encrypted_files_per_day, p_kms_keys, p_s3_read_requests_per_file,
                               p_s3_write_requests_per_file, p_kms_requests_per_encrypted_file, p_storage_days_per_month) IS NOT NULL THEN named_struct(
      'retained_tb', p_retained_tb, 'files_per_day', p_files_per_day, 'encrypted_files_per_day', coalesce(p_encrypted_files_per_day, 0.0),
      'kms_keys', coalesce(p_kms_keys, 0.0), 's3_read_requests_per_file', p_s3_read_requests_per_file, 'days_per_month', coalesce(p_storage_days_per_month, 30),
      's3_write_requests_per_file', coalesce(p_s3_write_requests_per_file, 1.0),
      'kms_requests_per_encrypted_file', coalesce(p_kms_requests_per_encrypted_file, 1.0),
      'request_assumptions_confirmed', coalesce(p_request_assumptions_confirmed, false)) END,
  'model_endpoints', CASE WHEN {N('p_model')} IS NOT NULL OR {N('p_model_component_id')} IS NOT NULL OR p_calls_per_day IS NOT NULL
        OR p_input_tokens_low IS NOT NULL OR p_input_tokens_expected IS NOT NULL OR p_input_tokens_high IS NOT NULL
        OR p_output_tokens_low IS NOT NULL OR p_output_tokens_expected IS NOT NULL OR p_output_tokens_high IS NOT NULL THEN array(named_struct(
      'component_id', coalesce({N('p_model_component_id')}, 'ADHOC-MODEL-01'), 'model', p_model, 'role', 'Model API', 'calls_per_day', p_calls_per_day, 'serving_mode', coalesce(upper({N('p_serving_mode')}), 'PAY_PER_TOKEN'),
      'input_tokens_low', p_input_tokens_low, 'input_tokens_expected', p_input_tokens_expected, 'input_tokens_high', p_input_tokens_high,
      'output_tokens_low', p_output_tokens_low, 'output_tokens_expected', p_output_tokens_expected, 'output_tokens_high', p_output_tokens_high)) END,
  'one_time_model_jobs', CASE WHEN {N('p_one_time_model')} IS NOT NULL OR {N('p_one_time_component_id')} IS NOT NULL
        OR {N('p_one_time_description')} IS NOT NULL OR p_one_time_input_tokens_low IS NOT NULL OR p_one_time_input_tokens_high IS NOT NULL
        OR p_one_time_output_tokens_low IS NOT NULL OR p_one_time_output_tokens_high IS NOT NULL OR p_one_time_api_calls IS NOT NULL
        THEN array(named_struct(
      'component_id', coalesce({N('p_one_time_component_id')}, 'ADHOC-ONE-TIME-01'), 'model', p_one_time_model,
      'description', coalesce({N('p_one_time_description')}, 'One-time model job'),
      'input_tokens_low', p_one_time_input_tokens_low, 'input_tokens_high', p_one_time_input_tokens_high,
      'output_tokens_low', p_one_time_output_tokens_low, 'output_tokens_high', p_one_time_output_tokens_high,
      'api_calls', p_one_time_api_calls, 'serving_mode', coalesce(upper({N('p_one_time_serving_mode')}), 'PAY_PER_TOKEN'))) END))""")
stmts.append("""CREATE OR REPLACE FUNCTION __FQ__.dcp_rates_json()
RETURNS STRING
COMMENT 'Internal pricing data assembly for the DCP calculator.'
RETURN
 SELECT to_json(named_struct('as_of',cast(current_date() AS STRING),
 'source','dcp_rate_card (Databricks); aws_pricing_list (AWS)',
 'rows',(SELECT collect_list(named_struct('provider',provider,'service',service,'sku',sku,'unit',unit,'region',region,
 'rate',rate,'status',status,'source',source,'effective_start',effective_start,'effective_end',effective_end,
 'observed_rate',observed_rate,'notes',coalesce(notes,''))) FROM __FQ__.dcp_rate_card WHERE provider <> 'AWS'),
 'aws_rows',(SELECT collect_list(named_struct('service_name',service_name,'region',region,'usage_type',usage_type,
 's3_storage_class',s3_storage_class,'charge_type',charge_type,'price_unit',price_unit,'list_price',list_price,
 'billed_rate',billed_rate,'rate_status',rate_status,'period_start',cast(period_start AS STRING),'period_end',cast(period_end AS STRING),'source_row_id',source_row_id))
 FROM __FQ__.aws_pricing_list WHERE region='us-east-1' AND usage_type IN
 ('USE1-Transferred-Bytes','TimedStorage-ByteHrs','Requests-Tier1','Requests-Tier2','us-east-1-KMS-Requests','us-east-1-KMS-Keys'))))""")
stmts.append(f"""CREATE OR REPLACE FUNCTION __FQ__.dcp_calc_run({ARGS})
RETURNS TABLE(use_case_id STRING, result STRING)
COMMENT 'Internal: resolve the workload, prepare pricing and run the DCP calculator. {WHO}'
RETURN
 WITH {RESOLVE}
 SELECT req.use_case_id, __FQ__.dcp_calc(req.r,
 __FQ__.dcp_rates_json(),
 req.ov,req.named) AS result FROM req""")
stmts.append(f"""CREATE OR REPLACE FUNCTION __FQ__.dcp_check_inputs({ARGS})
RETURNS TABLE(use_case_id STRING, status STRING, section STRING, component_id STRING, field STRING, issue STRING, blocking BOOLEAN,
              expected STRING, received STRING, question STRING)
COMMENT 'Validate before totals; READY permits dcp_calc_totals with identical JSON. p_request is a JSON object string, passed by name; omit unused parameters. Prose/rows use _first_estimate=true; omitted quantities receive audited source-calculator defaults then supplemental baselines, generated identities never need questions, unspecified areas stay UNKNOWN. Explicit null, invalid numbers, unsupported choices and conflicts remain unresolved; never replace them. Do not use legacy dcp_request for first estimates. Return prose, not validation rows.
Approved conversational translations (not relaxed calculator validation): request_id -> use_case_id; if both differ retain use_case_id and preserve request_id in metadata.original_identifiers. Uppercase exact processing workload enum matches. runtime_hours LOW/EXPECTED/HIGH -> runtime_hours_low/expected/high. datasync -> transfer; s3_kms -> storage; model_api -> model_endpoints. Conflicting aliases or runtime values require clarification. Status-only wrappers (including singleton sql list and one_time_model_jobs object) -> identical _areas state; preserve inactive IDs in metadata.original_inactive_component_ids, omit inactive singleton sections/use empty lists for inactive list sections. Never reconfirm explicit exclusions. Scalar dbu_per_hour requires confirmation of scenario applicability before expansion to a map.
Model rows: requests/day -> calls_per_day; per-call input/output tokens -> scenario token fields (single explicit quantity constant across scenarios). Monthly token TOTALS -> one aggregate call with calls_per_day=1, model_days_per_month=1; daily totals -> one aggregate call/day; preserve original units in metadata. One-time job bounds are total job tokens, never multiplied by calls/days. Never double-count aggregate tokens or silently price unsupported cache discounts. Exact supported model registry only.
RAG with daily API volume but no supplied model/token facts: use _model_planning={{"profile":"RAG_REFERENCE_V1","api_calls_per_day":<volume>,"include_initial_indexing":<boolean>}} and _first_estimate=true, omitting explicit model components. Include initial indexing when mentioned, requested conditionally, or RAG indexing frequency is unspecified; disclose the assumed initial full-corpus run separately from recurring queries. User requests/day may represent total API calls only as an explicit hypothetical assumption, not measured fact. Never discard supplied models/tokens to activate this profile. Adapter expands source role/model/token/corpus defaults with LOW confidence; dcp_calc_details returns full assumptions. Do not memorize model weights, prices or sample dollar results.'
RETURN
  WITH {RESOLVE},
  chk AS (SELECT req.use_case_id, from_json(__FQ__.dcp_check(req.r, req.ov, req.named),
                 'struct<status:string,issues:array<struct<section:string,component_id:string,field:string,issue:string,blocking:boolean,expected:string,received:string,question:string>>>') AS j
          FROM req)
  SELECT chk.use_case_id, chk.j.status, i.section, i.component_id, i.field, i.issue, i.blocking, i.expected, i.received, i.question
  FROM chk LATERAL VIEW OUTER explode(chk.j.issues) x AS i
  UNION ALL
  SELECT p.uc, 'UNKNOWN_USE_CASE', 'request', NULL, 'p_use_case', 'UNKNOWN_USE_CASE', true, 'a loaded use case id or name', p.uc,
         'No single loaded use case matches this name. Which use case is it (SELECT use_case_id, use_case_name FROM __FQ__.dcp_requests)?'
  FROM p WHERE p.rq IS NULL AND NOT EXISTS (SELECT 1 FROM req)""")
stmts.append(f"""CREATE OR REPLACE FUNCTION __FQ__.dcp_calc_totals({ARGS})
RETURNS TABLE(use_case_id STRING, use_case_name STRING, scenario STRING, scenario_label STRING, recurring_monthly_usd DOUBLE, core_monthly_usd DOUBLE,
              annual_usd DOUBLE, one_time_usd DOUBLE, first_year_usd DOUBLE, databricks_dbu DOUBLE, databricks_usd DOUBLE, aws_usd DOUBLE,
              pending_items INT, pending_detail STRING, status STRING, area_states STRING, confidence STRING, confidence_reason STRING, request_status STRING, errors STRING, next_step STRING,
              calculator_version STRING, rate_card_source STRING, disclaimer STRING)
COMMENT 'CALL ONLY AFTER dcp_check_inputs has returned READY for the same request, or for a named preset use case (p_use_case). For new requests validate first with dcp_check_inputs using identical canonical JSON. Spreadsheet/prose uses _first_estimate=true: omitted scenarios default LOW/EXPECTED/HIGH/STRESS while explicit scenario subsets are preserved; missing quantities receive audited defaults, unknown areas stay pending, generated identities never require a question. Present returned priced-area subtotal first; disclose defaults and confidence, then refinement questions. Do not use dcp_request for this flow. DCP CALCULATOR - totals by scenario (LOW / EXPECTED / HIGH / STRESS): recurring_monthly_usd (all-in monthly), core_monthly_usd (processing + SQL + recurring DataSync), annual (Year 2 on), one-time, first year, Databricks DBU and USD, AWS USD, pending count and pending_detail (each PENDING item and why - always report it), status (COMPLETE or PARTIAL_PENDING_INPUTS), area_states (each calculator area: INCLUDED, EXCLUDED, UNKNOWN or NOT_APPLICABLE - always report EXCLUDED / UNKNOWN areas as not estimated), confidence. request_status NEEDS_INPUT + errors when inputs must be supplied or corrected first, and next_step = exactly how to make the next call with the user''s answers; REJECTED + errors when validation fails. Show the numbers exactly as returned. Input: EITHER p_use_case (a loaded use case id or business name, case-insensitive) OR p_request (canonical request JSON; for spreadsheet/prose include _first_estimate=true). Optional p_overrides = JSON what-if map, e.g. ''{{"migration_gb": 8000, "retained_storage_tb": 8}}'' for a preset use case or dotted paths such as ''{{"transfer.daily_gb_high": 12}}''.'
RETURN
  WITH jj AS (SELECT r.use_case_id, from_json(r.result, '{RESULT}') AS j FROM {CALL} r)
  SELECT jj.use_case_id, jj.j.header.use_case_name, t.scenario, t.label, t.recurring_monthly_usd, t.core_monthly_usd, t.annual_usd,
         t.one_time_usd, t.first_year_usd, t.databricks_dbu, t.databricks_usd, t.aws_usd, t.pending_items,
         array_join(transform(jj.j.pending, x -> concat(x.component_id, ': ', x.reason)), '; '), t.status,
         array_join(transform(jj.j.areas, x -> concat(x.area, ': ', x.state)), '; '),
         jj.j.confidence.rating, jj.j.confidence.reason, jj.j.status, array_join(jj.j.errors, '; '), replace(jj.j.next_step, '<SCHEMA>.', '__FQ__.'), jj.j.header.calculator_version,
         jj.j.header.rate_card_source, jj.j.disclaimer
  FROM jj LATERAL VIEW OUTER explode(jj.j.totals) x AS t""")
stmts.append(f"""CREATE OR REPLACE FUNCTION __FQ__.dcp_calc_line_items({ARGS}, p_scenario STRING DEFAULT NULL)
RETURNS TABLE(use_case_id STRING, scenario STRING, component_id STRING, engine STRING, description STRING, quantity DOUBLE, unit STRING,
              rate DOUBLE, rate_status STRING, rate_source STRING, cost_usd DOUBLE, recurrence STRING, treatment STRING, evidence STRING,
              basis STRING, formula STRING, warnings STRING)
COMMENT 'DCP CALCULATOR - line items: one row per priced or pending cost (quantity x rate = cost_usd; PENDING lines have no cost and are not counted). p_scenario filters to LOW / EXPECTED / HIGH / STRESS. Quote rate, rate_status and rate_source from here; never change them. {WHO}'
RETURN
  SELECT r.use_case_id, l.scenario, l.component_id, l.engine, l.description, l.quantity, l.unit, l.rate, l.rate_status, l.rate_source,
         l.cost_usd, l.recurrence, l.treatment, l.evidence, l.basis, l.formula, l.warnings
  FROM {CALL} r
  LATERAL VIEW explode(from_json(r.result, '{RESULT}').line_items) x AS l
  WHERE {N('p_scenario')} IS NULL OR l.scenario = upper(p_scenario)""")
stmts.append(f"""CREATE OR REPLACE FUNCTION __FQ__.dcp_calc_details({ARGS})
RETURNS TABLE(use_case_id STRING, section STRING, component_id STRING, item STRING, detail STRING)
COMMENT 'DCP CALCULATOR - explanation: section = SUMMARY (the calculator plain-language summary), CONFIDENCE (rating + reason), PENDING (what could not be priced and why), COMPUTE_DECISION (selected compute, alternative, confidence, status), ASSUMPTION (each non-confirmed input and its basis), WARNING, NOTE, SCOPE_INCLUDED, SCOPE_EXCLUDED, AREA (each calculator area and its state), RATE (rates used and their source), DISCLAIMER, ERROR (validation). {WHO}'
RETURN
  WITH j AS (SELECT r.use_case_id, from_json(r.result, '{RESULT}') AS j FROM {CALL} r)
  SELECT use_case_id, 'SUMMARY', NULL, NULL, j.summary FROM j WHERE j.summary IS NOT NULL
  UNION ALL SELECT use_case_id, 'CONFIDENCE', NULL, j.confidence.rating, j.confidence.reason FROM j WHERE j.confidence IS NOT NULL
  UNION ALL SELECT use_case_id, 'PENDING', p.component_id, NULL, p.reason FROM j LATERAL VIEW explode(j.pending) x AS p
  UNION ALL SELECT use_case_id, 'COMPUTE_DECISION', d.component_id, d.selected,
         concat('alternative ', coalesce(d.alternative, '-'), '; confidence ', d.confidence, '; status ', d.status,
                '; streaming ', d.streaming_decision, '; eligible ', d.eligible) FROM j LATERAL VIEW explode(j.compute_decisions) x AS d
  UNION ALL SELECT use_case_id, 'ASSUMPTION', NULL, NULL, a FROM j LATERAL VIEW explode(j.assumptions) x AS a
  UNION ALL SELECT use_case_id, 'WARNING', NULL, NULL, w FROM j LATERAL VIEW explode(j.warnings) x AS w
  UNION ALL SELECT use_case_id, 'NOTE', NULL, NULL, n FROM j LATERAL VIEW explode(j.notes) x AS n
  UNION ALL SELECT use_case_id, 'SCOPE_INCLUDED', NULL, NULL, s FROM j LATERAL VIEW explode(j.scope.included) x AS s
  UNION ALL SELECT use_case_id, 'SCOPE_EXCLUDED', NULL, NULL, s FROM j LATERAL VIEW explode(j.scope.excluded) x AS s
  UNION ALL SELECT use_case_id, 'RATE', NULL, NULL, s FROM j LATERAL VIEW explode(j.scope.rates_used) x AS s
  UNION ALL SELECT use_case_id, 'AREA', a.area, a.state, NULL FROM j LATERAL VIEW explode(j.areas) x AS a
  UNION ALL SELECT use_case_id, 'ERROR', NULL, NULL, e FROM j LATERAL VIEW explode(j.errors) x AS e
  UNION ALL SELECT use_case_id, 'NEXT_STEP', NULL, NULL, replace(j.next_step, '<SCHEMA>.', '__FQ__.') FROM j WHERE j.next_step IS NOT NULL
  UNION ALL SELECT use_case_id, 'DISCLAIMER', NULL, NULL, j.disclaimer FROM j""")
q = lambda v: "NULL" if v is None else "'" + str(v).replace("\\", "\\\\").replace("'", "''") + "'"
INTAKE = ",\n    ".join("(" + ", ".join(q(v) for v in r) + ")" for r in adapter_module.intake_questions(m))
stmts.append(f"""CREATE OR REPLACE FUNCTION __FQ__.dcp_intake_questions(p_area STRING DEFAULT NULL)
RETURNS TABLE(area STRING, field STRING, type STRING, requirement STRING, default_value STRING, question STRING)
COMMENT 'DCP GUIDED INTAKE - request fields and REQUIRED/DEFAULT/OPTIONAL questions from the calculator schema. p_area is an area id: processing, sql, transfer, storage, model_endpoints, or one_time_model_jobs; use processing for scheduled batch and streaming workloads, not the workload type as p_area. Show defaults to users. Use after discovery or when no facts are provided; dcp_check_inputs returns exact missing-input questions for partially supplied requests.'
RETURN
  SELECT * FROM VALUES
    {{INTAKE}}
    AS v(area, field, type, requirement, default_value, question)
  WHERE {N('p_area')} IS NULL OR area = lower(trim(p_area))""".replace("{INTAKE}", INTAKE))
open(os.path.join(ROOT, "sql", "06_dcp_calculator.sql"), "w").write("\n-- @@\n".join(stmts) + "\n")

# ---- rate card seed = the calculator's reference registry; Databricks DBU rows are re-priced by the setup notebook / notebook 09 ----
BILLING_SKU = {"ENTERPRISE_JOBS_SERVERLESS": "ENTERPRISE_JOBS_SERVERLESS_COMPUTE", "SQL_PRO": "ENTERPRISE_SQL_PRO_COMPUTE",
               "ENTERPRISE_ALL_PURPOSE_COMPUTE": "ENTERPRISE_ALL_PURPOSE_COMPUTE",
               "ENTERPRISE_ALL_PURPOSE_SERVERLESS_COMPUTE": "ENTERPRISE_ALL_PURPOSE_SERVERLESS_COMPUTE",
               "ENTERPRISE_SERVERLESS_REAL_TIME_INFERENCE": "ENTERPRISE_SERVERLESS_REAL_TIME_INFERENCE"}
open(os.path.join(ROOT, "calculator", "rate_registry_seed.json"), "w").write(
    __import__("json").dumps({"calculator_version": VERSION, "billing_sku": BILLING_SKU,
                              "rows": [dataclasses.asdict(r) for r in m.DEFAULT_RATE_REGISTRY]}, indent=1))
sql_bytes = os.path.getsize(os.path.join(ROOT, "sql", "06_dcp_calculator.sql"))
print(f"calculator v{VERSION} key {KEY}: wrote sql/06_dcp_calculator.sql ({len(stmts)} statements, {sql_bytes} bytes; Python loader {len(LOADER.encode('utf-8'))} bytes) and calculator/rate_registry_seed.json")
