/* ARCO cart.js - multi-product cart for POSTER and SET products.
   Posters: every 3 posters, cheapest is free.
   Threshold discount applies after poster freebies.
   >= 4 000 DZD -> -500 DZD
   >= 6 000 DZD -> -1 000 DZD
   >= 9 500 DZD -> -2 000 DZD
   >=13 000 DZD -> -3 000 DZD
   Both discounts stack on a mixed cart, but threshold uses the discounted subtotal. */
(function () {
  "use strict";
  const SB_URL = 'https://mpkpehuatqsubohltssi.supabase.co/rest/v1';
  const SB_KEY = 'eyJhbGciOiJIUzI1NiIsInR5cCI6IkpXVCJ9.eyJpc3MiOiJzdXBhYmFzZSIsInJlZiI6Im1wa3BlaHVhdHFzdWJvaGx0c3NpIiwicm9sZSI6ImFub24iLCJpYXQiOjE3Nzk5OTc0NzUsImV4cCI6MjA5NTU3MzQ3NX0.v65rahP8E26xAnbcfOHJToKsja6q_A8v3Kxki8LAymk';
  const H = { apikey: SB_KEY, Authorization: `Bearer ${SB_KEY}`, 'Content-Type': 'application/json' };
  const KEY = 'arco_cart_v1';

  function read() { try { return JSON.parse(localStorage.getItem(KEY) || '[]'); } catch { return []; } }
  function notifyChange() { window.dispatchEvent(new CustomEvent('arco:cartchange', { detail: { count: read().length } })); }
  function write(c) { localStorage.setItem(KEY, JSON.stringify(c)); renderBadge(); notifyChange(); }
  function money(v) { return '⁦' + Number(v || 0).toLocaleString('fr-DZ') + ' DZD⁩'; }
  function esc(v) { return String(v ?? '').replace(/[&<>"']/g, c => ({ '&': '&amp;', '<': '&lt;', '>': '&gt;', '"': '&quot;', "'": '&#39;' }[c])); }
  
  function normalizeType(item) {
    return String(item?.product_type || item?.type || item?.productType || "").trim().toLowerCase();
  }
  function isPoster(item) {
    const type = normalizeType(item);
    const price = Number(item?.price || 0);
    return type === "poster" || (type !== "set" && price > 0 && price < 2900);
  }
  // ── Poster discount: cheapest of every 3 is free ──
  function computePosterDiscount(cart) {
    const posters = cart.filter(isPoster);
    const prices = posters.map(i => Number(i.price || 0));
    const freeCount = Math.floor(posters.length / 3);
    const sorted = posters.map((_, i) => i).sort((a, b) => prices[a] - prices[b]);
    const freeIdx = new Set(sorted.slice(0, freeCount));
    let discount = 0;
    posters.forEach((_, i) => { if (freeIdx.has(i)) discount += prices[i]; });
    // Map free indices back to full cart indices
    const posterCartIdx = [];
    cart.forEach((it, i) => { if (isPoster(it)) posterCartIdx.push(i); });
    const freeCartIdx = new Set([...freeIdx].map(pi => posterCartIdx[pi]));
    return { posterFreeDiscount: discount, freeCartIdx, freeCount };
  }

  // â”€â”€ Threshold discount on subtotal after poster freebies â”€â”€
  const THRESHOLDS = [
    { min: 13000, off: 3000 },
    { min: 9500,  off: 2000 },
    { min: 6000,  off: 1000 },
    { min: 4000,  off: 500  },
  ];
  function thresholdDiscount(subtotal) {
    for (const t of THRESHOLDS) if (subtotal >= t.min) return t.off;
    return 0;
  }
  function nextThreshold(subtotal) {
    for (let i = THRESHOLDS.length - 1; i >= 0; i--) {
      if (subtotal < THRESHOLDS[i].min) return THRESHOLDS[i];
    }
    return null;
  }

  // ── Full cart totals ──
  function computeTotals(cart) {
    const subtotal = cart.reduce((s, i) => s + Number(i.price || 0), 0);
    const { posterFreeDiscount, freeCartIdx, freeCount } = computePosterDiscount(cart);
    const afterPosters = Math.max(0, subtotal - posterFreeDiscount);
    const thresh = thresholdDiscount(afterPosters);
    const totalDiscount = posterFreeDiscount + thresh;
    return {
      subtotal,
      posterFreeDiscount,
      thresholdDiscount: thresh,
      totalDiscount,
      total: Math.max(0, subtotal - totalDiscount),
      freeCartIdx,
      freeCount,
    };
  }


  function normalizePhone(phone) {
    let value = String(phone || '')
      .replace(/[٠-٩]/g, d => String(d.charCodeAt(0) - 0x0660))
      .replace(/[۰-۹]/g, d => String(d.charCodeAt(0) - 0x06f0))
      .replace(/[\s\-‐-―().\u200e\u200f\u061c]/g, '');
    if (value.startsWith('+213')) value = '0' + value.slice(4);
    else if (value.startsWith('00213')) value = '0' + value.slice(5);
    return value;
  }
  const CHECKOUT_KEY = 'arco_checkout_v1';
  function readCheckout() {
    try {
      const value = JSON.parse(sessionStorage.getItem(CHECKOUT_KEY) || '{}');
      return value && typeof value === 'object' ? value : {};
    } catch { return {}; }
  }
  function saveCheckout(value) {
    try { sessionStorage.setItem(CHECKOUT_KEY, JSON.stringify({ ...readCheckout(), ...value })); } catch {}
  }
  function clearCheckout() { try { sessionStorage.removeItem(CHECKOUT_KEY); } catch {} }
  function arabicError(error) {
    const message = String(error?.message || '');
    return /[\u0600-\u06ff]/.test(message) ? message : 'تعذر إرسال الطلب. تحقق من اتصالك وحاول مرة أخرى، معلوماتك محفوظة.';
  }
  function amount(v) { return Number(v || 0).toLocaleString('fr-DZ'); }
  function slugOf(item) { return String(item?.product_slug || item?.slug || '').trim().toLowerCase(); }

  function trackFunnel(event, items, value, label) {
    const input = {
      content_name: label || (event === 'AddToCart' ? (items[0]?.product || 'Cart') : 'Cart'),
      content_ids: items.map(i => String(i.product_slug || '')),
      content_type: 'product',
      value: Number(value || 0),
      currency: 'DZD',
      num_items: items.length,
    };
    try {
      if (event === 'AddToCart' && window.ARCOMeta?.trackAddToCart) window.ARCOMeta.trackAddToCart(input);
      else if (event === 'InitiateCheckout' && window.ARCOMeta?.trackInitiateCheckout) window.ARCOMeta.trackInitiateCheckout(input);
      else if (window.fbq) window.fbq('track', event, input);
    } catch {}
    try {
      if (event === 'AddToCart' && window.ARCOTikTok?.trackAddToCart) window.ARCOTikTok.trackAddToCart(input);
      else if (event === 'InitiateCheckout' && window.ARCOTikTok?.trackInitiateCheckout) window.ARCOTikTok.trackInitiateCheckout(input);
      else if (window.ttq?.track) window.ttq.track(event, input);
    } catch {}
  }

  const catalog = new Map();
  const collectionCache = new Map();
  const collectionRequests = new Map();
  let activeCollection = null;

  function variantsOfProduct(p) {
    if (Array.isArray(p?.variants)) return p.variants;
    if (p?.variants && typeof p.variants === 'object') return Object.values(p.variants);
    return [];
  }
  function labelOf(v) { return String(v?.label || v?.name || v?.title || 'Standard'); }
  function standardSize(label) {
    const s = String(label || '').toLowerCase().replace(/سم|cm/g, '').replace(/[×*]/g, 'x').replace(/\s+/g, '');
    return s === '30x40' ? 'small' : s === '40x60' ? 'large' : '';
  }
  function rememberProducts(products) {
    (Array.isArray(products) ? products : []).forEach(p => {
      if (p?.slug) catalog.set(String(p.slug).toLowerCase(), p);
    });
  }
  function upgradeFor(item) {
    if (!isPoster(item) || item.custom_design || item.custom_upload || item.custom_design_url) return null;
    if (/custom|zikr/.test(slugOf(item))) return null;
    if (standardSize(item.variant) !== 'small') return null;
    const p = catalog.get(slugOf(item));
    if (p) {
      if (String(p.type || '').toLowerCase() === 'set') return null;
      const vars = variantsOfProduct(p);
      const small = vars.find(v => standardSize(labelOf(v)) === 'small');
      const large = vars.find(v => standardSize(labelOf(v)) === 'large');
      if (!small || !large || vars.length !== 2) return null;
      const price = Number(large.price || p.price || 0);
      if (price <= Number(item.price || 0)) return null;
      return { variant: labelOf(large), price, selected_options: item.selected_options ? (large.options || null) : null };
    }
    if (Number(item.price) === 1450) {
      return {
        variant: '40x60 cm',
        price: 1950,
        selected_options: item.selected_options ? { Taille: '40x60 cm' } : null,
      };
    }
    return null;
  }

  function bundleInfo(cart) {
    const posters = cart.filter(isPoster);
    const n = posters.length;
    const t = computeTotals(cart);
    if (!n) {
      return { count: 0, filled: 0, text: 'أضف لوحات من نفس المجموعة إلى طلبك', short: 'أضف لوحات أخرى من نفس المجموعة' };
    }
    const sample = posters[posters.length - 1];
    const future = count => computeTotals([...cart, ...Array.from({ length: count }, () => ({ ...sample }))]).total;
    const filled = n % 3 === 0 ? 3 : n % 3;
    let text, short;
    if (n === 1) {
      text = 'زيد لوحة وحدة وخوذ الثالثة مجاناً';
      short = '1/3 — ' + text;
    } else if (n === 2) {
      text = 'اختر لوحتك المجانية!';
      short = '2/3 — ' + text;
    } else if (n === 3) {
      const next = future(3);
      text = 'زيد 3 لوحات وخوذ 6 لوحات بـ ' + amount(next) + ' دج';
      short = '3/3 — عندك لوحة مجانية! زيد 3 بـ ' + amount(next) + ' دج';
    } else if (n === 4) {
      text = 'زيد لوحتين وخوذ 6 لوحات بـ ' + amount(future(2)) + ' دج';
      short = '4/6 — ' + text;
    } else if (n === 5) {
      const next = future(1);
      text = next === t.total ? 'زيد لوحة سادسة مجاناً — نفس السعر!' : 'زيد لوحة سادسة — المجموع ' + amount(next) + ' دج';
      short = '5/6 — ' + text;
    } else if (n % 3 === 0) {
      text = 'زيد 3 لوحات أخرى وخوذ لوحة إضافية مجاناً — المجموع ' + amount(future(3)) + ' دج';
      short = '3/3 — عندك ' + t.freeCount + ' لوحات مجانية!';
    } else if (n % 3 === 2) {
      const next = future(1);
      text = next === t.total ? 'زيد لوحة أخرى مجاناً — نفس السعر!' : 'زيد لوحة أخرى — المجموع ' + amount(next) + ' دج';
      short = '2/3 — ' + text;
    } else {
      text = 'زيد لوحتين، واللوحة التالية مجاناً';
      short = '1/3 — ' + text;
    }
    return { count: n, filled, text, short };
  }

  // ── Public API ──
  window.ARCOCart = {
    add(item) {
      const cart = read();
      cart.push(item);
      coBundle = false;
      write(cart);
      trackFunnel('AddToCart', [item], item.price);
      openAdded(item);
    },
    count() { return read().length; },
    has(slug) {
      const wanted = String(slug || '').trim().toLowerCase();
      if (!wanted) return false;
      return read().some(item => String(item.product_slug || item.slug || '').trim().toLowerCase() === wanted);
    },
    items() { return read(); },
    bundle() { return bundleInfo(read()); },
    setCollection(slug, products, name) {
      activeCollection = { slug, name: name || '' };
      rememberProducts(products);
      collectionCache.set(slug, products);
      refreshDrawerCart();
    },
    normalizePhone,
    readCheckout,
    saveCheckout,
    clearCheckout,
    showFieldError,
    arabicError,
    open: openDrawer,
    // Same math the server applies; lets landing pages show real prices.
    totals(items) { return computeTotals(items || read()); },
    discountTiers: THRESHOLDS.slice().reverse(),
    discountNudge(items) { return discountNudge(items); },
    track: trackFunnel,
    // Replace the cart with these items and jump straight to the COD form.
    checkout(items, opts = {}) {
      ensureUI();
      if (items) {
        coBundle = opts.bundle === true;
        coLabel = opts.label || '';
        coNote = opts.note || '';
        write(items);
      } else if (!read().length) return;
      document.getElementById('arco-added').classList.remove('show');
      window.ARCOCart_checkout();
      document.getElementById('arco-ov').classList.add('show');
      document.getElementById('arco-drawer').classList.add('show');
    },
  };
  let coLabel = '', coNote = '', coBundle = false;

  function ensureUI() {
    if (document.getElementById('arco-drawer')) return;

    const style = document.createElement('style');
    style.textContent = `
      .arco-ov{position:fixed;inset:0;background:rgba(0,0,0,.6);z-index:70;display:none;backdrop-filter:blur(4px)}
      .arco-ov.show{display:block}
      .arco-drawer{position:fixed;top:0;right:0;bottom:0;width:min(420px,100%);background:#0d0d0d;border-left:1px solid rgba(255,255,255,.1);z-index:80;transform:translateX(100%);transition:transform .25s;display:flex;flex-direction:column;direction:rtl;font-family:'Cairo',sans-serif;color:#fff}
      .arco-drawer.show{transform:translateX(0)}
      .arco-dh{display:flex;align-items:center;justify-content:space-between;padding:18px;border-bottom:1px solid rgba(255,255,255,.08)}
      .arco-dh h3{font:800 1.2rem/1 'Cairo',sans-serif;color:#F5C500}
      .arco-dh button{background:none;border:none;color:#aaa;font-size:24px;cursor:pointer}
      .arco-items{flex:1;overflow-y:auto;padding:14px}
      .arco-ci{display:flex;gap:10px;padding:10px;border:1px solid rgba(255,255,255,.08);border-radius:12px;margin-bottom:10px}
      .arco-ci img{width:60px;height:72px;object-fit:cover;border-radius:8px;background:#222;flex-shrink:0}
      .arco-ci .info{flex:1;min-width:0}
      .arco-ci .nm{font:700 .95rem/1.2 'Cairo',sans-serif;margin-bottom:3px}
      .arco-ci .vr{font-size:.78rem;color:#999}
      .arco-ci .pr{font:800 .95rem/1 'Cairo',sans-serif;color:#F5C500;margin-top:5px}
      .arco-ci .pr.free{color:#22c55e}
      .arco-ci .rm{background:none;border:none;color:#e11d48;cursor:pointer;font-size:18px;align-self:flex-start}
      .arco-promo{background:rgba(34,197,94,.12);border:1px solid rgba(34,197,94,.3);color:#5ef0a0;border-radius:12px;padding:12px;text-align:center;font:900 .95rem/1.4 'Changa','Cairo',sans-serif;margin-bottom:10px}
      .arco-promo.near{background:rgba(245,197,0,.1);border-color:rgba(245,197,0,.3);color:#F5C500}
      .arco-promo.thresh{background:rgba(59,130,246,.12);border-color:rgba(59,130,246,.3);color:#93c5fd}
      .arco-empty{text-align:center;color:#888;padding:50px 20px}
      .arco-foot{border-top:1px solid rgba(255,255,255,.08);padding:16px}
      .arco-sum{display:flex;justify-content:space-between;margin-bottom:6px;color:#ccc;font-size:.9rem}
      .arco-sum.tot{color:#fff;font-weight:800;font-size:1.05rem;border-top:1px solid rgba(255,255,255,.08);padding-top:8px;margin-top:8px}
      .arco-sum.disc{color:#22c55e}
      .arco-sum.thresh-disc{color:#93c5fd}
      .arco-cta{width:100%;background:#F5C500;color:#080808;border:none;border-radius:12px;padding:15px;font:800 1rem/1 'Cairo',sans-serif;cursor:pointer;margin-top:12px}
      .arco-browse{width:100%;background:rgba(255,255,255,.06);color:#fff;border:1px solid rgba(255,255,255,.12);border-radius:12px;padding:13px;font:700 .92rem/1 'Cairo',sans-serif;cursor:pointer;margin-top:8px}
      .arco-field{display:grid;gap:6px;margin-bottom:10px}
      .arco-field span,.arco-field label{font-size:.82rem;color:#ddd;font-weight:700}
      .arco-field input,.arco-field select{width:100%;background:#111;color:#fff;border:1px solid rgba(255,255,255,.12);border-radius:8px;padding:11px;outline:none;font-family:'Cairo',sans-serif}
      .arco-field input:focus,.arco-field select:focus{border-color:#F5C500}
      .arco-deliv{display:grid;grid-template-columns:1fr 1fr;gap:8px;margin-bottom:10px}
      .arco-deliv button{background:#111;border:1px solid rgba(255,255,255,.12);color:#fff;border-radius:8px;padding:11px;cursor:pointer;font-family:'Cairo',sans-serif;font-weight:700}
      .arco-deliv button.active{border-color:#F5C500;background:rgba(245,197,0,.08)}
      .arco-added{position:fixed;left:50%;bottom:calc(145px + env(safe-area-inset-bottom));transform:translate(-50%,8px);z-index:90;background:#181818;border:1px solid rgba(245,197,0,.65);border-radius:999px;padding:8px 16px;color:#fff;font:700 .8rem/1.4 'Changa','Cairo',sans-serif;width:max-content;max-width:calc(100% - 32px);direction:rtl;opacity:0;pointer-events:none!important;transition:opacity .18s,transform .18s;white-space:nowrap;overflow:hidden;text-overflow:ellipsis}
      .arco-added.show{transform:translate(-50%,0);opacity:1}
      body:not(:has(#collectionStickyCart)) .arco-added{bottom:calc(84px + env(safe-area-inset-bottom))}
      .arco-success{position:fixed;inset:0;background:rgba(8,8,8,.97);z-index:100;display:none;place-items:center;text-align:center;padding:24px;direction:rtl;font-family:'Cairo',sans-serif}
      .arco-success.show{display:grid}
      .arco-success-box{max-width:480px;width:100%}
      .arco-success-icon{font-size:52px;margin-bottom:6px}
      .arco-success h2{color:#F5C500;font-size:2rem;margin-bottom:10px}
      .arco-success p{color:#ddd;line-height:1.8}
      .arco-success-upsell{margin-top:20px;background:rgba(245,197,0,.08);border:1px solid rgba(245,197,0,.25);border-radius:16px;padding:16px 18px;text-align:center}
      .arco-success-upsell p{color:#F5C500;font-weight:800;font-size:1rem;margin-bottom:12px}
      .arco-success-browse-btn{display:inline-block;background:#F5C500;color:#080808;border:none;border-radius:10px;padding:12px 24px;font:800 .95rem/1 'Cairo',sans-serif;cursor:pointer;text-decoration:none}
      .arco-success-home-btn{display:inline-block;margin-top:10px;background:rgba(255,255,255,.06);color:#fff;border:1px solid rgba(255,255,255,.12);border-radius:10px;padding:11px 22px;font:700 .88rem/1 'Cairo',sans-serif;cursor:pointer;text-decoration:none}
      .arco-success-copy-toast{position:fixed;left:50%;bottom:24px;transform:translateX(-50%);background:#181818;color:#fff;border:1px solid rgba(255,255,255,.12);border-radius:999px;padding:10px 18px;z-index:110;opacity:0;pointer-events:none;transition:.2s}
      .arco-success-copy-toast.show{opacity:1}
      .arco-drawer,.arco-drawer *{box-sizing:border-box}
      .arco-drawer{padding-bottom:env(safe-area-inset-bottom);overscroll-behavior:contain}
      .arco-dh{padding:10px 14px;gap:8px;flex-shrink:0}
      .arco-dh h3{flex:1;line-height:1.3}
      .arco-dh .arco-close,.arco-dh .arco-back{width:44px;height:44px;min-width:44px;min-height:44px;display:inline-flex;align-items:center;justify-content:center;border:1px solid rgba(255,255,255,.14);border-radius:10px;color:#fff;padding:0;cursor:pointer}
      .arco-drawer button:focus-visible{outline:2px solid #F5C500;outline-offset:2px}
      .arco-items{min-height:0;overscroll-behavior:contain;padding:12px}
      .arco-ci{padding:8px;margin-bottom:8px;align-items:center;gap:9px}
      .arco-ci img{width:52px;height:64px;aspect-ratio:52/64}
      .arco-ci .nm{font-size:.88rem;white-space:nowrap;overflow:hidden;text-overflow:ellipsis;text-align:right;direction:ltr}
      .arco-ci .arco-line{display:flex;align-items:center;justify-content:space-between;gap:6px}
      .arco-ci .pr{margin-top:0}
      .arco-ci .rm{width:36px;min-height:44px;align-self:center;flex-shrink:0;padding:0}
      .arco-upgrade{display:inline-flex;align-items:center;min-height:32px;margin-top:5px;padding:4px 9px;border:1px solid rgba(245,197,0,.4);border-radius:7px;background:rgba(245,197,0,.07);color:#F5C500;font:700 .75rem/1.3 'Changa','Cairo',sans-serif;cursor:pointer}
      .arco-upgrade-all{width:100%;min-height:44px;margin-bottom:10px;padding:9px 10px;border:1px solid rgba(245,197,0,.55);border-radius:10px;background:rgba(245,197,0,.12);color:#F5C500;font:700 .82rem/1.4 'Changa','Cairo',sans-serif;cursor:pointer}
      .arco-promo{padding:9px 10px;margin-bottom:10px;font-size:.84rem}
      .arco-recs{margin-top:14px}
      .arco-recs h4{margin:0 0 8px;font:700 .95rem/1.4 'Changa','Cairo',sans-serif;color:#fff}
      .arco-rec-rail{display:flex;gap:8px;overflow-x:auto;scroll-snap-type:x proximity;padding-bottom:6px;overscroll-behavior-x:contain}
      .arco-rec{flex:0 0 132px;scroll-snap-align:start;border:1px solid rgba(255,255,255,.12);border-radius:10px;overflow:hidden;background:#151515;padding:6px}
      .arco-rec img{width:100%;height:88px;aspect-ratio:120/88;object-fit:cover;border-radius:6px;background:#222}
      .arco-rec-name{font-size:.73rem;line-height:1.4;white-space:nowrap;overflow:hidden;text-overflow:ellipsis;margin:5px 0 3px;direction:ltr;text-align:right}
      .arco-rec-bottom{display:flex;align-items:center;justify-content:space-between;gap:3px;color:#F5C500;font-size:.73rem;font-weight:700}
      .arco-rec-bottom small{display:block;color:#aaa;font-size:.65rem;font-weight:400;direction:ltr;text-align:right}
      .arco-rec-bottom button{width:44px;height:44px;flex:0 0 44px;border:0;border-radius:8px;background:#F5C500;color:#080808;font-size:25px;line-height:1;cursor:pointer}
      .arco-foot{padding:10px 14px 12px;flex-shrink:0}
      .arco-sum{margin-bottom:3px;gap:8px}
      .arco-sum.tot{padding-top:6px;margin-top:5px}
      .arco-cta{padding:13px;margin-top:8px;min-height:48px;line-height:1.3}
      .arco-browse{padding:10px;margin-top:6px;min-height:44px;line-height:1.3}
      .arco-drawer .arco-field input,.arco-drawer .arco-field select{font-size:16px;min-height:46px;scroll-margin:16px}
      .arco-drawer #co-phone{direction:ltr;text-align:left}
      .arco-field [aria-invalid="true"]{border-color:#ff6b81}
      .arco-error{color:#ffb3bf;background:rgba(225,29,72,.12);border:1px solid rgba(255,107,129,.4);border-radius:8px;padding:9px 11px;margin:-2px 0 10px;font:600 .85rem/1.5 'Changa','Cairo',sans-serif}
      .arco-error[hidden]{display:none}

      .arco-ci{display:grid;grid-template-columns:44px minmax(0,1fr) auto 30px;align-items:center;column-gap:8px;row-gap:2px;padding:6px 8px;margin-bottom:6px}
      .arco-ci img{width:44px;height:52px;grid-column:1;grid-row:1 / span 2}
      .arco-ci>.info{display:contents}
      .arco-ci .nm{grid-column:2 / span 2;grid-row:1;margin:0}
      .arco-ci .arco-line{grid-column:2;grid-row:2;justify-content:flex-start;gap:8px}
      .arco-ci .arco-upgrade{grid-column:3;grid-row:2;margin:0;min-height:32px;padding:3px 7px;font-size:.7rem;white-space:nowrap}
      .arco-ci .rm{grid-column:4;grid-row:1 / span 2;width:30px}
      .arco-ci>div:not(.info){grid-column:1;grid-row:1 / span 2}
      .arco-promo{padding:7px 9px;margin-bottom:7px}
      .arco-upgrade-all{margin-bottom:7px}
      .arco-recs{margin-top:10px}
      .arco-recs h4{margin-bottom:6px}
      .arco-rec img{height:64px;aspect-ratio:120/64}
      .arco-cart-view>.arco-foot{display:grid;grid-template-columns:1fr 1fr;column-gap:12px;padding-top:8px}
      .arco-cart-view>.arco-foot>.arco-sum:not(.tot){font-size:.74rem;margin:0}
      .arco-cart-view>.arco-foot>.arco-sum.tot{grid-column:1/-1;margin-top:4px;padding-top:4px}
      .arco-cart-view>.arco-foot>.arco-cta,.arco-cart-view>.arco-foot>.arco-browse{grid-column:1/-1}
.arco-ci{grid-template-columns:44px minmax(0,1fr) 30px}
            .arco-ci .nm{grid-column:2;grid-row:1}
            .arco-ci .arco-line{grid-column:2;grid-row:2;justify-content:space-between}
            .arco-ci .rm{grid-column:3;grid-row:1 / span 3;width:30px}
            .arco-ci .arco-upgrade{grid-column:2;grid-row:3;justify-self:start;min-height:28px;padding:2px 8px;white-space:nowrap}
            .arco-ci img{grid-row:1 / span 3;height:64px}
.arco-rec-name{display:block;direction:ltr;text-align:left;white-space:nowrap;overflow:hidden;text-overflow:ellipsis;min-height:0}
            .arco-drawer.keyboard-open{display:block;overflow-y:auto}
      .arco-drawer.keyboard-open .arco-dh{position:sticky;top:0;background:#0d0d0d;z-index:2;padding:4px 12px}
      .arco-drawer.keyboard-open .arco-items{overflow:visible;flex:none}
      .arco-drawer.keyboard-open .arco-foot{position:static}
      .arco-drawer.keyboard-open .arco-checkout-promo{display:none}
      @media(max-height:560px){
        .arco-drawer:has(#co-phone){display:block;overflow-y:auto}
        .arco-drawer:has(#co-phone) .arco-items{overflow:visible}
        .arco-drawer:has(#co-phone) .arco-foot{position:static}
        .arco-drawer:has(#co-phone) .arco-dh{padding:4px 12px}
        .arco-drawer:has(#co-phone) .arco-checkout-promo{display:none}
      }
`;
    style.textContent += [
      '.arco-bundle-summary{list-style:none;margin:0 0 14px;padding:0;display:grid;grid-template-columns:repeat(2,minmax(0,1fr));gap:6px}',
      '.arco-bundle-summary li{display:flex;align-items:center;gap:6px;min-width:0;padding:5px;border:1px solid rgba(255,255,255,.1);border-radius:9px;font-size:12px;line-height:1.3}',
      '.arco-bundle-summary img{width:36px;height:36px;object-fit:cover;border-radius:5px;flex:none}',
      '.arco-bundle-summary li>span{flex:1;min-width:0;overflow:hidden;display:-webkit-box;-webkit-line-clamp:2;-webkit-box-orient:vertical}',
      '.arco-bundle-summary small{display:block;color:#F5C500}',
      '.arco-bundle-summary bdi{flex:none;color:#F5C500;font-weight:700}',
      '.arco-bundle-summary li:only-child{grid-column:1 / -1}',
      '.arco-bundle-summary li>span{display:block;overflow:visible;overflow-wrap:anywhere}'
    ].join('');
    style.textContent += [
      '.arco-breakdown{margin:0 0 14px;padding:9px 11px;border:1px solid rgba(245,197,0,.3);border-radius:10px;background:#141414;font:600 .8rem/1.5 Changa,sans-serif}',
      '.arco-breakdown>div{display:flex;justify-content:space-between;gap:8px;padding:2px 0}',
      '.arco-breakdown .discount{color:#9be7b1}',
      '.arco-breakdown [data-breakdown]{direction:ltr;unicode-bidi:isolate}',
      '.arco-breakdown .final{border-top:1px solid rgba(255,255,255,.1);margin-top:4px;padding-top:5px;font-weight:800}',
      '.arco-breakdown-nudge{margin:7px 0 0;padding-top:7px;border-top:1px solid rgba(255,255,255,.1);color:#F5C500;font-size:.75rem;text-align:center}'
    ].join('');
    document.head.appendChild(style);

    const ov = document.createElement('div'); ov.className = 'arco-ov'; ov.id = 'arco-ov'; ov.onclick = closeDrawer;
    document.body.appendChild(ov);
    const drawer = document.createElement('div'); drawer.className = 'arco-drawer'; drawer.id = 'arco-drawer';
    drawer.setAttribute('role', 'dialog'); drawer.setAttribute('aria-modal', 'true'); drawer.setAttribute('aria-label', 'سلة المشتريات');
    document.body.appendChild(drawer);
    const added = document.createElement('div'); added.className = 'arco-added'; added.id = 'arco-added';
    added.setAttribute('role', 'status'); added.setAttribute('aria-live', 'polite');
    document.body.appendChild(added);
    const success = document.createElement('div'); success.className = 'arco-success'; success.id = 'arco-success';
    document.body.appendChild(success);
    const copyToast = document.createElement('div'); copyToast.className = 'arco-success-copy-toast'; copyToast.id = 'arco-success-copy-toast'; copyToast.textContent = 'تم نسخ الرقم';
    document.body.appendChild(copyToast);
    renderBadge();
  }

  function renderBadge() {
    const n = read().length;
    ['arco-cart-badge', 'sticky-cart-badge'].forEach(id => {
      const b = document.getElementById(id);
      if (!b) return;
      b.textContent = n;
      b.classList.toggle('zero', n === 0);
    });
  }

  function promoLines(cart) {
    const t = computeTotals(cart);
    const info = bundleInfo(cart);
    const lines = [];
    if (info.count > 0) {
      lines.push({ type: t.freeCount > 0 ? '' : 'near', msg: info.text });
    } else if (cart.length) {
      lines.push({ type: 'near', msg: 'المجموعة جاهزة بسعرها الخاص. تقدر تزيد معها لوحة تعجبك من نفس المجموعة.' });
    }
    return lines;
  }

  function openAdded(item) {
    ensureUI();
    const el = document.getElementById('arco-added');
    if (document.getElementById('arco-drawer').classList.contains('show')) {
      el.classList.remove('show');
      return;
    }
    el.textContent = '✓ تمت إضافة ' + String(item.product || 'اللوحة') + ' إلى السلة';
    el.classList.add('show');
    clearTimeout(window.__arcoAddedT);
    window.__arcoAddedT = setTimeout(() => el.classList.remove('show'), 1600);
  }

  function openDrawer() { ensureUI(); renderDrawer(); validateCart(); document.getElementById('arco-ov').classList.add('show'); document.getElementById('arco-drawer').classList.add('show'); document.getElementById('arco-added').classList.remove('show'); }
  function closeDrawer() {
    const d = document.getElementById('arco-drawer');
    if (!d) return;
    if (d.contains(document.activeElement)) document.activeElement.blur();
    document.getElementById('arco-ov').classList.remove('show');
    d.classList.remove('show', 'keyboard-open');
  }

  function renderDrawer() {
    const cart = read();
    const d = document.getElementById('arco-drawer');
    d.classList.remove('keyboard-open');
    if (!cart.length) {
      d.innerHTML = '<div class="arco-dh"><h3>سلة المشتريات</h3>' + closeButton() + '</div>'
        + '<div class="arco-empty">سلتك فارغة 🛒<br><br>أضف لوحات واستفد من العروض الحصرية!</div>';
      return;
    }
    const t = computeTotals(cart);
    const lines = promoLines(cart);
    const upgradeable = cart.map((item, i) => upgradeFor(item) ? i : -1).filter(i => i >= 0);
    let bulk = '';
    if (upgradeable.length === 3) {
      const upgraded = computeTotals(cart.map(applyUpgrade));
      bulk = '<button type="button" class="arco-upgrade-all" onclick="ARCOCart_upgrade(\'all\')">كبّر الكل لـ <bdi dir="ltr">40×60</bdi> (' + amount(upgraded.total) + ' بدل ' + amount(t.total) + ' دج)</button>';
    }
    d.innerHTML = '<div class="arco-cart-view" style="display:contents">'
      + '<div class="arco-dh"><h3>سلة المشتريات (' + cart.length + ')</h3>' + closeButton() + '</div>'
      + '<div class="arco-items">'
      + lines.map(l => '<div class="arco-promo ' + l.type + '">' + esc(l.msg) + '</div>').join('')
      + bulk
      + cart.map((it, i) => {
        const free = t.freeCartIdx.has(i);
        const upgrade = upgradeFor(it);
        return '<div class="arco-ci">'
          + (it.image ? '<img src="' + esc(it.image) + '" alt="" width="52" height="64" loading="lazy" decoding="async">' : '<div style="width:52px;height:64px;background:#222;border-radius:8px;flex-shrink:0"></div>')
          + '<div class="info"><div class="nm">' + esc(it.product) + '</div>'
          + '<div class="arco-line"><span class="vr"><bdi dir="ltr">' + esc(String(it.variant || '').replace(/^(\d+)x(\d+)\s*cm$/i, '$1×$2')) + '</bdi></span><span class="pr ' + (free ? 'free' : '') + '">' + (free ? 'مجانية 🎁' : money(it.price)) + '</span></div>'
          + (upgrade ? '<button type="button" class="arco-upgrade" onclick="ARCOCart_upgrade(' + i + ')">كبّرها&nbsp;<bdi dir="ltr">40×60</bdi>&nbsp;(+' + amount(upgrade.price - Number(it.price)) + ' دج)</button>' : '')
          + '</div><button type="button" class="rm" onclick="ARCOCart_remove(' + i + ')" aria-label="' + esc('حذف ' + (it.product || 'المنتج') + ' من السلة') + '">🗑</button></div>';
      }).join('')
      + recommendationsHTML(cart)
      + '</div><div class="arco-foot">'
      + '<div class="arco-sum"><span>المجموع الفرعي</span><span>' + money(t.subtotal) + '</span></div>'
      + (t.posterFreeDiscount > 0 ? '<div class="arco-sum disc"><span>لوحات مجانية 🎁</span><span>− ' + money(t.posterFreeDiscount) + '</span></div>' : '')
      + (t.thresholdDiscount > 0 ? '<div class="arco-sum thresh-disc"><span>خصم الطلب</span><span>− ' + money(t.thresholdDiscount) + '</span></div>' : '')
      + '<div class="arco-sum tot"><span>المجموع (بدون توصيل)</span><span id="arco-cart-total">' + money(t.total) + '</span></div>'
      + '<button type="button" class="arco-cta" onclick="ARCOCart_checkout()">إتمام الطلب</button>'
      + '<button type="button" class="arco-browse" onclick="ARCOCart_browseMore()">تصفح المزيد</button>'
      + '</div></div>';
  }

  window.ARCOCart_remove = function (i) { const c = read(); c.splice(i, 1); write(c); renderDrawer(); };

  window.ARCOCart_browseMore = function () {
    document.getElementById('arco-added')?.classList.remove('show');
    closeDrawer();
  };


  function recommendationCollection(cart) {
    if (activeCollection) return activeCollection.slug;
    for (let i = cart.length - 1; i >= 0; i--) {
      const c = cart[i].collection || catalog.get(slugOf(cart[i]))?.collection;
      if (c) return c;
    }
    try { return localStorage.getItem('arco_last_collection') || ''; } catch { return ''; }
  }

  function loadCollection(slug) {
    if (!slug || collectionCache.has(slug)) return;
    if (collectionRequests.has(slug)) return;
    const request = fetch(SB_URL + '/products?select=slug,name,price,type,variants,images,collection,is_bestseller,featured,sort_order&active=eq.true&collection=eq.' + encodeURIComponent(slug) + '&limit=500', { headers: H })
      .then(r => r.ok ? r.json() : [])
      .then(data => {
        const products = Array.isArray(data) ? data : [];
        rememberProducts(products);
        collectionCache.set(slug, products);
      })
      .catch(() => { collectionCache.set(slug, []); })
      .finally(() => {
        collectionRequests.delete(slug);
        refreshDrawerCart();
      });
    collectionRequests.set(slug, request);
  }

  let recommendationItems = [];
  function recommendationsHTML(cart) {
    const slug = recommendationCollection(cart);
    if (!slug) return '';
    if (!collectionCache.has(slug)) {
      loadCollection(slug);
      return '<div id="arco-recs"></div>';
    }
    const inCart = new Set(cart.map(slugOf));
    const products = (collectionCache.get(slug) || []).filter(p => p.slug && !inCart.has(String(p.slug).toLowerCase()));
    const ranked = products.map((p, index) => ({ p, index })).sort((a, b) => {
      const ap = String(a.p.type || '').toLowerCase() === 'poster' ? 0 : 1;
      const bp = String(b.p.type || '').toLowerCase() === 'poster' ? 0 : 1;
      return ap - bp
        || Number(!!b.p.is_bestseller) - Number(!!a.p.is_bestseller)
        || Number(!!b.p.featured) - Number(!!a.p.featured)
        || (a.p.sort_order ?? 999) - (b.p.sort_order ?? 999)
        || a.index - b.index;
    });
    recommendationItems = ranked.slice(0, 6).map(x => x.p);
    if (!recommendationItems.length) return '<div id="arco-recs"></div>';

    const posters = cart.filter(isPoster);
    const preferLarge = posters.length > 0 && posters.filter(p => standardSize(p.variant) === 'large').length > posters.length / 2;
    const title = activeCollection?.name ? 'كمّل من مجموعة ' + activeCollection.name : 'لوحات أخرى من نفس المجموعة';
    return '<section class="arco-recs" id="arco-recs" aria-label="اقتراحات من نفس المجموعة">'
      + '<h4>' + esc(title) + '</h4><div class="arco-rec-rail">'
      + recommendationItems.map((p, i) => {
        const vars = variantsOfProduct(p);
        const v = (preferLarge && vars.find(x => standardSize(labelOf(x)) === 'large')) || vars[0] || { label: 'Standard', price: p.price };
        const img = (Array.isArray(p.images) ? p.images[0] : p.images) || v.image || '';
        return '<div class="arco-rec">'
          + (img ? '<img src="' + esc(img) + '" alt="' + esc(p.name) + '" width="112" height="112" loading="lazy" decoding="async">' : '')
          + '<div class="arco-rec-name" title="' + esc(p.name) + '">' + esc(p.name) + '</div>'
          + '<div class="arco-rec-bottom"><span>' + esc(amount(v.price || p.price)) + ' دج<small>' + esc(labelOf(v).replace(/x/i, '×').replace(/\s*cm/i, '')) + '</small></span>'
          + '<button type="button" onclick="ARCOCart_addRecommendation(' + i + ')" aria-label="' + esc('أضف ' + p.name + ' إلى السلة') + '">+</button></div>'
          + '</div>';
      }).join('')
      + '</div></section>';
  }

  function refreshDrawerCart() {
    const d = document.getElementById('arco-drawer');
    if (!d || !d.querySelector('.arco-cart-view')) return;
    const scroll = d.querySelector('.arco-items')?.scrollTop || 0;
    const rail = d.querySelector('.arco-rec-rail')?.scrollLeft || 0;
    renderDrawer();
    const items = d.querySelector('.arco-items');
    if (items) items.scrollTop = scroll;
    const nextRail = d.querySelector('.arco-rec-rail');
    if (nextRail) nextRail.scrollLeft = rail;
  }

  window.ARCOCart_close = function () { closeDrawer(); };
  window.ARCOCart_addRecommendation = function (i) {
    const p = recommendationItems[i];
    if (!p) return;
    const cart = read();
    const posters = cart.filter(isPoster);
    const preferLarge = posters.length > 0 && posters.filter(x => standardSize(x.variant) === 'large').length > posters.length / 2;
    const vars = variantsOfProduct(p);
    const v = (preferLarge && vars.find(x => standardSize(labelOf(x)) === 'large')) || vars[0] || { label: 'Standard', price: p.price };
    window.ARCOCart.add({
      product_slug: p.slug,
      product: p.name,
      variant: labelOf(v),
      selected_options: null,
      price: Number(v.price || p.price || 0),
      image: v.image || (Array.isArray(p.images) ? p.images[0] : p.images) || '',
      product_type: String(p.type || p.product_type || ''),
      collection: p.collection || recommendationCollection(cart),
    });
    refreshDrawerCart();
  };

  function applyUpgrade(item) {
    const upgrade = upgradeFor(item);
    return upgrade ? { ...item, ...upgrade } : item;
  }
  window.ARCOCart_upgrade = function (i) {
    const cart = read();
    if (i === 'all') {
      const small = cart.map((item, index) => upgradeFor(item) ? index : -1).filter(index => index >= 0);
      small.forEach(index => { cart[index] = applyUpgrade(cart[index]); });
    } else {
      if (!cart[i]) return;
      cart[i] = applyUpgrade(cart[i]);
    }
    write(cart);
    refreshDrawerCart();
  };

  function closeButton() {
    return '<button type="button" class="arco-close" onclick="ARCOCart_close()" aria-label="إغلاق السلة"><span aria-hidden="true">×</span></button>';
  }

  function showFieldError(container, errorId, field, message) {
    const root = typeof container === 'string' ? document.getElementById(container) : container;
    if (!root) return;
    root.querySelectorAll('[aria-invalid="true"]').forEach(el => {
      el.removeAttribute('aria-invalid');
      el.removeAttribute('aria-describedby');
    });
    let error = document.getElementById(errorId);
    if (!error) {
      error = document.createElement('div');
      error.id = errorId;
      error.className = 'arco-error';
      error.setAttribute('role', 'alert');
      root.appendChild(error);
    }
    error.textContent = message || '';
    error.hidden = !message;
    if (!message) return;
    if (field) {
      const wrapper = field.closest('.arco-field, .field') || field;
      if (wrapper.parentNode) wrapper.insertAdjacentElement('afterend', error);
      field.setAttribute('aria-invalid', 'true');
      field.setAttribute('aria-describedby', errorId);
      field.focus({ preventScroll: true });
      field.scrollIntoView({ block: 'center', behavior: 'instant' });
    } else {
      const submit = root.querySelector('#co-submit, #order-btn');
      if (submit?.parentNode) submit.insertAdjacentElement('beforebegin', error);
      error.scrollIntoView({ block: 'center', behavior: 'instant' });
    }
  }

  function checkoutField(el) {
    if (!el || !el.matches) return null;
    if (el.closest('#arco-drawer') && el.matches('#co-name,#co-phone,#co-wilaya,#co-commune,#co-desk')) return 'cart';
    if (el.matches('#f-name,#f-phone,#f-wilaya,#f-commune,#f-desk')) return 'product';
    return null;
  }

  function syncKeyboard() {
    const active = document.activeElement;
    const kind = checkoutField(active);
    const drawer = document.getElementById('arco-drawer');
    const vv = window.visualViewport;
    const cartOpen = !!drawer?.querySelector('#co-phone');
    const viewportDropped = !!vv && (window.innerHeight - vv.height > 120);
    const shortViewport = (vv ? vv.height : window.innerHeight) <= 560;
    const cartKeyboard = cartOpen && (kind === 'cart' || ((viewportDropped || shortViewport) && kind === 'cart'));
    if (drawer) {
      drawer.classList.toggle('keyboard-open', cartKeyboard);
      if (cartKeyboard && vv && viewportDropped) {
        drawer.style.top = vv.offsetTop + 'px';
        drawer.style.height = vv.height + 'px';
        drawer.style.bottom = 'auto';
      } else {
        drawer.style.top = '';
        drawer.style.height = '';
        drawer.style.bottom = '';
      }
    }
    document.body?.classList.toggle('arco-product-keyboard', kind === 'product');
  }

  function revealFocused() {
    const active = document.activeElement;
    if (!checkoutField(active)) return;
    syncKeyboard();
    const drawer = document.getElementById('arco-drawer');
    const rect = active.getBoundingClientRect();
    const vv = window.visualViewport;
    const top = vv ? vv.offsetTop : 0;
    const bottom = top + (vv ? vv.height : window.innerHeight);
    let visibleTop = top + 8;
    let visibleBottom = bottom - 8;
    if (drawer?.contains(active)) {
      const header = drawer.querySelector('.arco-dh');
      if (header) visibleTop = Math.max(visibleTop, header.getBoundingClientRect().bottom + 4);
    }
    if (rect.top < visibleTop || rect.bottom > visibleBottom) {
      active.scrollIntoView({ block: 'center', behavior: 'instant' });
    }
  }

  document.addEventListener('focusin', e => {
    if (!checkoutField(e.target)) return;
    syncKeyboard();
    requestAnimationFrame(revealFocused);
    setTimeout(revealFocused, 250);
  });
  document.addEventListener('focusout', e => {
    if (!checkoutField(e.target)) return;
    setTimeout(syncKeyboard, 120);
  });
  window.visualViewport?.addEventListener('resize', () => { syncKeyboard(); revealFocused(); });
  window.visualViewport?.addEventListener('scroll', syncKeyboard);
  window.addEventListener('resize', () => { syncKeyboard(); revealFocused(); });
  document.addEventListener('keydown', e => {
    if (e.key === 'Escape' && document.getElementById('arco-drawer')?.classList.contains('show')) closeDrawer();
  });

  // ── Wilaya/commune data ──
  const WILAYAS = [['01','Adrar'],['02','Chlef'],['03','Laghouat'],['04','Oum El Bouaghi'],['05','Batna'],['06','Bejaia'],['07','Biskra'],['08','Bechar'],['09','Blida'],['10','Bouira'],['11','Tamanrasset'],['12','Tebessa'],['13','Tlemcen'],['14','Tiaret'],['15','Tizi Ouzou'],['16','Algiers'],['17','Djelfa'],['18','Jijel'],['19','Setif'],['20','Saida'],['21','Skikda'],['22','Sidi Bel Abbes'],['23','Annaba'],['24','Guelma'],['25','Constantine'],['26','Medea'],['27','Mostaganem'],['28',"M'Sila"],['29','Mascara'],['30','Ouargla'],['31','Oran'],['32','El Bayadh'],['33','Illizi'],['34','Bordj Bou Arreridj'],['35','Boumerdes'],['36','El Tarf'],['37','Tindouf'],['38','Tissemsilt'],['39','El Oued'],['40','Khenchela'],['41','Souk Ahras'],['42','Tipaza'],['43','Mila'],['44','Ain Defla'],['45','Naama'],['46','Ain Temouchent'],['47','Ghardaia'],['48','Relizane'],['49','Timimoun'],['50','Bordj Badji Mokhtar'],['51','Ouled Djellal'],['52','Beni Abbes'],['53','In Salah'],['54','In Guezzam'],['55','Touggourt'],['56','Djanet'],['57',"El M'Ghair"],['58','El Menia']];
  const WILAYA_DATA={"01 - Adrar":["Adrar","Akabli","Aougrout","Aoulef","Bordj Badji Mokhtar","Bouda","Charouine","Deldoul","Fenoughil","In Zghmir","Ksar Kaddour","Metarfa","Ouled Ahmed Tammi","Ouled Aissa","Ouled Said","Reggane","Sali","Sbaa","Talmine","Tamentit","Tamest","Timiaouine","Timimoun","Timokten","Tinerkouk","Tit","Tsabit","Zaouiet Kounta"],"02 - Chlef":["Abou El Hassen","Ain Merane","Benairia","Beni Bouateb","Beni Haoua","Beni Rached","Boukadir","Bouzghaia","Breira","Chettia","Chlef","Dahra","El Hadjadj","El Karimia","El Marsa","Harchoun","Herenfa","Labiod Medjadja","Moussadek","Oued Fodda","Oued Goussine","Oued Sly","Ouled Abbes","Ouled Ben Abdelkader","Ouled Fares","Oum Drou","Sendjas","Sidi Abderrahmane","Sidi Akacha","Sobha","Tadjna","Talassa","Taougrite","Tenes","Zeboudja"],"03 - Laghouat":["Aflou","Ain Mahdi","Ain Sidi Ali","Beidha","Benacer Ben Chohra","Brida","El Assafia","El Ghicha","El Haouaita","El Kheneg","Gueltat Sidi Saad","Hadj Mechri","Hassi Delaa","Hassi R'Mel","Ksar El Hirane","Laghouat","Oued M'Zi","Oued Morra","Sebgag","Sidi Bouzid","Sidi Makhlouf","Tadjmout","Tadjrouna","Taouiala"],"04 - Oum El Bouaghi":["Ain Babouche","Ain Beida","Ain Diss","Ain Fekroune","Ain Kercha","Ain M'lila","Ain Zitoun","Behir Chergui","Berriche","Bir Chouhada","Dhala","El Amiria","El Belala","El Djazia","El Fedjoudj Boughrara Saoudi","El Harmilia","Fkirina","Hanchir Toumghani","Ksar Sbahi","Meskiana","Oued Nini","Ouled Gacem","Ouled Hamla","Ouled Zouai","Oum El Bouaghi","Rahia","Sigus","Souk Naamane","Zorg"],"05 - Batna":["Ain Djasser","Ain Touta","Ain Yagout","Arris","Barika","Batna","Beni Foudhala El Hakania","Bitam","Boulhilat","Boumagueur","Boumia","Bouzina","Chemora","Chir","Djerma","Djezzar","El Hassi","El Madher","Fesdis","Foum Toub","Ghassira","Gosbat","Guigba","Hidoussa","Ichmoul","Inoughissen","Kimmel","Ksar Belezma","Larbaa","Lazrou","Lemsane","M'doukel","Maafa","Menaa","Merouana","Metkaouak","N Gaous","Oued Chaaba","Oued El Ma","Oued Taga","Ouled Ammar","Ouled Aouf","Ouled Fadel","Ouled Selam","Ouled Si Slimane","Ouyoun El Assafir","Rahbat","Ras El Aioun","Sefiane","Seggana","Seriana","Talkhamt","Taxlent","Tazoult","Teniet El Abed","Tighanimine","Tigherghar","Tilatou","Timgad","Tkout","Zanat El Beida"],"06 - Bejaia":["Adekar","Ait Djellil","Ait R'zine","Ait Smail","Akbou","Akfadou","Amalou","Amizour","Aokas","Barbacha","Bejaia","Beni Ksila","Beni Melikeche","Benimaouch","Boudjellil","Bouhamza","Boukhelifa","Chelata","Chemini","Darguina","Draa Kaid","El Kseur","Feraoun","Ifelain Ilmathen","Ighil Ali","Ighram","Kendira","Kherrata","Leflaye","M'cisna","Melbou","Oued Ghir","Ouzallaguen","Seddouk","Semaoun","Sidi Aich","Sidi Ayad","Souk El Thenine","Souk Oufella","Tala Hamza","Tamokra","Tamridjet","Taourirt Ighil","Taskriout","Tazmalt","Thinabdher","Tibane","Tichi","Tifra","Timzrit","Tizi N'berber","Toudja"],"07 - Biskra":["Ain Naga","Ain Zaatout","Besbes","Biskra","Bordj Ben Azzouz","Bouchagroun","Branis","Chetma","Djemorah","Doucen","Ech Chaiba","El Feidh","El Ghrous","El Hadjab","El Haouch","El Kantara","El Outaya","Foughala","Khanguet Sidinadji","Lichana","Lioua","M'lili","M'ziraa","Mchouneche","Mekhadma","Ouled Djellal","Oumache","Ourlal","Ras El Miaad","Sidi Khaled","Sidi Okba","Tolga","Zeribet El Oued"],"08 - Bechar":["Abadla","Bechar","Beni Abbes","Beni Ikhlef","Beni Ounif","Boukais","El Ouata","Erg Ferradj","Igli","Kenedsa","Kerzaz","Ksabi","Lahmar","Mechraa Houari Boumedienne","Meridja","Mogheul","Ouled Khoudir","Tabalbala","Taghit","Tamtert","Timoudi"],"09 - Blida":["Ain Romana","Beni Mered","Beni Tamou","BenKhlil","Blida","Bouarfa","Boufarik","Bougara","Bouinan","Chebli","Chiffa","Chrea","Djebabra","El Affroun","Guerrouaou","Hammam Melouane","Larbaa","Meftah","Mouzaia","Oued Djer","Oued El Alleug","Ouled Selama","Ouled Yaich","Souhane","Soumaa"],"10 - Bouira":["Aghbalou","Ahl El Ksar","Ain Bessem","Ain El Hadjar","Ain Laloui","Ain Turk","Ait Laaziz","Aomar","Ath Mansour","Bechloul","Bir Ghbalou","Bordj Oukhriss","Bouderbala","Bouira","Boukram","Chorfa","Dechmia","Dirah","Djebahia","El Adjiba","El Asnam","El Hachimia","El Hakimia","El Khebouzia","El Mokrani","Guerrouma","Hadjera Zerga","Haizer","Hanif","Kadiria","Lakhdaria","Maala","Maamora","Mchedallah","Mezdour","Oued El Berdi","Ouled Rached","Raouraoua","Ridane","Saharidj","Souk El Khemis","Sour El Ghozlane","Taghzout","Taguedit","Zbarbar"],"11 - Tamanrasset":["Abalessa","Foggaret Ezzaouia","Idles","In Amguel","In Ghar","In Guezzam","In Salah","Tamanrasset","Tazouk","Tinzaouatine"],"12 - Tebessa":["Ain Zerga","Bedjene","Bekkaria","Bir Dheb","Bir El Ater","Bir El Mokadem","Boukhadra","Boulhaf Dyr","Cheria","El Aouinet","El Kouif","El Ma El Biodh","El Mazeraa","El Meridj","El Ogla","Ferkane","Gorriguer","Hammamet","Lahouidjbet","Morsot","Negrine","Ouenza","Oum Ali","Sef saf El Ouesra","Stah Guentis","Tebessa","Tlidjene"],"13 - Tlemcen":["Ain Fetah","Ain Fezza","Ain Ghoraba","Ain Kebira","Ain Nehala","Ain Tallout","Ain Youcef","Amieur","Azails","Bab El Assa","Beni Bahdel","Beni Boussaid","Beni Mester","Beni Ouarsous","Beni Semiel","Beni Snous","Bensekrane","Bouhlou","Chetouane","Dar Yaghmouracene","Djebala","El Aricha","El Bouihi","El Fehoul","El Gor","Fellaoucene","Ghazaouet","Hammam Boughrara","Hennaya","Honaine","Maghnia","Mansourah","Marsa Ben Mhidi","Msirda Fouaga","Nedroma","Oued Chouly","Ouled Mimoun","Ouled Riyah","Remchi","Sabra","Sebbaa Chioukh","Sebdou","Sidi Abdelli","Sidi Djillali","Sidi Medjahed","Souahlia","Souani","Souk El Khemis","Souk Thlata","Terni Beni Hediel","Tianet","Tlemcen","Zenata"],"14 - Tiaret":["Ain Bouchekif","Ain Deheb","Ain El Hadid","Ain Kermes","Ain Zarit","Bougara","Chehaima","Dahmouni","Djillali Ben Amar","Faidja","Frenda","Guertoufa","Hamadia","Ksar Chellala","Madna","Mahdia","Mechraa Safa","Medrissa","Medroussa","Meghila","Mellakou","Nadorah","Naima","Oued Lilli","Ouled Djerad","Rahouia","Rechaiga","Sebaine","Sebt","Serghine","Sidi Abdelghani","Sidi Abderrahmane","Sidi Ali Mellal","Sidi Bakhti","Sidi Hosni","Sougueur","Tagdemt","Takhemaret","Tiaret","Tidda","Tousnina","Zmalet El Emir Abdelkade"],"15 - Tizi Ouzou":["Abi Youcef","Aghrib","Agouni Gueghrane","Ain El Hammam","Ain Zaouia","Ait Aggouacha","Ait Aissa Mimoun","Ait Bouadou","Ait Boumehdi","Ait Chaffaa","Ait Khelil","Ait Mahmoud","Ait Oumalou","Ait Toudert","Ait Yahia","Ait Yahia Moussa","Akbil","Akerrou","Assi Youcef","Azazga","Azzefoun","Beni Aissi","Beni Douala","Beni Yenni","Beni Ziki","Beni Zmenzer","Boghni","Boudjima","Bounouh","Bouzguene","Draa Ben Khedda","Draa El Mizan","Freha","Frikat","Iboudraren","Idjeur","Iferhounene","Ifigha","Iflissen","Illilten","Iloula Oumalou","Imsouhal","Irdjen","Larba Nath Irathen","Maatkas","Makouda","Mechtrass","Mekla","Mizrana","Mkira","Ouacif","Ouadhia","Ouaguenoun","Sidi Naamane","Souamaa","Souk El Thenine","Tadmait","Tigzirt","Timizart","Tirmitine","Tizi Ghenif","Tizi Nthlata","Tizi Ouzou","Tizi Rached","Yakourene","Yatafen","Zekri"],"16 - Algiers":["Ain Benian","Ain Taya","Alger Centre","Bab El Oued","Bab Ezzouar","Baba Hesen","Bachedjerah","Bains Romains","Baraki","Ben Aknoun","Beni Messous","Bir Mourad Rais","Bir Touta","Birkhadem","Bologhine Ibnou Ziri","Bordj El Bahri","Bordj El Kiffan","Bourouba","Bouzareah","Casbah","Cheraga","Dar El Beida","Dely Ibrahim","Djasr Kasentina","Douira","Draria","El Achour","El Biar","El Harrach","El Madania","El Magharia","El Mouradia","Herraoua","Hussein Dey","Hydra","Kheraisia","Kouba","Les Eucalyptus","Maalma","Marsa","Mohamed Belouzdad","Mohammadia","Oued Koriche","Oued Smar","Ouled Chebel","Ouled Fayet","Rahmania","Rais Hamidou","Reghaia","Rouiba","Sehaoula","Setaouali","Sidi M'hamed","Sidi Moussa","Souidania","Tessala el Merdja","Zeralda"],"17 - Djelfa":["Ain Chouhada","Ain El Ibel","Ain Fekka","Ain Maabed","Ain Oussera","Amourah","Benhar","Beni Yacoub","Birine","Bouira Lahdeb","Charef","Dar Chouikh","Deldoul","Djelfa","Douis","El Guedid","El Idrissia","El Khemis","Feidh El Botma","Guernini","Guettara","Had Sahary","Hassi Bahbah","Hassi El Euch","Hassi Fedoul","M'Liliha","Messaad","Moudjebara","Oum Laadham","Sed Rahal","Selmana","Sidi Baizid","Sidi Ladjel","Tadmit","Zaafrane","Zaccar"],"18 - Jijel":["Bordj T'her","Boudria Beni Yadjis","Bouraoui Belhadef","Boussif Ouled Askeur","Chahna","Chekfa","Djemaa Beni Habibi","Djmila","El Ancer","El Aouana","El Kennar Nouchfi","El Milia","Emir Abdelkader","Erraguene","Ghebala","Jijel","Kaous","Kemir Oued Adjoul","Ouadjana","Ouled Rabah","Ouled Yahia Khadrouch","Selma Benziada","Settara","Sidi Abdelaziz","Sidi Maarouf","Taher","Texena","Ziamma Mansouriah"],"19 - Setif":["Ain Abessa","Ain Arnat","Ain Azal","Ain El Kebira","Ain Lahdjar","Ain Legraj","Ain Oulmane","Ain Roua","Ain Sebt","Ait Naoual Mezada","Ait Tizi","Amoucha","Babor","Bazer Sakhra","Beidha Bordj","Belaa","Beni Aziz","Beni Chebana","Beni Fouda","Beni Mouhli","Beni Ouartilane","Beni Oussine","Bir El Arch","Bir Haddada","Bouandas","Bougaa","Bousselam","Boutaleb","Dehamcha","Djemila","Draa Kebila","El Eulma","El Ouldja","El Ouricia","Guellal","Guelta Zerka","Guenzet","Guidjel","Hamma","Hammam Essokhna","Hammam Guergour","Harbil","Ksar El Abtal","Maaouia","Maouklane","Mezloug","Oued El Barad","Ouled Addouane","Ouled Sabor","Ouled Sidi Ahmed","Ouled Tebben","Rosfa","Salah Bey","Serdj El Ghoul","Setif","Tachouda","Talaifacene","Taya","Tella","Tizi Nbechar"],"20 - Saida":["Ain El Hadjar","Ain Sekhouna","Ain Soltane","Doui Thabet","El Hassasna","Hounet","Maamora","Moulay Larbi","Ouled Brahim","Ouled Khaled","Saida","Sidi Ahmed","Sidi Amar","Sidi Boubekeur","Tircine","Youb"],"21 - Skikda":["Ain Bouziane","Ain Cherchar","Ain Kechra","Ain Zouit","Azzaba","Bein El Ouiden","Bekkouche Lakhdar","Ben Azzouz","Beni Bachir","Beni Oulbane","Beni Zid","Bouchtata","Cheraia","Collo","Djendel","El Ghedir","El Hadeaik","El Harrouch","El Marsa","Emdjez Edchich","Es Sebt","Filfila","Hamadi Krouma","Kanoua","Kerkera","Kheneg Mayoum","Oued Zehour","Ouldja Boulbalout","Ouled Attia","Ouled Hebaba","Oum Toub","Ramdane Djamel","Salah Bouchaour","Sidi Mezghiche","Skikda","Tamalous","Zerdazas","Zitouna"],"22 - Sidi Bel Abbes":["Ain Adden","Ain El Berd","Ain Kada","Ain Thrid","Ain Tindamine","Amarnas","Badredine El Mokrani","Belarbi","Ben Badis","Benachiba Chelia","Bir El Hammam","Boudjebaa El Bordj","Boukhanafis","Chetouane Belaila","Dhaya","El Hacaiba","Hassi Dahou","Hassi Zehana","Lamtar","Makedra","Marhoum","Mcid","Merine","Mezaourou","Mostefa Ben Brahim","Moulay Slissen","Oued Sbaa","Oued Sefioun","Oued Taourira","Ras El Ma","Redjem Demouche","Sehala Thaoura","Sfissef","Sidi Ali Benyoub","Sidi Ali Boussidi","Sidi Bel Abbes","Sidi Brahim","Sidi Chaib","Sidi Dahou","Sidi Hamadouche","Sidi Khaled","Sidi Lahcene","Sidi Yacoub","Tabia","Tafissour","Taoudmout","Teghalimet","Telagh","Tenira","Tessala","Tilmouni","Zerouala"],"23 - Annaba":["Ain Berda","Annaba","Berrahel","Chetaibi","Cheurfa","El Bouni","El Hadjar","Eulma","Oued El Aneb","Seraidi","Sidi Amer","Treat"],"24 - Guelma":["Ain Ben Beida","Ain Larbi","Ain Makhlouf","Ain Reggada","Ain Sandel","Belkhir","Ben Djarah","Beni Mezline","Bordj Sabat","Bou Hachana","Bou Hamdane","Bouati Mahmoud","Bouchegouf","Bouhamra Ahmed","Dahouara","Djeballah Khemissi","El Fedjoudj","Guelaat Bou Sbaa","Guelma","Hammam Maskhoutine","Hamman Nbail","Heliopolis","Houari Boumediene","Khezara","Medjez Amar","Medjez Sfa","Nechmaya","Oued Cheham","Oued Fragha","Oued Zenati","Ras El Agba","Roknia","Salaoua Announa","Tamlouka"],"25 - Constantine":["Ain Abid","Ain Smara","Beni Hamiden","Constantine","Didouche Mourad","El Khroub","Hamma Bouziane","Ibn Badis","Ibn Ziad","Mesaoud Boujeriou","Ouled Rahmoune","Zighoud Youcef"],"26 - Medea":["Ain Boucif","Ain Ouksir","Aissaouia","Aziz","Baata","Benchicao","Beni Slimane","Berrouaghia","Bir Ben Laabed","Boghar","Bouaiche","Bouaichoune","Bouchrahil","Boughezoul","Bouskene","Chahbounia","Chelalet El Adhaoura","Cheniguel","Derrag","Deux Bassins","Djouab","Draa Essamar","El Azizia","El Guelbelkebir","El Hamdania","El Omaria","El Ouinet","Hannacha","Kef Lakhdar","Khams Djouamaa","Ksar El Boukhari","Medea","Medjebar","Meftaha","Meghraoua","Mezerena","Mihoub","Ouamri","Oued Harbil","Ouled Antar","Ouled Bouachra","Ouled Brahim","Ouled Deide","Ouled Hellal","Ouled Maaref","Oum El Djalil","Ouzera","Rebaia","Saneg","Sedraia","Seghouane","Si Mahdjoub","Sidi Damed","Sidi Errabia","Sidi Naamane","Sidi Zahar","Sidi Ziane","Souagui","Tablat","Tafraout","Tamesguida","Tizi Mahdi","Tlatet Eddouair","Zoubiria"],"27 - Mostaganem":["Abdelmalek Ramdane","Achaacha","Ain Boudinar","Ain Nouissy","Ain Sidi Cherif","Ain Tadles","Bouguirat","El Hassiane","Fornaka","Hadjadj","Hassi Mameche","Khadra","Kheiredine","Mansourah","Mesra","Mezghrane","Mostaganem","Nekmaria","Oued El Kheir","Ouled Boughalem","Ouled Maallah","Safsaf","Sayada","Sidi Ali","Sidi Bellater","Sidi Lakhdar","Sirat","Souaflia","Sour","Stidia","Tazgait","Touahria"],"28 - M'Sila":["Ain El Hadjel","Ain El Melh","Ain Errich","Ain Fares","Ain Khadra","Belaiba","Ben Srour","Beni Ilmane","Benzouh","Berhoum","Bir Foda","Bou Saada","Bouti Sayah","Chellal","Dehahna","Djebel Messaad","El Hamel","El Houamed","Hammam Dhalaa","Khettouti Sed Djir","Khoubana","M'cif","M'sila","Maadid","Maarif","Magra","Medjedel","Mtarfa","Ouanougha","Oued Chair","Ouled Addi Guebala","Ouled Atia","Ouled Derradj","Ouled Madhi","Ouled Mansour","Ouled Sidi Brahim","Ouled Slimane","Oultene","Sidi Aissa","Sidi Ameur","Sidi Hadjeres","Sidi M'Hamed","Slim","Souamaa","Tamsa","Tarmount","Zarzour"],"29 - Mascara":["Ain Fares","Ain Fekan","Ain Ferah","Ain Frass","Alaimia","Aouf","Benian","Bou Hanifia","Bou Henni","Chorfa","El Bordj","El Gaada","El Ghomri","El Hachem","El Keurt","El Mamounia","El Menaouer","Ferraguig","Froha","Gharrous","Gherdjoum","Ghriss","Guettena","Hacine","Khalouia","Makdha","Maoussa","Mascara","Matemore","Moctadouz","Mohammadia","Nesmot","Oggaz","Oued El Abtal","Oued Taria","Ras Ain Amirouche","Sedjerara","Sehailia","Sidi Abdeldjebar","Sidi Abdelmoumene","Sidi Boussaid","Sidi Kada","Sig","Teghennif","Tizi","Zahana","Zelmata"],"30 - Ouargla":["Ain Beida","Balidat Ameur","Benaceur","El Allia","El Borma","El Hadjira","Hassi Ben Abdellah","Hassi Messaoud","Megarine","Mnaguer","Nezla","Ngoussa","Ouargla","Rouissat","Sidi Khouiled","Sidi Slimane","Taibet","Tamacine","Tebesbest","Touggourt","Zaouia El Abidia"],"31 - Oran":["Ain Biya","Ain Kerma","Ain Turk","Arzew","Ben Freha","Bethioua","Bir El Djir","Boufatis","Bousfer","Boutlelis","El Ancar","El Braya","El Karma","Es Senia","Gdyel","Hassi Ben Okba","Hassi Bounif","Hassi Mefsoukh","Marsat El Hadjadj","Mers El Kebir","Messerghin","Oran","Oued Tlelat","Sidi Ben Yebka","Sidi Chami","Tafraoui"],"32 - El Bayadh":["Ain El Orak","Arbaouat","Boualem","Bougtoub","Boussemghoun","Brezina","Cheguig","Chellala","El Abiodh Sidi Cheikh","El Bayadh","El Bnoud","El Kheither","El Mehara","Ghassoul","Kef El Ahmar","Krakda","Rogassa","Sidi Ameur","Sidi Slimane","Sidi Tifour","Stitten","Tousmouline"],"33 - Illizi":["Bordj El Haouasse","Bordj Omar Driss","Debdeb","Djanet","Illizi","In Amenas"],"34 - Bordj Bou Arreridj":["Ain Taghrout","Ain Tesra","Belimour","Ben Daoud","Bir Kasdali","Bordj Bou Arreridj","Bordj Ghdir","Bordj Zemoura","Colla","Djaafra","El Ach","El Achir","El Anseur","El Hamadia","El Main","El Mhir","Ghilassa","Haraza","Hasnaoua","Khelil","Ksour","Mansoura","Medjana","Ouled Brahem","Ouled Dahmane","Ouled Sidi Brahim","Rabta","Ras El Oued","Sidi Embarek","Tafreg","Taglait","Teniet En Nasr","Tesmart","Tixter"],"35 - Boumerdes":["Afir","Ammal","Baghlia","Ben Choud","Beni Amrane","Bordj Menaiel","Boudouaou","Boudouaou El Bahri","Boumerdes","Bouzegza Keddara","Chabet El Ameur","Corso","Dellys","Djinet","El Kharrouba","Hammedi","Isser","Khemis El Khechna","Laghata","Larbatache","Naciria","Ouled Aissa","Ouled Hedadj","Ouled Moussa","Si Mustapha","Sidi Daoud","Souk El Had","Taourga","Thenia","Tidjelabine","Timezrit","Zemmouri"],"36 - El Tarf":["Ain El Assel","Ain Kerma","Asfour","Ben M Hidi","Berrihane","Besbes","Bougous","Bouhadjar","Bouteldja","Chebaita Mokhtar","Chefia","Chihani","Drean","Echatt","El Aioun","El Kala","El Tarf","Hammam Beni Salah","Lac Des Oiseaux","Oued Zitoun","Raml Souk","Souarekh","Zerizer","Zitouna"],"37 - Tindouf":["Oum El Assel","Tindouf"],"38 - Tissemsilt":["Ammari","Beni Chaib","Beni Lahcene","Bordj Bou Naama","Bordj El Emir Abdelkader","Boucaid","Khemisti","Larbaa","Lardjem","Layoune","Lazharia","Maasem","Melaab","Ouled Bessem","Sidi Abed","Sidi Boutouchent","Sidi Lantri","Sidi Slimane","Tamalaht","Theniet El Had","Tissemsilt","Youssoufia"],"39 - El Oued":["Bayadha","Beni Guecha","Debila","Djamaa","Douar El Ma","El Mghair","El Ogla","El Oued","Guemar","Hamraia","Hassani Abdelkrim","Hassi Khelifa","Kouinine","Magrane","Mih Ouansa","Mrara","Nakhla","Oued El Alenda","Oum Touyour","Ourmas","Reguiba","Robbah","Sidi Amrane","Sidi Aoun","Sidi Khellil","Still","Taghzout","Taleb Larbi","Tendla","Trifaoui"],"40 - Khenchela":["Ain Touila","Babar","Baghai","Bouhmama","Chelia","Cherchar","Djellal","El Hamma","El Mahmal","El Oueldja","Ensigha","Kais","Khenchela","Khirane","Msara","Mtoussa","Ouled Rechache","Remila","Tamza","Taouzianat","Yabous"],"41 - Souk Ahras":["Ain Soltane","Ain Zana","Bir Bouhouche","Drea","Haddada","Hanancha","Khedara","Khemissa","M'daourouche","Mechroha","Merahna","Oued Keberit","Ouled Driss","Ouled Moumen","Oum El Adhaim","Quillen","Ragouba","Safel El Ouiden","Sedrata","Sidi Fredj","Souk Ahras","Taoura","Terraguelt","Tiffech","Zaarouria","Zouabi"],"42 - Tipaza":["Aghabal","Ahmer El Ain","Ain Tagourait","Attatba","Beni Milleuk","Bou Haroun","Bou Ismail","Bourkika","Chaiba","Cherchell","Damous","Douaouda","Fouka","Gouraya","Hadjerat Ennous","Hadjout","Khemisti","Kolea","Larhat","Menaceur","Messelmoun","Meurad","Nodor","Sidi Amar","Sidi Ghiles","Sidi Rached","Sidi Semiane","Tipaza"],"43 - Mila":["Ahmed Rachedi","Ain Beida Harriche","Ain Mellouk","Ain Tine","Amira Arras","Benyahia Abderrahmane","Bouhatem","Chelghoum Laid","Chigara","Derradji Bousselah","El Mechira","Elayadi Barbes","Ferdjioua","Grarem Gouga","Hamala","Mila","Minar Zarza","Oued Athmenia","Oued Endja","Oued Seguen","Ouled Khalouf","Rouached","Sidi Khelifa","Sidi Merouane","Tadjenanet","Tassadane Haddada","Telerghma","Terrai Bainen","Tessala Lamatai","Tiberguent","Yahia Beniguecha","Zeghaia"],"44 - Ain Defla":["Ain Benian","Ain Bouyahia","Ain Defla","Ain Lechiakh","Ain Soltane","Ain Torki","Arib","Barbouche","Bathia","Belaas","Ben Allal","Bir Ouled Khelifa","Bordj Emir Khaled","Boumedfaa","Bourached","Djelida","Djemaa Ouled Chikh","Djendel","El Abadia","El Amra","El Attaf","El Hassania","El Maine","Hammam Righa","Hoceinia","Khemis Miliana","Mekhatria","Miliana","Oued Chorfa","Oued Djemaa","Rouina","Sidi Lakhdar","Tachta Zegagha","Tarik Ibn Ziad","Tiberkanine","Zeddine"],"45 - Naama":["Ain Ben Khelil","Ain Sefra","Assela","Djeniane Bourzeg","El Biod","Kasdir","Makman Ben Amer","Mechria","Moghrar","Naama","Sfissifa","Tiout"],"46 - Ain Temouchent":["Aghlal","Ain El Arbaa","Ain Kihal","Ain Temouchent","Ain Tolba","Aoubellil","Beni Saf","Bou Zedjar","Chaabet El Ham","Chentouf","El Amria","El Emir Abdelkader","El Malah","El Messaid","Hammam Bouhadjar","Hassasna","Hassi El Ghella","Oued Berkeche","Oued Sabah","Ouled Boudjemaa","Ouled Kihal","Oulhaca El Gheraba","Sidi Ben Adda","Sidi Boumediene","Sidi Ouriache","Sidi Safi","Tamzoura","Terga"],"47 - Ghardaia":["Berriane","Bounoura","Dhayet Bendhahoua","El Atteuf","El Guerrara","El Meniaa","Ghardaia","Hassi Fehal","Hassi Gara","Mansoura","Metlili","Sebseb","Zelfana"],"48 - Relizane":["Ain Rahma","Ain Tarek","Ammi Moussa","Belaassel Bouzagza","Bendaoud","Beni Dergoun","Beni Zentis","Dar Ben Abdellah","Djidiouia","El Guettar","El Hamadna","El Hassi","El Matmar","El Ouldja","Had Echkalla","Hamri","Kalaa","Lahlef","Mazouna","Mediouna","Mendes","Merdja Sidi Abed","Ouarizane","Oued El Djemaa","Oued Essalem","Oued Rhiou","Ouled Aiche","Ouled Sidi Mihoub","Ramka","Relizane","Sidi Khettab","Sidi Lazreg","Sidi M'hamed Benali","Sidi M'hamed Benaouda","Sidi Saada","Souk El Had","Yellel","Zemmoura"],"49 - Timimoun":["Aougrout","Charouine","Deldoul","Ksar Kaddour","Metarfa","Ouled Aissa","Ouled Said","Talmine","Timimoun","Tinerkouk"],"50 - Bordj Baji Mokhtar":["Bordj Badji Mokhtar","Timiaouine"],"51 - Ouled Djellal":["Besbes","Chaiba","Doucen","Ouled Djellal","Ras El Miad","Sidi Khaled"],"52 - Beni Abbes":["Beni-Abbes","Beni-Ikhlef","El Ouata","Igli","Kerzaz","Ksabi","Ouled-Khodeir","Tamtert","Timoudi"],"53 - In Salah":["Ain Salah","Foggaret Ezzoua","Inghar"],"54 - In Guezzam":["Ain Guezzam","Tin Zouatine"],"55 - Touggourt":["Benaceur","Blidet Amor","El Alia","El-Hadjira","M'naguer","Megarine","Nezla","Sidi Slimane","Taibet","Tebesbest","Temacine","Touggourt","Zaouia El Abidia"],"56 - Djanet":["Bordj El Haouass","Djanet"],"57 - El M'Ghair":["Djamaa","El-M'ghaier","M'rara","Oum Touyour","Sidi Amrane","Sidi Khelil","Still","Tenedla"],"58 - El Menia":["El Meniaa","Hassi Fehal","Hassi Gara"]};
  const WILAYA_COMMUNES = Object.fromEntries(Object.entries(WILAYA_DATA).map(([key, value]) => [key.slice(0, 2), value]));
  let coShipping = { home_delivery: 0, stop_desk: 0 }, coDelivery = 'home', coDesks = null;

  function discountNudge(cart) {
    if (!cart.length) return null;
    const t = computeTotals(cart);
    const base = t.subtotal - t.posterFreeDiscount;
    const next = nextThreshold(base);
    const count = cart.reduce((n, i) => n + (normalizeType(i) === 'set' ? 3 : 1), 0);
    const remaining = next ? next.min - base : 0;
    if (count < 3 && !(next && remaining <= 500)) return null;
    const neg = v => '\u2066-' + amount(v) + '\u2069';
    const current = t.thresholdDiscount ? 'خصم ' + neg(t.thresholdDiscount) + ' مفعّل' : '';
    if (!next) return { text: 'أعلى خصم إضافي ' + neg(t.thresholdDiscount) + ' دج مفعّل ✓', upgrade: false, freeUpgrade: false };

    let best = null;
    if (remaining <= 500) {
      const seen = new Set();
      cart.forEach((item, idx) => {
        if (!upgradeFor(item)) return;
        const key = slugOf(item) || String(idx);
        if (seen.has(key)) return;
        seen.add(key);
        // Changing a design's size on /bundle changes every copy of that design.
        const changed = cart.map((it, j) => {
          const same = slugOf(item) ? slugOf(it) === slugOf(item) : j === idx;
          const up = same ? upgradeFor(it) : null;
          return up ? { ...it, price: up.price, variant: up.variant } : it;
        });
        const nt = computeTotals(changed);
        if (nt.thresholdDiscount >= next.off && (!best || nt.total < best.total)) best = nt;
      });
    }
    let text;
    const freeUpgrade = !!best && best.total <= t.total;
    if (freeUpgrade) {
      text = 'كبّر لوحة إلى \u206640×60\u2069 بدون زيادة · خصم ' + neg(next.off) + ' دج!';
    } else if (best) {
      text = (current ? current + ' · ' : '') + 'كبّر لوحة لخصم ' + neg(next.off) + ' دج!';
    } else {
      text = (current ? current + ' · ' : '') + 'باقي ' + amount(remaining) + ' دج لخصم ' + neg(next.off) + ' دج';
    }
    return { text, upgrade: !!best, freeUpgrade };
  }

  function bundleBreakdownHTML(cart, t) {
    const n = discountNudge(cart);
    const row = (key, label, value, cls) => '<div class="' + (cls || '') + '"><span>' + label + '</span><span data-breakdown="' + key + '">' + value + '</span></div>';
    return '<div class="arco-breakdown" id="co-breakdown" aria-label="تفاصيل السعر">'
      + row('subtotal', 'المجموع قبل التخفيض', money(t.subtotal))
      + row('free', 'لوحات مجانية' + (t.freeCount ? ' (' + t.freeCount + ')' : ''), (t.posterFreeDiscount ? '− ' : '') + money(t.posterFreeDiscount), 'discount')
      + row('threshold', 'خصم إضافي على الطلب', (t.thresholdDiscount ? '− ' : '') + money(t.thresholdDiscount), 'discount')
      + row('total', 'المجموع بدون توصيل', money(t.total), 'final')
      + (n ? '<p class="arco-breakdown-nudge">' + esc(n.text) + '</p>' : '')
      + '</div>';
  }

  function bundleSummaryHTML(cart) {
    return '<ul class="arco-bundle-summary" aria-label="محتوى الباقة">' + cart.map(it =>
      '<li>' + (it.image ? '<img src="' + esc(it.image) + '" alt="" width="36" height="36" decoding="async">' : '')
      + '<span>' + esc(it.product) + (normalizeType(it) === 'set' ? '<small>باقة ثلاثية</small>' : '') + '</span>'
      + '<bdi dir="ltr">' + esc(String(it.variant || '').replace(/^(\d+)x(\d+)\s*cm$/i, '$1×$2')) + '</bdi></li>'
    ).join('') + '</ul>';
  }

  window.ARCOCart_checkout = function () {
    const cart = read(); if (!cart.length) return;
    const alreadyCheckout = !!document.getElementById('co-phone');
    const t = computeTotals(cart);
    const d = document.getElementById('arco-drawer');
    d.innerHTML = `
      <div class="arco-dh"><h3>إتمام الطلب</h3><button type="button" class="arco-back" onclick="${coBundle ? 'ARCOCart_close()' : 'ARCOCart.open()'}" aria-label="${coBundle ? 'الرجوع إلى اختيار اللوحات' : 'الرجوع إلى السلة'}">→</button>${closeButton()}</div>
      <div class="arco-items">
        ${!coBundle && t.posterFreeDiscount > 0 ? `<div class="arco-promo arco-checkout-promo">🎁 لوحات مجانية: − ${money(t.posterFreeDiscount)}</div>` : ''}
        ${!coBundle && t.thresholdDiscount > 0 ? `<div class="arco-promo arco-checkout-promo thresh active">💥 خصم الطلب: − ${money(t.thresholdDiscount)}</div>` : ''}
        ${coBundle ? bundleSummaryHTML(cart) + bundleBreakdownHTML(cart, t) : ''}
        <div class="arco-field"><label for="co-name">الاسم الكامل</label><input id="co-name" name="name" type="text" autocomplete="name"></div>
        <div class="arco-field"><label for="co-phone">رقم الهاتف</label><input id="co-phone" name="phone" type="tel" inputmode="tel" autocomplete="tel" placeholder="05XXXXXXXX"></div>
        <div class="arco-field"><label for="co-wilaya">الولاية</label><select id="co-wilaya" onchange="ARCOCart_wilaya()"><option value="">اختر الولاية</option>${WILAYAS.map(w => `<option value="${w[0]}|${w[1]}">${w[0]} - ${w[1]}</option>`).join('')}</select></div>
        <div class="arco-deliv">
          <button id="co-home" class="active" onclick="ARCOCart_deliv('home')">إلى المنزل<br><small id="co-home-p">—</small></button>
          <button id="co-pickup" onclick="ARCOCart_deliv('pickup')">مكتب التوصيل<br><small id="co-pickup-p">—</small></button>
        </div>
        <div class="arco-field" id="co-commune-wrap"><label for="co-commune">البلدية</label><select id="co-commune"><option value="">اختر البلدية</option></select></div>
        <div class="arco-field" id="co-desk-wrap" style="display:none"><label for="co-desk">نقطة الاستلام</label><select id="co-desk" onchange="window.__coDesk=this.value"><option value="">اختر النقطة</option></select></div>
      </div>
      <div class="arco-foot">
        <div class="arco-sum"><span>المنتجات</span><span>${money(t.total)}</span></div>
        <div class="arco-sum"><span>التوصيل</span><span id="co-ship">التوصيل حسب الولاية</span></div>
        <div class="arco-sum tot"><span>المجموع</span><span id="co-total">${money(t.total)}</span></div>
        <button class="arco-cta" id="co-submit" onclick="ARCOCart_submit()">تأكيد الطلب (الدفع عند الاستلام)</button>
      </div>`;
    const saved = readCheckout();
    document.getElementById('co-name').value = saved.name || '';
    document.getElementById('co-phone').value = saved.phone || '';
    document.getElementById('co-wilaya').value = saved.wilaya || '';
    coDelivery = saved.delivery_type === 'pickup' ? 'pickup' : 'home';
    window.__coDesk = saved.station || '';
    coShipping = { home_delivery: 0, stop_desk: 0 };
    setDeliveryUI();
    if (saved.wilaya) {
      populateCommunes(saved.wilaya.split('|')[0]);
      document.getElementById('co-commune').value = saved.commune || '';
      loadCheckoutShipping(saved.wilaya);
      if (coDelivery === 'pickup') loadDesks();
    }
    const persist = () => saveCartCheckout();
    ['co-name','co-phone','co-commune','co-desk'].forEach(id => {
      const el = document.getElementById(id);
      el.addEventListener('input', persist);
      el.addEventListener('change', persist);
    });
    if (!d.dataset.errorBound) {
      d.addEventListener('input', clearCartFieldError);
      d.addEventListener('change', clearCartFieldError);
      d.dataset.errorBound = '1';
    }
    if (!alreadyCheckout) trackFunnel('InitiateCheckout', cart, t.total, coBundle ? coLabel : '');
    if (saved.name && saved.phone) scheduleDraft();
    syncKeyboard();
  };

  function clearCartFieldError(e) {
    const field = e.target;
    if (field?.getAttribute?.('aria-invalid') === 'true') {
      field.removeAttribute('aria-invalid');
      field.removeAttribute('aria-describedby');
      const error = document.getElementById('co-error');
      if (error) error.hidden = true;
    }
  }

  function saveCartCheckout() {
    if (!document.getElementById('co-name')) return;
    saveCheckout({
      name: document.getElementById('co-name').value,
      phone: document.getElementById('co-phone').value,
      wilaya: document.getElementById('co-wilaya').value,
      delivery_type: coDelivery,
      commune: document.getElementById('co-commune').value,
      station: window.__coDesk || '',
    });
    scheduleDraft();
  }

  let draftScriptPromise = null;
  function ensureDraftScript() {
    if (window.ARCODraft) return Promise.resolve(window.ARCODraft);
    if (!draftScriptPromise) {
      draftScriptPromise = new Promise(resolve => {
        const script = document.createElement('script');
        script.src = '/draft-capture.js?v=20261227-mobile-cro';
        script.onload = () => resolve(window.ARCODraft || null);
        script.onerror = () => { draftScriptPromise = null; resolve(null); };
        document.head.appendChild(script);
      });
    }
    return draftScriptPromise;
  }

  function cartDraftPayload() {
    const cart = read();
    if (!cart.length) return null;
    const saved = readCheckout();
    const phone = normalizePhone(saved.phone);
    const name = String(saved.name || '').trim();
    if (!name || !/^0[567]\d{8}$/.test(phone)) return null;
    const [wid, wname] = String(saved.wilaya || '').split('|');
    const delivery = saved.delivery_type === 'pickup' ? 'pickup' : 'home';
    return {
      name, phone,
      product_slug: cart[0].product_slug,
      wilaya: wname || '',
      wilaya_id: Number(wid || 0),
      commune: delivery === 'home' ? (saved.commune || '') : '',
      delivery_type: delivery,
      station_code: delivery === 'pickup' ? (saved.station || null) : null,
      event_source_url: location.href,
      attribution: window.ARCOAttribution?.getPayload?.(),
      ...(coBundle ? { bundle: true } : {}),
      items: cart.map(it => ({ product_slug: it.product_slug, variant_label: it.variant, selected_options: it.selected_options || null })),
    };
  }

  let submittingCart = false;
  function scheduleDraft() {
    if (submittingCart) return;
    if (window.ARCODraft?.scheduleCartDraft) {
      window.ARCODraft.scheduleCartDraft(cartDraftPayload);
    } else if (cartDraftPayload()) {
      ensureDraftScript().then(draft => {
        if (draft && !submittingCart && cartDraftPayload()) draft.scheduleCartDraft(cartDraftPayload);
      });
    }
  }
  window.addEventListener('arco:cartchange', () => {
    if (submittingCart || !read().length) return;
    try {
      if (sessionStorage.getItem('arco-cart-draft-v1')) scheduleDraft();
    } catch {}
  });

  function setDeliveryUI() {
    const type = coDelivery;
    document.getElementById('co-home').classList.toggle('active', type === 'home');
    document.getElementById('co-pickup').classList.toggle('active', type === 'pickup');
    document.getElementById('co-home').setAttribute('aria-pressed', String(type === 'home'));
    document.getElementById('co-pickup').setAttribute('aria-pressed', String(type === 'pickup'));
    document.getElementById('co-commune-wrap').style.display = type === 'home' ? 'grid' : 'none';
    document.getElementById('co-desk-wrap').style.display = type === 'pickup' ? 'grid' : 'none';
  }

  window.ARCOCart_deliv = function (type) {
    if (coDelivery !== type) {
      coDelivery = type;
    }
    setDeliveryUI();
    if (type === 'pickup') loadDesks();
    updateCoTotal();
    saveCartCheckout();
  };

  let shippingRequest = 0;
  async function loadCheckoutShipping(val) {
    const request = ++shippingRequest;
    const id = val.split('|')[0];
    let shipping = { home_delivery: 0, stop_desk: 0 };
    try {
      const r = await fetch(SB_URL + '/shipping_rates?wilaya_id=eq.' + Number(id) + '&select=home_delivery,stop_desk&limit=1', { headers: H });
      const data = await r.json();
      shipping = (Array.isArray(data) && data[0]) || shipping;
    } catch {}
    if (request !== shippingRequest || document.getElementById('co-wilaya')?.value !== val) return;
    coShipping = shipping;
    document.getElementById('co-home-p').textContent = money(coShipping.home_delivery);
    document.getElementById('co-pickup-p').textContent = money(coShipping.stop_desk);
    updateCoTotal();
  }

  window.ARCOCart_wilaya = async function () {
    const val = document.getElementById('co-wilaya').value;
    coShipping = { home_delivery: 0, stop_desk: 0 };
    window.__coDesk = '';
    document.getElementById('co-home-p').textContent = '—';
    document.getElementById('co-pickup-p').textContent = '—';
    document.getElementById('co-desk').innerHTML = '<option value="">اختر النقطة</option>';
    if (!val) {
      ++shippingRequest;
      document.getElementById('co-commune').innerHTML = '<option value="">اختر البلدية</option>';
      updateCoTotal();
      saveCartCheckout();
      return;
    }
    populateCommunes(val.split('|')[0]);
    updateCoTotal();
    saveCartCheckout();
    if (coDelivery === 'pickup') loadDesks();
    await loadCheckoutShipping(val);
  };

  function populateCommunes(wilayaId) {
    const sel = document.getElementById('co-commune'); if (!sel) return;
    const communes = WILAYA_COMMUNES[String(wilayaId).padStart(2, '0')] || [];
    sel.innerHTML = '<option value="">اختر البلدية</option>' + communes.map(n => `<option value="${esc(n)}">${esc(n)}</option>`).join('');
  }

  async function validateCart() {
    const cart = read(); if (!cart.length) return;
    const slugs = [...new Set(cart.map(i => String(i.product_slug || '').trim()).filter(Boolean))];
    const status = {};
    await Promise.all(slugs.map(async (slug) => {
      try {
        const r = await fetch(SB_URL + '/products?select=slug,name,price,type,variants,images,collection&active=eq.true&slug=ilike.' + encodeURIComponent(slug) + '&limit=1', { headers: H });
        if (!r.ok) return;
        const data = await r.json();
        const alive = Array.isArray(data) && data.length > 0;
        status[slug.toLowerCase()] = alive ? 'alive' : 'dead';
        if (alive) {
          const product = data[0];
          catalog.set(slug.toLowerCase(), product);
        }
      } catch {}
    }));
    const current = read();
    const filtered = current.filter(i => status[String(i.product_slug || '').trim().toLowerCase()] !== 'dead');
    if (filtered.length !== current.length) write(filtered);
    refreshDrawerCart();
  }

  async function loadDesks() {
    if (!document.getElementById('co-desk')) return;
    if (!coDesks) { try { const r = await fetch('/api/noest-desks'); if (r.ok) coDesks = await r.json(); } catch {} }
    const sel = document.getElementById('co-desk'); if (!sel) return;
    const id = (document.getElementById('co-wilaya').value || '').split('|')[0];
    const entries = Object.entries(coDesks || {}).filter(([code]) => id && new RegExp('^' + id + '[A-Z]').test(code));
    sel.innerHTML = '<option value="">اختر النقطة</option>' + entries.map(([code, dk]) => '<option value="' + esc(code) + '">' + esc(dk.name || code) + '</option>').join('');
    const desired = window.__coDesk || '';
    sel.value = entries.some(([code]) => code === desired) ? desired : '';
    window.__coDesk = sel.value;
  }

  function coShipCost() { return coDelivery === 'home' ? Number(coShipping.home_delivery || 0) : Number(coShipping.stop_desk || 0); }
  function updateCoTotal() {
    const t = computeTotals(read());
    const ship = coShipCost();
    const s = document.getElementById('co-ship'), tot = document.getElementById('co-total');
    const hasWilaya = !!document.getElementById('co-wilaya')?.value;
    if (s) s.textContent = hasWilaya ? (ship ? money(ship) : 'التوصيل حسب الولاية') : 'التوصيل حسب الولاية';
    if (tot) tot.textContent = money(t.total + ship);
  }

  window.ARCOCart_submit = async function () {
    const cart = read(); if (!cart.length || submittingCart) return;
    const name = document.getElementById('co-name').value.trim();
    const phone = normalizePhone(document.getElementById('co-phone').value);
    const wilayaVal = document.getElementById('co-wilaya').value;
    const commune = (document.getElementById('co-commune') || {}).value || '';
    const desk = window.__coDesk || '';
    const fail = (id, message) => showFieldError('arco-drawer', 'co-error', id ? document.getElementById(id) : null, message);
    showFieldError('arco-drawer', 'co-error', null, '');
    if (!name) return fail('co-name', 'أدخل الاسم الكامل');
    if (!/^0[567]\d{8}$/.test(phone)) return fail('co-phone', 'أدخل رقم هاتف جزائري صحيح، مثل 0555123456');
    if (!wilayaVal) return fail('co-wilaya', 'اختر الولاية');
    if (!coShipCost()) return fail('co-wilaya', 'سعر التوصيل غير متوفر حالياً. أعد اختيار الولاية أو حاول بعد قليل.');
    if (coDelivery === 'home' && !commune.trim()) return fail('co-commune', 'اختر البلدية');
    if (coDelivery === 'pickup' && !desk) return fail('co-desk', 'اختر نقطة الاستلام');
    document.getElementById('co-phone').value = phone;
    saveCartCheckout();
    const [wid, wname] = wilayaVal.split('|');
    submittingCart = true;
    const btn = document.getElementById('co-submit'); btn.textContent = 'جاري الإرسال...'; btn.disabled = true;
    const t = computeTotals(cart);
    const value = t.total + coShipCost();
    const payload = {
      name, phone, wilaya: wname, wilaya_id: Number(wid),
      commune: coDelivery === 'home' ? commune.trim() : '',
      delivery_type: coDelivery, station_code: coDelivery === 'pickup' ? desk : null,
      event_source_url: location.href,
      attribution: window.ARCOAttribution?.getPayload?.(),
      cart_discount: t.totalDiscount,
      ...(coBundle ? { bundle: true } : {}),
      notes: coNote || undefined,
      items: cart.map(it => ({ product_slug: it.product_slug, variant_label: it.variant, selected_options: it.selected_options || null }))
    };
    try {
      if (window.ARCODraft?.pauseCartDraft) {
        const draft = await window.ARCODraft.pauseCartDraft();
        if (draft?.id && draft.phone === phone) payload.draft_order_id = draft.id;
      }
      const r = await fetch('/api/create-order', { method: 'POST', headers: { 'Content-Type': 'application/json' }, body: JSON.stringify(payload) });
      const result = await r.json().catch(() => ({}));
      if (!r.ok || !result.ok) throw new Error(result.error || 'failed');
      if (window.ARCOMeta) window.ARCOMeta.trackPurchase({ content_name: coLabel || 'Cart', value, currency: 'DZD', eventID: result.order_id, num_items: cart.length });
      if (window.ARCOTikTok) window.ARCOTikTok.trackPurchase({ content_name: coLabel || 'Cart', value, currency: 'DZD', eventID: result.order_id });
      localStorage.removeItem(KEY);
      clearCheckout();
      window.ARCODraft?.clearCartDraft?.();
      submittingCart = false;
      renderBadge(); notifyChange();
      closeDrawer();
      // Success screen — push to browse more
      const sx = document.getElementById('arco-success');
      let last = '';
      try { last = localStorage.getItem('arco_last_collection') || ''; } catch {}
      const browseHref = last ? `/c/${encodeURIComponent(last)}` : '/';
      sx.innerHTML = `<div class="arco-success-box">
        <div class="arco-success-icon">🎉</div>
        <h2>تم استلام الطلب!</h2>
        <p>شكراً ${esc(name)}!<br>طلبك رقم <strong>#${esc(result.order_id)}</strong> تم بنجاح.<br>سيتواصل معك فريق ARCO قريباً لتأكيد التفاصيل.</p>
        <div class="arco-success-upsell">
          <p>🛍️ تصفح باقي اللوحات وأضف أكثر لمجموعتك!</p>
          <a class="arco-success-browse-btn" href="${browseHref}">تصفح المجموعات</a>
          <br>
          <a class="arco-success-home-btn" href="/">العودة للرئيسية</a>
        </div>
      </div>`;
      sx.classList.add('show');
    } catch (e) {
      submittingCart = false;
      window.ARCODraft?.resumeCartDraft?.();
      btn.textContent = 'تأكيد الطلب (الدفع عند الاستلام)'; btn.disabled = false;
      fail(null, arabicError(e));
    }
  };

  if (document.readyState === 'loading') document.addEventListener('DOMContentLoaded', ensureUI);
  else ensureUI();
})();
