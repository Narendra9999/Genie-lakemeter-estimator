"""Generate portable Lakeview Usage Analytics definition (aggregate views only)."""
import json
from pathlib import Path
ROOT=Path(__file__).resolve().parents[1]


def build(title="DCP Estimator — Usage Analytics"):
    queries={
      "adoption":"SELECT unique_users, audit_activity_events, unattributed_activity_events, CASE WHEN audit_activity_events=0 THEN 'NO_MATCHING_AUDIT_EVENTS' ELSE 'SCOPED_AUDIT_ACTIVITY' END AS audit_coverage FROM dcp_usage_adoption",
      "summary":"SELECT observed_user_turns, estimate_requests, successful_estimates, incomplete_estimates, failed_estimates, unverified_estimates, in_progress_estimates, keyword_detected_requests, known_outcome_success_rate FROM dcp_usage_summary",
      "adoption_trend":"SELECT event_date, active_users, activity_events, api_error_events FROM dcp_usage_adoption_daily ORDER BY event_date",
      "volume":"SELECT event_date, outcome, requests FROM dcp_usage_daily ORDER BY event_date, outcome",
      "workloads":"SELECT workload_pattern, sum(requests) AS requests FROM dcp_usage_workloads GROUP BY workload_pattern ORDER BY requests DESC",
      "input_quality":"SELECT validation_issue, sum(affected_requests) AS affected_requests FROM dcp_usage_input_quality GROUP BY validation_issue ORDER BY affected_requests DESC",
      "reliability":"SELECT outcome, failure_category, sum(affected_requests) AS affected_requests FROM dcp_usage_failures GROUP BY outcome, failure_category ORDER BY affected_requests DESC",
      "genie":"SELECT genie_status, sum(user_turns) AS user_turns FROM dcp_usage_genie_status GROUP BY genie_status ORDER BY user_turns DESC",
      "freshness":"SELECT last_archive_refresh FROM dcp_usage_freshness",
    }
    datasets=[{"name":name,"displayName":name.replace("_"," ").title(),"queryLines":[sql+"\n"]} for name,sql in queries.items()]
    layout=[]
    def text(name,body,y,height=1):
        layout.append({"widget":{"name":name,"multilineTextboxSpec":{"lines":[body]}},"position":{"x":0,"y":y,"width":12,"height":height}})
    def widget(name,dataset,fields,spec,x,y,width=4,height=3):
        spec["frame"]={"showTitle":True,"title":name.replace("_"," ").title()}
        layout.append({"widget":{"name":name,"queries":[{"name":"main_query","query":{"datasetName":dataset,"fields":[{"name":f,"expression":"`"+f+"`"} for f in fields],"disaggregated":True}}],"spec":spec},"position":{"x":x,"y":y,"width":width,"height":height}})
    text("title","# "+title,0)
    text("scope","Configured retention window. Adoption counts audit identities; estimate outcomes use API-visible calculator evidence. Incomplete ≠ failure. Unverified requests are shown separately. No raw conversations in this dashboard.",1,2)
    for idx,(name,ds,field) in enumerate([
      ("Audited_Unique_Users","adoption","unique_users"),("Estimate_Requests","summary","estimate_requests"),("Successful_Estimates","summary","successful_estimates"),
      ("Incomplete_Estimates","summary","incomplete_estimates"),("Failed_Estimates","summary","failed_estimates"),("Unverified_Estimate_Requests","summary","unverified_estimates")]):
        widget(name,ds,[field],{"version":2,"widgetType":"counter","encodings":{"value":{"fieldName":field,"displayName":name.replace("_"," "),"format":{"type":"number","decimalPlaces":{"type":"max","places":0}}}}},(idx%3)*4,3+(idx//3)*3)
    def chart(name,ds,xfield,yfield,x,y,kind="bar",series=None):
        fields=[xfield,yfield]+([series] if series else [])
        enc={"x":{"fieldName":xfield,"scale":{"type":"temporal" if xfield=="event_date" else "categorical"}},"y":{"fieldName":yfield,"scale":{"type":"quantitative"}}}
        if series:enc["color"]={"fieldName":series,"scale":{"type":"categorical"}}
        widget(name,ds,fields,{"version":3,"widgetType":kind,"encodings":enc},x,y,6,5)
    chart("Daily_Active_Users","adoption_trend","event_date","active_users",0,9,"line")
    chart("Estimate_Volume_And_Outcomes","volume","event_date","requests",6,9,"bar","outcome")
    chart("Requested_Workload_Patterns","workloads","workload_pattern","requests",0,14)
    chart("Input_Validation_Issues","input_quality","validation_issue","affected_requests",6,14)
    chart("Failure_And_Incomplete_Categories","reliability","failure_category","affected_requests",0,19,"bar","outcome")
    chart("Genie_User_Turn_Status","genie","genie_status","user_turns",6,19)
    widget("Reliability_And_Coverage","summary",["observed_user_turns","in_progress_estimates","keyword_detected_requests","known_outcome_success_rate"],{"version":2,"widgetType":"table","encodings":{"columns":[{"fieldName":f,"displayName":f.replace("_"," ").title()} for f in ["observed_user_turns","in_progress_estimates","keyword_detected_requests","known_outcome_success_rate"]]}},0,24,12,4)
    widget("Last_Archive_Refresh","freshness",["last_archive_refresh"],{"version":2,"widgetType":"table","encodings":{"columns":[{"fieldName":"last_archive_refresh","displayName":"Last successful archive refresh (UTC)"}]}},0,28,12,3)
    widget("Audit_Identity_Coverage","adoption",["audit_activity_events","unattributed_activity_events","audit_coverage"],{"version":2,"widgetType":"table","encodings":{"columns":[{"fieldName":f,"displayName":f.replace("_"," ").title()} for f in ["audit_activity_events","unattributed_activity_events","audit_coverage"]]}},0,31,12,3)
    text("definitions","Success rate uses known terminal outcomes only (success / success + incomplete + failure); unverified and in-progress are excluded. Multiple workload patterns can belong to one request. Daily active users must not be summed for period uniques. API-visible archives omit some interactions; zero audit events does not prove zero users.",34,2)
    return {"datasets":datasets,"pages":[{"name":"usage_analytics","displayName":"Usage Analytics","pageType":"PAGE_TYPE_CANVAS","layoutVersion":"GRID_V1","layout":layout}]}


if __name__=="__main__":
    path=ROOT/"dashboards/dcp_usage_analytics.lvdash.json"
    path.parent.mkdir(exist_ok=True)
    path.write_text(json.dumps(build(),indent=2)+"\n")
    print("Generated",path.name)
