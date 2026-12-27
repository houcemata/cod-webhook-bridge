export function normalizePhone(phone) {
  let value = String(phone || "")
    .replace(/[٠-٩]/g, (digit) => String(digit.charCodeAt(0) - 0x0660))
    .replace(/[۰-۹]/g, (digit) => String(digit.charCodeAt(0) - 0x06f0))
    .replace(/[\s\-‐-―().\u200e\u200f\u061c]/g, "");
  if (value.startsWith("+213")) value = "0" + value.slice(4);
  else if (value.startsWith("00213")) value = "0" + value.slice(5);
  return value;
}
