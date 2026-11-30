import { useEffect, useRef, useState } from 'react';
import { FixLinks } from '../../app/ErrorFix';
import { Link } from 'react-router-dom';
import { ShowMath } from '../../app/ShowMath';
import { ErrorNotice, Loading, PageHeader, Stat } from '../../app/ui';
import { db, errorMessage, rpc, unwrap } from '../../lib/db';
import { dateTime } from '../../lib/format';
import { useLiveQuery } from '../../lib/useLiveQuery';
import { addDays, localToday, pctText } from './productionShared';

// Printer board (wow factor #5): what each P2S is printing, how far along, when it
// finishes, the queue waiting for a printer, and 30-day utilization / scrap.

interface Printer {
  id: string;
  code: string;
  name: string;
  model: string | null;
  is_active: boolean;
  notes: string | null;
}
interface Job {
  id: string;
  mo_no: string;
  status: 'planned' | 'in_progress';
  printer_id: string | null;
  plates: number;
  qty_started: number;
  qty_planned: number;
  started_at: string | null;
  due_date: string | null;
  so_id: string | null;
  item: { name: string; print_minutes: number | null } | null;
  finish?: string | null;
}
interface LoadedSpool {
  printer_id: string;
  ams_slot: number;
  spool_no: string;
  grams_left: number;
  item: { color: string | null; name: string } | null;
}
interface Stats {
  printer_id: string;
  jobs: number;
  units_started: number;
  units_scrapped: number;
  scrap_rate: number | null;
  busy_hours: number;
  utilization: number | null;
}

async function load() {
  const c = db();
  const today = localToday();
  const [printers, jobs, stats, spools] = await Promise.all([
    c.from('printers').select('*').order('sort_order').then(unwrap<Printer[]>),
    c.from('production_orders').select('id, mo_no, status, printer_id, plates, qty_started, qty_planned, started_at, due_date, so_id, item:items!production_orders_item_id_fkey(name, print_minutes)')
      .in('status', ['planned', 'in_progress']).order('created_at').then((r) => unwrap(r) as unknown as Job[]),
    c.rpc('printer_stats', { p_from: addDays(today, -29), p_to: today }).then(unwrap<Stats[]>),
    c.from('spools').select('printer_id, ams_slot, spool_no, grams_left, item:items(color, name)').eq('status', 'loaded').then((r) => unwrap(r) as unknown as LoadedSpool[]),
  ]);
  const running = jobs.filter((j) => j.status === 'in_progress');
  const finishes = await Promise.all(running.map((j) => rpc<string>('mo_estimated_finish', { p_mo_id: j.id })));
  running.forEach((j, i) => (j.finish = finishes[i]));
  return { printers, jobs, stats: new Map(stats.map((s) => [s.printer_id, s])), spools };
}

/** Queue order for starting prints: earliest due date first (no date last), then oldest. */
function queueOrder(jobs: Job[]): Job[] {
  return jobs
    .map((j, i) => ({ j, i }))
    .sort((a, b) => (a.j.due_date ?? '9999-12-31').localeCompare(b.j.due_date ?? '9999-12-31') || a.i - b.i)
    .map((x) => x.j);
}

/**
 * Start a planned print on a chosen printer: put it on that printer first (so the
 * filament comes off that printer's spools), then issue the components, which
 * moves the order to "in progress" exactly like "Issue components & start".
 */
async function startOn(job: Job, printerId: string) {
  // The board can be a moment behind: make sure the print is still waiting, or
  // assign_printer would MOVE a print that already started to this printer.
  const now = unwrap<{ status: string } | null>(await db().from('production_orders').select('status').eq('id', job.id).maybeSingle());
  if (now?.status !== 'planned') throw new Error(`${job.mo_no} already started (status: ${now?.status ?? 'unknown'}).`);
  await rpc('assign_printer', { p_mo_id: job.id, p_printer_id: printerId });
  await rpc('issue_production_order', { p_mo_id: job.id, p_at: new Date().toISOString() });
}

const AUTO_KEY = 'pp-printer-autostart';

