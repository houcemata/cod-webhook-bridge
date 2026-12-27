import test from "node:test";
import assert from "node:assert/strict";
import { countOrders, orderScore, rankCollection, pinProduct } from "../api/_collection-rank.js";

const now = Date.parse("2026-12-27T12:00:00Z");
const ago = (days) => new Date(now - days * 86400000).toISOString();
const product = (slug, extra = {}) => ({ slug, name: "Name " + slug, created_at: ago(100), ...extra });
const order = (slug, days = 1, extra = {}) => ({
  status: "delivered",
  created_at: ago(days),
  items: [{ product_slug: slug }],
  ...extra,
});
const slugs = (list) => list.map((p) => p.slug);

test("scores 7-day orders three times on top of 30-day orders", () => {
  const products = [product("monthly"), product("hot"), product("old")];
  const orders = [
    ...Array.from({ length: 4 }, () => order("monthly", 10)),
    order("hot", 2),
    order("hot", 3),
    order("old", 31),
  ];
  const stats = countOrders(products, orders, now);
  assert.deepEqual(stats.get("hot"), { orders_7d: 2, orders_30d: 2 });
  assert.deepEqual(stats.get("monthly"), { orders_7d: 0, orders_30d: 4 });
  assert.deepEqual(stats.get("old"), { orders_7d: 0, orders_30d: 0 });
  assert.equal(orderScore(stats.get("hot")), 8);
  assert.equal(orderScore(stats.get("monthly")), 4);
  assert.deepEqual(slugs(rankCollection(products, { orders, now })), ["hot", "monthly", "old"]);
});

test("counts each product once per order, supports legacy orders, and excludes invalid sales", () => {
  const products = [product("a"), product("b")];
  const orders = [
    order("a", 1, { items: [{ product_slug: "a" }, { product_slug: "a" }, { product_slug: "b" }] }),
    order("a", 2, { status: "draft" }),
    order("a", 2, { status: "canceled" }),
    order("a", 2, { status: "cancelled" }),
    order("a", 2, { status: "duplicated" }),
    order("a", 7, { status: "confirmed", from_draft: true }),
    order("b", 30),
    { status: "pending", created_at: ago(8).replace("Z", ""), items: null, product: "Name a" },
    order("a", -1),
    order("unknown", 1),
  ];
  const stats = countOrders(products, orders, now);
  assert.deepEqual(stats.get("a"), { orders_7d: 2, orders_30d: 3 });
  assert.deepEqual(stats.get("b"), { orders_7d: 1, orders_30d: 2 });
});

test("falls back to all-time sales, bestseller and featured flags, then date and slug", () => {
  const products = [
    product("z"),
    product("b"),
    product("a"),
    product("newer", { created_at: ago(30) }),
    product("featured", { featured: true }),
    product("best", { is_bestseller: true }),
    product("history"),
    product("recent"),
    product("undated", { created_at: null }),
  ];
  const stats = {
    history: { orders_all_time: 12 },
    recent: { orders_7d: 0, orders_30d: 1 },
  };
  assert.deepEqual(slugs(rankCollection(products, { stats, now })), [
    "recent", "history", "best", "featured", "newer", "a", "b", "z", "undated",
  ]);
});

test("sprinkles at most four fresh designs into slots 5–12 and preserves the top four", () => {
  const products = Array.from({ length: 20 }, (_, i) => product("p" + String(i).padStart(2, "0")));
  const stats = Object.fromEntries(products.map((p, i) => [p.slug, { orders_30d: 100 - i }]));
  for (const i of [0, 14, 15, 16, 17, 18]) products[i].created_at = ago(3);
  products[19].created_at = ago(15);
  const result = slugs(rankCollection(products, { stats, now }));
  assert.deepEqual(result.slice(0, 4), ["p00", "p01", "p02", "p03"]);
  assert.deepEqual([4, 6, 8, 10].map((i) => result[i]), ["p14", "p15", "p16", "p17"]);
  assert.deepEqual([5, 7, 9, 11].map((i) => result[i]), ["p04", "p05", "p06", "p07"]);
  assert.deepEqual(result.slice(12), ["p08", "p09", "p10", "p11", "p12", "p13", "p18", "p19"]);
  assert.equal(new Set(result).size, products.length);
});

test("includes designs exactly 14 days old and ignores future or older designs", () => {
  const products = Array.from({ length: 8 }, (_, i) => product("p" + i));
  const stats = Object.fromEntries(products.map((p, i) => [p.slug, { orders_30d: 20 - i }]));
  products[5].created_at = ago(14);
  products[6].created_at = ago(14.01);
  products[7].created_at = ago(-1);
  const result = slugs(rankCollection(products, { stats, now }));
  assert.equal(result[4], "p5");
  assert.equal(result[5], "p4");
});

test("pins an ad product to slot one without duplicating or losing products", () => {
  const products = Array.from({ length: 8 }, (_, i) => product("p" + i));
  const base = slugs(rankCollection(products, { now }));
  const pinned = slugs(rankCollection(products, { now, pin: "p6", featured: "p3" }));
  assert.deepEqual(pinned, ["p6", ...base.filter((s) => s !== "p6")]);
  assert.equal(rankCollection(products, { now, featured: "p3" })[0].slug, "p3");
  assert.deepEqual(slugs(rankCollection(products, { now, pin: "missing" })), base);
  assert.equal(rankCollection(products, { now, pin: "missing", featured: "p2" })[0].slug, "p2");
  assert.deepEqual(slugs(pinProduct(products, "p0")), slugs(products));
});

test("returns the same order across runs and input permutations without mutating input", () => {
  const products = Array.from({ length: 15 }, (_, i) => product("p" + String(i).padStart(2, "0"), {
    created_at: i % 3 === 0 ? ago(2) : ago(60),
  }));
  const original = structuredClone(products);
  const orders = [order("p04", 1), order("p08", 10)];
  const first = slugs(rankCollection(products, { orders, now }));
  assert.deepEqual(slugs(rankCollection(products, { orders, now })), first);
  assert.deepEqual(slugs(rankCollection([...products].reverse(), { orders: [...orders].reverse(), now })), first);
  assert.deepEqual(products, original);
});

test("handles empty and small collections", () => {
  assert.deepEqual(rankCollection([], { now }), []);
  assert.deepEqual(rankCollection(undefined), []);
  assert.deepEqual(slugs(rankCollection([product("one")], { now, pin: "one" })), ["one"]);
  const small = [
    product("a"), product("b"), product("c"), product("d"),
    product("e", { created_at: ago(1) }),
    product("f", { created_at: ago(2) }),
  ];
  const result = rankCollection(small, { now, pin: "f" });
  assert.equal(result.length, small.length);
  assert.equal(result[0].slug, "f");
  assert.deepEqual(new Set(slugs(result)), new Set(slugs(small)));
});
