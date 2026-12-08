import Foundation
import SQLite3

struct ActivityItem: Identifiable, Equatable {
    enum Kind: String { case input, approval, failed, done, running, background }

    let id: String
    let title: String
    let project: String
    let kind: Kind
    let snippet: String
    let stamp: String

    var needsAttention: Bool { kind != .running && kind != .background }
    var dismissKey: String { "\(id)|\(kind.rawValue)|\(stamp)" }
}

struct ProjectRef: Identifiable, Hashable {
    let id: String
    let title: String
    let root: String
}

extension T3State {
    static let activitySQL = """
    WITH t AS (
      SELECT th.thread_id, th.title, th.project_id, th.payload_json p FROM orchestration_v2_projection_threads th
      WHERE th.deleted_at IS NULL AND th.archived_at IS NULL
        AND coalesce(json_extract(th.payload_json,'$.lineage.relationshipToParent'),'') <> 'subagent'
        AND coalesce(json_extract(th.payload_json,'$.lineage.sideChat'),0) IN (0,'false')
        AND coalesce(json_extract(th.payload_json,'$.settledOverride'),'') <> 'settled'
        AND NOT coalesce(json_extract(th.payload_json,'$.snoozedUntil') > strftime('%Y-%m-%dT%H:%M:%fZ','now'),0)
        AND th.updated_at > strftime('%Y-%m-%dT%H:%M:%fZ','now','-14 days')
    ), latest AS (
      SELECT r.thread_id, r.status, r.completed_at, r.requested_at FROM orchestration_v2_projection_runs r
      JOIN (SELECT thread_id, max(ordinal) o FROM orchestration_v2_projection_runs
            WHERE thread_id IN (SELECT thread_id FROM t) GROUP BY thread_id) m
        ON m.thread_id = r.thread_id AND m.o = r.ordinal
    ), pending AS (
      SELECT thread_id, max(kind) kind, max(created_at) created_at FROM orchestration_v2_projection_runtime_requests
      WHERE status = 'pending' GROUP BY thread_id
    ), classified AS (
      SELECT t.thread_id, t.title, t.project_id,
        CASE
          WHEN pd.thread_id IS NOT NULL AND pd.kind = 'user_input' THEN 'input'
          WHEN pd.thread_id IS NOT NULL THEN 'approval'
          WHEN l.status IN ('queued','preparing','starting','running','waiting') THEN 'running'
          WHEN EXISTS (SELECT 1 FROM orchestration_v2_projection_provider_threads pt
                       WHERE pt.thread_id = t.thread_id
                         AND coalesce(json_array_length(pt.payload_json,'$.pendingBackgroundTasks'),0) > 0)
            OR EXISTS (SELECT 1 FROM json_each(t.p, '$.pullRequests') pr WHERE json_type(pr.value, '$.watch') = 'object')
            OR EXISTS (SELECT 1 FROM orchestration_v2_projection_turn_items ti
                       WHERE ti.thread_id = t.thread_id AND ti.type = 'subagent' AND ti.status = 'running'
                         AND ti.updated_at > strftime('%Y-%m-%dT%H:%M:%fZ','now','-1 day')) THEN 'background'
          WHEN l.status = 'failed' AND (json_extract(t.p,'$.lastVisitedAt') IS NULL OR l.completed_at > json_extract(t.p,'$.lastVisitedAt')) THEN 'failed'
          WHEN l.status = 'completed' AND json_extract(t.p,'$.lastVisitedAt') IS NOT NULL AND l.completed_at > json_extract(t.p,'$.lastVisitedAt') THEN 'done'
        END kind,
        coalesce(pd.created_at, l.completed_at, l.requested_at, '') stamp
      FROM t LEFT JOIN latest l USING (thread_id) LEFT JOIN pending pd USING (thread_id)
    )
    SELECT c.thread_id, c.title, coalesce(pr.title,''), c.kind, c.stamp,
      coalesce((SELECT json_extract(m.payload_json,'$.text') FROM orchestration_v2_projection_messages m
                WHERE m.thread_id = c.thread_id AND m.role = 'assistant' AND m.message_id NOT LIKE '%thinking%'
                  AND json_extract(m.payload_json,'$.text') <> ''
                ORDER BY m.created_at DESC LIMIT 1), '')
    FROM classified c LEFT JOIN projection_projects pr ON pr.project_id = c.project_id
    WHERE c.kind IS NOT NULL
    ORDER BY CASE c.kind WHEN 'input' THEN 0 WHEN 'approval' THEN 0 WHEN 'failed' THEN 1 WHEN 'done' THEN 2 ELSE 3 END, c.stamp DESC
    LIMIT 30
    """

    func activity() -> [ActivityItem] {
        rows(Self.activitySQL).compactMap { r in
            guard let kind = ActivityItem.Kind(rawValue: r[3]) else { return nil }
            let snippet = r[5]
                .replacingOccurrences(of: "\n", with: " ")
                .replacingOccurrences(of: "**", with: "")
                .replacingOccurrences(of: "`", with: "")
            return ActivityItem(id: r[0], title: r[1], project: r[2], kind: kind,
                                snippet: String(snippet.prefix(220)), stamp: r[4])
        }
    }

    func projects() -> [ProjectRef] {
        rows("""
            SELECT p.project_id, p.title, p.workspace_root FROM projection_projects p
            LEFT JOIN (SELECT project_id, max(updated_at) u FROM orchestration_v2_projection_threads GROUP BY project_id) t
              ON t.project_id = p.project_id
            WHERE p.deleted_at IS NULL AND p.archived_at IS NULL
            ORDER BY coalesce(t.u, p.updated_at) DESC
            """).map { ProjectRef(id: $0[0], title: $0[1], root: $0[2]) }
    }
}
