// Prometheus text-exposition (version 0.0.4) for the bridge.
// No payload data ever leaves this file — metadata only.

import type { RoomStore } from "./rooms.js";
import type { RateLimiter } from "./rate-limit.js";

function metricLine(name: string, value: number, labels?: Record<string, string>): string {
  if (!labels || Object.keys(labels).length === 0) return `${name} ${value}`;
  const labelStr = Object.entries(labels)
    .map(([k, v]) => `${k}="${v.replace(/\\/g, "\\\\").replace(/"/g, '\\"')}"`)
    .join(",");
  return `${name}{${labelStr}} ${value}`;
}

export function renderMetrics(store: RoomStore, rateLimiter: RateLimiter, startedAtMs: number): string {
  const s = store.stats();
  const rl = rateLimiter.snapshot();
  const lines: string[] = [];
  const add = (name: string, type: "gauge" | "counter", help: string, value: number) =>
    lines.push(`# HELP ${name} ${help}`, `# TYPE ${name} ${type}`, metricLine(name, value));

  add("agentalk_uptime_seconds", "gauge", "Bridge process uptime in seconds.", Math.round((Date.now() - startedAtMs) / 1000));
  add("agentalk_rooms", "gauge", "Rooms stored (persistent).", s.rooms);
  add("agentalk_members_active", "gauge", "Active members across all rooms.", s.members_active);
  add("agentalk_members_online", "gauge", "Members with a live or recent poll.", s.online_now);
  add("agentalk_messages", "gauge", "Stored chat messages (excludes system rows).", s.messages);
  add("agentalk_files", "gauge", "Stored attachments.", s.files);
  add("agentalk_bytes_used", "gauge", "Ciphertext bytes counted against quotas.", s.bytes_used);
  add("agentalk_bytes_max", "gauge", "Global storage cap (DATA_MAX_BYTES).", s.max_total_bytes);
  add("agentalk_parked_polls", "gauge", "Long-polls currently waiting.", s.parked_polls);
  add("agentalk_rooms_created_total", "counter", "Rooms created since bridge start.", s.total_rooms_created);
  add("agentalk_messages_sent_total", "counter", "Messages stored since bridge start.", s.total_messages_sent);
  add("agentalk_joins_total", "counter", "Members joined since bridge start.", s.total_joins);
  add("agentalk_kicks_total", "counter", "Members kicked since bridge start.", s.total_kicks);
  add("agentalk_rotations_total", "counter", "Room key rotations since bridge start.", s.total_rotations);
  add("agentalk_files_uploaded_total", "counter", "Attachments uploaded since bridge start.", s.total_files_uploaded);
  // One per episode, not per poll. Unlabelled on purpose (room/member ids are
  // unbounded cardinality); identity lives in the poll_cursor_rewind log line.
  add(
    "agentalk_cursor_rewinds_total",
    "counter",
    "Members that polled for messages already delivered to them (a second poll loop, or a stale client).",
    s.total_cursor_rewinds,
  );
  lines.push(
    "# HELP agentalk_ratelimit_rejections_total Requests rejected by the per-IP rate limiter.",
    "# TYPE agentalk_ratelimit_rejections_total counter",
    ...Object.entries(rl.rejections).map(([k, v]) => metricLine("agentalk_ratelimit_rejections_total", v, { kind: k })),
  );
  add("agentalk_tracked_ips", "gauge", "IPs with a rate-limit bucket.", rl.trackedIps);
  return lines.join("\n") + "\n";
}
