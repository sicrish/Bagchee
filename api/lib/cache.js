/**
 * Simple in-memory TTL cache.
 * Usage:
 *   const result = await cache.get('key', ttlMs, () => expensiveQuery());
 *   cache.invalidate('key');        // single key
 *   cache.invalidatePrefix('filter'); // all keys starting with prefix
 *
 * Bounded (LRU + expiry sweep): keys include per-book ids and caller-controlled
 * strings (search keywords), so an unbounded Map grew until the API ran out of
 * memory. 5000 entries keeps every hot key while capping memory.
 */
import { BoundedCache } from './boundedCache.js';

const store = new BoundedCache({ max: 5000 });

export const cache = {
    async get(key, ttlMs, fetcher) {
        // Values are wrapped so a cached `undefined`/`null` still counts as a hit.
        const entry = store.get(key);
        if (entry) return entry.data;
        const data = await fetcher();
        store.set(key, { data }, ttlMs);
        return data;
    },

    invalidate(key) {
        store.delete(key);
    },

    invalidatePrefix(prefix) {
        store.deleteByPrefix(prefix);
    },
};
