// Pricing tests for /api/create-order, run against the real handler with
// Supabase, IP lookup, push and analytics stubbed. Nothing leaves the machine.
//   node --experimental-test-module-mocks --test scripts/test-create-order-pricing.mjs
import { test, mock } from "node:test";
import assert from "node:assert/strict";

const api = (f) => new URL("../api/" + f, import.meta.url).href;
const poster = (slug) => ({
  name: slug.toUpperCase(), slug, price: 1450, active: true, type: "poster",
  variants: [
    { name: "30x40 cm", label: "30x40 cm", price: 1450, options: { Taille: "30x40 cm" } },
    { name: "40x60 cm", label: "40x60 cm", price: 1950, options: { Taille: "40x60 cm" } },
  ],
});
const set = (slug) => ({
  name: slug.toUpperCase(), slug, price: 2900, active: true, type: "set",
  variants: [{ name: "30x40 cm", label: "30x40 cm", price: 2900 }, { name: "40x60 cm", label: "40x60 cm", price: 3900 }],
});
const PRODUCTS = Object.fromEntries(
  [poster("oran-01"), poster("london-02"), poster("paris-01"), poster("ace"), set("ess-liquid-set"), set("levi-split")].map((p) => [p.slug, p])
);
const SHIPPING = { 25: { home_delivery: 450, stop_desk: 300 } };
let inserted = [];
let analytics = [];

function query(table) {
  const f = {};
  const q = {
    select: () => q, eq: (k, v) => ((f[k] = v), q), neq: () => q, gte: () => q, order: () => q, limit: () => q,
    ilike: (k, v) => ((f[k] = String(v).toLowerCase()), q),
    insert: async (row) => { inserted.push(row); return { error: null }; },
    update: () => ({ eq: async () => ({ error: null }) }),
    maybeSingle: async () => {
      if (table === "products") return { data: PRODUCTS[f.slug] || null, error: null };
      if (table === "shipping_rates") return { data: SHIPPING[f.wilaya_id] || null, error: null };
      return { data: null, error: null }; // no drafts
    },
    in: (k, values) => ((f["in"] = values), q),
    then: (ok) => ok(table === "products"
      ? { data: (f.in || []).map((slug) => PRODUCTS[slug]).filter(Boolean), error: null }
      : { count: 0, data: [], error: null }),
  };
  return q;
}
mock.module(api("_auth.js"), { exports: { getServiceClient: () => ({ from: query, rpc: async () => ({ data: 1 }) }) } });
mock.module(api("_ip.js"), { exports: {
  clientIpFromRequest: () => "105.100.1.1", checkIpCountry: async () => ({ ok: true }),
  IP_BLOCKED_MESSAGE: "blocked", IP_LIMIT_MESSAGE: "limit",
} });
mock.module(api("_push.js"), { exports: { sendNewOrderPush: async () => {} } });
mock.module(api("_analytics.js"), { exports: { sendAllAnalytics: async (e) => { analytics.push(e); } } });
globalThis.fetch = async () => ({ ok: true }); // ntfy

const { default: handler } = await import(api("create-order.js"));

const customer = { name: "Test", phone: "0555123456", wilaya: "Constantine", wilaya_id: 25, commune: "El Khroub", delivery_type: "home" };
async function order(body) {
  inserted = []; analytics = [];
  let status = 0, json = null;
  const res = { status(c) { status = c; return res; }, json(j) { json = j; return res; } };
  await handler({ method: "POST", headers: { host: "x" }, body: { ...customer, ...body } }, res);
  assert.equal(status, 200, JSON.stringify(json));
  return { row: inserted[0], json, value: analytics[0]?.value };
}
const items = (...pairs) => pairs.map(([product_slug, variant_label]) => ({ product_slug, variant_label }));
const S = "30x40 cm", L = "40x60 cm";

test("1 panel pays full price", async () => {
  const { row, value } = await order({ items: items(["oran-01", S]) });
  assert.equal(row.prix_total, 1450 + 450);
  assert.equal(value, row.prix_total);
});

