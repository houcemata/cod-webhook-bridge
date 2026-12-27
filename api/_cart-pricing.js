export function isPosterItem(item) {
  const type = String(item?.product_type || item?.type || "").trim().toLowerCase();
  const price = Number(item?.price || 0);
  return type === "poster" || (type !== "set" && price > 0 && price < 2900);
}

export function orderValueDiscount(subtotal) {
  if (subtotal >= 13000) return 3000;
  if (subtotal >= 9500) return 2000;
  if (subtotal >= 6000) return 1000;
  if (subtotal >= 4000) return 500;
  return 0;
}
