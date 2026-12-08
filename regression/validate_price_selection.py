"""Opt-in SQL tests for price selection on a configured warehouse; fixtures only."""
import sys,json
from pathlib import Path
from datetime import datetime,timezone
root=Path(__file__).resolve().parents[1];sys.path[:0]=[str(root/'calculator'),str(root/'regression')]
from agent_regression import AgentClient
from rate_refresh import refresh_rates
out=root/'benchmark/results'/('price-selection-'+datetime.now(timezone.utc).strftime('%Y%m%dT%H%M%SZ'));out.mkdir(parents=True)
import argparse
parser=argparse.ArgumentParser(description='Read-only SQL fixture tests; does not mutate billing data, agent or rate card')
parser.add_argument('--profile',required=True);parser.add_argument('--space-id',required=True);args=parser.parse_args()
c=AgentClient(args.profile,args.space_id,out,360)
config=c.w.api_client.do('GET','/api/2.0/genie/spaces/'+c.agent_id,query={'include_serialized_space':'true'})
(out/'agent-config.json').write_text(json.dumps(config,indent=2))
seed=json.loads((root/'calculator/rate_registry_seed.json').read_text())
class Proxy:
 def __init__(self,fixture=None):self.fixture=fixture;self.rows=[]
 def sql(self,q):
  if self.fixture:q=q.replace('FROM system.billing.account_prices','FROM ('+self.fixture+') fixture')
  r=c.sql(q);self.result=[tuple(x) for x in r.get('result',{}).get('data_array',[])];self.result=[(float(x[0]),*x[1:4],int(x[4])) for x in self.result];return self
 def collect(self):return self.result
 def createDataFrame(self,rows,schema):self.rows=rows;return self
 def selectExpr(self,*x):return self
 @property
 def write(self):return self
 def mode(self,*x):return self
 def option(self,*x):return self
 def saveAsTable(self,*x):pass
sku,base=next(iter(seed['billing_sku'].items()));regional=base+'_US_EAST_N_VIRGINIA'
small={'billing_sku':{sku:base},'rows':[r for r in seed['rows'] if r['sku']==sku]}
def fixture(records):
 def lit(s):return "'"+s.replace("'","''")+"'"
 rows=[]
 for name,rate,start,end in records:
  rows.append('SELECT '+lit(name)+' AS sku_name, '+lit('AWS')+' AS cloud, '+lit('DBU')+' AS usage_unit, '+lit('USD')+' AS currency_code, named_struct(\'default\', CAST('+str(rate)+' AS DOUBLE)) AS pricing, TIMESTAMP '+lit(start)+' AS price_start_time, '+('TIMESTAMP '+lit(end) if end else 'CAST(NULL AS TIMESTAMP)')+' AS price_end_time')
 return ' UNION ALL '.join(rows)
cases={
 'active_regional':([(regional,.41,'2020-01-01',None),(base,.52,'2020-01-01',None)],.41,'GOVERNED'),
 'latest_expired':([(regional,.31,'2020-01-01','2021-01-01'),(regional,.39,'2021-01-01','2022-01-01')],.39,'REFERENCE_ONLY'),
 'active_generic':([(base,.47,'2020-01-01',None)],.47,'REFERENCE_ONLY'),
 'expired_generic':([(base,.33,'2020-01-01','2022-01-01')],.33,'REFERENCE_ONLY'),
 'future_ignored':([(regional,.91,'2099-01-01',None),(regional,.39,'2021-01-01','2022-01-01')],.39,'REFERENCE_ONLY'),
 'active_generic_before_expired':([(base,.47,'2020-01-01',None),(regional,.39,'2021-01-01','2022-01-01')],.47,'REFERENCE_ONLY'),
 'conflicting_active':([(regional,.41,'2020-01-01',None),(regional,.51,'2020-01-01',None)],None,'PENDING'),
}
results={}
for label,(records,rate,status) in cases.items():
 p=Proxy(fixture(records));refresh_rates(p,'test.test',small,'ACCOUNT_PRICES','US_EAST_N_VIRGINIA');row=p.rows[0]
 assert row[5:7]==(rate,status),(label,row)
 results[label]={'status':'PASS','row':row};print(label,'PASS',flush=True)
(out/'selection-tests.json').write_text(json.dumps(results,indent=2))
