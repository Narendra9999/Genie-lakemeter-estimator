import json
from pathlib import Path
import sys
import unittest
from datetime import datetime,timezone
ROOT=Path(__file__).resolve().parents[1]
sys.path.insert(0,str(ROOT/'scripts'))
from usage_outcomes import summarize,project,table_rows
NOW=datetime(2026,12,8,tzinfo=timezone.utc)


def call(name='dcp_calc_totals',cid='t',request=None):
    req=request or {'processing':[{'workload_type':'SCHEDULED_BATCH','name':'secret customer','runs_per_month':99887766}]}
    return {'type':'function_call','name':'execute_sql','call_id':cid,'arguments':json.dumps({'sql':"SELECT * FROM c.s."+name+"(p_request => '"+json.dumps(req)+"')"})}


def output(header,values,cid='t',status='completed'):
    return {'type':'function_call_output','call_id':cid,'status':status,
            'output':'| '+' | '.join(header)+' |\n| '+' | '.join(['---']*len(header))+' |\n'+''.join('| '+' | '.join(v)+' |\n' for v in values)}


class UsageOutcomeTests(unittest.TestCase):
    def summarize(self,items=(),status='COMPLETED',text='Estimate this workload'):
        return summarize('agent','conversation','message',NOW,{'status':status,'content':text},items)

    def test_success_requires_complete_calculator_evidence_not_http_or_chat_completion(self):
        complete=output(['request_status','status','scenario'],[['OK','COMPLETE','LOW'],['OK','COMPLETE','HIGH']])
        row=self.summarize([call(),complete])
        self.assertEqual(row['outcome'],'SUCCESS')
        self.assertIsNone(row['failure_category'])
        self.assertEqual(self.summarize([call()])['outcome'],'UNVERIFIED')
        self.assertEqual(self.summarize()['outcome'],'UNVERIFIED')
        self.assertEqual(self.summarize([call(),output(['request_status'],[['OK']])])['outcome'],'UNVERIFIED')

    def test_incomplete_and_input_quality_have_categorical_reasons(self):
        check=call('dcp_check_inputs','c')
        issue=output(['status','issue','field','received'],[['NEEDS_INPUT','MISSING','runtime_hours_expected','secret value']],cid='c')
        row=self.summarize([check,issue]);self.assertEqual(row['outcome'],'INCOMPLETE')
        self.assertEqual(row['failure_category'],'MISSING_INPUT')
        self.assertEqual(row['validation_fields'],['runtime_hours_expected'])
        partial=output(['request_status','status'],[['OK','PARTIAL_PENDING_INPUTS']])
        self.assertEqual(self.summarize([call(),partial])['failure_category'],'PENDING_COST_OR_SCOPE')

    def test_failure_types_and_recovery_are_distinct(self):
        rejected=output(['request_status'],[['REJECTED']])
        self.assertEqual(self.summarize([call(),rejected])['failure_category'],'CALCULATOR_REJECTED')
        failed=output([],[],status='failed')
        row=self.summarize([call(),failed]);self.assertEqual(row['outcome'],'FAILURE')
        self.assertEqual(row['failure_category'],'SQL_EXECUTION')
        success=output(['request_status','status'],[['OK','COMPLETE']])
        recovered=self.summarize([call(),failed,success])
        self.assertEqual(recovered['outcome'],'SUCCESS')
        self.assertEqual(recovered['observed_errors'],['SQL_EXECUTION'])
        self.assertEqual(self.summarize(status='FAILED')['failure_category'],'AGENT_EXECUTION')

    def test_workload_patterns_are_allowlisted_not_sensitive_user_labels(self):
        request={'processing':[{'workload_type':'SCHEDULED_BATCH'},{'workload_type':'private-model'}],
                 'sql':{'concurrent_users':12},'storage':{'retained_tb':98765432},
                 'transfer':{'status':'NOT_APPLICABLE'},'model_endpoints':[{'model':'sensitive-model'}]}
        row=self.summarize([call(request=request)])
        self.assertEqual(row['workload_patterns'],['MODEL_API_RECURRING','S3_KMS','SCHEDULED_BATCH','SQL_REPORTING'])
        encoded=json.dumps(row,default=str)
        for value in ['private-model','sensitive-model','98765432','concurrent_users']:
            self.assertNotIn(value,encoded)

    def test_raw_values_and_unknown_issue_labels_never_enter_dashboard_metrics(self):
        bad=output(['status','issue','field'],[['NEEDS_INPUT','secret issue','secret field']],'t')
        row=self.summarize([call('dcp_check_inputs'),bad])
        self.assertEqual(row['validation_issues'],['OTHER'])
        self.assertEqual(row['validation_fields'],['OTHER'])
        encoded=json.dumps(row,default=str)
        self.assertNotIn('secret',encoded);self.assertNotIn('99887766',encoded)

    def test_not_estimate_and_in_progress_are_not_failures(self):
        self.assertEqual(self.summarize(text='Hello')['outcome'],'NOT_ESTIMATE')
        self.assertEqual(self.summarize(status='EXECUTING_QUERY')['outcome'],'IN_PROGRESS')
        self.assertEqual(self.summarize(status='INCOMPLETE')['outcome'],'INCOMPLETE')
        self.assertEqual(self.summarize(status='COMPLETED')['detection_basis'],'INTENT_KEYWORD')

    def test_duplicate_scenario_and_chart_queries_still_project_one_user_turn(self):
        message={'agent_id':'a','conversation_id':'c','message_id':'m','source_time':NOW,
                 'content_json':json.dumps({'content':'Estimate cost','status':'COMPLETED'})}
        native=[{'id':'m_input','type':'message','role':'user','content':[]},call(),
                output(['request_status','status'],[['OK','COMPLETE']]),call(cid='chart'),
                output(['request_status','status'],[['OK','COMPLETE']],cid='chart')]
        items=[{'agent_id':'a','conversation_id':'c','source_time':NOW,'content_json':json.dumps(i)} for i in native]
        results=project([message],items)
        self.assertEqual(len(results),1);self.assertEqual(results[0]['outcome'],'SUCCESS')
        self.assertEqual(project([message],items),results)

    def test_chat_query_attachment_captures_request_but_not_unobserved_success(self):
        sql=json.loads(call()['arguments'])['sql']
        message={'agent_id':'a','conversation_id':'c','message_id':'m','source_time':NOW,
                 'content_json':json.dumps({'content':'Run this','status':'COMPLETED','attachments':[{'query':{'query':sql}}]})}
        row=project([message],[])[0]
        self.assertEqual(row['detection_basis'],'CALCULATOR_CALL')
        self.assertEqual(row['outcome'],'UNVERIFIED')
        self.assertEqual(row['workload_patterns'],['SCHEDULED_BATCH'])

    def test_pipe_table_ignores_prose_and_preserves_escaped_pipes(self):
        self.assertEqual(list(table_rows('Result COMPLETE and OK')),[])
        rows=list(table_rows('| status | note |\n| --- | --- |\n| COMPLETE | x \\| y |'))
        self.assertEqual(rows[0]['status'],'COMPLETE')