test("buy 2 get 3: the 3rd panel is free", async () => {
  const { row, json } = await order({ items: items(["oran-01", S], ["london-02", S], ["oran-01", S]) });
  assert.equal(json.free_count, 1);
  assert.equal(row.items.filter((i) => i.is_free).length, 1);
  assert.equal(row.prix_total, 2900 + 450);
});

test("buy 4 get 6: 2 free, then the existing -500 order discount", async () => {
  const { row, json, value } = await order({ items: items(...Array(6).fill(["ace", S])) });
  assert.equal(json.free_count, 2);
  assert.equal(row.prix_total, 4 * 1450 - 500 + 450);
  assert.equal(value, row.prix_total, "CAPI Purchase value is the real bundle total");
});

test("buy 4 get 6 in 40x60: 2 free, -1000", async () => {
  const { row } = await order({ items: items(...Array(6).fill(["paris-01", L])) });
  assert.equal(row.prix_total, 4 * 1950 - 1000 + 450);
});

test("mixed sizes: the cheapest panels are the free ones", async () => {
  const three = await order({ items: items(["oran-01", L], ["london-02", L], ["ace", S]) });
  assert.deepEqual(three.row.items.filter((i) => i.is_free).map((i) => i.line_price === 0 && i.price), [1450]);
  assert.equal(three.row.prix_total, 2 * 1950 + 450);
  const six = await order({ items: items(["oran-01", L], ["oran-01", L], ["ace", S], ["paris-01", L], ["ace", S], ["london-02", L]) });
  assert.deepEqual(six.row.items.filter((i) => i.is_free).map((i) => i.price), [1450, 1450]);
  assert.equal(six.row.prix_total, 4 * 1950 - 1000 + 450);
});

test("tampered client prices and totals are ignored", async () => {
  const honest = await order({ items: items(...Array(6).fill(["ace", S])) });
  const tampered = await order({
    prix_total: 10, total: 10, cart_discount: 99999, shipping_cost: 0,
    items: Array(6).fill({ product_slug: "ace", variant_label: S, price: 1, line_price: 0, is_free: true }),
  });
  assert.equal(tampered.row.prix_total, honest.row.prix_total);
  assert.equal(tampered.row.shipping_cost, 450);
  assert.equal(tampered.row.items.filter((i) => i.is_free).length, 2);
});

test("non-bundle single-product order is unchanged", async () => {
  const { row, value } = await order({ product_slug: "oran-01", variant_label: L });
  assert.equal(row.prix_total, 1950 + 450);
  assert.equal(row.product, "ORAN-01");
  assert.equal(row.items, undefined);
  assert.equal(value, 1950 + 450);
});

test("sets never become free (existing cart rule)", async () => {
  const { row } = await order({ items: items(["ess-liquid-set", S], ["oran-01", S], ["london-02", S], ["ace", S]) });
  assert.equal(row.items.find((i) => i.product_slug === "ess-liquid-set").is_free, false);
  assert.equal(row.prix_total, 2900 + 2 * 1450 - 500 + 450); // 1 poster free, 5800 -> -500
});

const storedDiscount = (row) => row.items.reduce((sum, i) => sum + (i.order_discount || 0), 0);

test("bundle buy 2 get 3: 3rd free, below first order discount", async () => {
  const { row, json, value } = await order({ bundle: true, items: items(["oran-01", S], ["london-02", S], ["oran-01", S]) });
  assert.equal(json.free_count, 1);
  assert.equal(row.prix_total, 2900 + 450);
  assert.equal(storedDiscount(row), 0);
  assert.equal(value, row.prix_total);
});

test("bundle buy 4 get 6 at 30x40: 5,300 + shipping", async () => {
  const { row, json, value } = await order({ bundle: true, items: items(...Array(6).fill(["ace", S])) });
  assert.equal(json.free_count, 2);
  assert.equal(row.prix_total, 5300 + 450);
  assert.equal(storedDiscount(row), 500);
  assert.equal(value, 5300 + 450, "CAPI Purchase value is the real bundle total");
});

