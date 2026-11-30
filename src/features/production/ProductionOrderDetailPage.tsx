import { useState, type ReactNode } from 'react';
import { FixLinks } from '../../app/ErrorFix';
import { Link, useNavigate, useParams } from 'react-router-dom';
import { ErrorNotice, Loading, PageHeader } from '../../app/ui';
import { db, errorMessage, rpc, unwrap } from '../../lib/db';
import { date, dateTime, money, qty, unitCost } from '../../lib/format';
import type { Account, Availability, Item, LedgerRow, Location, ProductionOrder, ProductionOrderComponent, ReasonCode } from '../../lib/types';
import { useLiveQuery } from '../../lib/useLiveQuery';
import { JournalTables } from '../../app/JournalTables';
import { MoStatusBadge, hoursText, nowLocalInput, toLocalInput, useProductionRefData } from './productionShared';

interface ComponentView extends ProductionOrderComponent {
  item: Pick<Item, 'id' | 'sku' | 'name' | 'uom' | 'item_type'>;
}

interface View {
  mo: ProductionOrder;
  item: Item;
  components: ComponentView[];
  build: Location;
  output: Location;
  ledger: LedgerRow[];
  accounts: Map<string, Account>;
  so: { id: string; order_no: string } | null;
  stock: Map<string, number>;
}

async function load(id: string): Promise<View> {
  const c = db();
  const mo = await c.from('production_orders').select('*').eq('id', id).maybeSingle().then(unwrap<ProductionOrder | null>);
  if (!mo) throw new Error('That production order does not exist.');
  const [item, components, locations, ledger, accounts, so, avail] = await Promise.all([
    c.from('items').select('*').eq('id', mo.item_id).single().then(unwrap<Item>),
    c.from('production_order_components')
      .select('*, item:items(id, sku, name, uom, item_type)')
      .eq('mo_id', id)
      .then((r) => unwrap(r) as unknown as ComponentView[]),
    c.from('locations').select('*').in('id', [mo.location_id, mo.output_location_id]).then(unwrap<Location[]>),
    c.from('ledger').select('id, journal_id, posted_at, account_code, debit, credit, source_type, memo').eq('source_id', id).order('posted_at').order('id').then(unwrap<LedgerRow[]>),
    c.from('accounts').select('code, name, type').then(unwrap<Account[]>),
    mo.so_id ? c.from('sales_orders').select('id, order_no').eq('id', mo.so_id).maybeSingle().then(unwrap<{ id: string; order_no: string } | null>) : Promise.resolve(null),
    c.from('v_availability').select('*').eq('location_id', mo.location_id).then(unwrap<Availability[]>),
  ]);
  const loc = (lid: string) => locations.find((l) => l.id === lid)!;
  return {
    mo,
    item,
    components: components.sort((a, b) => a.item.name.localeCompare(b.item.name)),
    build: loc(mo.location_id),
    output: loc(mo.output_location_id),
    ledger,
    accounts: new Map(accounts.map((a) => [a.code, a])),
    so,
    stock: new Map(avail.map((a) => [a.item_id, Number(a.qty_on_hand)])),
  };
}

