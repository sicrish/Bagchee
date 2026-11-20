// Run: node --test lib/boundedCache.test.js
import { test } from 'node:test';
import assert from 'node:assert/strict';
import { BoundedCache } from './boundedCache.js';
import { cache } from './cache.js';

const sleep = (ms) => new Promise((r) => setTimeout(r, ms));

test('never holds more than max entries, dropping the oldest first', () => {
    const c = new BoundedCache({ max: 3, sweepMs: 0 });
    for (const k of ['a', 'b', 'c', 'd', 'e']) c.set(k, k);
    assert.equal(c.size, 3);
    assert.equal(c.get('a'), undefined);
    assert.equal(c.get('b'), undefined);
    assert.equal(c.get('e'), 'e');
});

test('a read marks an entry as recently used', () => {
    const c = new BoundedCache({ max: 2, sweepMs: 0 });
    c.set('a', 1);
    c.set('b', 2);
    c.get('a');      // a is now newest
    c.set('c', 3);   // evicts b, not a
    assert.equal(c.get('a'), 1);
    assert.equal(c.get('b'), undefined);
});

test('re-setting a key replaces it without growing', () => {
    const c = new BoundedCache({ max: 5, sweepMs: 0 });
    c.set('a', 1);
    c.set('a', 2);
    assert.equal(c.size, 1);
    assert.equal(c.get('a'), 2);
});

test('expired entries are missed and removed on read', async () => {
    const c = new BoundedCache({ max: 10, ttlMs: 20, sweepMs: 0 });
    c.set('a', 1);
    assert.equal(c.get('a'), 1);
    await sleep(30);
    assert.equal(c.get('a'), undefined);
    assert.equal(c.size, 0);
});

test('per-entry TTL overrides the default', async () => {
    const c = new BoundedCache({ max: 10, ttlMs: 20, sweepMs: 0 });
    c.set('long', 1, 10_000);
    c.set('short', 2);
    await sleep(30);
    assert.equal(c.get('long'), 1);
    assert.equal(c.get('short'), undefined);
});

test('prune() drops every expired entry without a read', async () => {
    const c = new BoundedCache({ max: 100, ttlMs: 20, sweepMs: 0 });
    for (let i = 0; i < 50; i++) c.set(`k${i}`, i);
    c.set('keep', 'x', 10_000);
    await sleep(30);
    c.prune();
    assert.equal(c.size, 1);
    assert.equal(c.get('keep'), 'x');
});

test('the background sweep empties the cache after a burst', async () => {
    const c = new BoundedCache({ max: 100, ttlMs: 10, sweepMs: 15 });
    for (let i = 0; i < 50; i++) c.set(`k${i}`, i);
    await sleep(50);
    assert.equal(c.size, 0);
    c.close();
});

test('deleteByPrefix only removes matching keys', () => {
    const c = new BoundedCache({ max: 10, sweepMs: 0 });
    c.set('related:1', 1);
    c.set('related:2', 2);
    c.set('product:1', 3);
    c.deleteByPrefix('related:');
    assert.equal(c.size, 1);
    assert.equal(c.get('product:1'), 3);
});

test('rejects a missing or zero max', () => {
    assert.throws(() => new BoundedCache({}));
    assert.throws(() => new BoundedCache({ max: 0 }));
});

// --- lib/cache.js (shared app cache) keeps its old contract ---

test('cache.get calls the fetcher once, then serves the cached value', async () => {
    let calls = 0;
    const fetcher = async () => { calls++; return { n: 1 }; };
    const a = await cache.get('t:once', 10_000, fetcher);
    const b = await cache.get('t:once', 10_000, fetcher);
    assert.equal(calls, 1);
    assert.equal(a, b);
});

test('cache.get treats a cached null as a hit', async () => {
    let calls = 0;
    await cache.get('t:null', 10_000, async () => { calls++; return null; });
    const v = await cache.get('t:null', 10_000, async () => { calls++; return 'x'; });
    assert.equal(v, null);
    assert.equal(calls, 1);
});

test('cache.invalidate and invalidatePrefix force a re-fetch', async () => {
    let calls = 0;
    const f = async () => ++calls;
    await cache.get('t:inv', 10_000, f);
    cache.invalidate('t:inv');
    assert.equal(await cache.get('t:inv', 10_000, f), 2);
    await cache.get('t:pre:1', 10_000, f);
    cache.invalidatePrefix('t:pre:');
    assert.equal(await cache.get('t:pre:1', 10_000, f), 4);
});

test('cache stays bounded under a flood of distinct keys (bot crawl)', async () => {
    let calls = 0;
    const f = async () => ++calls;
    await cache.get('t:flood:first', 600_000, f);
    for (let i = 0; i < 6000; i++) await cache.get(`t:flood:${i}`, 600_000, f);
    const before = calls;
    await cache.get('t:flood:first', 600_000, f); // evicted -> fetched again
    await cache.get('t:flood:5999', 600_000, f);  // newest -> still cached
    assert.equal(calls, before + 1);
});