test("bundle buy 4 get 6 at 40x60: 6,800 + shipping", async () => {
  const { row } = await order({ bundle: true, items: items(...Array(6).fill(["paris-01", L])) });
  assert.equal(row.prix_total, 6800 + 450);
  assert.equal(storedDiscount(row), 1000);
});

test("bundle with mixed sizes: cheapest are free, then order discount", async () => {
  const three = await order({ bundle: true, items: items(["oran-01", L], ["london-02", S], ["ace", S]) });
  assert.deepEqual(three.row.items.filter((i) => i.is_free).map((i) => i.price), [1450]);
  assert.equal(three.row.prix_total, 3400 + 450);
  const six = await order({ bundle: true, items: items(["oran-01", L], ["oran-01", L], ["ace", S], ["paris-01", L], ["ace", S], ["london-02", L]) });
  assert.deepEqual(six.row.items.filter((i) => i.is_free).map((i) => i.price), [1450, 1450]);
  assert.equal(six.row.prix_total, 6800 + 450);
  assert.equal(storedDiscount(six.row), 1000);
  const sixMixed = await order({ bundle: true, items: items(["oran-01", L], ["oran-01", L], ["ace", S], ["paris-01", S], ["ace", S], ["london-02", S]) });
  assert.equal(sixMixed.row.prix_total, 5800 + 450);
  assert.equal(storedDiscount(sixMixed.row), 1000);
  const oneUpgrade = await order({ bundle: true, items: items(["oran-01", L], ...Array(5).fill(["ace", S])) });
  assert.equal(oneUpgrade.row.prix_total, 5300 + 450);
  assert.equal(storedDiscount(oneUpgrade.row), 1000);
});

test("bundle flag does not change pricing; tampered prices still ignored", async () => {
  const str = await order({ bundle: "true", items: items(...Array(6).fill(["ace", S])) });
  assert.equal(str.row.prix_total, 4 * 1450 - 500 + 450, "a non-boolean flag keeps cart pricing");
  const tampered = await order({
    bundle: true, prix_total: 10, cart_discount: 99999,
    items: Array(6).fill({ product_slug: "ace", variant_label: S, price: 1, is_free: true }),
  });
  assert.equal(tampered.row.prix_total, 5300 + 450);
});

test("non-bundle cart orders still get the order-value discount", async () => {
  const six = await order({ items: items(...Array(6).fill(["ace", S])) });
  assert.equal(six.row.prix_total, 4 * 1450 - 500 + 450);
  assert.equal(six.row.items[0].order_discount, 500);
  const off = await order({ bundle: false, items: items(...Array(6).fill(["paris-01", L])) });
  assert.equal(off.row.prix_total, 4 * 1950 - 1000 + 450);
});

const SET = "ess-liquid-set", SET2 = "levi-split";
const bundleCases = [
  ["one small set", [[SET, S]], 2900],
  ["one large set", [[SET, L]], 3900], // 3900 - 0
  ["two small sets", [[SET, S], [SET2, S]], 5300], // 5800 - 500
  ["two large sets", [[SET, L], [SET2, L]], 6800], // 7800 - 1000
  ["two sets of different sizes", [[SET, S], [SET2, L]], 5800], // 6800 - 1000
  ["small set and three small posters", [[SET, S], ["oran-01", S], ["london-02", S], ["ace", S]], 5300], // 5800 - 500
  ["large set and three large posters", [[SET, L], ["oran-01", L], ["london-02", L], ["ace", L]], 6800], // 7800 - 1000
  ["small set and mixed posters", [[SET, S], ["oran-01", L], ["london-02", L], ["ace", S]], 5800], // 6800 - 1000
  ["large set and mixed posters", [[SET, L], ["oran-01", S], ["london-02", S], ["ace", L]], 6300], // 7300 - 1000
  ["single poster bundle", [["oran-01", L]], 1950], // 1950 - 0
];

