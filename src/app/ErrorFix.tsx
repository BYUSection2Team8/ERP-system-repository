import type { ReactNode } from 'react';
import { Link } from 'react-router-dom';
import { db, unwrap } from '../lib/db';
import { useLiveQuery } from '../lib/useLiveQuery';
import { useAuth } from '../features/auth/AuthProvider';

// "Fix it" links under staff error messages: the database says what is wrong,
// this points to the screen that fixes it. Customers never see these.

const NOT_ENOUGH = /Not enough (.+?) at (.+?): on hand (-?[\d.]+), needed ([\d.]+)/;
const SPOOL = /No spool with barcode|is not loaded in a printer|^SP-[0-9]+ is empty/;

interface FixItem {
  id: string;
  name: string;
  item_type: 'finished' | 'purchased';
}

async function loadFix(name: string) {
  const c = db();
  const items = await c.from('items').select('id, name, item_type').eq('name', name).limit(1).then(unwrap<FixItem[]>);
  const item = items[0] ?? null;
  let supplierId: string | null = null;
  if (item && item.item_type === 'purchased') {
    const s = await c.from('item_suppliers').select('supplier_id, is_preferred').eq('item_id', item.id)
      .order('is_preferred', { ascending: false }).limit(1).then(unwrap<{ supplier_id: string }[]>);
    supplierId = s[0]?.supplier_id ?? null;
  }
  return { item, supplierId };
}

function NotEnoughLinks({ name, short }: { name: string; short: number }) {
  const { data } = useLiveQuery(() => loadFix(name), ['items', 'item_suppliers'], [name]);
  const item = data?.item;
  const qty = Math.max(1, Math.ceil(short));
  return (
    <span className="fix-links">
      <span className="fix-label">Fix it:</span>
      {item?.item_type === 'purchased' && (
        <Link to={`/purchasing/new?item=${item.id}&qty=${qty}${data?.supplierId ? `&supplier=${data.supplierId}` : ''}`}>
          Order {qty} more {name}
        </Link>
      )}
      {item && item.item_type !== 'purchased' && (
        <Link to={`/production/new?item=${item.id}&qty=${qty}`}>Plan a production order for {qty}</Link>
      )}
      {item && <Link to={`/inventory/transfer?item=${item.id}`}>Move stock from another location</Link>}
      <Link to={`/mrp?q=${encodeURIComponent(name)}`}>See it in MRP</Link>
      {item && <Link to={`/inventory/item/${item.id}`}>Item page</Link>}
    </span>
  );
}

/** Links that fix a known error, or nothing. Accepts any notice content; only plain text is read. */
export function FixLinks({ text }: { text: ReactNode }) {
  const { role } = useAuth();
  if (role !== 'staff' || typeof text !== 'string') return null;
  const m = NOT_ENOUGH.exec(text);
  if (m) return <NotEnoughLinks name={m[1]} short={Number(m[4]) - Number(m[3])} />;
  if (SPOOL.test(text)) {
    return (
      <span className="fix-links">
        <span className="fix-label">Fix it:</span>
        <Link to="/production/spools">Filament spools</Link>
      </span>
    );
  }
  return null;
}
