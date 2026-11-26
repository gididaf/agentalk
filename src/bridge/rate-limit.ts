// Per-IP token-bucket rate limiter. State is in-memory per process; resets on
// restart. Single-instance only.
//
// v2 dropped the concurrent-channels-per-IP cap: rooms persist for ever and an
// IP is not a stable owner, so "how many live rooms does this IP hold" stopped
// meaning anything. Disk is bounded instead by per-room and global byte caps
// (see RoomConfig) and by the upload-bytes bucket here.

export interface RateLimitConfig {
  roomsPerHour: number;
  messagesPerHour: number;
  joinsPerHour: number;
  uploadBytesPerHour: number;
}

export function loadConfig(): RateLimitConfig {
  return {
    roomsPerHour: Number(process.env.RL_ROOMS_PER_HOUR ?? process.env.RL_CHANNELS_PER_HOUR ?? 10),
    messagesPerHour: Number(process.env.RL_MESSAGES_PER_HOUR ?? 1000),
    joinsPerHour: Number(process.env.RL_JOINS_PER_HOUR ?? 120),
    uploadBytesPerHour: Number(process.env.RL_UPLOAD_BYTES_PER_HOUR ?? 200 * 1024 * 1024),
  };
}

interface Bucket {
  tokens: number;
  lastRefillMs: number;
}

function take(bucket: Bucket, capacity: number, refillPerMs: number, cost = 1): boolean {
  const now = Date.now();
  const elapsed = now - bucket.lastRefillMs;
  bucket.tokens = Math.min(capacity, bucket.tokens + elapsed * refillPerMs);
  bucket.lastRefillMs = now;
  if (bucket.tokens >= cost) {
    bucket.tokens -= cost;
    return true;
  }
  return false;
}

export type RateLimitDecision =
  | { allowed: true }
  | { allowed: false; reason: "rate_limited"; retryAfterSec: number };

export type LimitKind = "rooms" | "messages" | "joins" | "uploads";

export class RateLimiter {
  private buckets: Record<LimitKind, Map<string, Bucket>> = {
    rooms: new Map(),
    messages: new Map(),
    joins: new Map(),
    uploads: new Map(),
  };
  private rejections: Record<LimitKind, number> = { rooms: 0, messages: 0, joins: 0, uploads: 0 };

  constructor(private readonly config: RateLimitConfig) {}

  private capacity(kind: LimitKind): number {
    switch (kind) {
      case "rooms":
        return this.config.roomsPerHour;
      case "messages":
        return this.config.messagesPerHour;
      case "joins":
        return this.config.joinsPerHour;
      case "uploads":
        return this.config.uploadBytesPerHour;
    }
  }

  // Note there is deliberately no poll limit: a 50s long-poll is ~72 requests
  // per hour per member, and throttling it would break the transport.
  check(kind: LimitKind, ip: string, cost = 1): RateLimitDecision {
    const cap = this.capacity(kind);
    const perMs = cap / 3_600_000;
    let b = this.buckets[kind].get(ip);
    if (!b) {
      b = { tokens: cap, lastRefillMs: Date.now() };
      this.buckets[kind].set(ip, b);
    }
    if (!take(b, cap, perMs, cost)) {
      this.rejections[kind] += 1;
      return { allowed: false, reason: "rate_limited", retryAfterSec: Math.max(1, Math.ceil((cost - b.tokens) / perMs / 1000)) };
    }
    return { allowed: true };
  }

  snapshot(): { config: RateLimitConfig; rejections: Record<LimitKind, number>; trackedIps: number } {
    const ips = new Set<string>();
    for (const m of Object.values(this.buckets)) for (const k of m.keys()) ips.add(k);
    return { config: this.config, rejections: { ...this.rejections }, trackedIps: ips.size };
  }
}
