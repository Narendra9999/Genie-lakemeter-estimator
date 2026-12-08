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
