# Databricks notebook source
# MAGIC %md
# MAGIC # DCP Genie feedback-driven instruction optimization
# MAGIC Opt-in GEPA run. Imports rated Genie conversations and additional unrated examples,
# MAGIC evaluates candidate instructions on an isolated clone, and logs a candidate to MLflow.
# MAGIC It does not promote a candidate to the source agent or change calculator/rate data.

# COMMAND ----------
import json
from pathlib import Path
import sys

for key, default in {
    'source_space_id':'',
    'experiment_path':'',
    'prompt_name':'',
    'reflection_model':'',
    'max_metric_calls':'',
}.items():
    dbutils.widgets.text(key, default)
params={key:dbutils.widgets.get(key).strip() for key in
        ['source_space_id','experiment_path','prompt_name','reflection_model','max_metric_calls']}
if not all(params.values()):
    raise ValueError('Provide source_space_id, experiment_path, prompt_name, reflection_model and max_metric_calls through widgets or bundle variables')
if not params['source_space_id'] or len(params['prompt_name'].split('.')) != 3:
    raise ValueError('Set source_space_id and a catalog.schema.prompt_name in an authorized UC schema')
if int(params['max_metric_calls']) <= 0:
    raise ValueError('max_metric_calls must be positive')
root=Path.cwd().parent
sys.path[:0]=[str(root/'scripts'),str(root/'regression')]
from genie_gepa import run
summary=run(params['source_space_id'],params['experiment_path'],params['prompt_name'],
            params['reflection_model'],int(params['max_metric_calls']))
dbutils.notebook.exit(json.dumps(summary))
