"""Deterministic, categorical telemetry from API-visible calculator evidence.

No prompts, SQL, workload quantities, identities or calculator amounts leave this module.
This is an evidence projection, not a language-model judge of answer correctness.
"""
import hashlib
import json
import re

WORKLOADS={"SCHEDULED_BATCH","EVENT_DRIVEN_BATCH","CONTINUOUS_STREAMING","ML_TRAINING","BATCH_SCORING"}
AREAS={"processing","sql","transfer","storage","model_endpoints","one_time_model_jobs"}
FIELDS={"workload_type","runtime_hours_low","runtime_hours_expected","runtime_hours_high","runs_per_month","dbu_per_hour","concurrent_users","model","calls_per_day","input_tokens_low","input_tokens_expected","input_tokens_high","output_tokens_low","output_tokens_expected","output_tokens_high","retained_tb","files_per_day","s3_read_requests_per_file","daily_gb_low","daily_gb_expected","daily_gb_high","_areas","request","scenarios"}
ISSUES={"MISSING","WRONG_TYPE","INVALID_VALUE","UNKNOWN_FIELD","AREA_UNCONFIRMED","RANGE_BOUND_MISSING","UNKNOWN_USE_CASE"}


def table_rows(text):
    """Read only pipe-table evidence; prose is never treated as calculator status."""
    header=None
    for line in text.splitlines():
        if not line.lstrip().startswith("|"):
            header=None;continue
        cells=[v.strip().strip("`*") for v in re.split(r"(?<!\\)\|",line.strip().strip("|"))]
        if header is None:
            header=cells;continue
        if all(re.fullmatch(r":?-+:?",v) for v in cells):
            continue
        if len(cells)==len(header):
            yield dict(zip(header,cells))


def signals(sql):
    functions={s.lower() for s in re.findall(r"\b(dcp_\w+)`?\s*\(",sql,re.I)}
    areas,workloads=set(),set()
    match=re.search(r"p_request\s*=>\s*'((?:''|[^'])*)'",sql,re.I)
    if match:
        try:
            req=json.loads(match[1].replace("''", "'"))
            if isinstance(req,dict):
                for a in AREAS:
                    value=req.get(a)
                    if value and not (isinstance(value,dict) and value.get("status") in {"NOT_APPLICABLE","EXCLUDED","UNKNOWN"}):
                        areas.add(a)
                for component in req.get("processing",[]) if isinstance(req.get("processing"),list) else []:
                    if isinstance(component,dict) and component.get("workload_type") in WORKLOADS:
                        workloads.add(component["workload_type"])
                plan=req.get("_model_planning")
                if isinstance(plan,dict) and plan.get("profile")=="RAG_REFERENCE_V1":
                    areas.add("model_endpoints")
                    if plan.get("include_initial_indexing") is True:areas.add("one_time_model_jobs")
        except (ValueError,TypeError):
            pass
    return functions,areas,workloads


