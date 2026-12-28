/** Token bucket per key. In memory, so limits are per process. */
export class RateLimit {
  private m = new Map<string, { n: number; t: number }>();
  private burst: number;
  private perSec: number;
  constructor(burst: number, perSec: number) { this.burst = burst; this.perSec = perSec; }
  allow(key: string): boolean {
    const t = performance.now() / 1000;
    if (this.m.size > 50_000) for (const [k, b] of this.m) if (b.n + (t - b.t) * this.perSec >= this.burst) this.m.delete(k);
    const b = this.m.get(key) ?? { n: this.burst, t };
    b.n = Math.min(this.burst, b.n + (t - b.t) * this.perSec); b.t = t;
    this.m.set(key, b);
    if (b.n < 1) return false;
    b.n--;
    return true;
  }
}

/** Short-lived secrets. Bounded, so unauthenticated callers cannot fill memory. */
export class Expiring<T> {
  private m = new Map<string, { v: T; exp: number }>();
  private ttl: number;
  private max: number;
  constructor(ttlSec: number, max = 10_000) { this.ttl = ttlSec * 1000; this.max = max; }
  set(key: string, v: T): boolean {
    if (this.m.size >= this.max) this.sweep();
    if (this.m.size >= this.max) return false;
    this.m.set(key, { v, exp: performance.now() + this.ttl });
    return true;
  }
  get(key: string): T | undefined {
    const e = this.m.get(key);
    if (e && e.exp <= performance.now()) { this.m.delete(key); return undefined; }
    return e?.v;
  }
  take(key: string): T | undefined { const v = this.get(key); this.m.delete(key); return v; }
  delete(key: string) { this.m.delete(key); }
  sweep() { const t = performance.now(); for (const [k, e] of this.m) if (e.exp <= t) this.m.delete(k); }
}
