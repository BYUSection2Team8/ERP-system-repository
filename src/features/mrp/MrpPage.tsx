import { useState, type ReactNode } from 'react';
import { FixLinks } from '../../app/ErrorFix';
import { Link, useSearchParams } from 'react-router-dom';
import { ErrorNotice, Loading, PageHeader, Stat } from '../../app/ui';
import { db, errorMessage, rpc, unwrap } from '../../lib/db';
import { date, money, qty } from '../../lib/format';
import type { Item, MrpComponentRow, MrpParentRow, Supplier } from '../../lib/types';
import { useLiveQuery } from '../../lib/useLiveQuery';
import { localToday } from '../production/productionShared';

type Mode = 'week' | 'day';
/** Same 4-week horizon either way: 4 weekly periods or 28 daily ones. */
const PERIODS: Record<Mode, number> = { week: 4, day: 28 };

type Bucketed<T> = Omit<T, 'week_no' | 'week_start'> & { period_no: number; period_start: string };
type ParentRow = MrpParentRow & { order_demand: number; forecast_demand: number };

/** mrp_parent_buckets / mrp_component_buckets (028), shaped like the weekly rows the page always used. */
async function load(mode: Mode, forecast: boolean) {
  const c = db();
  const args = { p_periods: PERIODS[mode], p_period_days: mode === 'week' ? 7 : 1, p_forecast: forecast };
  const toWeek = <T,>(r: Bucketed<T>) => ({ ...r, week_no: r.period_no, week_start: r.period_start }) as unknown as T;
  const [parents, comps, items, suppliers, boms] = await Promise.all([
    c.rpc('mrp_parent_buckets', args).then((r) => unwrap<Bucketed<ParentRow>[]>(r).map((x) => toWeek<ParentRow>(x))),
    c.rpc('mrp_component_buckets', args).then((r) => unwrap<Bucketed<MrpComponentRow>[]>(r).map((x) => toWeek<MrpComponentRow>(x))),
    c.from('items').select('*').then(unwrap<Item[]>),
    c.from('suppliers').select('*').then(unwrap<Supplier[]>),
    c.from('boms').select('parent_item_id, component_item_id').then(unwrap<{ parent_item_id: string; component_item_id: string }[]>),
  ]);
  return {
    parents: group(parents),
    comps: group(comps),
    items: new Map(items.map((i) => [i.id, i])),
    suppliers: new Map(suppliers.map((s) => [s.id, s])),
    boms,
  };
}

function group<T extends { item_id: string; week_no: number }>(rows: T[]): Map<string, T[]> {
  const m = new Map<string, T[]>();
  for (const r of rows) m.set(r.item_id, [...(m.get(r.item_id) ?? []), r]);
  for (const v of m.values()) v.sort((a, b) => a.week_no - b.week_no);
  return m;
}

function periodLabel(isoDate: string, i: number, mode: Mode): string {
  const d = date(isoDate).replace(/, \d{4}$/, '');
  if (mode === 'day') {
    const wd = new Date(`${isoDate}T12:00:00`).toLocaleDateString('en-US', { weekday: 'short' });
    return i === 0 ? `Today · ${d}` : `${wd} ${d}`;
  }
  return `${i === 0 ? 'This week' : `Week ${i + 1}`} · ${d}`;
}

