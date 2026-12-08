"""Feedback provenance and conversation leakage checks, independent of MLflow compute."""
import copy
from pathlib import Path
import sys
import unittest
sys.path.insert(0, str(Path(__file__).resolve().parents[1]/'scripts'))
from genie_gepa import dataset_row, export_feedback, split_records, replay_input, workspace_reflection

class FakeClient:
    api_client = property(lambda self: self)
    def do(self, method, path, query=None):
        if path.endswith('/conversations'):
            return {'conversations':[{'conversation_id':'C1'}]}
        if path.endswith('/messages'):
            return {'messages':[
                {'message_id':'M2','created_timestamp':2,'status':'COMPLETED','content':'Show a category chart','feedback':{'rating':'POSITIVE','comment':''}},
                {'message_id':'M1','created_timestamp':1,'status':'COMPLETED','content':'Estimate SQL for 10 users'}]}
        return {'data':[
            {'type':'message','role':'assistant','metadata':{'message_id':'M1'},'content':[{'text':'Prior estimate'}]},
            {'type':'message','role':'assistant','metadata':{'message_id':'M2'},'content':[{'text':'Category chart'},{'text':'','metadata':{'viz':{'attachment_id':'A1'}}}]}]}

class GenieGepaTests(unittest.TestCase):
    def test_rated_followup_retains_prior_user_and_assistant_context(self):
        records=export_feedback(FakeClient(),'source',extra=1)
        rated=next(r for r in records if r['feedback'])
        self.assertEqual([m['role'] for m in rated['messages']],['user','assistant','user'])
        self.assertEqual(rated['messages'][1]['content'],'Prior estimate')
        self.assertTrue(rated['native_chart'])
        self.assertEqual(rated['feedback']['rating'],'POSITIVE')

    def test_unrated_examples_are_not_fabricated_human_feedback(self):
        record=next(r for r in export_feedback(FakeClient(),'source') if not r['feedback'])
        original=copy.deepcopy(record)
        row=dataset_row(record)
        self.assertEqual(row['expectations']['human_rating'],'UNRATED')
        self.assertEqual(row['expectations']['human_comment'],'')
        self.assertEqual(record,original)

    def test_holdout_uses_disjoint_conversations_and_target_questions(self):
        records=[{'conversation_id':str(i),'messages':[{'role':'user','content':str(i)}]} for i in range(8)]
        records.append(copy.deepcopy(records[1]))
        train,holdout=split_records(records)
        self.assertTrue(train and holdout)
        self.assertFalse({r['conversation_id'] for r in train}&{r['conversation_id'] for r in holdout})
        self.assertFalse({r['messages'][-1]['content'] for r in train}&{r['messages'][-1]['content'] for r in holdout})

    def test_single_conversation_is_not_enough_for_independent_holdout(self):
        with self.assertRaises(ValueError):
            split_records([{'conversation_id':'same','messages':[{'content':'Question'}]}])

    def test_replay_retains_history_for_single_message_genie_transport(self):
        import json
        messages=[{'role':'user','content':'Original workload'}, {'role':'assistant','content':'Old estimate'}, {'role':'user','content':'Show category charts'}]
        encoded=replay_input(messages)
        data=json.loads(encoded[encoded.index('{'):])
        self.assertEqual(data['prior_conversation'],messages[:-1])
        self.assertEqual(data['current_request'],'Show category charts')
        self.assertEqual(replay_input(messages[:1]),'Original workload')

    def test_reflection_uses_sdk_managed_workspace_authentication(self):
        from unittest.mock import Mock
        w=Mock()
        w.api_client.do.return_value={'choices':[{'message':{'content':'Candidate instructions'}}]}
        self.assertEqual(workspace_reflection(w,'databricks:/example','Reflect'),'Candidate instructions')
        args=w.api_client.do.call_args
        self.assertEqual(args.args,('POST','/serving-endpoints/example/invocations'))
        self.assertNotIn('api_key',args.kwargs['body'])
        with self.assertRaises(ValueError):workspace_reflection(w,'external:/example','Reflect')


class PaginationIntegrityTests(unittest.TestCase):
    def test_unhandled_items_cursor_refuses_silent_truncation(self):
        from unittest.mock import Mock
        from genie_gepa import pages
        w=Mock()
        w.api_client.do.return_value={'data':[{'id':'first'}],'has_more':True,'last_id':'first'}
        with self.assertRaises(RuntimeError):list(pages(w,'/items','data'))
