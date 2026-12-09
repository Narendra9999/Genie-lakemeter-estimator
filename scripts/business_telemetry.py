"""Genie API archive adapter; raw content belongs only in restricted monitoring tables."""
import json
from datetime import datetime, timezone


def timestamp(value):
    if value is None:
        return None
    if isinstance(value, (int, float)):
        return datetime.fromtimestamp(value / 1000 if value > 1e11 else value, timezone.utc)
    return datetime.fromisoformat(str(value).replace("Z", "+00:00")).astimezone(timezone.utc)


def pages(w, path, field, *, items=False, max_pages=1000):
    query = {"limit":100, "order":"asc"} if items else {"page_size":100}
    seen = set()
    for _ in range(max_pages):
        result = w.api_client.do("GET", path, query=query)
        yield from result.get(field, [])
        if items:
            if not result.get("has_more"):
                return
            cursor, parameter = result.get("last_id"), "after"
        else:
            cursor, parameter = result.get("next_page_token"), "page_token"
            if not cursor and not result.get("has_more"):
                return
        if not cursor or cursor in seen:
            raise RuntimeError("Missing/repeated pagination cursor; archive batch not published")
        seen.add(cursor)
        query = {**query, parameter:cursor}
    raise RuntimeError("Monitoring pagination bound exceeded; archive batch not published")


def collect(w, agent_id, since, retrieved_at=None):
    """Full retained-window reconciliation. No logging of transcripts or API errors.

    Chat messages and Agent items are different representations of an exchange;
    archive separately, never sum them to measure usage. Agent API omits some data.
    """
    now = retrieved_at or datetime.now(timezone.utc)
    messages, items = {}, {}
    for conv in pages(w, f"/api/2.0/genie/spaces/{agent_id}/conversations", "conversations"):
        cid = conv["conversation_id"]
        source = list(pages(w, f"/api/2.0/genie/spaces/{agent_id}/conversations/{cid}/messages", "messages"))
        times = {m["message_id"]:timestamp(m.get("created_timestamp")) for m in source}
        # Skip old conversations only when all available source-time evidence is old.
        conv_time = timestamp(conv.get("created_timestamp")) or min((t for t in times.values() if t), default=None)
        activity = timestamp(conv.get("last_updated_timestamp")) or max((t for t in times.values() if t), default=conv_time)
        if activity and activity < since:
            continue
        for msg in source:
            created = times[msg["message_id"]]
            if created is None or created < since:
                continue
            messages[(cid,msg["message_id"])] = {
                "agent_id":agent_id,"conversation_id":cid,"message_id":msg["message_id"],
                "content_json":json.dumps(msg, separators=(",",":")),
                "status":msg.get("status"),"source_time":created,"source_time_basis":"MESSAGE_CREATED",
                "retrieved_at":now,"first_seen_at":now,
            }
        for item in pages(w, f"/api/2.0/genie/agents/{agent_id}/conversations/{cid}/items", "data", items=True):
            iid = item["id"]
            linked = (item.get("metadata") or {}).get("message_id") or iid.removesuffix("_input")
            created = timestamp(item.get("created_at")) or times.get(linked)
            basis = "ITEM_CREATED" if item.get("created_at") is not None else "LINKED_MESSAGE_CREATED"
            if created is None:
                # Conservative retention: unknown-age items inherit conversation creation,
                # not retrieval time, so old content cannot be retained indefinitely.
                created, basis = conv_time, "CONVERSATION_CREATED_FALLBACK"
            if created is None or created < since:
                continue
            items[(cid,iid)] = {
                "agent_id":agent_id,"conversation_id":cid,"item_id":iid,
                "item_type":item.get("type"),"role":item.get("role"),
                "content_json":json.dumps(item,separators=(",",":")),"status":item.get("status"),
                "source_time":created,"source_time_basis":basis,"retrieved_at":now,"first_seen_at":now,
            }
    return list(messages.values()), list(items.values())
