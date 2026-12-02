import { db, unwrap } from '../../lib/db';
import { date } from '../../lib/format';
import { useLiveQuery } from '../../lib/useLiveQuery';
import type { PromiseLine } from '../../lib/types';

/** How an estimated available date was reached (_available_date_info, 027). */
export interface DateInfo {
  date: string;
  kind: 'on_order' | 'supplier_lead' | 'printing' | 'make';
  po_no?: string;
  lead_days?: number;
  supplier?: string | null;
  print_days?: number;
  wait_days?: number;
  part?: string | null;
  part_info?: DateInfo | null;
  planned_due?: string | null;
}

/** What a customer may see: days only, no part or supplier names. */
export interface CustomerDate {
  item_id: string;
  available_date: string | null;
  wait_days: number | null;
  print_days: number | null;
  printing_now: boolean;
}

export const days = (n: number | null | undefined) => `${n ?? 0} day${n === 1 ? '' : 's'}`;

function partSource(i: DateInfo | null | undefined): string {
  if (!i) return '';
  if (i.kind === 'on_order') return `on ${i.po_no}, expected ${date(i.date)}`;
  if (i.kind === 'supplier_lead') return `not on order; ${i.supplier ?? 'supplier'} lead time ${days(i.lead_days)}`;
  return `ready about ${date(i.date)}`;
}

/** Staff wording, e.g. "LED tealight: not on order; Amazon Business lead time 3 days + production 2 days". */
export function staffBreakdown(i: DateInfo | null | undefined): string {
  if (!i) return '';
  if (i.kind === 'on_order') return `${i.po_no} expected ${date(i.date)}`;
  if (i.kind === 'supplier_lead') return `Not on order: ${i.supplier ?? 'supplier'} lead time ${days(i.lead_days)}`;
  if (i.kind === 'printing') return 'Printing now';
  const parts = i.part ? `Waiting on ${i.part} (${partSource(i.part_info)}): ${days(i.wait_days)}` : 'Parts on hand';
  const planned = i.planned_due && i.planned_due === i.date ? ` · scheduled: production order due ${date(i.planned_due)}` : '';
  return `${parts} + production ${days(i.print_days)}${planned}`;
}

/** Customer wording, e.g. "Waiting on parts: 3 days + Printing: 2 days". */
export function customerBreakdown(d: CustomerDate | undefined): string {
  if (!d) return '';
  if (d.printing_now) return 'Printing now';
  return `${(d.wait_days ?? 0) > 0 ? `Waiting on parts: ${days(d.wait_days)} + ` : ''}Printing: ${days(d.print_days)}`;
}

/** Staff: breakdowns for the given items, live. Empty on a database without 027. */
export function useDateBreakdown(itemIds: string[]) {
  const ids = [...new Set(itemIds)].sort();
  const key = ids.join(',');
  const { data } = useLiveQuery(
    async () => {
      if (ids.length === 0) return new Map<string, DateInfo>();
      try {
        const rows = unwrap<{ item_id: string; info: DateInfo }[]>(await db().rpc('available_date_breakdown', { p_items: ids }));
        return new Map(rows.map((r) => [r.item_id, r.info]));
      } catch {
        return new Map<string, DateInfo>();
      }
    },
    ['inventory_txn', 'purchase_orders', 'production_orders', 'items'],
    [key],
  );
  return data ?? new Map<string, DateInfo>();
}

/** Customers: day counts for the given items. Empty on a database without 027. */
export async function loadCustomerDates(itemIds: string[]): Promise<Map<string, CustomerDate>> {
  const ids = [...new Set(itemIds)];
  if (ids.length === 0) return new Map();
  try {
    const rows = unwrap<CustomerDate[]>(await db().rpc('portal_available_dates', { p_items: ids }));
    return new Map(rows.map((r) => [r.item_id, r]));
  } catch {
    return new Map();
  }
}

/** lead_time_for_qty (034): when an order quantity can be ready, part by part. */
export interface LeadTimePart {
  name: string;
  uom: 'ea' | 'g';
  need: number;
  have: number;
  short: number;
  date: string;
  info: DateInfo | null;
}
export interface LeadTime {
  date: string;
  kind: 'in_stock' | 'make' | 'on_order' | 'supplier_lead' | 'printing';
  qty?: number;
  on_hand?: number;
  make_units?: number;
  plates?: number;
  printers?: number;
  print_days?: number;
  wait_days?: number;
  /** Days of printing already planned or running ahead of this (036). */
  queue_days?: number;
  parts?: LeadTimePart[];
  po_no?: string;
  lead_days?: number;
  supplier?: string | null;
}

/**
 * Staff: total lead time for each (item, quantity), live. makeAll = true for a
 * production order (make every unit); false for a sales order (finished stock first).
 * Empty on a database without 034.
 */
