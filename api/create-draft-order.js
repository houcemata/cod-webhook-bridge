import { getServiceClient } from "./_auth.js";
import { getCustomCatalogProduct } from "./_catalog.js";
import { clientIpFromRequest, checkIpCountry, IP_BLOCKED_MESSAGE } from "./_ip.js";
import { buildAttribution } from "./_attribution.js";
import { normalizePhone } from "./_phone.js";
import { isPosterItem, orderValueDiscount } from "./_cart-pricing.js";

function normalizeText(value) {
  return String(value || "").trim();
}


function createOrderId() {
  return `${Date.now()}${Math.floor(100 + Math.random() * 900)}`;
}

function isSameOriginRequest(req) {
  const origin = req.headers.origin;
  const host = req.headers.host;
  if (!origin || !host) return true;
  try {
    return new URL(origin).host === host;
  } catch {
    return false;
  }
}

function resolveVariant(product, payload) {
  const raw = product.variants;
  let list = [];
  if (Array.isArray(raw)) list = raw;
  else if (raw && typeof raw === "object") {
    list = Object.entries(raw).map(([name, value]) =>
      typeof value === "object" ? { name, ...value } : { name, price: value }
    );
  }
  if (!list.length) {
    return { name: "Standard", label: "Standard", price: Number(product.price || 0) };
  }
  const variantLabel = normalizeText(payload.variant_label).toLowerCase();
  if (variantLabel) {
    const match = list.find((variant) => {
      const label = normalizeText(variant.label || variant.name).toLowerCase();
      return label === variantLabel;
    });
    if (match) return match;
  }
  return list[0];
}

async function saveCartDraft(res, supabase, body, phone, ip, attribution) {
  const name = normalizeText(body.name);
  if (!name) return res.status(400).json({ error: "Name is required" });
  const items = body.items;
  if (!items.length || items.length > 100) {
    return res.status(400).json({ error: "Cart is empty or too large" });
  }
  const slugs = [...new Set(items.map((item) => normalizeText(item?.product_slug)).filter(Boolean))];
  if (!slugs.length) return res.status(400).json({ error: "No valid items" });

  const columns = "name, slug, price, active, variants, type, images";
  const { data: rows, error } = await supabase
    .from("products")
    .select(columns)
    .in("slug", slugs)
    .eq("active", true);
  if (error) return res.status(500).json({ error: "Failed to load cart products" });

  const resolved = [];
  for (const item of items) {
    const slug = normalizeText(item?.product_slug);
    let product = (rows || []).find((row) => row.slug === slug)
      || getCustomCatalogProduct(slug)
      || getCustomCatalogProduct(slug.toLowerCase());
    if (!product && slug) {
      const result = await supabase.from("products")
        .select(columns).ilike("slug", slug).eq("active", true).limit(1).maybeSingle();
      product = result.data;
    }
    if (!product) return res.status(404).json({ error: "Product not found" });

    const selected = item.selected_options;
    const rawVariants = Array.isArray(product.variants) ? product.variants : [];
    const optionMatch = selected && typeof selected === "object"
      ? rawVariants.find((v) => v.options && Object.keys(v.options).length === Object.keys(selected).length
        && Object.keys(v.options).every((key) => String(v.options[key]) === String(selected[key])))
      : null;
    const variant = optionMatch || resolveVariant(product, item || {});
    const price = Number(variant.price || product.price || 0);
    resolved.push({
      product_slug: product.slug,
      product: product.name || product.slug,
      product_type: product.type || "",
      variant: normalizeText(variant.label || variant.name || "Standard"),
      options: item.selected_options || variant.options || null,
      price,
      image: normalizeText(variant.image || (Array.isArray(product.images) ? product.images[0] : "")),
    });
  }

  const posters = resolved.filter(isPosterItem);
  const free = new Set([...posters].sort((a, b) => a.price - b.price).slice(0, Math.floor(posters.length / 3)));
  const stored = resolved.map((item) => ({
    ...item,
    is_free: free.has(item),
    line_price: free.has(item) ? 0 : item.price,
  }));
  const subtotal = stored.reduce((sum, item) => sum + item.line_price, 0);
  const deliveryType = body.delivery_type === "pickup" ? "pickup" : "home";
  const wilayaId = Number(body.wilaya_id);
  let shippingCost = 0;
  if (Number.isInteger(wilayaId) && wilayaId > 0) {
    const { data: shipping } = await supabase.from("shipping_rates")
      .select("home_delivery, stop_desk").eq("wilaya_id", wilayaId).limit(1).maybeSingle();
    shippingCost = Number((deliveryType === "pickup" ? shipping?.stop_desk : shipping?.home_delivery) || 0);
  }

  const draftData = {
    name,
    phone,
    wilaya: normalizeText(body.wilaya),
    commune: deliveryType === "home" ? normalizeText(body.commune) : "",
    type_livraison: deliveryType,
    station_code: deliveryType === "pickup" ? normalizeText(body.station_code) || null : null,
    product: "سلة " + stored.length + " قطع",
    variable: stored.map((item) => item.variant).join(" + ").slice(0, 250),
    prix_total: Math.max(0, subtotal - (body.bundle === true ? 0 : orderValueDiscount(subtotal))) + shippingCost,
    shipping_cost: shippingCost,
    status: "draft",
    from_draft: true,
    notes: "cart draft lead",
    items: stored,
    ip_address: ip,
    ...attribution,
  };

  let existing = null;
  const draftId = normalizeText(body.draft_order_id);
  if (draftId) {
    const result = await supabase.from("orders").select("id, order_id")
      .eq("order_id", draftId).eq("status", "draft").eq("notes", "cart draft lead")
      .eq("phone", phone).maybeSingle();
    if (result.error) return res.status(500).json({ error: "Failed to update draft order" });
    existing = result.data;
  }
  if (!existing) {
    const result = await supabase.from("orders").select("id, order_id")
      .eq("phone", phone).eq("status", "draft").eq("notes", "cart draft lead")
      .order("created_at", { ascending: false }).limit(1).maybeSingle();
    if (result.error) return res.status(500).json({ error: "Failed to update draft order" });
    existing = result.data;
  }
  if (existing) {
    const result = await supabase.from("orders").update(draftData)
      .eq("id", existing.id).eq("status", "draft").select("id, order_id").maybeSingle();
    if (result.error) return res.status(500).json({ error: "Failed to update draft order" });
    if (result.data) return res.status(200).json({ ok: true, draft_order_id: result.data.order_id, reused: true });
    return res.status(409).json({ error: "Draft order already completed" });
  }

  const orderId = createOrderId();
  const result = await supabase.from("orders").insert({ order_id: orderId, ...draftData });
  if (result.error) {
    console.error("[create-draft-order] cart insert failed:", result.error);
    return res.status(500).json({ error: "Failed to save draft order" });
  }
  return res.status(200).json({ ok: true, draft_order_id: orderId });
}

