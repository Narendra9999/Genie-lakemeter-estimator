"""Dashboard lifecycle and environment isolation without remote calls."""
import json
from pathlib import Path
import sys
from types import SimpleNamespace as Obj
from unittest.mock import Mock
import unittest
sys.path.insert(0, str(Path(__file__).resolve().parents[1]/'scripts'))
from usage_dashboard import deploy


class DashboardJobTests(unittest.TestCase):
    def client(self):
        w = Mock()
        w.config.host = 'https://test-workspace.example'
        w.statement_execution.execute_statement.return_value = Obj(
            statement_id='statement', status=Obj(state=Obj(value='SUCCEEDED')))
        w.lakeview.list.return_value = []
        w.lakeview.create.return_value = Obj(dashboard_id='created')
        w.lakeview.update.return_value = Obj(dashboard_id='existing')
        return w

    def run_deploy(self, w, **overrides):
        params = dict(catalog='other_catalog', schema='other_schema', warehouse_id='warehouse',
                      display_name='Configured dashboard', parent_path='/Workspace/Shared/estimator')
        return deploy(w, **(params | overrides))

    def test_new_dashboard_binds_and_validates_every_dataset(self):
        w = self.client()
        result = self.run_deploy(w)
        self.assertEqual(result['action'], 'CREATED')
        self.assertEqual(w.statement_execution.execute_statement.call_count, 9)
        for call in w.statement_execution.execute_statement.call_args_list:
            self.assertEqual(call.kwargs['catalog'], 'other_catalog')
            self.assertEqual(call.kwargs['schema'], 'other_schema')
            self.assertEqual(call.kwargs['warehouse_id'], 'warehouse')
        args = w.lakeview.create.call_args
        self.assertIn('# Configured dashboard', args.args[0].serialized_dashboard)
        self.assertEqual(args.kwargs, {'dataset_catalog':'other_catalog', 'dataset_schema':'other_schema'})
        for ds in json.loads(args.args[0].serialized_dashboard)['datasets']:
            self.assertEqual((ds['catalog'], ds['schema']), ('other_catalog','other_schema'))
            self.assertNotIn('fevm', ''.join(ds['queryLines']))
        w.lakeview.publish.assert_not_called()

    def test_rerun_updates_matching_name_and_normalized_folder(self):
        w = self.client()
        w.lakeview.list.return_value = [Obj(display_name='Configured dashboard',
            path='/Shared/estimator/dashboard.lvdash.json', dashboard_id='existing')]
        self.assertEqual(self.run_deploy(w)['action'], 'UPDATED')
        w.lakeview.create.assert_not_called()
        self.assertEqual(w.lakeview.update.call_args.args[0], 'existing')

    def test_basic_listing_without_paths_fetches_full_metadata(self):
        w = self.client()
        w.lakeview.list.return_value = [Obj(display_name='Configured dashboard', dashboard_id='existing')]
        w.lakeview.get.return_value = Obj(dashboard_id='existing', parent_path='/Shared/estimator')
        self.assertEqual(self.run_deploy(w)['action'], 'UPDATED')
        w.lakeview.get.assert_called_once_with('existing')
        w.lakeview.create.assert_not_called()

    def test_explicit_id_does_not_discover_or_create(self):
        w = self.client()
        self.run_deploy(w, dashboard_id='existing')
        w.lakeview.list.assert_not_called()
        w.lakeview.create.assert_not_called()

    def test_duplicate_matches_require_explicit_selection(self):
        w = self.client()
        row = Obj(display_name='Configured dashboard', path='/Shared/estimator/d.lvdash.json', dashboard_id='existing')
        w.lakeview.list.return_value = [row,row]
        with self.assertRaisesRegex(ValueError, 'Multiple dashboards'):
            self.run_deploy(w)
        w.lakeview.update.assert_not_called()
        w.lakeview.create.assert_not_called()

    def test_failed_dataset_never_mutates_dashboard(self):
        w = self.client()
        w.statement_execution.execute_statement.return_value.status.state.value = 'FAILED'
        with self.assertRaisesRegex(RuntimeError, 'dataset validation failed'):
            self.run_deploy(w)
        w.lakeview.update.assert_not_called()
        w.lakeview.create.assert_not_called()

    def test_invalid_identifier_fails_before_querying(self):
        w = self.client()
        with self.assertRaises(ValueError):
            self.run_deploy(w, schema='schema;DROP')
        w.statement_execution.execute_statement.assert_not_called()
