# Databricks notebook source
# MAGIC %md
# MAGIC # Usage Analytics — aggregate reporting surface
# COMMAND ----------
from pathlib import Path
import re
for k in ["monitoring_catalog","monitoring_schema","reporting_catalog","reporting_schema"]:
    dbutils.widgets.text(k,"")
p={k:dbutils.widgets.get(k).strip() for k in ["monitoring_catalog","monitoring_schema","reporting_catalog","reporting_schema"]}
if not all(re.fullmatch(r"[A-Za-z_][A-Za-z0-9_]*",v) for v in p.values()):
    raise ValueError("Configure existing restricted monitoring and approved aggregate reporting schemas")
source=p["monitoring_catalog"]+"."+p["monitoring_schema"]
target=p["reporting_catalog"]+"."+p["reporting_schema"]
for statement in (Path.cwd().parent/"sql/16_genie_usage_views.sql").read_text().split("-- @@"):
    spark.sql(statement.replace("__MONITORING__",source).replace("__REPORTING__",target))
dbutils.notebook.exit("Usage Analytics aggregate views refreshed; no raw grants added")