export function useLeadTimes(lines: { itemId: string; qty: number }[], makeAll: boolean) {
  const clean = lines.filter((l) => l.itemId && l.qty > 0);
  const key = clean.map((l) => `${l.itemId}:${l.qty}`).join(',');
  const { data, error } = useLiveQuery(
    async () => {
      const out = new Map<string, LeadTime>();
      await Promise.all(
        clean.map(async (l) => {
          const r = await db().rpc('lead_time_for_qty', { p_item: l.itemId, p_qty: l.qty, p_make_all: makeAll });
          if (!r.error && r.data) out.set(`${l.itemId}:${l.qty}`, r.data as LeadTime);
        }),
      );
      return out;
    },
    ['inventory_txn', 'purchase_orders', 'production_orders', 'items'],
    [key, makeAll],
  );
  return { times: data ?? new Map<string, LeadTime>(), error };
}

function partLine(p: LeadTimePart): string {
  const fmt = (n: number) => (p.uom === 'g' ? `${Math.round(n).toLocaleString()} g` : Math.round(n * 100) / 100);
  const when =
    p.info?.kind === 'on_order'
      ? `on ${p.info.po_no}, expected ${date(p.date)}`
      : p.info?.kind === 'supplier_lead'
        ? `not on order: ${p.info.supplier ?? 'supplier'} lead time ${days(p.info.lead_days)} (order today → ${date(p.date)})`
        : `ready about ${date(p.date)}`;
  return `${p.name}: need ${fmt(p.need)}, have ${fmt(p.have)} — ${when}`;
}

/** "When can we have it?" panel for new sales and production orders (staff). */
export function LeadTimePanel({
  lines,
  makeAll = false,
  title = 'When can we have it?',
}: {
  lines: { itemId: string; name: string; qty: number }[];
  makeAll?: boolean;
  title?: string;
}) {
  const { times } = useLeadTimes(lines.map((l) => ({ itemId: l.itemId, qty: l.qty })), makeAll);
  const shown = lines.filter((l) => l.itemId && l.qty > 0);
  if (shown.length === 0) return null;
  const latest = [...times.values()].map((t) => t.date).sort().pop();
  return (
    <div className="card lead-time">
      <div className="lead-time-head">
        <strong>{title}</strong>
        {latest && shown.length > 1 && <span className="muted small">Whole order: {date(latest)}</span>}
      </div>
      <ul>
        {shown.map((l) => {
          const t = times.get(`${l.itemId}:${l.qty}`);
          return (
            <li key={`${l.itemId}:${l.qty}`}>
              <div>
                <strong>{l.name}</strong> × {l.qty}:{' '}
                {!t ? (
                  <span className="muted">working it out…</span>
                ) : t.kind === 'in_stock' ? (
                  <span className="good">in stock now</span>
                ) : (
                  <strong>{date(t.date)}</strong>
                )}
              </div>
              {t && t.kind === 'make' && (
                <div className="muted small">
                  {(t.parts ?? []).length === 0 ? 'Parts on hand' : `Waiting on parts ${days(t.wait_days)}`}
                  {(t.queue_days ?? 0) > 0 && `, printer queue ${days(t.queue_days)} (the longer one counts)`} + printing {days(t.print_days)}
                  {' '}({t.plates} plate{t.plates === 1 ? '' : 's'} on {t.printers} printer{t.printers === 1 ? '' : 's'}
                  {!makeAll && Number(t.on_hand) > 0 ? `; ${t.on_hand} already in stock` : ''})
                  {(t.parts ?? []).map((p) => (
                    <div key={p.name} className="bad">{partLine(p)}</div>
                  ))}
                </div>
              )}
              {t && (t.kind === 'on_order' || t.kind === 'supplier_lead') && (
                <div className="muted small">
                  {t.kind === 'on_order' ? `On ${t.po_no}` : `Not on order: ${t.supplier ?? 'supplier'} lead time ${days(t.lead_days)}`}
                </div>
              )}
            </li>
          );
        })}
      </ul>
    </div>
  );
}

/**
 * How a promised date (036) is made up, in words a customer may see, e.g.
 * "480 to print (480 plates on 4 printers): printers busy with earlier orders 2 days + printing 6 days".
 */
export function promiseBreakdown(p: PromiseLine | undefined): string {
  if (!p) return '';
  if (p.in_stock) return 'on the shelf';
  if (p.plates == null) return `restocking: ${days(p.print_days)}`;
  const wait = p.wait_days ?? 0;
  const queue = p.queue_days ?? 0;
  const start =
    wait <= 0 && queue <= 0
      ? ''
      : wait >= queue
        ? `waiting on parts ${days(wait)} + `
        : `printers busy with earlier orders ${days(queue)} + `;
  const made = Number(p.make_units ?? p.qty);
  return `${made} to print (${p.plates} plate${p.plates === 1 ? '' : 's'} on ${p.printers} printer${p.printers === 1 ? '' : 's'}): ${start}printing ${days(p.print_days)}`;
}
