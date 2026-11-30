import { useState } from 'react';

// Product photos live in public/products/<slug>.jpg (one per product family, shared
// by every color). Items are matched by family name first, then by SKU prefix, so a
// renamed family still finds its photo. Anything without a photo (filament, parts,
// custom quotes, new designs) gets a colored initials tile instead.
const byFamily: Record<string, string> = {
  'dragon': 'dragon',
  'fidget spinner': 'fidget-spinner',
  'christmas ornament': 'christmas-ornament',
  'temple led tealight': 'temple-led-tealight',
  'army soldiers (lot of 10)': 'army-soldiers',
  'byu logo': 'byu-logo',
  'magnet alphabet set': 'magnet-alphabet-set',
  'keychain': 'keychain',
  'airplane': 'airplane',
};

const bySkuPrefix: Record<string, string> = {
  DRG: 'dragon',
  SPN: 'fidget-spinner',
  ORN: 'christmas-ornament',
  TMP: 'temple-led-tealight',
  ARM: 'army-soldiers',
  BYU: 'byu-logo',
  MAG: 'magnet-alphabet-set',
  KEY: 'keychain',
  AIR: 'airplane',
};

export interface PhotoSubject {
  name: string;
  product_family?: string | null;
  sku?: string | null;
}

export function productPhotoUrl(p: PhotoSubject): string | null {
  const slug =
    (p.product_family && byFamily[p.product_family.trim().toLowerCase()]) ||
    (p.sku && bySkuPrefix[p.sku.split('-')[0].toUpperCase()]) ||
    null;
  return slug ? `${import.meta.env.BASE_URL}products/${slug}.jpg` : null;
}

const tileColors = ['#2ec4b6', '#1e3a66', '#e0a100', '#7c5cbf', '#d9534f', '#17714f'];

function initials(text: string): string {
  const words = text.replace(/[^A-Za-z0-9 ]/g, ' ').split(/\s+/).filter(Boolean);
  return (words.length > 1 ? words[0][0] + words[1][0] : (words[0] ?? '?').slice(0, 2)).toUpperCase();
}

/** Square product photo, or an initials tile when there is no photo. */
export function ProductPhoto({ item, size = 40, className = '' }: { item: PhotoSubject; size?: number; className?: string }) {
  const [failed, setFailed] = useState(false);
  const url = productPhotoUrl(item);
  const label = item.product_family ?? item.name;
  const style = { width: size, height: size };
  if (url && !failed) {
    return <img className={`product-photo ${className}`} style={style} src={url} alt={label} loading="lazy" onError={() => setFailed(true)} />;
  }
  const hash = [...label].reduce((h, ch) => (h * 31 + ch.charCodeAt(0)) >>> 0, 7);
  return (
    <span
      className={`product-photo placeholder ${className}`}
      style={{ ...style, background: tileColors[hash % tileColors.length], fontSize: Math.max(11, size * 0.36) }}
      aria-hidden="true"
    >
      {initials(label)}
    </span>
  );
}
