(function () {
  const PHONE_RE = /^0[567]\d{8}$/;
  const STORAGE_PREFIX = "arco-draft-order-id";
  const inFlight = new Map();

  function storageKey(meta = {}) {
    return [
      STORAGE_PREFIX,
      meta.product_slug || "",
      meta.phone || "",
      meta.variant_label || "",
      meta.delivery_type || "",
    ].join(":");
  }

  function cleanPhone(phone) {
    let value = String(phone || "")
      .replace(/[٠-٩]/g, (digit) => String(digit.charCodeAt(0) - 0x0660))
      .replace(/[۰-۹]/g, (digit) => String(digit.charCodeAt(0) - 0x06f0))
      .replace(/[\s\-‐-―().\u200e\u200f\u061c]/g, "");
    if (value.startsWith("+213")) value = "0" + value.slice(4);
    else if (value.startsWith("00213")) value = "0" + value.slice(5);
    return value;
  }

  async function createDraft(payload) {
    const response = await fetch("/api/create-draft-order", {
      method: "POST",
      headers: { "Content-Type": "application/json" },
      body: JSON.stringify(payload),
    });
    const data = await response.json().catch(() => ({}));
    if (!response.ok || !data.ok) {
      throw new Error(data.error || "draft_capture_failed");
    }
    return data;
  }

  function getStoredDraftId(meta = {}) {
    return localStorage.getItem(storageKey(meta)) || "";
  }

  function clearStoredDraftId(meta = {}) {
    localStorage.removeItem(storageKey(meta));
  }

  function bindDraftCapture(config = {}) {
    const input = document.getElementById(config.phoneInputId || "f-phone");
    if (!input || typeof config.buildPayload !== "function") return false;

    let timer = null;
    let paused = false;
    const pending = new Set();

    const attemptCapture = async () => {
      if (paused) return;
      const payload = config.buildPayload();
      if (!payload) return;

      const phone = cleanPhone(payload.phone);
      if (!PHONE_RE.test(phone)) return;

      const key = storageKey({ ...payload, phone });
      if (inFlight.get(key)) return;

      inFlight.set(key, true);
      let finish;
      const request = new Promise((resolve) => { finish = resolve; });
      pending.add(request);
      try {
        const result = await createDraft({ ...payload, phone, mode: "draft" });
        const draftId = result.draft_order_id || result.order_id || "";
        if (draftId) {
          localStorage.setItem(key, draftId);
          if (typeof config.onCaptured === "function") {
            config.onCaptured(draftId, payload);
          }
        }
      } catch (error) {
        if (typeof config.onError === "function") {
          config.onError(error);
        }
      } finally {
        inFlight.delete(key);
        pending.delete(request);
        finish();
      }
    };

    const scheduleCapture = () => {
      if (paused) return;
      clearTimeout(timer);
      timer = setTimeout(attemptCapture, config.debounceMs || 900);
    };

    input.addEventListener("input", scheduleCapture);
    input.addEventListener("blur", attemptCapture);

    const extraIds = Array.isArray(config.watchInputIds) ? config.watchInputIds : [];
    extraIds.forEach((id) => {
      const el = document.getElementById(id);
      if (!el || el === input) return;
      el.addEventListener("input", scheduleCapture);
      el.addEventListener("change", scheduleCapture);
      el.addEventListener("blur", attemptCapture);
    });

    window.ARCODraft.triggerCapture = scheduleCapture;
    window.ARCODraft.pauseProductDraft = async () => {
      paused = true;
      clearTimeout(timer);
      await Promise.all([...pending]);
    };
    window.ARCODraft.resumeProductDraft = () => { paused = false; };

    return true;
  }

  // Cart drafts are separate from single-product drafts.
  const CART_DRAFT_KEY = "arco-cart-draft-v1";
  let cartTimer = null;
  let cartPending = null;
  let cartBuilder = null;
  let cartPaused = false;
  let cartQueued = false;

  function readCartDraft() {
    try { return JSON.parse(sessionStorage.getItem(CART_DRAFT_KEY) || "{}") || {}; }
    catch { return {}; }
  }
  function saveCartDraft(value) {
    try { sessionStorage.setItem(CART_DRAFT_KEY, JSON.stringify(value)); } catch {}
  }

  async function captureCartDraft() {
    clearTimeout(cartTimer);
    cartTimer = null;
    if (cartPaused || !cartBuilder) return;
    if (cartPending) {
      cartQueued = true;
      return cartPending;
    }
    const payload = cartBuilder();
    if (!payload) return;
    const phone = cleanPhone(payload.phone);
    const name = String(payload.name || "").trim();
    if (!name || !PHONE_RE.test(phone) || !Array.isArray(payload.items) || !payload.items.length) return;

    const body = { ...payload, name, phone, mode: "draft" };
    const signature = JSON.stringify({ ...body, attribution: undefined, event_source_url: undefined });
    const stored = readCartDraft();
    if (stored.signature === signature && stored.id) return;
    if (stored.id && stored.phone === phone) body.draft_order_id = stored.id;

    cartPending = (async () => {
      try {
        const result = await createDraft(body);
        const id = result.draft_order_id || result.order_id || "";
        if (id) saveCartDraft({ id, phone, signature });
      } catch {
        // Draft capture must never interrupt checkout.
      } finally {
        cartPending = null;
      }
    })();
    await cartPending;
    if (cartQueued) {
      cartQueued = false;
      if (!cartPaused) return captureCartDraft();
    }
  }

  function scheduleCartDraft(buildPayload) {
    cartBuilder = buildPayload;
    if (cartPaused) return;
    clearTimeout(cartTimer);
    cartTimer = setTimeout(captureCartDraft, 900);
  }

  async function pauseCartDraft() {
    cartPaused = true;
    clearTimeout(cartTimer);
    cartTimer = null;
    cartQueued = false;
    if (cartPending) await cartPending;
    return readCartDraft();
  }

  function resumeCartDraft() {
    cartPaused = false;
  }

  function clearCartDraft() {
    clearTimeout(cartTimer);
    cartTimer = null;
    cartQueued = false;
    cartBuilder = null;
    cartPaused = false;
    try { sessionStorage.removeItem(CART_DRAFT_KEY); } catch {}
  }

  window.ARCODraft = {
    normalizePhone: cleanPhone,
    scheduleCartDraft,
    pauseCartDraft,
    resumeCartDraft,
    clearCartDraft,
    bindDraftCapture,
    getStoredDraftId,
    clearStoredDraftId,
    triggerCapture: null,
  };
})();
