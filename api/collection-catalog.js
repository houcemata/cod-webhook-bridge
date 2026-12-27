import { countOrders, rankCollection, EXCLUDED_ORDER_STATUSES } from "./_collection-rank.js";

const DAY = 24 * 60 * 60 * 1000;
const PAGE = 1000;
const CACHE = "public, s-maxage=300, stale-while-revalidate=900";
const ALIASES = new Map([["gaming", "games"], ["girls", "girl"]]);
const PRODUCT_FIELDS = [
  "slug", "name", "price", "original_price", "images", "variants",
  "collection", "subcollection", "type", "is_bestseller", "featured", "sort_order",
];

function connection() {
  const url = process.env.SUPABASE_URL;
  const key = process.env.SUPABASE_SERVICE_ROLE_KEY;
  if (!url || !key) throw new Error("Supabase server keys are not configured");
  return { url: url.replace(/\/$/, ""), key };
}

async function query(db, table, params, range, count = false) {
  const url = new URL(db.url + "/rest/v1/" + table);
  for (const [k, v] of Object.entries(params)) url.searchParams.append(k, v);
  const headers = { apikey: db.key, Authorization: "Bearer " + db.key };
  if (range) {
    headers.Range = range[0] + "-" + range[1];
    headers["Range-Unit"] = "items";
  }
  if (count) headers.Prefer = "count=exact";
  const response = await fetch(url, { method: "GET", headers, signal: AbortSignal.timeout(8000) });
  if (response.status === 416 && range && range[0] > 0) return { rows: [], total: range[0] };
  if (!response.ok) throw new Error("Supabase " + table + " read failed (" + response.status + ")");
  const rows = await response.json();
  if (!Array.isArray(rows)) throw new Error("Invalid Supabase response");
  const contentRange = response.headers.get("content-range") || "";
  const totalText = contentRange.split("/")[1];
  const total = totalText && /^\d+$/.test(totalText) ? Number(totalText) : null;
  return { rows, total };
}

async function readAll(db, table, params) {
  const first = await query(db, table, params, [0, PAGE - 1], true);
  const rows = first.rows.slice();
  if (!rows.length) return rows;

  if (first.total !== null) {
    const size = rows.length;
    const requests = [];
    for (let offset = size; offset < first.total; offset += size) {
      const end = Math.min(offset + size, first.total) - 1;
      requests.push(query(db, table, params, [offset, end]).then((page) => {
        if (page.rows.length !== end - offset + 1) throw new Error("Catalog changed during paging");
        return page.rows;
      }));
    }
    for (const page of await Promise.all(requests)) rows.push(...page);
    return rows;
  }

  while (true) {
    const offset = rows.length;
    const page = await query(db, table, params, [offset, offset + PAGE - 1]);
    if (!page.rows.length) return rows;
    rows.push(...page.rows);
  }
}

function slimProduct(p) {
  const out = {};
  for (const key of PRODUCT_FIELDS) {
    const value = p[key];
    if (value === null || value === undefined) continue;
    out[key] = value;
  }
  if (Array.isArray(p.images)) out.images = p.images.filter(Boolean).slice(0, 1);
  if (Array.isArray(p.variants)) {
    out.variants = p.variants.map((v) => {
      if (!v || typeof v !== "object") return v;
      const variant = {};
      for (const key of ["label", "name", "title", "price", "image", "options"]) {
        if (v[key] !== undefined && v[key] !== null) variant[key] = v[key];
      }
      if (variant.label) {
        if (variant.name === variant.label) delete variant.name;
        if (variant.title === variant.label) delete variant.title;
      }
      return variant;
    });
  }
  return out;
}

function param(req, url, name) {
  const value = req.query?.[name] ?? url.searchParams.get(name);
  return typeof value === "string" ? value.trim() : "";
}

function send(res, status, body, cache = "no-store") {
  res.setHeader("Cache-Control", cache);
  res.setHeader("Content-Type", "application/json; charset=utf-8");
  res.status(status);
  return res.json(body);
}

export default async function handler(req, res) {
  if (req.method !== "GET" && req.method !== "HEAD") {
    res.setHeader("Allow", "GET, HEAD");
    return send(res, 405, { error: "Method not allowed" });
  }

  const url = new URL(req.url || "/", "http://localhost");
  const requested = param(req, url, "slug");
  if (!requested || requested.length > 100) {
    return send(res, 400, { error: "A valid collection slug is required" });
  }
  const slug = ALIASES.get(requested) || requested;
  const pin = param(req, url, "pin");
  const featured = param(req, url, "featured");

  try {
    const db = connection();
    const now = Date.now();
    const since = new Date(now - 30 * DAY).toISOString();
    const [collections, products, orders] = await Promise.all([
      query(db, "collections", {
        select: "slug,name_ar,name_en,has_subs,subs",
        slug: "eq." + slug,
        limit: "1",
      }),
      readAll(db, "products", {
        select: [...PRODUCT_FIELDS, "created_at"].join(","),
        active: "eq.true",
        collection: "eq." + slug,
        order: "id.asc",
      }),
      readAll(db, "orders", {
        select: "id,created_at,status,product,items",
        created_at: "gte." + since,
        or: "(status.is.null,status.not.in.(" + EXCLUDED_ORDER_STATUSES.join(",") + "))",
        order: "id.asc",
      }),
    ]);

    const collection = collections.rows[0] || null;
    if (!collection && !products.length) {
      return send(res, 404, { error: "Collection not found" });
    }

    const stats = countOrders(products, orders, now);
    const ranked = rankCollection(products, { stats, now, pin, featured }).map(slimProduct);
    return send(res, 200, {
      collection,
      products: ranked,
      meta: {
        total: ranked.length,
        ranked_at: new Date(now).toISOString(),
        window_days: 30,
        hot_days: 7,
      },
    }, CACHE);
  } catch (error) {
    console.error("collection-catalog:", error?.message || error);
    return send(res, 503, { error: "Catalog temporarily unavailable" });
  }
}