export function MrpPage() {
  const [mode, setMode] = useState<Mode>('week');
  const [forecast, setForecast] = useState(false);
  const [urlParams] = useSearchParams();
  const [search, setSearch] = useState(urlParams.get('q') ?? '');
  const [family, setFamily] = useState('');
  const [actionOnly, setActionOnly] = useState(false);
  const { data, error, loading } = useLiveQuery(() => load(mode, forecast), [
    'sales_orders',
    'sales_order_lines',
    'production_orders',
    'purchase_orders',
    'purchase_order_lines',
    'inventory_txn',
  ], [mode, forecast]);
  const weekLabel = (iso: string, i: number) => periodLabel(iso, i, mode);
  const horizon = mode === 'week' ? 'the next 4 weeks' : 'the next 28 days';
  const [busy, setBusy] = useState<string | null>(null);
  const [result, setResult] = useState<{ ok: boolean; text: ReactNode } | null>(null);
  const today = localToday();

  if (loading) return <Loading what="material requirements" />;
  if (error) return <ErrorNotice message={error} />;
  if (!data) return null;

  const weeks = [...data.parents.values(), ...data.comps.values()][0]?.map((r) => r.week_start) ?? [];
  const parentIds = [...data.parents.keys()].sort((a, b) => (data.items.get(a)?.name ?? '').localeCompare(data.items.get(b)?.name ?? ''));
  const compIds = [...data.comps.keys()].sort((a, b) => (data.items.get(a)?.name ?? '').localeCompare(data.items.get(b)?.name ?? ''));

  // Filters: product family, name search, and "only items that need action".
  const familyOf = (id: string) => data.items.get(id)?.product_family ?? data.items.get(id)?.name ?? '';
  const families = [...new Set(parentIds.map(familyOf))].sort();
  const term = search.trim().toLowerCase();
  const words = term.split(/\s+/).filter(Boolean);
  const nameMatch = (id: string) => {
    const text = `${data.items.get(id)?.name ?? ''} ${data.items.get(id)?.sku ?? ''}`.toLowerCase();
    return words.every((w) => text.includes(w));
  };
  const shownParents = parentIds.filter(
    (pid) =>
      (!family || familyOf(pid) === family) &&
      nameMatch(pid) &&
      (!actionOnly || data.parents.get(pid)!.some((r) => r.planned_plates > 0)),
  );
  // With a product chosen or searched for, show the parts its bill of materials uses
  // (a search can also name a part directly, e.g. "bearing" or "PLA").
  const scoped = family !== '' || term !== '';
  const matchedProducts = parentIds.filter((pid) => (!family || familyOf(pid) === family) && nameMatch(pid));
  const partsOfShown = new Set(
    data.boms.filter((b) => matchedProducts.includes(b.parent_item_id)).map((b) => b.component_item_id),
  );
  const shownComps = compIds.filter(
    (cid) =>
      (!scoped || partsOfShown.has(cid) || (!family && term !== '' && nameMatch(cid))) &&
      (!actionOnly || data.comps.get(cid)!.some((r) => Number(r.planned_order_units) > 0)),
  );
  const filtered = family !== '' || term !== '' || actionOnly;

  // Suggested purchase orders: every planned order, grouped by preferred supplier.
  const bySupplier = new Map<string, MrpComponentRow[]>();
  for (const rows of data.comps.values())
    for (const r of rows)
      if (Number(r.planned_order_units) > 0 && r.supplier_id) bySupplier.set(r.supplier_id, [...(bySupplier.get(r.supplier_id) ?? []), r]);
  const plannedMos = [...data.parents.values()].flat().filter((r) => r.planned_plates > 0);
  const lateOrders = [...bySupplier.values()].flat().filter((r) => r.order_by_date && r.order_by_date < today).length;

  async function createPo(supplierId: string) {
    const rows = bySupplier.get(supplierId) ?? [];
    setBusy(supplierId);
    setResult(null);
    try {
      const id = await rpc<string>('create_purchase_order', {
        p: {
          supplier_id: supplierId,
          source: 'mrp',
          notes: 'Created from MRP',
          lines: rows.map((r) => ({ item_id: r.item_id, qty: Number(r.planned_order_units), need_date: r.need_date })),
        },
      });
      setResult({ ok: true, text: <>Purchase order sent to {data!.suppliers.get(supplierId)?.name}. <Link to={`/purchasing/${id}`}>Open it</Link>. MRP now counts it as a scheduled receipt.</> });
    } catch (e) {
      setResult({ ok: false, text: errorMessage(e) });
    } finally {
      setBusy(null);
    }
  }

  async function createMo(r: MrpParentRow) {
    const key = `${r.item_id}|${r.week_no}`;
    setBusy(key);
    setResult(null);
    try {
      const id = await rpc<string>('create_production_order', {
        p_item: r.item_id,
        p_qty: Number(r.planned_qty),
        p_due_date: r.need_date,
        p_notes: 'Planned by MRP',
      });
      setResult({ ok: true, text: <>Production order planned. <Link to={`/production/${id}`}>Open it</Link>. Its components stay on the requirements list until it is issued.</> });
    } catch (e) {
      setResult({ ok: false, text: errorMessage(e) });
    } finally {
      setBusy(null);
    }
  }

  return (
    <div>
      <PageHeader
        title="Material requirements planning"
        subtitle={`Open sales orders${forecast ? ' (or the sales forecast, if larger)' : ''} × bill of material, netted against stock, open production orders and open purchase orders, over ${horizon}.`}
        actions={
          <>
            <Link className="btn" to="/production">Production orders</Link>
            <Link className="btn" to="/purchasing">Purchase orders</Link>
          </>
        }
      />

      <div className="stats">
        <Stat label="Products with open demand" value={parentIds.length} hint="Items we make, on placed sales orders" />
        <Stat label="Production to plan" value={plannedMos.length} hint={plannedMos.length ? 'Weeks needing a new production order' : 'Demand is covered'} tone={plannedMos.length ? 'warn' : undefined} />
        <Stat label="Components to order" value={[...bySupplier.values()].flat().length} hint={`${bySupplier.size} supplier${bySupplier.size === 1 ? '' : 's'}`} tone={bySupplier.size ? 'warn' : undefined} />
        <Stat label="Order-by date already passed" value={lateOrders} tone={lateOrders ? 'bad' : undefined} hint={lateOrders ? 'Order today and expedite' : 'Nothing late'} />
      </div>

      <div className="toolbar spaced">
        <div className="tabs" role="group" aria-label="Period">
          <button className={mode === 'week' ? 'active' : ''} onClick={() => setMode('week')}>Weekly</button>
          <button className={mode === 'day' ? 'active' : ''} onClick={() => setMode('day')}>Daily</button>
        </div>
        <label className="check" title="Off: confirmed sales orders only (the textbook MRP input). On: each period uses the larger of the confirmed orders and the forecast (average daily sales over the demand history setting × days in the period).">
          <input type="checkbox" checked={forecast} onChange={(e) => setForecast(e.target.checked)} /> Include sales forecast
        </label>
      </div>

      <div className="toolbar mrp-filters">
        <select value={family} onChange={(e) => setFamily(e.target.value)} aria-label="Product">
          <option value="">All products</option>
          {families.map((f) => <option key={f} value={f}>{f}</option>)}
        </select>
        <input
          className="grow"
          value={search}
          onChange={(e) => setSearch(e.target.value)}
          placeholder="Search a product, color, part or SKU (e.g. Dragon Red, PLA, bearing)"
          aria-label="Search MRP"
        />
        <label className="check">
          <input type="checkbox" checked={actionOnly} onChange={(e) => setActionOnly(e.target.checked)} /> Only items that need action
        </label>
        {filtered && (
          <button className="btn small" onClick={() => { setFamily(''); setSearch(''); setActionOnly(false); }}>
            Clear filters
          </button>
        )}
        <span className="muted small">
          Showing {shownParents.length} of {parentIds.length} products · {shownComps.length} of {compIds.length} parts
        </span>
      </div>

      <div className="card muted small">
        <strong>How MRP works here.</strong> (1) Gross demand = open quantity on placed sales orders, in the {mode === 'week' ? 'week' : 'day'} it is needed (overdue goes in the first {mode === 'week' ? 'week' : 'day'})
        {forecast && <>, or the forecast for that {mode === 'week' ? 'week' : 'day'} when it is larger (average daily sales × days; the first week counts from today)</>}.
        (2) Net = demand − finished stock − open production orders; planned production is rounded up to whole plates, started by need date − production lead time.
        (3) Each planned plate × its bill of material, plus components of planned (not yet issued) production orders = gross component requirements.
        (4) Net component requirement = requirements − on hand − open purchase orders arriving by that week; the planned order is rounded up to whole purchase units
        (spools of 985 g, each) and must be ordered by the need date − supplier lead time.
      </div>

      {result && <div className={`notice ${result.ok ? 'ok' : 'error'} spaced`}>{result.text}<FixLinks text={result.text} /></div>}

      <h2>Suggested purchase orders</h2>
      {bySupplier.size === 0 ? (
        <p className="muted">Nothing to order: on-hand stock and open purchase orders cover every component requirement in {horizon}.</p>
      ) : (
        <div className="supplier-cards">
          {[...bySupplier.entries()].map(([sid, rows]) => {
            const sup = data.suppliers.get(sid);
            const total = rows.reduce((s, r) => s + Number(r.planned_order_units) * Number(r.unit_cost ?? 0), 0);
            return (
              <div className="card" key={sid}>
                <div className="page-header" style={{ marginBottom: '0.5rem' }}>
                  <div>
                    <strong>{sup?.name ?? 'Supplier'}</strong>
                    <div className="muted small">Lead time {sup?.quoted_lead_days ?? '?'} days · {sup?.payment_terms}</div>
                  </div>
                  <button className="btn primary" disabled={busy !== null} onClick={() => createPo(sid)}>
                    {busy === sid ? 'Sending…' : 'Create & send PO'}
                  </button>
                </div>
                <table className="table">
                  <thead>
                    <tr>
                      <th>Component</th>
                      <th className="num">Order</th>
                      <th>Need by</th>
                      <th>Order by</th>
                      <th className="num">Est. cost</th>
                    </tr>
                  </thead>
                  <tbody>
                    {rows.map((r) => {
                      const late = r.order_by_date !== null && r.order_by_date < today;
                      return (
                        <tr key={`${r.item_id}-${r.week_no}`}>
                          <td>{data.items.get(r.item_id)?.name}</td>
                          <td className="num">{qty(r.planned_order_units)} {r.purchase_uom}{Number(r.stock_per_purchase_unit) !== 1 && <div className="muted small">{qty(r.planned_order_qty, 'g')}</div>}</td>
                          <td>{date(r.need_date)}</td>
                          <td className={late ? 'bad strong' : ''}>{date(r.order_by_date)}{late && <div className="small">late: order now</div>}</td>
                          <td className="num">{money(Number(r.planned_order_units) * Number(r.unit_cost ?? 0))}</td>
                        </tr>
                      );
                    })}
                  </tbody>
                  <tfoot>
                    <tr>
                      <td colSpan={4}>Estimated total (price list)</td>
                      <td className="num">{money(total)}</td>
                    </tr>
                  </tfoot>
                </table>
              </div>
            );
          })}
        </div>
      )}

      <h2>Level 0 — products we make</h2>
      {parentIds.length === 0 ? (
        <p className="muted">No placed sales orders for made items in {horizon}{forecast ? ', and no sales history to forecast from' : '. Turn on the sales forecast to plan from recent sales'}.</p>
      ) : (
        shownParents.length === 0 ? (
          <p className="muted">No products match the filters.</p>
        ) : shownParents.map((pid) => {
          const rows = data.parents.get(pid)!;
          const item = data.items.get(pid);
          const upp = Number(item?.units_per_plate ?? 1);
          const releases = releaseBuckets(rows, (r) => (r.planned_plates > 0 ? r.start_by : null), weeks, mode);
          const book: BookRow[] = [
            ...(forecast
              ? [
                  { label: 'Confirmed orders', sub: true, cells: rows.map((r) => zero(r.order_demand)) },
                  { label: 'Forecast', sub: true, cells: rows.map((r) => zero(r.forecast_demand)) },
                ]
              : []),
            { label: forecast ? 'Gross requirements (larger of the two)' : 'Gross requirements', cells: rows.map((r) => zero(r.gross_demand)) },
            { label: 'Scheduled receipts', hint: 'open production orders', cells: rows.map((r) => zero(r.scheduled_output)) },
            { label: 'Projected on hand', start: qty(rows[0].on_hand), cells: rows.map((r) => qty(r.projected_balance)) },
            { label: 'Net requirements', cells: rows.map((r) => <span className={Number(r.net_requirement) > 0 ? 'bad' : ''}>{zero(r.net_requirement)}</span>) },
            {
              label: 'Planned order receipts',
              cells: rows.map((r) => (r.planned_plates > 0 ? <><strong>{qty(r.planned_qty)}</strong><div className="muted small">{r.planned_plates} plate{r.planned_plates === 1 ? '' : 's'}</div></> : zero(0))),
            },
            {
              label: 'Planned order releases',
              strong: true,
              cells: releases.map((list) =>
                list.length === 0 ? zero(0) : list.map((r) => (
                  <div key={r.week_no}>
                    <strong>{qty(r.planned_qty)}</strong>
                    <div className={`small ${r.start_by && r.start_by < today ? 'bad strong' : 'muted'}`}>
                      start {date(r.start_by).replace(/, \d{4}$/, '')}{r.start_by && r.start_by < today ? ' (late)' : ''}
                    </div>
                    <button className="btn link small" disabled={busy !== null} onClick={() => createMo(r)}>
                      {busy === `${r.item_id}|${r.week_no}` ? 'Planning…' : 'Release (plan it)'}
                    </button>
                  </div>
                )),
              ),
            },
          ];
          return (
            <MrpRecord
              key={pid}
              title={<Link to={`/inventory/item/${pid}`}>{item?.name}</Link>}
              facts={[`LT = ${rows[0].lead_days} day${rows[0].lead_days === 1 ? '' : 's'}`, upp === 1 ? 'Q: L4L (lot for lot)' : `Q: multiples of ${upp} (one plate)`]}
              note={rows.every((r) => r.planned_plates === 0) ? 'No production needed: stock and open production cover it' : undefined}
              periods={weeks.map((w, i) => weekLabel(w, i))}
              rows={book}
            />
          );
        })
      )}

      <h2>Level 1 — components (filament and parts)</h2>
      {compIds.length === 0 ? (
        <p className="muted">No component requirements in {horizon}: no planned production needs parts.</p>
      ) : (
        shownComps.length === 0 ? (
          <p className="muted">No parts match the filters.</p>
        ) : shownComps.map((cid) => {
          const rows = data.comps.get(cid)!;
          const item = data.items.get(cid);
          const uom = item?.uom ?? 'ea';
          const sup = rows[0].supplier_id ? data.suppliers.get(rows[0].supplier_id) : undefined;
          const pack = Number(rows[0].stock_per_purchase_unit);
          const releases = releaseBuckets(rows, (r) => (Number(r.planned_order_units) > 0 ? r.order_by_date : null), weeks, mode);
          const book: BookRow[] = [
            { label: 'Gross requirements', cells: rows.map((r) => zero(r.gross_requirement, uom)) },
            { label: 'Scheduled receipts', hint: 'open purchase orders', cells: rows.map((r) => zero(r.scheduled_receipts, uom)) },
            { label: 'Projected on hand', start: qty(rows[0].on_hand, uom), cells: rows.map((r) => qty(r.projected_balance, uom)) },
            { label: 'Net requirements', cells: rows.map((r) => <span className={Number(r.net_requirement) > 0 ? 'bad' : ''}>{zero(r.net_requirement, uom)}</span>) },
            {
              label: 'Planned order receipts',
              cells: rows.map((r) =>
                Number(r.planned_order_units) > 0 ? (
                  <><strong>{qty(r.planned_order_units)} {r.purchase_uom}</strong>{pack !== 1 && <div className="muted small">{qty(r.planned_order_qty, uom)}</div>}</>
                ) : zero(0),
              ),
            },
            {
              label: 'Planned order releases',
              strong: true,
              cells: releases.map((list) =>
                list.length === 0 ? zero(0) : list.map((r) => (
                  <div key={r.week_no}>
                    <strong>{qty(r.planned_order_units)} {r.purchase_uom}</strong>
                    <div className={`small ${r.order_by_date && r.order_by_date < today ? 'bad strong' : 'muted'}`}>
                      order by {date(r.order_by_date).replace(/, \d{4}$/, '')}{r.order_by_date && r.order_by_date < today ? ' (late)' : ''}
                    </div>
                  </div>
                )),
              ),
            },
          ];
          return (
            <MrpRecord
              key={cid}
              title={<Link to={`/inventory/item/${cid}`}>{item?.name}</Link>}
              facts={[
                `LT = ${rows[0].lead_days} day${rows[0].lead_days === 1 ? '' : 's'}`,
                pack === 1 ? 'Q: L4L (lot for lot)' : `Q: whole ${rows[0].purchase_uom} of ${qty(pack, uom)}`,
                sup?.name ?? 'No supplier',
              ]}
              note={rows.every((r) => Number(r.planned_order_units) === 0) ? 'Nothing to order: on hand + open POs cover it' : undefined}
              periods={weeks.map((w, i) => weekLabel(w, i))}
              rows={book}
            />
          );
        })
      )}
    </div>
  );
}

