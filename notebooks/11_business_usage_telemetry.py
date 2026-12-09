# Databricks notebook source
# MAGIC %md
# MAGIC # Archive API-visible Genie conversations
# MAGIC Restricted monitoring content. Not a guaranteed complete transcript.
# COMMAND ----------
from datetime import datetime, timedelta, timezone
from pathlib import Path
import re
import sys
from databricks.sdk import WorkspaceClient
from delta.tables import DeltaTable

for name, default in {"enabled":"false","source_space_id":"","telemetry_catalog":"","telemetry_schema":"","retention_days":""}.items():
    dbutils.widgets.text(name,default)
p={k:dbutils.widgets.get(k).strip() for k in ["enabled","source_space_id","telemetry_catalog","telemetry_schema","retention_days"]}
if p["enabled"].lower() != "true":
    dbutils.notebook.exit("Conversation archive disabled; no source content read")
for name in ["telemetry_catalog","telemetry_schema"]:
    if not re.fullmatch(r"[A-Za-z_][A-Za-z0-9_]*",p[name]):
        raise ValueError("Configure an existing restricted monitoring catalog/schema")
if not re.fullmatch(r"[a-fA-F0-9]{32}",p["source_space_id"]):
    raise ValueError("Configure source_space_id")
if not p["retention_days"]:
    raise ValueError("Provide retention_days through the notebook widget or bundle variable telemetry_retention_days")
retention=int(p["retention_days"])
if not 1 <= retention <= 365:
    raise ValueError("Retention must be 1..365 days")
sys.path.insert(0,str(Path.cwd().parent/"scripts"))
from business_telemetry import collect
now=datetime.now(timezone.utc)
try:
    messages,items=collect(WorkspaceClient(),p["source_space_id"],now-timedelta(days=retention),now)
except Exception:
    raise RuntimeError("Genie archive source collection failed; batch not published. Check access, pagination and source availability through approved operational monitoring.") from None
fq=p["telemetry_catalog"]+"."+p["telemetry_schema"]
common="content_json string, status string, source_time timestamp, source_time_basis string, retrieved_at timestamp, first_seen_at timestamp"
for suffix,rows,schema,key in [
    ("messages",messages,"agent_id string, conversation_id string, message_id string, "+common,"message_id"),
    ("items",items,"agent_id string, conversation_id string, item_id string, item_type string, role string, "+common,"item_id")]:
    table=fq+".genie_conversation_"+suffix
    spark.sql("CREATE TABLE IF NOT EXISTS "+table+" ("+schema+") USING DELTA")
    if rows:
        frame=spark.createDataFrame(rows,schema).dropDuplicates(["agent_id","conversation_id",key])
        updates={c:"s."+c for c in frame.columns if c!="first_seen_at"}
        (DeltaTable.forName(spark,table).alias("t")
            .merge(frame.alias("s"),f"t.agent_id=s.agent_id AND t.conversation_id=s.conversation_id AND t.{key}=s.{key}")
            .whenMatchedUpdate(set=updates).whenNotMatchedInsertAll().execute())
    spark.sql("DELETE FROM "+table+" WHERE source_time < current_timestamp() - INTERVAL "+str(retention)+" DAYS")
# Categorical evidence only; stakeholder datasets never include transcript content.
from usage_outcomes import project
metrics=project(messages,items)
metric_schema="event_key string, agent_id string, conversation_id string, message_id string, event_time timestamp, is_estimate_request boolean, detection_basis string, outcome string, failure_category string, observed_errors array<string>, workload_patterns array<string>, validation_issues array<string>, validation_fields array<string>, genie_status string, evidence_coverage string"
metric_table=fq+".dcp_estimate_usage_events"
spark.sql("CREATE TABLE IF NOT EXISTS "+metric_table+" ("+metric_schema+") USING DELTA")
if metrics:
    metric_frame=spark.createDataFrame(metrics,metric_schema).dropDuplicates(["event_key"])
    (DeltaTable.forName(spark,metric_table).alias("t").merge(metric_frame.alias("s"),"t.event_key=s.event_key")
        .whenMatchedUpdateAll().whenNotMatchedInsertAll().execute())
spark.sql("DELETE FROM "+metric_table+" WHERE event_time < current_timestamp() - INTERVAL "+str(retention)+" DAYS")
# Success marker is written only after all archive and evidence tables finish. Tables are not an atomic snapshot.
runs=fq+".genie_archive_runs"
spark.sql("CREATE TABLE IF NOT EXISTS "+runs+" (agent_id string, completed_at timestamp, message_rows bigint, item_rows bigint, coverage string) USING DELTA")
spark.createDataFrame([(p["source_space_id"],datetime.now(timezone.utc),len(messages),len(items),"API_VISIBLE_ONLY")],"agent_id string, completed_at timestamp, message_rows long, item_rows long, coverage string").write.mode("append").saveAsTable(runs)
spark.sql("DELETE FROM "+runs+" WHERE completed_at < current_timestamp() - INTERVAL "+str(retention)+" DAYS")
dbutils.notebook.exit("Genie API-visible archive refreshed; aggregate business metrics refreshed alongside native monitoring")