def summarize(agent_id,cid,mid,when,message,items):
    areas,workloads,issues,fields,errors=set(),set(),set(),set(),set()
    calls={}; attempted=False; totals=[]; incomplete=False
    status=str(message.get("status", "")).upper()
    user_text=message.get("content", "")
    if not isinstance(user_text,str):user_text=""
    for item in items:
        if item.get("type")=="message" and item.get("role")=="user" and not user_text:
            user_text=" ".join(c.get("text","") for c in item.get("content",[]) if isinstance(c,dict))
        if item.get("type")=="function_call" and item.get("name")=="execute_sql":
            try:sql=json.loads(item.get("arguments","{}" )).get("sql", "")
            except (ValueError,TypeError):continue
            fn,ar,wl=signals(sql);calls[item.get("call_id")]=fn;areas|=ar;workloads|=wl
            attempted |= "dcp_calc_totals" in fn or "dcp_check_inputs" in fn
        if item.get("type")=="function_call_output":
            fn=calls.get(item.get("call_id"),set())
            if not fn:continue
            if str(item.get("status", "")).lower()=="failed":errors.add("SQL_EXECUTION")
            text=item.get("output", "")
            rows=list(table_rows(text)) if isinstance(text,str) else []
            if "dcp_check_inputs" in fn:
                for row in rows:
                    issue=row.get("issue", "")
                    if issue:
                        issues.add(issue if issue in ISSUES else "OTHER")
                        field=row.get("field", "");fields.add(field if field in FIELDS else "OTHER")
                    incomplete |= row.get("status") in {"NEEDS_INPUT","UNKNOWN_USE_CASE"}
            if "dcp_calc_totals" in fn:
                # Latest totals result wins; previous failed/validation evidence is retained separately.
                totals=rows
    # Chat-mode query attachments have equivalent structured text evidence only when returned.
    # No inference from a COMPLETED message or dollars mentioned in answer prose.
    request_status={row.get("request_status") for row in totals}
    if "REJECTED" in request_status:errors.add("CALCULATOR_REJECTED")
    complete=bool(totals) and all(row.get("request_status")=="OK" and row.get("status")=="COMPLETE" for row in totals)
    partial=any(row.get("status")=="PARTIAL_PENDING_INPUTS" for row in totals)
    incomplete |= "NEEDS_INPUT" in request_status
    explicit_intent=bool(re.search(r"\b(?:estimat(?:e|es|ion)|cost|pricing)\b",user_text,re.I))
    is_request=attempted or explicit_intent
    if status in {"FAILED","CANCELLED","CANCELED"}:errors.add("AGENT_EXECUTION")
    terminal=status in {"COMPLETED","FAILED","CANCELLED","CANCELED","INCOMPLETE"}
    if not is_request:
        outcome,category="NOT_ESTIMATE",None
    elif not terminal:
        outcome,category="IN_PROGRESS",None
    elif status in {"FAILED","CANCELLED","CANCELED"}:
        outcome,category="FAILURE","AGENT_EXECUTION"
    elif complete:
        outcome,category="SUCCESS",None
    elif "REJECTED" in request_status:
        outcome,category="FAILURE","CALCULATOR_REJECTED"
    elif errors:
        outcome,category="FAILURE","SQL_EXECUTION"
    elif partial:
        outcome,category="INCOMPLETE","PENDING_COST_OR_SCOPE"
    elif incomplete or status=="INCOMPLETE":
        outcome="INCOMPLETE"
        category="UNCONFIRMED_SCOPE" if "AREA_UNCONFIRMED" in issues else "MISSING_INPUT" if "MISSING" in issues else "INVALID_INPUT" if issues else "AWAITING_INPUT"
    else:
        outcome,category="UNVERIFIED","INSUFFICIENT_EVIDENCE"
    pattern=set(workloads)
    pattern|={"SQL_REPORTING" for a in areas if a=="sql"}
    pattern|={"DATASYNC_TRANSFER" for a in areas if a=="transfer"}
    pattern|={"S3_KMS" for a in areas if a=="storage"}
    pattern|={"MODEL_API_RECURRING" for a in areas if a=="model_endpoints"}
    pattern|={"MODEL_API_ONE_TIME" for a in areas if a=="one_time_model_jobs"}
    if is_request and not pattern:pattern.add("UNCLASSIFIED")
    return {"event_key":hashlib.sha256((agent_id+":"+cid+":"+mid).encode()).hexdigest(),
        "agent_id":agent_id,"conversation_id":cid,"message_id":mid,"event_time":when,
        "is_estimate_request":is_request,"detection_basis":"CALCULATOR_CALL" if attempted else "INTENT_KEYWORD" if explicit_intent else "NONE",
        "outcome":outcome,"failure_category":category,"observed_errors":sorted(errors),
        "workload_patterns":sorted(pattern),"validation_issues":sorted(issues),"validation_fields":sorted(fields),
        "genie_status":status if status in {"COMPLETED","FAILED","CANCELLED","CANCELED","INCOMPLETE","SUBMITTED","FILTERING_CONTEXT","ASKING_AI","EXECUTING_QUERY","IN_PROGRESS"} else "UNKNOWN",
        "evidence_coverage":"API_VISIBLE_ONLY"}


def project(messages,items):
    groups={};sources={}
    for row in messages:
        key=(row["agent_id"],row["conversation_id"],row["message_id"])
        sources[key]=(row["source_time"],json.loads(row["content_json"]));groups[key]=[]
    for key,(_,message) in sources.items():
        for index,attachment in enumerate(message.get("attachments",[])):
            query=attachment.get("query")
            if isinstance(query,dict) and query.get("query"):
                groups[key].append({"type":"function_call","name":"execute_sql","call_id":"chat-"+str(index),
                                    "arguments":json.dumps({"sql":query["query"]})})
    message_keys=set(sources)
    current={}
    for row in items:
        item=json.loads(row["content_json"]);conv=(row["agent_id"],row["conversation_id"])
        if item.get("type")=="message" and item.get("role")=="user":
            current[conv]=item["id"].removesuffix("_input")
        mid=(item.get("metadata") or {}).get("message_id") or current.get(conv)
        if not mid:continue
        key=(*conv,mid);groups.setdefault(key,[]).append(item)
        if key not in sources:
            sources[key]=(row["source_time"],{"status":item.get("status"),"content":""})
        # For an item-only turn, use the terminal assistant status rather than user-input completion.
        if key not in message_keys and item.get("type")=="message" and item.get("role")=="assistant":
            sources[key]=(sources[key][0],{"status":item.get("status"),"content":""})
    return [summarize(*key,sources[key][0],sources[key][1],values) for key,values in groups.items()]
