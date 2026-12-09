# Databricks notebook source
# MAGIC %md
# MAGIC # Create or update Usage Analytics
# MAGIC Uses the configured aggregate views. Validates every dataset before updating an unpublished draft.
# COMMAND ----------
import json
from pathlib import Path
import sys
from databricks.sdk import WorkspaceClient

names = ['reporting_catalog', 'reporting_schema', 'warehouse_id', 'dashboard_name',
         'dashboard_parent_path', 'dashboard_id', 'query_timeout_seconds']
for name in names:
    dbutils.widgets.text(name, '')
p = {name: dbutils.widgets.get(name).strip() for name in names}
if any(not p[name] for name in names if name != 'dashboard_id'):
    raise ValueError('Provide reporting location, warehouse, dashboard name/folder and query timeout')
sys.path.insert(0, str(Path.cwd().parent/'scripts'))
from usage_dashboard import deploy
result = deploy(WorkspaceClient(), catalog=p['reporting_catalog'], schema=p['reporting_schema'],
                warehouse_id=p['warehouse_id'], display_name=p['dashboard_name'],
                parent_path=p['dashboard_parent_path'], dashboard_id=p['dashboard_id'],
                timeout_seconds=int(p['query_timeout_seconds']))
dbutils.jobs.taskValues.set(key='dashboard_id', value=result['dashboard_id'])
dbutils.jobs.taskValues.set(key='dashboard_url', value=result['url'])
dbutils.notebook.exit(json.dumps(result))
