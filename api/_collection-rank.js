const DAY = 24 * 60 * 60 * 1000;
export const EXCLUDED_ORDER_STATUSES = ["draft", "canceled", "duplicated"];

// Supabase stores these timestamps without a time zone; they are UTC.
export function timestamp(value) {
  if (value instanceof Date) return value.getTime();
  if (typeof value === "number") return value;
  if (!value) return NaN;
  const s = String(value).trim().replace(" ", "T");
  const zoned = /(?:Z|[+-]\d{2}(?::?\d{2})?)$/i.test(s);
  return Date.parse(zoned ? s : s + "Z");
}

const norm = (v) => String(v ?? "").trim().toLowerCase();
const num = (v) => {
  const n = Number(v);
  return Number.isFinite(n) && n > 0 ? n : 0;
};

export function isCountedOrder(order) {
  const status = norm(order?.status);
  return !!order && !EXCLUDED_ORDER_STATUSES.includes(status) && status !== "cancelled";
}

export function countOrders(products = [], orders = [], now = Date.now()) {
  const current = timestamp(now);
  const bySlug = new Map();
  const byName = new Map();
  const stats = new Map();
  for (const p of products) {
    bySlug.set(norm(p.slug), p.slug);
    if (p.name && !byName.has(norm(p.name))) byName.set(norm(p.name), p.slug);
    stats.set(p.slug, { orders_7d: 0, orders_30d: 0 });
  }

  for (const order of orders) {
    if (!isCountedOrder(order)) continue;
    const created = timestamp(order.created_at);
    if (!Number.isFinite(created) || created < current - 30 * DAY || created > current) continue;

    const matched = new Set();
    let items = order.items;
    if (typeof items === "string") {
      try { items = JSON.parse(items); } catch { items = null; }
    }
    if (Array.isArray(items) && items.length) {
      for (const item of items) {
        if (!item || typeof item !== "object") continue;
        const slug = item.product_slug || item.slug;
        const match = slug ? bySlug.get(norm(slug)) : byName.get(norm(item.product || item.name));
        if (match !== undefined) matched.add(match);
      }
    } else if (order.product) {
      const match = bySlug.get(norm(order.product)) ?? byName.get(norm(order.product));
      if (match !== undefined) matched.add(match);
    }

    for (const slug of matched) {
      const s = stats.get(slug);
      s.orders_30d++;
      if (created >= current - 7 * DAY) s.orders_7d++;
    }
  }
  return stats;
}

export function orderScore(stats = {}) {
  return num(stats.orders_7d) * 3 + num(stats.orders_30d);
}

function compareText(a, b) {
  const x = String(a ?? "");
  const y = String(b ?? "");
  return x < y ? -1 : x > y ? 1 : 0;
}

export function pinProduct(products = [], ...candidates) {
  for (const candidate of candidates) {
    if (typeof candidate !== "string" || !candidate.trim()) continue;
    const wanted = candidate.trim();
    let index = products.findIndex((p) => p.slug === wanted);
    if (index < 0) index = products.findIndex((p) => norm(p.slug) === norm(wanted));
    if (index >= 0) {
      const result = products.slice();
      const [pinned] = result.splice(index, 1);
      result.unshift(pinned);
      return result;
    }
  }
  return products.slice();
}

export function rankCollection(products = [], options = {}) {
  if (!Array.isArray(products) || products.length === 0) return [];
  const now = options.now === undefined ? Date.now() : timestamp(options.now);
  const source = options.stats ?? (options.orders ? countOrders(products, options.orders, now) : null);
  const lookup = (slug) => {
    if (!source) return {};
    if (source instanceof Map) return source.get(slug) || {};
    return Object.prototype.hasOwnProperty.call(source, slug) ? source[slug] || {} : {};
  };

  const entries = products.map((product) => {
    const s = { ...lookup(product.slug) };
    for (const key of ["orders_7d", "orders_30d", "orders_all_time"]) {
      if (s[key] === undefined && product[key] !== undefined) s[key] = product[key];
    }
    const created = timestamp(product.created_at);
    return {
      product,
      score: orderScore(s),
      allTime: num(s.orders_all_time),
      created: Number.isFinite(created) ? created : -Infinity,
    };
  });

  entries.sort((a, b) => {
    if (a.score !== b.score) return b.score - a.score;
    return b.allTime - a.allTime
      || Number(!!b.product.is_bestseller) - Number(!!a.product.is_bestseller)
      || Number(!!b.product.featured) - Number(!!a.product.featured)
      || (a.created === b.created ? 0 : a.created > b.created ? -1 : 1)
      || compareText(a.product.slug, b.product.slug);
  });

  const sorted = entries.map((e) => e.product);
  const top = sorted.slice(0, 4);
  const fresh = entries.slice(4).filter((e) => e.created >= now - 14 * DAY && e.created <= now).slice(0, 4);
  const freshSet = new Set(fresh.map((e) => e.product));
  const queue = fresh.map((e) => e.product);
  const rest = sorted.slice(4).filter((p) => !freshSet.has(p));

  const result = top.slice();
  let f = 0;
  let r = 0;
  while (f < queue.length || r < rest.length) {
    const slot = result.length + 1;
    const freshSlot = slot === 5 || slot === 7 || slot === 9 || slot === 11;
    if (f < queue.length && (freshSlot || r >= rest.length)) result.push(queue[f++]);
    else result.push(rest[r++]);
  }

  return pinProduct(result, options.pin, options.featured);
}
