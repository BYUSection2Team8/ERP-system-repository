import { db, unwrap } from '../../lib/db';
import { date } from '../../lib/format';
import { useLiveQuery } from '../../lib/useLiveQuery';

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
