import { useState, type FormEvent } from 'react';
import { Link } from 'react-router-dom';
import { errorMessage, rpc } from '../../lib/db';
import { unitCost } from '../../lib/format';
import type { Item, ItemSupplier } from '../../lib/types';

export type PriceRow = ItemSupplier & { item: Pick<Item, 'id' | 'name' | 'sku' | 'uom'> };
type PurchasedItem = Pick<Item, 'id' | 'name' | 'sku' | 'uom'>;

interface Draft {
  item_id: string;
  unit_cost: string;
  purchase_uom: string;
  pack: string;
  part_no: string;
  lead: string;
  preferred: boolean;
}

const blank: Draft = { item_id: '', unit_cost: '', purchase_uom: 'ea', pack: '1', part_no: '', lead: '', preferred: false };

/**
 * The items one supplier sells (its price list): add, change or remove. Saved
 * through save_supplier_item / remove_supplier_item (026), which keep exactly
 * one preferred supplier per item — the one suggested orders go to.
 */
export function SupplierItems({
  supplierId,
  quotedLead,
  rows,
  items,
  onChanged,
}: {
  supplierId: string;
  quotedLead: number;
  rows: PriceRow[];
  items: PurchasedItem[];
  onChanged: () => void | Promise<void>;
}) {
  const [draft, setDraft] = useState<Draft>(blank);
  const [editing, setEditing] = useState<string | null>(null);
  const [removing, setRemoving] = useState<string | null>(null);
  const [busy, setBusy] = useState(false);
  const [msg, setMsg] = useState<{ ok: boolean; text: string } | null>(null);

  const sorted = [...rows].sort((a, b) => a.item.name.localeCompare(b.item.name));
  const choices = items.filter((i) => i.id === editing || !rows.some((r) => r.item_id === i.id));
  const item = items.find((i) => i.id === draft.item_id);
  const wasPreferred = rows.some((r) => r.item_id === editing && r.is_preferred);

  const set = <K extends keyof Draft>(k: K, v: Draft[K]) => setDraft({ ...draft, [k]: v });

  function reset() {
    setDraft(blank);
    setEditing(null);
  }

  function edit(r: PriceRow) {
    setEditing(r.item_id);
    setRemoving(null);
    setMsg(null);
    setDraft({
      item_id: r.item_id,
      unit_cost: String(Number(r.unit_cost)),
      purchase_uom: r.purchase_uom,
      pack: String(Number(r.stock_per_purchase_unit)),
      part_no: r.supplier_part_no ?? '',
      lead: r.lead_time_days === null ? '' : String(r.lead_time_days),
      preferred: r.is_preferred,
    });
  }

  async function act(fn: () => Promise<unknown>, done: string) {
    setBusy(true);
    setMsg(null);
    try {
      await fn();
      setMsg({ ok: true, text: done });
      reset();
      setRemoving(null);
      await onChanged();
    } catch (e) {
      setMsg({ ok: false, text: errorMessage(e) });
    } finally {
      setBusy(false);
    }
  }

  function save(e: FormEvent) {
    e.preventDefault();
    void act(
      () =>
        rpc('save_supplier_item', {
          p: {
            supplier_id: supplierId,
            item_id: draft.item_id,
            unit_cost: Number(draft.unit_cost),
            purchase_uom: draft.purchase_uom,
            stock_per_purchase_unit: Number(draft.pack),
            supplier_part_no: draft.part_no.trim() || null,
            lead_time_days: draft.lead === '' ? null : Number(draft.lead),
            is_preferred: draft.preferred,
          },
        }),
      editing ? `Saved ${item?.name}.` : `Added ${item?.name}.`,
    );
  }

  return (
    <div>
      <h2 style={{ marginTop: 0 }}>Items supplied</h2>
      {sorted.length === 0 ? (
        <p className="muted">No items yet. Add what this supplier sells below.</p>
      ) : (
        <div className="table-wrap">
          <table className="table">
            <thead>
              <tr>
                <th>Item</th>
                <th className="num">Price</th>
                <th>Unit</th>
                <th className="num">Lead</th>
                <th></th>
              </tr>
            </thead>
            <tbody>
              {sorted.map((r) => (
                <tr key={r.item_id}>
                  <td>
                    <Link to={`/inventory/item/${r.item_id}`}>{r.item.name}</Link>
                    {r.is_preferred && <span className="badge ok">preferred</span>}
                    {r.supplier_part_no && <div className="muted small">Part {r.supplier_part_no}</div>}
                  </td>
                  <td className="num">{unitCost(r.unit_cost)}</td>
                  <td>
                    {r.purchase_uom}
                    {Number(r.stock_per_purchase_unit) !== 1 && <span className="muted small"> ({Number(r.stock_per_purchase_unit)} {r.item.uom})</span>}
                  </td>
                  <td className="num">{r.lead_time_days ?? quotedLead} d</td>
                  <td className="num">
                    {removing === r.item_id ? (
                      <>
                        <button type="button" className="btn danger" disabled={busy} onClick={() => void act(() => rpc('remove_supplier_item', { p_supplier: supplierId, p_item: r.item_id }), `Removed ${r.item.name}.`)}>
                          Confirm remove
                        </button>{' '}
                        <button type="button" className="btn link" onClick={() => setRemoving(null)}>Keep</button>
                      </>
                    ) : (
                      <>
                        <button type="button" className="btn link" disabled={busy} onClick={() => edit(r)}>Edit</button>{' '}
                        <button type="button" className="btn link" disabled={busy} onClick={() => { reset(); setRemoving(r.item_id); }}>Remove</button>
                      </>
                    )}
                  </td>
                </tr>
              ))}
            </tbody>
          </table>
        </div>
      )}

      <form className="form card" onSubmit={save} style={{ marginTop: '0.75rem' }}>
        <strong>{editing ? 'Change item' : 'Add an item'}</strong>
        <label>
          Item
          <select value={draft.item_id} onChange={(e) => set('item_id', e.target.value)} disabled={editing !== null} required>
            <option value="">Choose a purchased item…</option>
            {choices.map((i) => (
              <option key={i.id} value={i.id}>{i.name}</option>
            ))}
          </select>
        </label>
        <div className="form-row">
          <label>
            Price per purchase unit ($)
            <input type="number" min="0" step="any" value={draft.unit_cost} onChange={(e) => set('unit_cost', e.target.value)} required />
          </label>
          <label>
            Bought as
            <input value={draft.purchase_uom} onChange={(e) => set('purchase_uom', e.target.value)} placeholder="ea, spool, tube…" required />
          </label>
          <label>
            {item?.uom === 'g' ? 'Grams in one' : 'Pieces in one'}
            <input type="number" min="0.0001" step="any" value={draft.pack} onChange={(e) => set('pack', e.target.value)} required />
          </label>
        </div>
        <div className="form-row">
          <label>
            Supplier part no. (optional)
            <input value={draft.part_no} onChange={(e) => set('part_no', e.target.value)} />
          </label>
          <label>
            Lead time in days (optional)
            <input type="number" min="0" step="1" value={draft.lead} onChange={(e) => set('lead', e.target.value)} placeholder={`Quoted: ${quotedLead}`} />
          </label>
          <label className="check">
            <input type="checkbox" checked={draft.preferred} disabled={wasPreferred} onChange={(e) => set('preferred', e.target.checked)} />
            Preferred supplier for this item
          </label>
        </div>
        <p className="muted small" style={{ margin: 0 }}>
          Suggested orders go to an item's preferred supplier. To move the preference, tick this box on the other supplier.
        </p>
        {msg && <div className={`notice ${msg.ok ? 'ok' : 'error'}`}>{msg.text}</div>}
        <div className="page-actions">
          <button className="btn primary" disabled={busy}>{busy ? 'Saving…' : editing ? 'Save item' : 'Add item'}</button>
          {editing && <button type="button" className="btn link" onClick={reset}>Cancel</button>}
        </div>
      </form>
    </div>
  );
}
