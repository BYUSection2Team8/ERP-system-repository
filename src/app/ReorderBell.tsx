import { useEffect, useRef, useState } from 'react';
import { Link, useLocation } from 'react-router-dom';
import { db, rpc, unwrap } from '../lib/db';
import { date, qty } from '../lib/format';
import { useLiveQuery } from '../lib/useLiveQuery';
import { reorderTables, type ReorderRow } from '../features/purchasing/reorderShared';
import { localToday } from '../features/production/productionShared';

interface DraftLine {
  item_id: string;
  po: { id: string; po_no: string; status: string };
}

interface BellData {
  rows: ReorderRow[];
  draftFor: Map<string, DraftLine['po']>;
  auto: boolean;
}

async function load(): Promise<BellData> {
  const c = db();
  const [rows, drafts, auto] = await Promise.all([
    c.from('v_reorder_plan').select('*').eq('below_reorder_point', true).order('name').then(unwrap<ReorderRow[]>),
    c.from('purchase_order_lines').select('item_id, po:purchase_orders!inner(id, po_no, status)').eq('po.status', 'draft')
      .then((r) => unwrap(r) as unknown as DraftLine[]),
    c.from('settings').select('value').eq('key', 'auto_reorder').maybeSingle().then((r) => unwrap<{ value: string } | null>(r)?.value === 'true'),
  ]);
  const draftFor = new Map(drafts.map((d) => [d.item_id, d.po]));
  // Auto-reorder (028): items at their reorder point without a draft get one, for a person to approve.
  if (auto && rows.some((r) => r.replenish_by === 'purchase' && r.supplier_id && !draftFor.has(r.item_id))) {
    try {
      if ((await rpc<number>('auto_reorder', {})) > 0) return load();
    } catch {
      // Older database without 028, or nothing to draft: just show the list.
    }
  }
  return { rows, draftFor, auto };
}

/**
 * What is needed now: enough to cover orders due soon and get back above the
 * reorder point (one day of usage on top), in whole purchase units. The full
 * economic batch (EOQ) is shown only as a hint.
 */
function needNow(r: ReorderRow): { units: number; qty: number } {
  const pack = Number(r.pack) || 1;
  const short = Number(r.reorder_point) - Number(r.position) + Number(r.avg_daily);
  const units = Math.max(1, Math.ceil(short / pack));
  return { units, qty: units * pack };
}

/** Stock will not last until a new order could arrive. */
function runsOutFirst(r: ReorderRow): boolean {
  return Number(r.position) <= 0 || (r.days_of_supply !== null && Number(r.days_of_supply) < Number(r.lead_days));
}

/**
 * Top-bar bell: every item at or below its reorder point (v_reorder_plan), with
 * how much to order and by when. An item leaves the list once open purchase or
 * production orders lift it back above its reorder point.
 */
export function ReorderBell() {
  const { data, error } = useLiveQuery(load, reorderTables);
  const [open, setOpen] = useState(false);
  const box = useRef<HTMLDivElement>(null);
  const { pathname } = useLocation();

  useEffect(() => setOpen(false), [pathname]);

  useEffect(() => {
    if (!open) return;
    const close = (e: MouseEvent) => !box.current?.contains(e.target as Node) && setOpen(false);
    const esc = (e: KeyboardEvent) => e.key === 'Escape' && setOpen(false);
    document.addEventListener('mousedown', close);
    document.addEventListener('keydown', esc);
    return () => {
      document.removeEventListener('mousedown', close);
      document.removeEventListener('keydown', esc);
    };
  }, [open]);

  // Only what has to be ordered or printed today (order-by date today or earlier).
  const today = localToday();
  const rows = [...(data?.rows ?? [])]
    .filter((r) => r.order_by_date !== null && r.order_by_date <= today)
    .sort((a, b) => Number(runsOutFirst(b)) - Number(runsOutFirst(a)));
  const count = rows.length;
  const label = error ? 'Reorder alerts could not load' : `${count} item${count === 1 ? '' : 's'} to order or print today`;

  return (
    <div className="bell" ref={box}>
      <button type="button" className="bell-button" onClick={() => setOpen(!open)} aria-expanded={open} aria-label={label} title={label}>
        <svg viewBox="0 0 24 24" width="20" height="20" fill="none" stroke="currentColor" strokeWidth="2" strokeLinecap="round" strokeLinejoin="round" aria-hidden="true">
          <path d="M18 8a6 6 0 0 0-12 0c0 7-3 9-3 9h18s-3-2-3-9" />
          <path d="M13.7 21a2 2 0 0 1-3.4 0" />
        </svg>
        {count > 0 && <span className="bell-count">{count}</span>}
      </button>
      {open && (
        <div className="bell-panel">
          <div className="bell-head">
            <strong>Order or print today{data?.auto && <span className="muted small"> · auto-reorder on</span>}</strong>
            <Link to="/purchasing/reorder" onClick={() => setOpen(false)}>Reorder planning</Link>
          </div>
          {error && <div className="notice error">{error}</div>}
          {!error && data === null && <p className="muted">Loading…</p>}
          {!error && data !== null && count === 0 && <p className="muted">Nothing has to be ordered or printed today.</p>}
          <ul>
            {rows.map((r) => (
              <li key={r.item_id} className={runsOutFirst(r) ? 'urgent' : ''}>
                <Link to="/purchasing/reorder" onClick={() => setOpen(false)}>
                  <strong>{r.name}</strong>
                  <span>
                    {r.replenish_by === 'purchase'
                      ? `Order ${qty(needNow(r).units)} ${r.purchase_uom} from ${r.supplier_name ?? 'no supplier yet'}`
                      : `Print ${qty(needNow(r).qty)} now`}
                    {r.order_by_date && r.order_by_date < today ? ` · was due ${date(r.order_by_date)}` : ' · today'}
                  </span>
                  {r.eoq_units !== null && Number(r.eoq_units) > needNow(r).units && (
                    <span className="muted small">
                      Economic batch: {qty(Number(r.eoq_units) * (r.replenish_by === 'purchase' ? 1 : Number(r.pack) || 1))}
                      {r.replenish_by === 'purchase' ? ` ${r.purchase_uom}` : ''} (see Reorder planning)
                    </span>
                  )}
                  {runsOutFirst(r) && <span className="bad small">Will run out before it can be replaced</span>}
                </Link>
                {data?.draftFor.get(r.item_id) && (
                  <Link className="bell-draft" to={`/purchasing/${data.draftFor.get(r.item_id)!.id}`} onClick={() => setOpen(false)}>
                    Draft {data.draftFor.get(r.item_id)!.po_no} waiting for approval
                  </Link>
                )}
              </li>
            ))}
          </ul>
        </div>
      )}
    </div>
  );
}