function zero(v: number | string, uom: 'ea' | 'g' = 'ea') {
  return Number(v) === 0 ? <span className="muted">0</span> : qty(v, uom);
}

interface BookRow {
  label: string;
  hint?: string;
  sub?: boolean;
  strong?: boolean;
  /** Value in the "Start" column (only projected on hand has one). */
  start?: ReactNode;
  cells: ReactNode[];
}

/**
 * Planned order releases: each planned receipt is released in the period that
 * holds its start-by / order-by date (need date − lead time). Releases that are
 * already late land in the first period, marked late.
 */
function releaseBuckets<T extends { week_no: number }>(rows: T[], releaseDate: (r: T) => string | null, weeks: string[], mode: Mode): T[][] {
  const out: T[][] = weeks.map(() => []);
  const days = mode === 'week' ? 7 : 1;
  const start = weeks[0] ? new Date(`${weeks[0]}T12:00:00`).getTime() : 0;
  for (const r of rows) {
    const d = releaseDate(r);
    if (!d || out.length === 0) continue;
    const diff = Math.round((new Date(`${d}T12:00:00`).getTime() - start) / 86400000);
    const i = Math.min(out.length - 1, Math.max(0, Math.floor(diff / days)));
    out[i].push(r);
  }
  return out;
}

/** One item laid out like the textbook MRP record: Start column, then one column per period. */
function MrpRecord({ title, facts, note, periods, rows }: { title: ReactNode; facts: string[]; note?: string; periods: string[]; rows: BookRow[] }) {
  return (
    <div className="mrp-record">
      <div className="table-wrap">
        <table className="table mrp-book">
          <thead>
            <tr>
              <th className="mrp-book-item">{title}</th>
              <th className="num">Start</th>
              {periods.map((p, i) => (
                <th key={i} className="num">
                  {i + 1}
                  <div className="muted small">{p.replace(/^(This week|Week \d+|Today) · /, '')}</div>
                </th>
              ))}
            </tr>
            {facts.map((f) => (
              <tr key={f} className="mrp-book-fact">
                <td>{f}</td>
                <td />
                {periods.map((_, i) => <td key={i} />)}
              </tr>
            ))}
            {note && (
              <tr className="mrp-book-fact">
                <td colSpan={periods.length + 2} className="small good">{note}</td>
              </tr>
            )}
          </thead>
          <tbody>
            {rows.map((r) => (
              <tr key={r.label} className={r.sub ? 'mrp-book-sub' : r.strong ? 'mrp-book-strong' : ''}>
                <td>
                  {r.label}
                  {r.hint && <div className="muted small">{r.hint}</div>}
                </td>
                <td className="num">{r.start ?? ''}</td>
                {r.cells.map((c, i) => <td key={i} className="num">{c}</td>)}
              </tr>
            ))}
          </tbody>
        </table>
      </div>
    </div>
  );
}
