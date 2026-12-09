-- Run as a scheduled SQL task. All raw activity/transcript objects require restricted grants.
-- No SELECT *: persist only the explicitly approved activity fields and stable identity metadata.
SELECT assert_true(length(:source_workspace_id) > 0 AND length(:source_agent_id) = 32,
                   'Configure workspace and agent IDs'),
       assert_true(cast(:retention_days AS INT) BETWEEN 1 AND 365, 'Invalid retention');

CREATE TABLE IF NOT EXISTS IDENTIFIER(:activity_table)
USING DELTA
AS SELECT
  sha2(to_json(named_struct('account', a.account_id, 'workspace', a.workspace_id,
    'request', a.request_id, 'time', a.event_time, 'action', a.action_name,
    'params', map_from_entries(array_sort(map_entries(a.request_params))), 'code', a.response.status_code)), 256) AS audit_event_key,
  a.event_time, a.event_date, a.account_id, a.workspace_id, a.request_id,
  a.user_identity.email AS user_email, a.action_name, a.request_params,
  a.response.status_code AS status_code,
  a.request_params.space_id AS agent_id, current_timestamp() AS retrieved_at
FROM system.access.audit AS a WHERE false;

MERGE INTO IDENTIFIER(:activity_table) AS t
USING (
  SELECT audit_event_key, event_time, event_date, account_id, workspace_id, request_id,
         user_email, action_name, request_params, status_code, agent_id, retrieved_at
  FROM (SELECT
    sha2(to_json(named_struct('account', a.account_id, 'workspace', a.workspace_id,
      'request', a.request_id, 'time', a.event_time, 'action', a.action_name,
      'params', map_from_entries(array_sort(map_entries(a.request_params))), 'code', a.response.status_code)), 256) AS audit_event_key,
    a.event_time, a.event_date, a.account_id, a.workspace_id, a.request_id,
    a.user_identity.email AS user_email, a.action_name, a.request_params,
    a.response.status_code AS status_code,
    a.request_params.space_id AS agent_id, current_timestamp() AS retrieved_at
  FROM system.access.audit AS a
  WHERE a.service_name = 'aibiGenie'
    AND a.action_name IN ('genieStartConversationMessage', 'genieCreateConversationMessage',
                          'genieCreateAgenticResponse', 'createAgenticResponse')
    AND cast(a.workspace_id AS STRING) = :source_workspace_id
    AND a.request_params.space_id = :source_agent_id
    AND a.event_date >= date_sub(current_date(), cast(:retention_days AS INT))
    AND a.event_time >= timestampadd(DAY, -cast(:retention_days AS INT), current_timestamp())
  ) AS scoped_events
  QUALIFY row_number() OVER (PARTITION BY audit_event_key ORDER BY retrieved_at DESC) = 1
) AS s ON t.audit_event_key = s.audit_event_key
WHEN MATCHED THEN UPDATE SET *
WHEN NOT MATCHED THEN INSERT *;

DELETE FROM IDENTIFIER(:activity_table)
WHERE event_time < timestampadd(DAY, -cast(:retention_days AS INT), current_timestamp());
