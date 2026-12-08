# Databricks notebook source
# MAGIC %md
# MAGIC # Refresh DCP rates
# MAGIC Databricks DBU prices come from the selected system billing table. Active regional prices are preferred, then active generic, latest expired regional and latest expired generic. Fallbacks are provisional, not governed; missing or conflicting prices stay PENDING. AWS rates retain their calculator-registry basis.

# COMMAND ----------
import json
import re

dbutils.widgets.text("catalog", "", "Catalog")
dbutils.widgets.text("schema", "dcp_estimator", "Schema")
dbutils.widgets.dropdown("rate_source", "ACCOUNT_PRICES", ["ACCOUNT_PRICES", "LIST_PRICES"], "Billing source")
dbutils.widgets.text("sku_region", "US_EAST_N_VIRGINIA", "Billing SKU suffix")
parts = [dbutils.widgets.get(key).strip() for key in ("catalog", "schema")]
if not all(re.fullmatch(r"[A-Za-z_][A-Za-z0-9_]*", part) for part in parts):
    raise ValueError("Provide catalog and schema as simple SQL identifiers")
FQ = ".".join(parts)

# COMMAND ----------
SEED = json.loads('{"calculator_version": "4.0.2", "billing_sku": {"ENTERPRISE_JOBS_SERVERLESS": "ENTERPRISE_JOBS_SERVERLESS_COMPUTE", "SQL_PRO": "ENTERPRISE_SQL_PRO_COMPUTE", "ENTERPRISE_ALL_PURPOSE_COMPUTE": "ENTERPRISE_ALL_PURPOSE_COMPUTE", "ENTERPRISE_ALL_PURPOSE_SERVERLESS_COMPUTE": "ENTERPRISE_ALL_PURPOSE_SERVERLESS_COMPUTE", "ENTERPRISE_SERVERLESS_REAL_TIME_INFERENCE": "ENTERPRISE_SERVERLESS_REAL_TIME_INFERENCE"}, "rows": [{"provider": "DATABRICKS", "service": "JOBS", "sku": "ENTERPRISE_JOBS_SERVERLESS", "unit": "DBU", "region": "US_EAST_1", "rate": 0.3465, "status": "GOVERNED", "source": "system.billing.account_prices", "effective_start": "2026-01-01", "effective_end": null, "observed_rate": null, "notes": ""}, {"provider": "DATABRICKS", "service": "SQL", "sku": "SQL_PRO", "unit": "DBU", "region": "US_EAST_1", "rate": 0.4235, "status": "GOVERNED", "source": "system.billing.account_prices", "effective_start": "2026-01-01", "effective_end": null, "observed_rate": null, "notes": ""}, {"provider": "DATABRICKS", "service": "ALL_PURPOSE", "sku": "ENTERPRISE_ALL_PURPOSE_COMPUTE", "unit": "DBU", "region": "US_EAST_1", "rate": 0.5005, "status": "GOVERNED", "source": "system.billing.account_prices", "effective_start": "2026-01-01", "effective_end": null, "observed_rate": null, "notes": ""}, {"provider": "DATABRICKS", "service": "ALL_PURPOSE", "sku": "ENTERPRISE_ALL_PURPOSE_SERVERLESS_COMPUTE", "unit": "DBU", "region": "US_EAST_1", "rate": 0.7315, "status": "GOVERNED", "source": "system.billing.account_prices", "effective_start": "2026-01-01", "effective_end": null, "observed_rate": null, "notes": ""}, {"provider": "DATABRICKS", "service": "FOUNDATION_MODEL_API", "sku": "ENTERPRISE_SERVERLESS_REAL_TIME_INFERENCE", "unit": "DBU", "region": "US_EAST_1", "rate": 0.07, "status": "REFERENCE_ONLY", "source": "Databricks public pricing cross-check", "effective_start": "2026-09-21", "effective_end": null, "observed_rate": null, "notes": "Model account rate $0.07/DBU is a planning fallback until the exact account rate is resolved."}, {"provider": "AWS", "service": "DATASYNC", "sku": "DataSync-Bytes", "unit": "GB", "region": "US_EAST_1", "rate": 0.0125, "status": "VALIDATED_OBSERVED", "source": "Cloudability validated sample", "effective_start": "2026-08-01", "effective_end": null, "observed_rate": 0.0095, "notes": ""}, {"provider": "AWS", "service": "S3", "sku": "TimedStorage-ByteHrs", "unit": "GB_MONTH", "region": "US_EAST_1", "rate": 0.023, "status": "REFERENCE_ONLY", "source": "AWS S3 Standard list planning rate", "effective_start": "2026-08-01", "effective_end": null, "observed_rate": 0.02105655, "notes": "S3 storage uses the $0.023 list rate (matches the presented SEND figure); Cloudability observed $0.0211. Standard to be decided."}, {"provider": "AWS", "service": "S3", "sku": "Requests-Tier1", "unit": "REQUEST_1000", "region": "US_EAST_1", "rate": 0.005, "status": "VALIDATED_OBSERVED", "source": "Cloudability August 2026 export", "effective_start": "2026-08-01", "effective_end": null, "observed_rate": 0.0038, "notes": "Write, copy, list requests."}, {"provider": "AWS", "service": "S3", "sku": "Requests-Tier2", "unit": "REQUEST_1000", "region": "US_EAST_1", "rate": 0.0004, "status": "VALIDATED_OBSERVED", "source": "Cloudability August 2026 export", "effective_start": "2026-08-01", "effective_end": null, "observed_rate": 0.000304, "notes": "Read requests."}, {"provider": "AWS", "service": "KMS", "sku": "KMS-Requests", "unit": "REQUEST_10000", "region": "US_EAST_1", "rate": 0.03, "status": "VALIDATED_OBSERVED", "source": "Cloudability validated sample", "effective_start": "2026-08-01", "effective_end": null, "observed_rate": 0.0228, "notes": ""}, {"provider": "AWS", "service": "KMS", "sku": "KMS-Keys", "unit": "KEY_MONTH", "region": "US_EAST_1", "rate": 1.0, "status": "VALIDATED_OBSERVED", "source": "Cloudability validated sample", "effective_start": "2026-08-01", "effective_end": null, "observed_rate": 0.76, "notes": ""}]}')
"""Refresh the DCP rate card; missing or ambiguous DBU prices remain pending."""
import re


