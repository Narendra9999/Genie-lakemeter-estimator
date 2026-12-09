"""Validate the deployable dashboard's dataset/encoding and privacy contracts."""
import importlib.util
import json
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
spec = importlib.util.spec_from_file_location('usage_dashboard', ROOT/'scripts/build_usage_dashboard.py')
module = importlib.util.module_from_spec(spec)
spec.loader.exec_module(module)


def test_deployed_artifact_matches_builder():
    assert json.loads((ROOT/'dashboards/dcp_usage_analytics.lvdash.json').read_text()) == module.build()


def test_dashboard_reads_aggregate_views_only():
    dashboard = module.build()
    for dataset in dashboard['datasets']:
        query = ''.join(dataset['queryLines'])
        assert 'FROM dcp_usage_' in query
        for restricted in ('content_json', 'user_email', 'request_params', 'conversation_id', 'genie_conversation_'):
            assert restricted not in query
        assert 'fevm_catalog_naren' not in query


def test_widget_fields_and_supported_versions():
    dashboard = module.build()
    datasets = {d['name'] for d in dashboard['datasets']}
    def fields(value):
        if isinstance(value, dict):
            if 'fieldName' in value:
                yield value['fieldName']
            for v in value.values():
                yield from fields(v)
        elif isinstance(value, list):
            for v in value:
                yield from fields(v)
    for entry in dashboard['pages'][0]['layout']:
        widget = entry['widget']
        if 'spec' not in widget:
            continue
        query = widget['queries'][0]['query']
        assert query['datasetName'] in datasets
        available = {f['name'] for f in query['fields']}
        assert set(fields(widget['spec'])).issubset(available)
        spec = widget['spec']
        assert spec['version'] == (3 if spec['widgetType'] in ('line', 'bar') else 2)
        pos = entry['position']
        assert pos['x'] + pos['width'] <= 12
