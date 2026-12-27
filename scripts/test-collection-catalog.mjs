import test from "node:test";
import assert from "node:assert/strict";
import handler from "../api/collection-catalog.js";

async function call(query, method = "GET") {
  const headers = {};
  const res = {
    code: 200,
    headers,
    setHeader(k, v) { headers[k.toLowerCase()] = v; },
    status(code) { this.code = code; return this; },
    json(body) { this.body = body; return this; },
  };
  await handler({ method, url: "/api/collection-catalog?" + query }, res);
  return res;
}

test("catalog endpoint pages orders, returns slim ranked products, and caches success", async (t) => {
  const original = globalThis.fetch;
  const env = { url: process.env.SUPABASE_URL, key: process.env.SUPABASE_SERVICE_ROLE_KEY };
  process.env.SUPABASE_URL = "https://example.supabase.co";
  process.env.SUPABASE_SERVICE_ROLE_KEY = "test-key";
  t.after(() => {
    globalThis.fetch = original;
    for (const [name, value] of [["SUPABASE_URL", env.url], ["SUPABASE_SERVICE_ROLE_KEY", env.key]]) {
      if (value === undefined) delete process.env[name];
      else process.env[name] = value;
    }
  });

  const requests = [];
  const now = new Date().toISOString();
  const orders = Array.from({ length: 1201 }, (_, i) => ({
    id: i + 1,
    created_at: now,
    status: "delivered",
    product: null,
    items: [{ product_slug: i < 1200 ? "a" : "b" }],
  }));
  // Put the winning product beyond the first 1,000 rows.
  orders.forEach((o, i) => { o.items[0].product_slug = i === 0 ? "a" : i >= 1000 ? "b" : "other"; });
  let fail = false;
  globalThis.fetch = async (input, init) => {
    const url = new URL(input);
    const table = url.pathname.split("/").pop();
    requests.push({ table, url, init });
    if (fail) return new Response("failure", { status: 500 });
    let rows;
    if (table === "collections") rows = [{ slug: "anime", name_ar: "أنمي", subs: [] }];
    if (table === "products") rows = ["a", "b", "c"].map((slug) => ({
      slug, name: slug, price: 1450, images: ["one.jpg", "two.jpg"],
      variants: [{ label: "30x40 cm", name: "30x40 cm", price: 1450 }],
      description_ar: "long description", created_at: "2026-01-01T00:00:00",
    }));
    if (table === "orders") rows = orders;
    const range = init.headers.Range;
    const total = rows.length;
    if (range) {
      const [start, end] = range.split("-").map(Number);
      rows = rows.slice(start, Math.min(end + 1, start + 1000));
    }
    return new Response(JSON.stringify(rows), {
      headers: range ? { "content-range": "0-" + (rows.length - 1) + "/" + total } : {},
    });
  };

  const res = await call("slug=anime");
  assert.equal(res.code, 200);
  assert.equal(res.headers["cache-control"], "public, s-maxage=300, stale-while-revalidate=900");
  assert.deepEqual(res.body.products.map((p) => p.slug), ["b", "a", "c"]);
  assert.equal(res.body.meta.total, 3);
  assert.equal(res.body.meta.window_days, 30);
  assert.equal(res.body.meta.hot_days, 7);
  assert.deepEqual(res.body.products[0].images, ["one.jpg"]);
  assert.equal("description_ar" in res.body.products[0], false);
  assert.equal("created_at" in res.body.products[0], false);
  assert.deepEqual(res.body.products[0].variants, [{ label: "30x40 cm", price: 1450 }]);

  const orderRequests = requests.filter((r) => r.table === "orders");
  assert.equal(orderRequests.length, 2);
  assert.equal(orderRequests[1].init.headers.Range, "1000-1200");
  assert.match(orderRequests[0].url.searchParams.get("created_at"), /^gte\./);
  assert.match(orderRequests[0].url.searchParams.get("or"), /draft,canceled,duplicated/);
  assert.ok(requests.every((r) => r.init.method === "GET"));
  const productRequest = requests.find((r) => r.table === "products");
  assert.equal(productRequest.url.searchParams.get("active"), "eq.true");

  const pinned = await call("slug=anime&pin=c");
  assert.deepEqual(pinned.body.products.map((p) => p.slug), ["c", "b", "a"]);

  assert.equal((await call("")).code, 400);
  assert.equal((await call("slug=anime", "POST")).code, 405);

  fail = true;
  const log = t.mock.method(console, "error", () => {});
  const failed = await call("slug=anime");
  assert.equal(failed.code, 503);
  assert.equal(failed.headers["cache-control"], "no-store");
  assert.equal(log.mock.callCount(), 1);
});