for (const [name, pairs, expected] of bundleCases) {
  test("bundle pricing: " + name, async () => {
    const { row, value } = await order({
      bundle: true,
      phone: "+213 555-12-34-56",
      items: pairs.map(([product_slug, variant_label]) => ({ product_slug, variant_label, price: 1, product_type: "poster" })),
    });
    assert.equal(row.phone, "0555123456");
    assert.equal(row.prix_total, expected + 450);
    assert.equal(value, expected + 450);
    const normal = await order({ items: items(...pairs) });
    assert.equal(normal.row.prix_total, expected + 450);
    assert.deepEqual(row.items.map((i) => [i.product_slug, i.variant, i.product_type]),
      pairs.map(([slug, size]) => [slug, size, PRODUCTS[slug].type]));
    assert.ok(row.items.filter((i) => i.product_type === "set").every((i) => !i.is_free && i.line_price === i.price));
  });
}

test("bundle orders normalize international, Arabic and dashed phone numbers", async () => {
  for (const phone of ["+213555123456", "00213 555 123 456", "0555-12-34-56", "٠٥٥٥١٢٣٤٥٦", "+٢١٣ ٥٥٥ ١٢٣ ٤٥٦", "۰۵۵۵۱۲۳۴۵۶"]) {
    const { row } = await order({ bundle: true, phone, items: items([SET, S]) });
    assert.equal(row.phone, "0555123456", phone);
  }
  inserted = [];
  let status;
  const res = { status(c) { status = c; return res; }, json() { return res; } };
  await handler({ method: "POST", headers: { host: "x" }, body: { ...customer, bundle: true, phone: "+213123", items: items([SET, S]) } }, res);
  assert.equal(status, 400);
  assert.equal(inserted.length, 0);
});

const { default: draftHandler } = await import(api("create-draft-order.js"));
async function draft(body) {
  inserted = []; analytics = [];
  let status, json;
  const res = { status(c) { status = c; return res; }, json(j) { json = j; return res; } };
  await draftHandler({ method: "POST", headers: { host: "x" }, body: { ...customer, mode: "draft", ...body } }, res);
  assert.equal(status, 200, JSON.stringify(json));
  return inserted[0];
}

test("bundle drafts keep real sets, bundle prices and normalized phones without Purchase", async () => {
  for (const [name, pairs, expected] of bundleCases) {
    const row = await draft({ bundle: true, phone: "٠٠٢١٣٥٥٥١٢٣٤٥٦", items: items(...pairs) });
    assert.equal(row.status, "draft", name);
    assert.equal(row.phone, "0555123456", name);
    assert.equal(row.prix_total, expected + 450, name);
    assert.deepEqual(row.items.map((i) => [i.product_slug, i.product_type]), pairs.map(([slug]) => [slug, PRODUCTS[slug].type]));
    assert.equal(analytics.length, 0);
  }
  const normal = await draft({ items: items([SET, S], [SET2, S]) });
  assert.equal(normal.prix_total, 5800 - 500 + 450);
});

const { readFileSync } = await import("node:fs");
const { runInNewContext } = await import("node:vm");
const cartSource = readFileSync(new URL("../public/cart.js", import.meta.url), "utf8");
const pricingStart = cartSource.indexOf("  function normalizeType(");
const pricingEnd = cartSource.indexOf("  function normalizePhone(");
assert.ok(pricingStart >= 0 && pricingEnd > pricingStart);
const clientTotals = runInNewContext(cartSource.slice(pricingStart, pricingEnd) + "\ncomputeTotals;", { coBundle: true });

const expectedDiscount = (subtotal) =>
  subtotal >= 13000 ? 3000 : subtotal >= 9500 ? 2000 : subtotal >= 6000 ? 1000 : subtotal >= 4000 ? 500 : 0;
