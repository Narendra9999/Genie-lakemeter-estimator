"""Native source pagination, retention and idempotent transcript projection."""
import json
from pathlib import Path
import sys
import unittest
from datetime import datetime, timezone
from unittest.mock import Mock
ROOT=Path(__file__).resolve().parents[1]
sys.path.insert(0,str(ROOT/"scripts"))
from business_telemetry import pages, collect
NOW=datetime(2026,12,8,tzinfo=timezone.utc)
SINCE=datetime(2026,12,1,tzinfo=timezone.utc)

class NativeMonitoringTests(unittest.TestCase):
    def test_agent_cursor_uses_last_id_as_after_and_keeps_order(self):
        w=Mock();w.api_client.do.side_effect=[
            {'data':[{'id':'a'}],'last_id':'a','has_more':True},
            {'data':[{'id':'b'}],'last_id':'b','has_more':False}]
        self.assertEqual([v['id'] for v in pages(w,'/items','data',items=True)],['a','b'])
        self.assertEqual(w.api_client.do.call_args_list[1].kwargs['query'],{'limit':100,'order':'asc','after':'a'})

    def test_chat_cursor_uses_page_token(self):
        w=Mock();w.api_client.do.side_effect=[{'messages':[{'id':1}],'next_page_token':'next'}, {'messages':[{'id':2}]}]
        self.assertEqual(len(list(pages(w,'/messages','messages'))),2)
        self.assertEqual(w.api_client.do.call_args_list[1].kwargs['query']['page_token'],'next')

    def test_missing_repeated_or_excessive_cursor_fails_closed(self):
        for responses in [
            [{'data':[],'has_more':True}],
            [{'data':[],'has_more':True,'last_id':'a'},{'data':[],'has_more':True,'last_id':'a'}]]:
            w=Mock();w.api_client.do.side_effect=responses
            with self.assertRaises(RuntimeError):list(pages(w,'/items','data',items=True))
        w=Mock();w.api_client.do.return_value={'data':[],'has_more':True,'last_id':'a'}
        with self.assertRaises(RuntimeError):list(pages(w,'/items','data',items=True,max_pages=1))

    def client(self,old_conversation=False):
        w=Mock()
        def do(method,path,query):
            if path.endswith('/conversations'):
                return {'conversations':[{'conversation_id':'c','created_timestamp':'2020-01-01T00:00:00Z' if old_conversation else '2026-12-02T00:00:00Z'}]}
            if path.endswith('/messages'):
                return {'messages':[{'message_id':'m','created_timestamp':'2026-12-03T00:00:00Z','content':'approved sensitive prompt','status':'COMPLETED'}]}
            if path.endswith('/items'):
                return {'data':[
                    {'id':'m_input','type':'message','role':'user','content':[{'text':'approved sensitive prompt'}],'status':'completed'},
                    {'id':'call','type':'function_call','arguments':'sensitive SQL','status':'completed'},
                    {'id':'call','type':'function_call','arguments':'updated SQL','status':'completed'},
                    {'id':'old','type':'message','created_at':1577836800,'content':[]},
                    {'id':'answer','type':'message','role':'assistant','metadata':{'message_id':'m'},'content':[{'text':'approved response'}]}]}
            raise AssertionError(path)
        w.api_client.do.side_effect=do
        return w

    def test_preserves_payload_and_keys_without_collapsing_chat_and_agent_records(self):
        messages,items=collect(self.client(),'agent',SINCE,NOW)
        self.assertEqual(len(messages),1)
        self.assertEqual({i['item_id'] for i in items},{'m_input','call','answer'})
        self.assertEqual(json.loads(messages[0]['content_json'])['content'],'approved sensitive prompt')
        self.assertEqual(json.loads(next(i for i in items if i['item_id']=='call')['content_json'])['arguments'],'updated SQL')
        self.assertTrue(all(i['agent_id']=='agent' and i['conversation_id']=='c' and i['retrieved_at']==NOW for i in items))
        self.assertEqual(collect(self.client(),'agent',SINCE,NOW),(messages,items))

    def test_unknown_age_items_use_conservative_source_time_not_retrieval_time(self):
        messages,items=collect(self.client(old_conversation=True),'agent',SINCE,NOW)
        self.assertEqual(len(messages),1)
        self.assertNotIn('call',{i['item_id'] for i in items})
        self.assertEqual({i['item_id'] for i in items},{'m_input','answer'})
        self.assertTrue(all(i['source_time_basis']=='LINKED_MESSAGE_CREATED' for i in items))

    def test_source_failure_does_not_return_partial_archive(self):
        w=self.client()
        original=w.api_client.do.side_effect
        def fail(method,path,query):
            if path.endswith('/items'):raise PermissionError('restricted API response')
            return original(method,path,query)
        w.api_client.do.side_effect=fail
        with self.assertRaises(PermissionError):collect(w,'agent',SINCE,NOW)

    def test_materialization_is_scoped_idempotent_and_does_not_grant_raw_access(self):
        sql=(ROOT/'sql/15_genie_activity.sql').read_text()
        self.assertIn("a.service_name = 'aibiGenie'",sql)
        self.assertIn('a.request_params.space_id = :source_agent_id',sql)
        self.assertIn('cast(a.workspace_id AS STRING) = :source_workspace_id',sql)
        self.assertIn('t.audit_event_key = s.audit_event_key',sql)
        self.assertIn('WHEN NOT MATCHED THEN INSERT',sql)
        self.assertNotIn('GRANT SELECT',sql)
        self.assertIn("'genieCreateAgenticResponse'",sql)
        self.assertIn("'createAgenticResponse'",sql)
        self.assertIn('PARTITION BY audit_event_key',sql)
        self.assertNotIn('SELECT DISTINCT',sql)
        notebook=(ROOT/'notebooks/11_business_usage_telemetry.py').read_text()
        self.assertIn('c!="first_seen_at"',notebook)
        self.assertIn('API_VISIBLE_ONLY',notebook)
        self.assertIn('if p["enabled"].lower() != "true"',notebook)
