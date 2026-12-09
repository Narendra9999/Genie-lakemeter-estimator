-- __MONITORING__ = restricted source schema; __REPORTING__ = approved aggregate schema.
-- Stakeholders receive SELECT on these aggregate views only, never the source tables.
CREATE OR REPLACE VIEW __REPORTING__.dcp_usage_adoption AS
SELECT count(DISTINCT user_email) AS unique_users, count(*) AS audit_activity_events,
       count_if(user_email IS NULL) AS unattributed_activity_events,
       min(event_time) AS window_start, max(event_time) AS last_activity
FROM __MONITORING__.genie_activity;
-- @@
CREATE OR REPLACE VIEW __REPORTING__.dcp_usage_adoption_daily AS
SELECT event_date, count(DISTINCT user_email) AS active_users,
       count(*) AS activity_events, count_if(status_code >= 400) AS api_error_events
FROM __MONITORING__.genie_activity GROUP BY event_date;
-- @@
CREATE OR REPLACE VIEW __REPORTING__.dcp_usage_summary AS
SELECT count(*) AS observed_user_turns,
 count_if(is_estimate_request) AS estimate_requests,
 count_if(outcome='SUCCESS') AS successful_estimates,
 count_if(outcome='INCOMPLETE') AS incomplete_estimates,
 count_if(outcome='FAILURE') AS failed_estimates,
 count_if(outcome='UNVERIFIED') AS unverified_estimates,
 count_if(outcome='IN_PROGRESS') AS in_progress_estimates,
 count_if(is_estimate_request AND detection_basis='INTENT_KEYWORD') AS keyword_detected_requests,
 try_divide(count_if(outcome='SUCCESS'), count_if(outcome IN ('SUCCESS','INCOMPLETE','FAILURE'))) AS known_outcome_success_rate,
 min(event_time) AS window_start, max(event_time) AS last_observed_turn
FROM __MONITORING__.dcp_estimate_usage_events;
-- @@
CREATE OR REPLACE VIEW __REPORTING__.dcp_usage_daily AS
SELECT cast(event_time AS DATE) AS event_date, outcome, count(*) AS requests
FROM __MONITORING__.dcp_estimate_usage_events
WHERE is_estimate_request GROUP BY cast(event_time AS DATE), outcome;
-- @@
CREATE OR REPLACE VIEW __REPORTING__.dcp_usage_failures AS
SELECT cast(event_time AS DATE) AS event_date, outcome, failure_category, count(*) AS affected_requests
FROM __MONITORING__.dcp_estimate_usage_events
WHERE is_estimate_request AND outcome IN ('FAILURE','INCOMPLETE','UNVERIFIED')
GROUP BY cast(event_time AS DATE), outcome, failure_category;
-- @@
CREATE OR REPLACE VIEW __REPORTING__.dcp_usage_workloads AS
SELECT cast(event_time AS DATE) AS event_date, pattern AS workload_pattern, count(*) AS requests
FROM __MONITORING__.dcp_estimate_usage_events LATERAL VIEW explode(workload_patterns) AS pattern
WHERE is_estimate_request GROUP BY cast(event_time AS DATE), pattern;
-- @@
CREATE OR REPLACE VIEW __REPORTING__.dcp_usage_input_quality AS
SELECT cast(event_time AS DATE) AS event_date, issue AS validation_issue, count(*) AS affected_requests
FROM __MONITORING__.dcp_estimate_usage_events LATERAL VIEW explode(validation_issues) AS issue
WHERE is_estimate_request GROUP BY cast(event_time AS DATE), issue;
-- @@
CREATE OR REPLACE VIEW __REPORTING__.dcp_usage_genie_status AS
SELECT cast(event_time AS DATE) AS event_date, genie_status, count(*) AS user_turns
FROM __MONITORING__.dcp_estimate_usage_events GROUP BY cast(event_time AS DATE), genie_status;
-- @@
CREATE OR REPLACE VIEW __REPORTING__.dcp_usage_freshness AS
SELECT max(completed_at) AS last_archive_refresh, max(message_rows) AS max_messages_in_recent_batch
FROM __MONITORING__.genie_archive_runs;
