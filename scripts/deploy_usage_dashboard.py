"""Validate aggregate dataset queries and create/update a draft Usage Analytics dashboard.

No publication or grants. Pass an explicitly selected Databricks CLI profile.
"""
import argparse
import json
import subprocess
import time
from build_usage_dashboard import build


def deploy(args):
    def cli(*command):
        result = subprocess.run(['databricks', *command, '--profile', args.profile, '--output', 'json'], capture_output=True, text=True)
        if result.returncode:
            raise RuntimeError(result.stderr)
        return json.loads(result.stdout)

    dashboard = build(title=args.display_name)
    for dataset in dashboard['datasets']:
        result = cli('api', 'post', '/api/2.0/sql/statements', '--json', json.dumps({
            'warehouse_id': args.warehouse_id, 'catalog': args.catalog, 'schema': args.schema,
            'statement': ''.join(dataset['queryLines']), 'wait_timeout': '10s'}))
        deadline = time.monotonic() + 300
        while result['status']['state'] not in ('SUCCEEDED', 'FAILED', 'CANCELED', 'CLOSED'):
            if time.monotonic() >= deadline:
                cli('api', 'post', '/api/2.0/sql/statements/'+result['statement_id']+'/cancel')
                raise RuntimeError('Dataset validation timed out: '+dataset['name'])
            time.sleep(2)
            result = cli('api', 'get', '/api/2.0/sql/statements/'+result['statement_id'])
        if result['status']['state'] != 'SUCCEEDED':
            raise RuntimeError('Dataset validation failed: '+dataset['name']+' '+json.dumps(result['status']))
        # Do not print result rows or source contents.
        print('Validated '+dataset['name'], flush=True)

    command = ['lakeview', 'update', args.dashboard_id] if args.dashboard_id else ['lakeview', 'create']
    command += ['--display-name', args.display_name, '--warehouse-id', args.warehouse_id,
                '--dataset-catalog', args.catalog, '--dataset-schema', args.schema,
                '--serialized-dashboard', json.dumps(dashboard)]
    if args.parent_path:
        command += ['--json', json.dumps({'parent_path': args.parent_path})]
    result = cli(*command)
    print(json.dumps({'dashboard_id': result['dashboard_id'], 'path': result.get('path'), 'status': 'DRAFT'}))


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    for name in ('profile', 'catalog', 'schema', 'warehouse-id'):
        parser.add_argument('--'+name, required=True)
    parser.add_argument('--display-name', default='DCP Estimator — Usage Analytics')
    parser.add_argument('--dashboard-id', help='Update this draft rather than create another')
    parser.add_argument('--parent-path', help='Existing workspace folder for a new draft')
    deploy(parser.parse_args())