function remaining(ms: number) {
  if (ms <= 0) return 'done — waiting to be taken off';
  const m = Math.round(ms / 60000);
  return m >= 60 ? `${Math.floor(m / 60)} h ${m % 60} min left` : `${m} min left`;
}

export function PrinterBoardPage() {
  const { data, error, loading } = useLiveQuery(load, ['production_orders', 'printers']);
  const [now, setNow] = useState(Date.now());
  useEffect(() => {
    const t = window.setInterval(() => setNow(Date.now()), 30000);
    return () => window.clearInterval(t);
  }, []);

  const [busy, setBusy] = useState(false);
  const [messages, setMessages] = useState<{ ok: boolean; text: string; moId?: string }[]>([]);
  const [auto, setAuto] = useState(() => {
    try {
      return localStorage.getItem(AUTO_KEY) === 'on';
    } catch {
      return false;
    }
  });
  // Prints that could not start (usually missing parts or filament). Auto-start skips
  // them so it does not retry every refresh; a manual click always tries again.
  const failed = useRef(new Set<string>());
  // Prints started from this page that the board has not caught up with yet
  // (job id -> printer id), so the same print is never offered twice.
  const [started, setStarted] = useState<Record<string, string>>({});
  // Printer chosen for each waiting print in the queue table.
  const [rowPrinter, setRowPrinter] = useState<Record<string, string>>({});
  useEffect(() => {
    if (!data) return;
    setStarted((s) => {
      const keep = Object.entries(s).filter(([id]) => data.jobs.some((j) => j.id === id && j.status === 'planned'));
      return keep.length === Object.keys(s).length ? s : Object.fromEntries(keep);
    });
  }, [data]);

  const activePrinters = (data?.printers ?? []).filter((p) => p.is_active);
  const runningJobs = (data?.jobs ?? []).filter((j) => j.status === 'in_progress');
  const queuedJobs = queueOrder((data?.jobs ?? []).filter((j) => j.status === 'planned' && !started[j.id]));
  const takenNow = new Set(Object.values(started));
  const idlePrinters = activePrinters.filter((p) => !takenNow.has(p.id) && !runningJobs.some((j) => j.printer_id === p.id));

  /** Fill the given printers with the next prints in the queue. */
  async function fill(printers: Printer[], jobs: Job[], skipFailed: boolean) {
    if (busy || printers.length === 0 || jobs.length === 0) return;
    setBusy(true);
    const out: { ok: boolean; text: string; moId?: string }[] = [];
    const left = jobs.filter((j) => !(skipFailed && failed.current.has(j.id)));
    for (const p of printers) {
      while (left.length > 0) {
        const j = left.shift()!;
        try {
          await startOn(j, p.id);
          failed.current.delete(j.id);
          setStarted((s) => ({ ...s, [j.id]: p.id }));
          out.push({ ok: true, text: `${j.mo_no} (${j.item?.name ?? 'print'}) started on ${p.name}.` });
          break;
        } catch (e) {
          failed.current.add(j.id);
          out.push({ ok: false, text: `${j.mo_no} could not start: ${errorMessage(e)}`, moId: j.id });
        }
      }
    }
    setMessages(out);
    setBusy(false);
  }

  // Auto-start: while this page is open, a free printer takes the next print.
  const autoKey = `${idlePrinters.map((p) => p.id).join(',')}|${queuedJobs.map((j) => j.id).join(',')}`;
  useEffect(() => {
    if (!auto || busy || idlePrinters.length === 0) return;
    if (queuedJobs.every((j) => failed.current.has(j.id))) return;
    void fill(idlePrinters, queuedJobs, true);
    // eslint-disable-next-line react-hooks/exhaustive-deps
  }, [auto, autoKey]);

  function toggleAuto(on: boolean) {
    setAuto(on);
    try {
      localStorage.setItem(AUTO_KEY, on ? 'on' : 'off');
    } catch {
      /* storage blocked: the switch still works until the page is closed */
    }
  }

  return (
    <div>
      <PageHeader
        title="Printer board"
        subtitle="Each print is put on the least busy printer when its components are issued (you can move it on the production order). Progress and finish times use the item's print time and the number of plates."
        actions={
          <>
            <button
              className="btn primary"
              disabled={busy || idlePrinters.length === 0 || queuedJobs.length === 0}
              title={idlePrinters.length === 0 ? 'Every printer is busy' : queuedJobs.length === 0 ? 'Nothing is waiting' : 'Start the next waiting print on every free printer'}
              onClick={() => fill(idlePrinters, queuedJobs, false)}
            >
              {busy ? 'Starting…' : `Start prints on free printers (${Math.min(idlePrinters.length, queuedJobs.length)})`}
            </button>
            <Link className="btn" to="/production">Production orders</Link>
          </>
        }
      />
      <label className="check autostart">
        <input type="checkbox" checked={auto} onChange={(e) => toggleAuto(e.target.checked)} />
        Auto-start: while this page is open, a free printer starts the next waiting print (earliest due date first)
      </label>
      {messages.length > 0 && (
        <div className="notice-stack">
          {messages.map((m, i) => (
            <div key={i} className={`notice ${m.ok ? 'ok' : 'warn'}`}>{m.text}{m.moId && /Not enough/.test(m.text) && (<span className="fix-links"><span className="fix-label">All parts at once:</span><Link to={`/production/${m.moId}`}>Order all missing parts for this print</Link></span>)}<FixLinks text={m.text} /></div>
          ))}
        </div>
      )}
      {loading && <Loading what="printers" />}
      {error && <ErrorNotice message={error} />}
      {data && (() => {
        const running = data.jobs.filter((j) => j.status === 'in_progress');
        const queued = queuedJobs;
        const queueHours = queued.reduce((s, j) => s + (j.plates * Number(j.item?.print_minutes ?? 60)) / 60, 0);
        const busyCount = data.printers.filter((p) => running.some((j) => j.printer_id === p.id)).length;
        return (
          <>
            <div className="stats">
              <Stat label="Printers busy" value={`${busyCount} of ${data.printers.filter((p) => p.is_active).length}`} />
              <Stat label="Prints running" value={running.length} />
              <Stat label="Waiting for a printer" value={queued.length} hint={`${queueHours.toFixed(1)} print hours planned`} />
            </div>
            <div className="printer-grid">
              {data.printers.map((p) => {
                const jobs = running.filter((j) => j.printer_id === p.id);
                const st = data.stats.get(p.id);
                return (
                  <div key={p.id} className={`card printer-card ${jobs.length ? 'busy' : 'idle'}`}>
                    <div className="printer-head">
                      <h2 style={{ margin: 0 }}>{p.name}</h2>
                      <span className={`badge ${jobs.length ? 'ok' : ''}`}>{!p.is_active ? 'Out of service' : jobs.length ? 'Printing' : 'Idle'}</span>
                    </div>
                    <div className="muted small">{p.model}</div>
                    {jobs.length === 0 && <p className="muted">No print running.</p>}
                    {jobs.length === 0 && idlePrinters.some((x) => x.id === p.id) && (
                      <button
                        className="btn"
                        disabled={busy || queuedJobs.length === 0}
                        title={queuedJobs.length === 0 ? 'Nothing is waiting' : `Start ${queuedJobs[0].mo_no} on ${p.name}`}
                        onClick={() => fill([p], queuedJobs, false)}
                      >
                        {queuedJobs.length === 0 ? 'Nothing waiting' : `Start next print (${queuedJobs[0].mo_no})`}
                      </button>
                    )}
                    {jobs.map((j) => {
                      const start = j.started_at ? new Date(j.started_at).getTime() : now;
                      const end = j.finish ? new Date(j.finish).getTime() : now;
                      const pct = Math.min(1, Math.max(0, (now - start) / Math.max(1, end - start)));
                      return (
                        <div key={j.id} className="printer-job">
                          <Link to={`/production/${j.id}`}><strong>{j.mo_no}</strong></Link> · {j.item?.name}
                          <div className="muted small">{j.plates} plate{j.plates === 1 ? '' : 's'} · started {dateTime(j.started_at)}</div>
                          <div className="progress"><span style={{ width: `${Math.round(pct * 100)}%` }} /></div>
                          <div className="small">{Math.round(pct * 100)}% · {remaining(end - now)} · done about {dateTime(j.finish)}</div>
                        </div>
                      );
                    })}
                    <div className="ams-row small">
                      {[1, 2, 3, 4].map((n) => {
                        const s = data.spools.find((x) => x.printer_id === p.id && x.ams_slot === n);
                        return (
                          <span key={n} className={`ams-chip ${s && Number(s.grams_left) < 100 ? 'low' : ''}`} title={s ? `${s.spool_no}: ${Number(s.grams_left)} g left` : 'Empty slot'}>
                            {s ? `${s.item?.color ?? s.item?.name} ${Math.round(Number(s.grams_left))} g` : '—'}
                          </span>
                        );
                      })}
                    </div>
                    {st && (
                      <>
                        <div className="printer-stats small">
                          <span>Last 30 days: <strong>{st.jobs}</strong> jobs</span>
                          <span>Utilization <strong>{pctText(st.utilization)}</strong></span>
                          <span className={Number(st.scrap_rate) >= 0.08 ? 'bad' : ''}>Scrap <strong>{pctText(st.scrap_rate)}</strong></span>
                        </div>
                        <ShowMath
                          rows={[
                            { label: 'Busy hours (start → finish of each print, clipped to the 30 days)', value: Number(st.busy_hours).toLocaleString() },
                            { label: 'Utilization = busy hours ÷ (30 × 24 h)', value: pctText(st.utilization) },
                            { label: `Scrap rate = ${Number(st.units_scrapped)} scrapped ÷ ${Number(st.units_started)} started`, value: pctText(st.scrap_rate) },
                          ]}
                        />
                      </>
                    )}
                  </div>
                );
              })}
            </div>
            {running.some((j) => !j.printer_id) && (
              <p className="notice warn">Some running prints have no printer. Open the production order to assign one.</p>
            )}
            <h2>Waiting for a printer ({queued.length})</h2>
            {queued.length === 0 ? (
              <p className="muted">Nothing planned.</p>
            ) : (
              <div className="table-wrap">
                <table className="table">
                  <thead>
                    <tr><th>Order</th><th>Item</th><th className="num">Plates</th><th className="num">Print hours</th><th>Due</th><th /></tr>
                  </thead>
                  <tbody>
                    {queued.map((j) => (
                      <tr key={j.id}>
                        <td><Link to={`/production/${j.id}`}>{j.mo_no}</Link>{j.so_id && <span className="badge">for an order</span>}</td>
                        <td>{j.item?.name}</td>
                        <td className="num">{j.plates}</td>
                        <td className="num">{((j.plates * Number(j.item?.print_minutes ?? 60)) / 60).toFixed(1)}</td>
                        <td>{j.due_date ?? '—'}</td>
                        <td className="num">
                          {idlePrinters.length === 0 ? (
                            <span className="muted small">All printers busy</span>
                          ) : (
                            <div className="start-on">
                              <select
                                aria-label={`Printer for ${j.mo_no}`}
                                value={idlePrinters.some((p) => p.id === rowPrinter[j.id]) ? rowPrinter[j.id] : idlePrinters[0].id}
                                onChange={(e) => setRowPrinter((r) => ({ ...r, [j.id]: e.target.value }))}
                              >
                                {idlePrinters.map((p) => <option key={p.id} value={p.id}>{p.name}</option>)}
                              </select>
                              <button
                                className="btn small"
                                disabled={busy}
                                onClick={() => {
                                  const pid = idlePrinters.some((p) => p.id === rowPrinter[j.id]) ? rowPrinter[j.id] : idlePrinters[0].id;
                                  void fill(idlePrinters.filter((p) => p.id === pid), [j], false);
                                }}
                              >
                                Start
                              </button>
                            </div>
                          )}
                        </td>
                      </tr>
                    ))}
                  </tbody>
                </table>
              </div>
            )}
            <p className="muted small">Failure rate by printer: <Link to="/reports?tab=failures">Reports → Print failures</Link>.</p>
          </>
        );
      })()}
    </div>
  );
}