export default async function handler(req, res) {
  if (req.method !== "POST") {
    return res.status(405).json({ error: "Method not allowed" });
  }

  try {
    if (!isSameOriginRequest(req)) {
      return res.status(403).json({ error: "Forbidden origin" });
    }

    // ── IP gate (null + proxy/VPN + non-DZ) ──
    const ip = clientIpFromRequest(req);
    if (!ip) {
      console.warn("[create-draft] blocked: no IP detected");
      return res.status(403).json({ error: IP_BLOCKED_MESSAGE });
    }
    const { ok, reason } = await checkIpCountry(ip);
    if (!ok) {
      console.warn(`[create-draft] blocked IP: ${ip} reason: ${reason}`);
      return res.status(403).json({ error: IP_BLOCKED_MESSAGE });
    }

    const supabase = getServiceClient();
    const body = req.body || {};
    const productSlug = normalizeText(body.product_slug);
    const phone = normalizePhone(body.phone);
    const attribution = buildAttribution(body.attribution, body.event_source_url, req.headers.referer);

    if (Array.isArray(body.items)) {
      if (!/^0[567][0-9]{8}$/.test(phone)) return res.status(400).json({ error: "Invalid phone number" });
      return await saveCartDraft(res, supabase, body, phone, ip, attribution);
    }

    if (!productSlug) return res.status(400).json({ error: "Product is required" });
    if (!/^0[567]\d{8}$/.test(phone)) return res.status(400).json({ error: "Invalid phone number" });

    const { data: productRow, error: productError } = await supabase
      .from("products")
      .select("name, slug, price, active, variants")
      .ilike("slug", productSlug)
      .eq("active", true)
      .limit(1)
      .maybeSingle();

    const product = productRow
      || getCustomCatalogProduct(productSlug)
      || getCustomCatalogProduct(productSlug.toLowerCase());

    if (productError || !product) {
      return res.status(404).json({ error: "Product not found" });
    }

    const variant = resolveVariant(product, body);
    const productName = product.name || product.slug;
    const shippingCost = Number(body.shipping_cost || 0);
    const draftData = {
      name: normalizeText(body.name) || "",
      phone,
      wilaya: normalizeText(body.wilaya) || "",
      commune: normalizeText(body.commune) || "",
      type_livraison: body.delivery_type === "pickup" ? "pickup" : "home",
      station_code: body.delivery_type === "pickup" ? normalizeText(body.station_code) || null : null,
      product: productName,
      variable: normalizeText(variant.label || variant.name || "Standard"),
      prix_total: Number(variant.price || product.price || 0) + shippingCost,
      shipping_cost: shippingCost,
      status: "draft",
      from_draft: true,
      notes: normalizeText(body.notes) || "draft lead",
      ip_address: ip,
      ...attribution,
    };
    const orderData = { order_id: createOrderId(), ...draftData };

    const { data: existingDraft } = await supabase
      .from("orders")
      .select("id, order_id")
      .eq("phone", phone)
      .eq("product", productName)
      .eq("status", "draft")
      .order("created_at", { ascending: false })
      .limit(1)
      .maybeSingle();

    if (existingDraft) {
      const { error: updateError } = await supabase
        .from("orders")
        .update(draftData)
        .eq("id", existingDraft.id);
      if (updateError) {
        console.error("[create-draft-order] update failed:", updateError);
        return res.status(500).json({ error: "Failed to update draft order" });
      }
      return res.status(200).json({ ok: true, draft_order_id: existingDraft.order_id, reused: true });
    }

    const { error: insertError } = await supabase.from("orders").insert(orderData);
    if (insertError) {
      console.error("[create-draft-order] insert failed:", insertError);
      return res.status(500).json({ error: "Failed to save draft order" });
    }

    return res.status(200).json({ ok: true, draft_order_id: orderData.order_id });
  } catch (err) {
    console.error("[create-draft-order]", err);
    return res.status(500).json({ error: err.message || "Draft order creation failed" });
  }
}
