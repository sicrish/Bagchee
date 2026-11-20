/**
 * Bounded in-memory TTL cache with LRU eviction.
 *
 * Plain Maps that only check the TTL on read never shrink: every key ever seen
 * stays in memory. With bots crawling ~130k books (and caller-controlled keys
 * like search keywords and page paths), the API heap grew until it hit Node's
 * limit and crashed (Nov 2026). This cache:
 *   - caps the number of entries (least-recently-used is dropped first),
 *   - drops expired entries on read, and
 *   - sweeps expired entries periodically so memory falls back after a burst.
 */
export class BoundedCache {
    /**
     * @param {object} opts
     * @param {number} opts.max      max entries kept (required, > 0)
     * @param {number} [opts.ttlMs]  default time-to-live per entry
     * @param {number} [opts.sweepMs] how often to purge expired entries (0 = never)
     */
    constructor({ max, ttlMs = 60_000, sweepMs = 60_000 } = {}) {
        if (!(max > 0)) throw new Error('BoundedCache: max must be > 0');
        this.max = max;
        this.ttlMs = ttlMs;
        this.map = new Map(); // insertion order == recency order (oldest first)
        if (sweepMs > 0) {
            this._timer = setInterval(() => this.prune(), sweepMs);
            this._timer.unref?.(); // never keep the process alive for this
        }
    }

    /** Returns the cached value, or undefined if missing/expired. */
    get(key) {
        const entry = this.map.get(key);
        if (!entry) return undefined;
        if (Date.now() >= entry.expiresAt) {
            this.map.delete(key);
            return undefined;
        }
        // Mark as most recently used.
        this.map.delete(key);
        this.map.set(key, entry);
        return entry.value;
    }

    set(key, value, ttlMs = this.ttlMs) {
        const ttl = ttlMs > 0 ? ttlMs : this.ttlMs;
        this.map.delete(key);
        this.map.set(key, { value, expiresAt: Date.now() + ttl });
        while (this.map.size > this.max) {
            this.map.delete(this.map.keys().next().value);
        }
    }

    delete(key) {
        this.map.delete(key);
    }

    deleteByPrefix(prefix) {
        for (const key of this.map.keys()) {
            if (key.startsWith(prefix)) this.map.delete(key);
        }
    }

    /** Removes every expired entry. */
    prune() {
        const now = Date.now();
        for (const [key, entry] of this.map) {
            if (now >= entry.expiresAt) this.map.delete(key);
        }
    }

    get size() {
        return this.map.size;
    }

    /** Stops the background sweep (tests / shutdown). */
    close() {
        if (this._timer) clearInterval(this._timer);
    }
}