export function ProductionOrderDetailPage() {
  const { id = '' } = useParams();
  const { data, error, loading, reload } = useLiveQuery(() => load(id), ['production_orders', 'production_order_components', 'inventory_txn', 'ledger'], [id]);
  const ref = useProductionRefData();
  const [busy, setBusy] = useState<string | null>(null);
  const [result, setResult] = useState<{ ok: boolean; text: string } | null>(null);
  // '' = "now": the box shows the current minute, but the exact current time is sent, so
  // completing in the same minute as the start is not refused as "before the start time".
  const [startAt, setStartAt] = useState('');
  const [good, setGood] = useState('');
  const [scrapReason, setScrapReason] = useState('');
  const [finishAt, setFinishAt] = useState('');
  const atIso = (v: string) => (v === '' ? new Date() : new Date(v)).toISOString();
  const [cancelling, setCancelling] = useState(false);
  const [cancelReason, setCancelReason] = useState('');

  if (loading) return <Loading what="production order" />;
  if (error) return <ErrorNotice message={error} />;
  if (!data) return null;
  const { mo, item, components } = data;

  async function act(name: string, fn: string, args: Record<string, unknown>, done: string) {
    setBusy(name);
    setResult(null);
    try {
      await rpc(fn, args);
      await reload(); // show the new status at once instead of waiting for Realtime
      setResult({ ok: true, text: done });
      setCancelling(false);
    } catch (e) {
      setResult({ ok: false, text: errorMessage(e) });
    } finally {
      setBusy(null);
    }
  }

  const short = components.filter((c) => (data.stock.get(c.item_id) ?? 0) < Number(c.qty_required));
  const started = Number(mo.qty_started);
  const goodN = good === '' ? started : Number(good);
  const scrapN = started - goodN;
  const goodValid = Number.isInteger(goodN) && goodN >= 0 && goodN <= started;
  const needReason = scrapN > 0;

  // Earliest finish with good units: start + print rounds + assembly (same as the
  // database's mo_estimated_finish, which refuses earlier times since 027).
  const printers = Math.max(1, ref.data?.settings.get('printer_count') ?? 4);
  const printMinutes = Math.ceil(mo.plates / printers) * Number(item.print_minutes ?? 60);
  const assemblyMinutes = mo.plates * Number(item.assembly_minutes ?? 0);
  const earliest = mo.started_at ? new Date(new Date(mo.started_at).getTime() + Math.round(printMinutes + assemblyMinutes) * 60000) : null;
  const now = new Date();
  // Box left alone: now, or the earliest finish if that is still ahead (good units only).
  const finishTime = finishAt !== '' ? new Date(finishAt) : goodN > 0 && earliest && earliest > now ? new Date(Math.ceil(earliest.getTime() / 60000) * 60000) : now;
  const tooSoon = goodN > 0 && earliest !== null && finishTime < earliest;

  // Cost-rate explanation (same settings the database used / will use).
  const s = ref.data?.settings;
  const laborRate = s?.get('labor_rate') ?? 0;
  const perPlateMin = (s?.get('setup_minutes_per_plate') ?? 0) + (s?.get('cleanup_minutes_per_plate') ?? 0) + Number(item.assembly_minutes ?? 0);
  const printHours = Number(item.print_minutes ?? 0) / 60;
  const std = ref.data?.standardCost.get(item.id);

  return (
    <div>
      <PageHeader
        title={`Production order ${mo.mo_no}`}
        subtitle={
          <>
            {qty(mo.qty_planned)} × <Link to={`/inventory/item/${item.id}`}>{item.name}</Link> · {mo.plates} plate{mo.plates === 1 ? '' : 's'} of {item.units_per_plate} · build at {data.build.name}
          </>
        }
        actions={<Link className="btn" to="/production">All production orders</Link>}
      />

      <Steps mo={mo} />

      {(mo.status === 'planned' || mo.status === 'in_progress' || mo.printer_id) && <PrinterPicker mo={mo} />}

      {mo.status === 'planned' && (
        <div className="card action-card">
          {short.length > 0 ? (
            <div className="notice warn">
              <strong>Can't issue yet.</strong> {data.build.name} is short:{' '}
              {short.map((c) => `${c.item.name} (needs ${qty(c.qty_required, c.item.uom)}, has ${qty(data.stock.get(c.item_id) ?? 0, c.item.uom)})`).join('; ')}.{' '}
              <Link to="/mrp">MRP</Link> shows what to order, or order everything below in one click.
            </div>
          ) : (
            <p className="muted">Issuing takes every component out of {data.build.name} at its weighted-average cost and moves the value into Work in process. The start time is recorded.</p>
          )}
          <div className="page-actions">
            <label className="inline">
              Start time
              <input type="datetime-local" value={startAt || nowLocalInput()} onChange={(e) => setStartAt(e.target.value)} />
            </label>
            <button
              className="btn primary"
              disabled={busy !== null || short.length > 0}
              onClick={() => act('issue', 'issue_production_order', { p_mo_id: mo.id, p_at: atIso(startAt) }, `${mo.mo_no} issued: components consumed, order in progress.`)}
            >
              {busy === 'issue' ? 'Issuing…' : 'Issue components & start'}
            </button>
            {!cancelling ? (
              <button className="btn" disabled={busy !== null} onClick={() => setCancelling(true)}>Cancel order…</button>
            ) : (
              <form
                className="inline-form"
                onSubmit={(e) => {
                  e.preventDefault();
                  void act('cancel', 'cancel_production_order', { p_mo_id: mo.id, p_reason: cancelReason.trim() || null }, `${mo.mo_no} cancelled.`);
                }}
              >
                <input value={cancelReason} onChange={(e) => setCancelReason(e.target.value)} placeholder="Reason" autoFocus />
                <button className="btn danger" disabled={busy !== null}>Confirm cancel</button>
                <button type="button" className="btn link" onClick={() => setCancelling(false)}>Keep order</button>
              </form>
            )}
          </div>
        </div>
      )}
      {mo.status === 'planned' && short.length > 0 && (
        <OrderMissingParts short={short} stock={data.stock} buildId={mo.location_id} moNo={mo.mo_no} />
      )}

      {mo.status === 'in_progress' && (
        <form
          className="card action-card"
          onSubmit={(e) => {
            e.preventDefault();
            void act(
              'complete',
              'complete_production_order',
              { p_mo_id: mo.id, p_qty_good: goodN, p_qty_scrap: scrapN, p_scrap_reason: needReason ? scrapReason : null, p_at: finishTime.toISOString() },
              `${mo.mo_no} completed: ${goodN} good received into ${data.output.name}${scrapN > 0 ? `, ${scrapN} scrapped` : ''}.`,
            );
          }}
        >
          <p className="muted">
            Record what came off the printer. Good + scrapped must equal the {qty(started)} started. Good units go into {data.output.name} at the rolled-up cost; scrapped units' cost is
            expensed as production scrap (cost of poor quality).
          </p>
          <div className="form-row">
            <label>
              Good units
              <input type="number" min={0} max={started} step={1} value={good === '' ? String(started) : good} onChange={(e) => setGood(e.target.value)} />
            </label>
            <label>
              Scrapped / reworked
              <input value={goodValid ? scrapN : '—'} readOnly tabIndex={-1} />
            </label>
            <label className="grow">
              Scrap reason {needReason && <span className="bad">(required)</span>}
              <select value={scrapReason} onChange={(e) => setScrapReason(e.target.value)} disabled={!needReason} required={needReason}>
                <option value="">{needReason ? 'Choose a quality reason…' : 'No scrap'}</option>
                {(ref.data?.scrapReasons ?? []).map((r) => (
                  <option key={r.code} value={r.code}>{r.description}</option>
                ))}
              </select>
            </label>
            <label>
              Finish time
              <input
                type="datetime-local"
                value={finishAt || toLocalInput(finishTime)}
                min={earliest && goodN > 0 ? toLocalInput(earliest) : undefined}
                onChange={(e) => setFinishAt(e.target.value)}
              />
            </label>
          </div>
          {earliest && (
            <p className="muted small" style={{ margin: 0 }}>
              Earliest finish with good units: <strong>{dateTime(earliest.toISOString())}</strong> = start {dateTime(mo.started_at)} + {printMinutes} min printing
              ({Math.ceil(mo.plates / printers)} round{Math.ceil(mo.plates / printers) === 1 ? '' : 's'} of {mo.plates} plate{mo.plates === 1 ? '' : 's'} on {printers} printers)
              {assemblyMinutes > 0 && <> + {assemblyMinutes} min assembly</>}. A later time, also in the future, is fine. A failed print can end any time: use Report print failure below.
            </p>
          )}
          {tooSoon && <div className="notice warn">Too soon: with good units this order can't finish before {dateTime(earliest!.toISOString())}.</div>}
          <div className="page-actions">
            <button className="btn primary" disabled={busy !== null || !goodValid || (needReason && !scrapReason) || tooSoon}>
              {busy === 'complete' ? 'Completing…' : 'Complete order'}
            </button>
          </div>
        </form>
      )}

      {mo.status === 'in_progress' && <ReportFailure mo={mo} reasons={ref.data?.scrapReasons ?? []} />}

      {result && <div className={`notice ${result.ok ? 'ok' : 'error'} spaced`}>{result.text}<FixLinks text={result.text} /></div>}

      <div className="detail-grid">
        <div>
          <h2>Components (bill of material × {mo.plates} plates)</h2>
          <div className="table-wrap">
            <table className="table">
              <thead>
                <tr>
                  <th>Component</th>
                  <th className="num">Required</th>
                  <th className="num">Issued</th>
                  {mo.status === 'planned' ? <th className="num">On hand</th> : <th className="num">Unit cost</th>}
                  <th className="num">Cost</th>
                </tr>
              </thead>
              <tbody>
                {components.map((c) => (
                  <tr key={c.item_id}>
                    <td><Link to={`/inventory/item/${c.item_id}`}>{c.item.name}</Link></td>
                    <td className="num">{qty(c.qty_required, c.item.uom)}</td>
                    <td className="num">{qty(c.qty_issued, c.item.uom)}</td>
                    {mo.status === 'planned' ? (
                      <td className={`num ${short.some((x) => x.item_id === c.item_id) ? 'bad strong' : ''}`}>{qty(data.stock.get(c.item_id) ?? 0, c.item.uom)}</td>
                    ) : (
                      <td className="num">{c.unit_cost === null ? '—' : unitCost(c.unit_cost)}</td>
                    )}
                    <td className="num">{c.unit_cost === null ? '—' : money(Number(c.qty_issued) * Number(c.unit_cost))}</td>
                  </tr>
                ))}
              </tbody>
            </table>
          </div>
          <dl className="facts">
            <dt>Due</dt>
            <dd>{date(mo.due_date)}</dd>
            <dt>Output to</dt>
            <dd>{data.output.name}</dd>
            {data.so && (
              <>
                <dt>For sales order</dt>
                <dd><Link to={`/sales/${data.so.id}`}>{data.so.order_no}</Link></dd>
              </>
            )}
            {mo.notes && (
              <>
                <dt>Notes</dt>
                <dd>{mo.notes}</dd>
              </>
            )}
          </dl>
        </div>
        <div>
          <h2>Cost roll-up</h2>
          <div className="card">
            {mo.status === 'planned' || mo.status === 'cancelled' ? (
              <p className="muted">
                Nothing costed yet. Standard cost today: {std ? `${unitCost(std.total_cost)} per unit` : '—'} (materials {std ? unitCost(std.material_cost) : '—'}, machine{' '}
                {std ? unitCost(std.machine_cost) : '—'}, labor {std ? unitCost(std.labor_cost) : '—'}).
              </p>
            ) : (
              <table className="totals">
                <tbody>
                  <tr>
                    <td>Materials issued<div className="muted small">components at weighted-average cost</div></td>
                    <td className="num">{money(mo.material_cost)}</td>
                  </tr>
                  <tr>
                    <td>
                      Machine time
                      <div className="muted small">{mo.plates} plates × {printHours.toFixed(2)} h × {unitCost(ref.data?.machineRate ?? 0)}/h</div>
                    </td>
                    <td className="num">{mo.status === 'completed' ? money(mo.machine_cost) : <span className="muted">at completion</span>}</td>
                  </tr>
                  <tr>
                    <td>
                      Labor
                      <div className="muted small">{mo.plates} plates × {perPlateMin} min (setup, cleanup, assembly) × {money(laborRate)}/h</div>
                    </td>
                    <td className="num">{mo.status === 'completed' ? money(mo.labor_cost) : <span className="muted">at completion</span>}</td>
                  </tr>
                  {mo.status === 'completed' && (
                    <>
                      <tr className="grand">
                        <td>Total ÷ {qty(mo.qty_started)} started</td>
                        <td className="num">{money(Number(mo.material_cost) + Number(mo.machine_cost) + Number(mo.labor_cost))}</td>
                      </tr>
                      <tr>
                        <td className="strong">Rolled-up unit cost</td>
                        <td className="num strong">{unitCost(mo.unit_cost)}</td>
                      </tr>
                      <tr>
                        <td>{qty(mo.qty_good)} good → inventory</td>
                        <td className="num">{money(Number(mo.qty_good) * Number(mo.unit_cost))}</td>
                      </tr>
                      {Number(mo.qty_scrap) > 0 && (
                        <tr>
                          <td className="bad">
                            {qty(mo.qty_scrap)} scrapped → production scrap
                            <div className="small">{ref.data?.scrapReasons.find((r) => r.code === mo.scrap_reason)?.description ?? mo.scrap_reason}</div>
                          </td>
                          <td className="num bad">{money(Number(mo.qty_scrap) * Number(mo.unit_cost))}</td>
                        </tr>
                      )}
                    </>
                  )}
                </tbody>
              </table>
            )}
          </div>
          <dl className="facts">
            <dt>Created</dt>
            <dd>{dateTime(mo.created_at)}</dd>
            <dt>Started</dt>
            <dd>{dateTime(mo.started_at)}</dd>
            <dt>Finished</dt>
            <dd>{dateTime(mo.finished_at)}</dd>
            {mo.started_at && mo.finished_at && (
              <>
                <dt>Cycle time</dt>
                <dd>{hoursText((new Date(mo.finished_at).getTime() - new Date(mo.started_at).getTime()) / 3600000)}</dd>
              </>
            )}
          </dl>
        </div>
      </div>

      <JournalTables
        ledger={data.ledger}
        accounts={data.accounts}
        names={{ production_issue: 'Issue to production', production_complete: 'Production complete' }}
        empty={mo.status === 'planned' ? 'Nothing is posted until the order is issued.' : 'Cancelled before issue: nothing was posted.'}
      />
    </div>
  );
}

function Steps({ mo }: { mo: ProductionOrder }) {
  const steps =
    mo.status === 'cancelled'
      ? [
          { label: 'Planned', at: mo.created_at, done: true },
          { label: 'Cancelled', at: null as string | null, done: true },
        ]
      : [
          { label: 'Planned', at: mo.created_at, done: true },
          { label: 'Issued (in progress)', at: mo.started_at, done: mo.started_at !== null },
          { label: 'Completed', at: mo.finished_at, done: mo.finished_at !== null },
        ];
  return (
    <div className="steps-wrap">
      <ol className={`steps ${mo.status}`}>
        {steps.map((s) => (
          <li key={s.label} className={s.done ? 'done' : ''}>
            <span className="step-label">{s.label}</span>
            <span className="muted small">{s.done ? (s.at ? dateTime(s.at) : '') : 'Not yet'}</span>
          </li>
        ))}
      </ol>
      <MoStatusBadge status={mo.status} />
    </div>
  );
}

/**
 * Wow factor #2: one click when a print fails on the printer. The database
 * scraps the failed units (cost of poor quality), creates the reprint for the
 * same sales order and starts it if components are on hand; the customer's
 * tracking page moves back to "Printing" by itself.
 */
function ReportFailure({ mo, reasons }: { mo: ProductionOrder; reasons: ReasonCode[] }) {
  const navigate = useNavigate();
  const [open, setOpen] = useState(false);
  const [reason, setReason] = useState('');
  const [failed, setFailed] = useState(String(Number(mo.qty_started)));
  const [busy, setBusy] = useState(false);
  const [err, setErr] = useState<string | null>(null);
  const started = Number(mo.qty_started);
  const n = Number(failed);
  const ok = Number.isInteger(n) && n >= 1 && n <= started && reason !== '';

  async function submit() {
    setBusy(true);
    setErr(null);
    try {
      const id = await rpc<string>('report_print_failure', { p_mo_id: mo.id, p_reason: reason, p_qty_failed: n });
      navigate(`/production/${id}`);
    } catch (e) {
      setErr(errorMessage(e));
    } finally {
      setBusy(false);
    }
  }

  if (!open) {
    return (
      <div className="spaced">
        <button className="btn danger" onClick={() => setOpen(true)}>Report print failure…</button>
      </div>
    );
  }
  return (
    <form className="card action-card failure-card" onSubmit={(e) => { e.preventDefault(); void submit(); }}>
      <h2 style={{ margin: 0 }}>Report print failure</h2>
      <p className="muted">
        Scraps the failed units now (their filament, machine time and labor go to production scrap on the P&amp;L), then creates a reprint for the same
        {mo.so_id ? ' sales order' : ' quantity'} and starts it if the components are on hand. Units that printed fine still go into stock.
      </p>
      <div className="form-row">
        <label className="grow">
          What went wrong
          <select value={reason} onChange={(e) => setReason(e.target.value)} required autoFocus>
            <option value="">Choose a failure reason…</option>
            {reasons.map((r) => <option key={r.code} value={r.code}>{r.description}</option>)}
          </select>
        </label>
        <label>
          Units failed (of {started})
          <input type="number" min={1} max={started} step={1} value={failed} onChange={(e) => setFailed(e.target.value)} />
        </label>
      </div>
      {err && <div className="notice error">{err}<FixLinks text={err} /></div>}
      <div className="page-actions">
        <button className="btn danger" disabled={!ok || busy}>{busy ? 'Recording…' : 'Scrap & reprint'}</button>
        <button type="button" className="btn link" onClick={() => setOpen(false)}>Never mind</button>
      </div>
    </form>
  );
}

/** Which printer runs this print (assigned automatically at issue; staff can move it). */
function PrinterPicker({ mo }: { mo: ProductionOrder }) {
  const printers = useLiveQuery(
    async () => unwrap<{ id: string; name: string; is_active: boolean }[]>(await db().from('printers').select('id, name, is_active').order('sort_order')),
    ['printers'],
  );
  const [err, setErr] = useState<string | null>(null);
  const editable = mo.status === 'planned' || mo.status === 'in_progress';
  const current = printers.data?.find((p) => p.id === mo.printer_id);
  return (
    <div className="inline-form spaced">
      <span className="muted">Printer:</span>
      {editable ? (
        <select
          value={mo.printer_id ?? ''}
          onChange={async (e) => {
            setErr(null);
            try {
              await rpc('assign_printer', { p_mo_id: mo.id, p_printer_id: e.target.value });
            } catch (x) {
              setErr(errorMessage(x));
            }
          }}
        >
          <option value="" disabled>{mo.status === 'planned' ? 'Assigned automatically when started' : 'Not assigned'}</option>
          {(printers.data ?? []).filter((p) => p.is_active).map((p) => <option key={p.id} value={p.id}>{p.name}</option>)}
        </select>
      ) : (
        <strong>{current?.name ?? '—'}</strong>
      )}
      <Link className="btn link" to="/production/printers">Printer board</Link>
      {err && <span className="bad small">{err}</span>}
    </div>
  );
}

interface SupplierPrice {
  item_id: string;
  supplier_id: string;
  purchase_uom: string;
  stock_per_purchase_unit: number;
  unit_cost: number;
  is_preferred: boolean;
  supplier: { name: string } | null;
}

/**
 * Every part this print is short of, grouped by each part's preferred supplier,
 * with one click that creates and sends all the purchase orders (one per supplier),
 * shipped to the build location. Parts we make link to a production order instead.
 */
function OrderMissingParts({
  short,
  stock,
  buildId,
  moNo,
}: {
  short: ComponentView[];
  stock: Map<string, number>;
  buildId: string;
  moNo: string;
}) {
  const ids = short.map((c) => c.item_id);
  const { data: prices } = useLiveQuery(
    async () =>
      ids.length === 0
        ? []
        : (unwrap(
            await db()
              .from('item_suppliers')
              .select('item_id, supplier_id, purchase_uom, stock_per_purchase_unit, unit_cost, is_preferred, supplier:suppliers(name)')
              .in('item_id', ids),
          ) as unknown as SupplierPrice[]),
    ['item_suppliers', 'purchase_orders'],
    [ids.join(',')],
  );
  const [busy, setBusy] = useState(false);
  const [done, setDone] = useState<{ ok: boolean; text: ReactNode }[]>([]);
  if (short.length === 0) return null;

  // Pick each part's preferred (else cheapest) supplier and round up to whole purchase units.
  const groups = new Map<string, { name: string; lines: { c: ComponentView; units: number; uom: string; cost: number }[] }>();
  const made: ComponentView[] = [];
  const noSupplier: ComponentView[] = [];
  for (const c of short) {
    if (c.item.item_type !== 'purchased') {
      made.push(c);
      continue;
    }
    const p = (prices ?? [])
      .filter((x) => x.item_id === c.item_id)
      .sort((a, b) => Number(b.is_preferred) - Number(a.is_preferred) || Number(a.unit_cost) - Number(b.unit_cost))[0];
    if (!p) {
      noSupplier.push(c);
      continue;
    }
    const need = Number(c.qty_required) - (stock.get(c.item_id) ?? 0);
    const pack = Number(p.stock_per_purchase_unit) || 1;
    const units = Math.max(1, Math.ceil(need / pack));
    const g = groups.get(p.supplier_id) ?? { name: p.supplier?.name ?? 'Supplier', lines: [] };
    g.lines.push({ c, units, uom: p.purchase_uom, cost: units * Number(p.unit_cost) });
    groups.set(p.supplier_id, g);
  }

  async function orderAll() {
    setBusy(true);
    const out: { ok: boolean; text: ReactNode }[] = [];
    for (const [sid, g] of groups) {
      try {
        const id = await rpc<string>('create_purchase_order', {
          p: {
            supplier_id: sid,
            source: 'mrp',
            ship_to_location_id: buildId,
            notes: `Missing parts for ${moNo}`,
            lines: g.lines.map((l) => ({ item_id: l.c.item_id, qty: l.units })),
          },
        });
        out.push({ ok: true, text: <>Purchase order sent to {g.name}. <Link to={`/purchasing/${id}`}>Open it</Link></> });
      } catch (e) {
        out.push({ ok: false, text: `${g.name}: ${errorMessage(e)}` });
      }
    }
    setDone(out);
    setBusy(false);
  }

  const poCount = groups.size;
  return (
    <div className="card order-missing" id="missing-parts">
      <h2 style={{ marginTop: 0 }}>Order all missing parts</h2>
      {prices === null ? (
        <p className="muted">Looking up suppliers…</p>
      ) : (
        <>
          {[...groups.values()].map((g) => (
            <div key={g.name} className="order-missing-group">
              <strong>{g.name}</strong>
              <ul>
                {g.lines.map((l) => (
                  <li key={l.c.item_id}>
                    {l.c.item.name}: order {qty(l.units)} {l.uom}
                    <span className="muted small"> (short {qty(Number(l.c.qty_required) - (stock.get(l.c.item_id) ?? 0), l.c.item.uom)}, about {money(l.cost)})</span>
                  </li>
                ))}
              </ul>
            </div>
          ))}
          {made.map((c) => (
            <div key={c.item_id} className="small">
              {c.item.name} is made here: <Link to={`/production/new?item=${c.item_id}&qty=${Math.ceil(Number(c.qty_required) - (stock.get(c.item_id) ?? 0))}`}>plan a production order</Link>
            </div>
          ))}
          {noSupplier.map((c) => (
            <div key={c.item_id} className="small bad">
              {c.item.name} has no supplier yet: <Link to="/suppliers">add it to a supplier</Link>
            </div>
          ))}
          {poCount > 0 && done.length === 0 && (
            <button className="btn primary" disabled={busy} onClick={orderAll}>
              {busy ? 'Sending…' : `Order all missing parts (${poCount} purchase order${poCount === 1 ? '' : 's'})`}
            </button>
          )}
          {done.map((d, i) => (
            <div key={i} className={`notice ${d.ok ? 'ok' : 'error'} spaced`}>{d.text}</div>
          ))}
          {done.some((d) => d.ok) && (
            <p className="muted small">When the parts arrive, receive the purchase orders, then click Issue components &amp; start.</p>
          )}
        </>
      )}
    </div>
  );
}
