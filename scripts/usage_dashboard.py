"""Validate aggregate datasets, then create/update an unpublished usage dashboard."""
import json
import re
import time
from build_usage_dashboard import build


def _folder(path):
    value = (path or '').removeprefix('/Workspace').rstrip('/')
    return value or '/'


def deploy(w, *, catalog, schema, warehouse_id, display_name, parent_path,
           dashboard_id='', timeout_seconds=300, poll_seconds=2):
    from databricks.sdk.service.dashboards import Dashboard

    if not all(re.fullmatch(r'[A-Za-z_][A-Za-z0-9_]*', v) for v in (catalog, schema)):
        raise ValueError('Provide reporting catalog/schema as simple SQL identifiers')
    if not warehouse_id or not display_name or not parent_path.startswith('/'):
        raise ValueError('Provide warehouse_id, display_name and an absolute parent_path')
    if timeout_seconds <= 0:
        raise ValueError('timeout_seconds must be positive')
    dashboard = build(title=display_name)
    # Keep portable bare view names; bind each dataset to this deployment context.
    for dataset in dashboard['datasets']:
        dataset.update(catalog=catalog, schema=schema)
        response = w.statement_execution.execute_statement(
            statement=''.join(dataset['queryLines']), warehouse_id=warehouse_id,
            catalog=catalog, schema=schema, wait_timeout='10s', row_limit=1)
        deadline = time.monotonic() + timeout_seconds
        while True:
            state = response.status.state.value
            if state == 'SUCCEEDED':
                break
            if state in {'FAILED', 'CANCELED', 'CLOSED'}:
                raise RuntimeError('Dashboard dataset validation failed: '+dataset['name'])
            if time.monotonic() >= deadline:
                w.statement_execution.cancel_execution(response.statement_id)
                raise RuntimeError('Dashboard dataset validation timed out: '+dataset['name'])
            time.sleep(poll_seconds)
            response = w.statement_execution.get_statement(response.statement_id)

    if not dashboard_id:
        matches = []
        for candidate in w.lakeview.list(show_trashed=False):
            if candidate.display_name != display_name:
                continue
            # BASIC list results omit path/parent_path; GET is required for folder identity.
            if not getattr(candidate, 'path', None) and not getattr(candidate, 'parent_path', None):
                candidate = w.lakeview.get(candidate.dashboard_id)
            folder = getattr(candidate, 'parent_path', None) or (candidate.path or '').rsplit('/', 1)[0]
            if _folder(folder) == _folder(parent_path):
                matches.append(candidate)
        if len(matches) > 1:
            raise ValueError('Multiple dashboards match this name/folder; configure dashboard_id')
        if matches:
            dashboard_id = matches[0].dashboard_id
    body = Dashboard(display_name=display_name, warehouse_id=warehouse_id,
                     serialized_dashboard=json.dumps(dashboard))
    context = {'dataset_catalog': catalog, 'dataset_schema': schema}
    if dashboard_id:
        result = w.lakeview.update(dashboard_id, body, **context)
        action = 'UPDATED'
    else:
        body.parent_path = parent_path
        result = w.lakeview.create(body, **context)
        action = 'CREATED'
    return {'dashboard_id': result.dashboard_id, 'action': action,
            'status': 'DRAFT', 'validated_datasets': len(dashboard['datasets']),
            'url': w.config.host.rstrip('/')+'/sql/dashboardsv3/'+result.dashboard_id}