def refresh_rates(spark, fq, seed, rate_source, sku_region):
    if rate_source not in ('ACCOUNT_PRICES', 'LIST_PRICES'):
        raise ValueError('rate_source must be ACCOUNT_PRICES or LIST_PRICES')
    if not re.fullmatch(r'[A-Z0-9_]+', sku_region):
        raise ValueError('sku_region must be a billing SKU suffix')
    table = 'system.billing.account_prices' if rate_source == 'ACCOUNT_PRICES' else 'system.billing.list_prices'
    price = 'pricing.default' if rate_source == 'ACCOUNT_PRICES' else 'coalesce(pricing.effective_list.default, pricing.default)'
    live = {}
    for sku, billing_sku in seed['billing_sku'].items():
        name = billing_sku + '_' + sku_region
        candidates = spark.sql(f"""
            WITH eligible AS (
              SELECT DISTINCT CAST({price} AS DOUBLE) AS rate, upper(sku_name) AS billing_sku,
                     CAST(price_start_time AS STRING) AS started,
                     CAST(price_end_time AS STRING) AS ended,
                     CASE WHEN price_end_time IS NULL OR price_end_time > current_timestamp()
                          THEN CASE WHEN upper(sku_name) = '{name}' THEN 0 ELSE 1 END
                          ELSE CASE WHEN upper(sku_name) = '{name}' THEN 2 ELSE 3 END END AS priority
              FROM {table}
              WHERE upper(sku_name) IN ('{name}', '{billing_sku}') AND upper(cloud) = 'AWS'
                AND usage_unit = 'DBU' AND currency_code = 'USD'
                AND price_start_time <= current_timestamp()
                AND {price} IS NOT NULL AND {price} >= 0
            ), ranked AS (
              SELECT *, dense_rank() OVER (ORDER BY priority,
                CASE WHEN priority >= 2 THEN ended END DESC,
                CASE WHEN priority >= 2 THEN started END DESC) AS preference
              FROM eligible
            )
            SELECT rate, billing_sku, started, ended, priority FROM ranked WHERE preference = 1
        """).collect()
        # Equal-price duplicate records are usable; conflicting top-ranked prices are not.
        values = {r[0] for r in candidates}
        selected = sorted(candidates, key=lambda r: (str(r[2]), str(r[3])), reverse=True)[0] if len(values) == 1 else None
        live[sku] = (selected, name, len(values))
    rows = []
    for original in seed['rows']:
        row = dict(original)
        billing_sku = None
        if row['provider'] == 'DATABRICKS' and row['unit'] == 'DBU':
            selected, requested_sku, count = live.get(row['sku'], (None, None, 0)) if row['region'] == 'US_EAST_1' else (None, None, 0)
            rate, billing_sku, started, ended, priority = selected if selected else (None, requested_sku, None, None, None)
            fallback = priority is not None and priority > 0
            notes = []
            if fallback:
                notes.append('PROVISIONAL estimate, not a governed estimate: fallback price used')
                if priority >= 2:
                    notes.append('latest expired corresponding price')
                if priority in (1, 3):
                    notes.append('generic SKU instead of region-specific SKU')
            if selected:
                notes.append(f'Selected {billing_sku}; source validity {started} to {ended or "open"}')
            if rate_source == 'LIST_PRICES':
                notes.append('List price used for testing; not governed account pricing.')
            row.update(observed_rate=row['rate'], rate=rate,
                       status=('GOVERNED' if rate_source == 'ACCOUNT_PRICES' and not fallback else 'REFERENCE_ONLY') if rate is not None else 'PENDING',
                       source=table if rate is not None else f'{table}: {count} preferred prices for {requested_sku} (exactly one required)',
                       # Snapshot validity is distinct from the original billing row's validity,
                       # which remains in notes; an expired source must still be priceable here.
                       effective_start='2026-01-01', effective_end=None,
                       notes='; '.join(notes))
        rows.append(tuple(row.get(field) for field in ('provider', 'service', 'sku', 'unit', 'region', 'rate', 'status', 'source', 'effective_start', 'effective_end', 'observed_rate', 'notes')) + (billing_sku,))
    frame = spark.createDataFrame(rows, 'provider string, service string, sku string, unit string, region string, rate double, status string, source string, effective_start string, effective_end string, observed_rate double, notes string, billing_sku string')
    frame.selectExpr('*', 'current_timestamp() AS refreshed_at').write.mode('overwrite').option('overwriteSchema', 'true').saveAsTable(f'{fq}.dcp_rate_card')

refresh_rates(spark, FQ, SEED, dbutils.widgets.get("rate_source"), dbutils.widgets.get("sku_region").strip().upper())
display(spark.sql(f"SELECT provider, sku, rate, status, source FROM {FQ}.dcp_rate_card ORDER BY provider, sku"))