const extendedCases = [];
const smallPrices = [1450, 2900, 2900, 3850, 5300, 5300, 6250, 7700, 7700, 8150];
const largePrices = [1950, 3900, 3900, 5350, 6800, 6800, 7750, 9700, 9700, 10650];
for (let n = 1; n <= 10; n++) {
  const free = Math.floor(n / 3);
  extendedCases.push([n + " small singles", Array(n).fill(["ace", S]), smallPrices[n - 1], free]);
  extendedCases.push([n + " large singles", Array(n).fill(["ace", L]), largePrices[n - 1], free]);
}
extendedCases.push(
  ["15 small singles reach the highest tier", Array(15).fill(["ace", S]), 11500, 5],
  ["one set + one single = 4 panels", [[SET, S], ["ace", S]], 3850, 0],
  ["one set + two singles = 5 panels", [[SET, S], ["ace", S], ["oran-01", L]], 5300, 0],
  ["two sets + one single = 7 panels", [[SET, S], [SET2, S], ["ace", S]], 6250, 0],
  ["two sets + two singles = 8 panels", [[SET, L], [SET2, S], ["ace", S], ["oran-01", S]], 7700, 0],
  ["three small sets = 9 panels", [[SET, S], [SET2, S], [SET, S]], 7700, 0],
  ["three large sets = 9 panels", [[SET, L], [SET2, L], [SET, L]], 9700, 0],
  ["four large sets = 12 panels", [[SET, L], [SET2, L], [SET, L], [SET2, L]], 12600, 0],
  ["three sets + one single = 10 panels", [[SET, S], [SET2, S], [SET, S], ["ace", L]], 8650, 0],
  ["one set + four singles = 7 panels", [["ace", L], [SET, S], ["oran-01", S], ["ace", L], ["london-02", S]], 7250, 1],
  ["one set + six singles = 9 panels", [...Array(6).fill(["ace", S]), [SET2, L]], 7700, 2],
  ["two sets + four singles = 10 panels", [[SET, S], ...Array(4).fill(["ace", S]), [SET2, S]], 8150, 1],
  ["ten mixed singles", Array.from({ length: 10 }, (_, i) => ["ace", i % 2 ? L : S]), 10650, 3],
);

for (const [name, pairs, expected, free] of extendedCases) {
  test("extended bundle pricing: " + name, async () => {
    const { row, json, value } = await order({ bundle: true, items: items(...pairs) });
    const cart = pairs.map(([slug, size]) => {
      const p = PRODUCTS[slug];
      return { price: p.variants.find((v) => v.label === size).price, product_type: p.type };
    });
    const client = clientTotals(cart);
    const main = await order({ items: items(...pairs) });
    assert.equal(row.prix_total, expected + 450);
    assert.equal(main.row.prix_total, row.prix_total);
    assert.equal(value, expected + 450);
    assert.equal(json.free_count, free);
    assert.equal(row.items.filter((i) => i.is_free).length, free);
    const afterFree = row.items.reduce((sum, i) => sum + i.line_price, 0);
    assert.equal(storedDiscount(row), expectedDiscount(afterFree));
    assert.equal(client.total, expected);
    assert.equal(client.freeCount, free);
    assert.equal(client.thresholdDiscount, expectedDiscount(afterFree));
    assert.deepEqual([...client.freeCartIdx].sort((a, b) => a - b),
      row.items.flatMap((i, index) => i.is_free ? [index] : []));
    assert.deepEqual(row.items.map((i) => [i.product_slug, i.variant, i.product_type]),
      pairs.map(([slug, size]) => [slug, size, PRODUCTS[slug].type]));
    assert.ok(row.items.filter((i) => i.product_type === "set").every((i) => !i.is_free && i.line_price === i.price));
  });
}

test("extended bundle drafts keep the same prices", async () => {
  for (const [name, pairs, expected] of extendedCases) {
    const row = await draft({ bundle: true, items: items(...pairs) });
    assert.equal(row.prix_total, expected + 450, name);
  }
});
