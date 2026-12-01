// Backups page: download all data as one Excel file, and (owner only) restore
// from such a file in "update" or "replace everything" mode.
//
// The file layout is the same as the shared Google Sheet, so a copy downloaded
// from either place can be imported. Dates are written and read as India time
// explicitly, never through the browser's own timezone.

import {
  supabase, requireAuth, renderNav, handleError, toast, el, confirmAction,
  LEAD_STATUSES, LEAD_SOURCES, FOLLOWUP_STATUSES, ORDER_STATUSES, ORDER_UNITS,
  normalizePhone, isValidIndianMobile, isValidMoney, istDateString,
} from './app.js';

// Pinned, patched SheetJS from SheetJS's own CDN (the copy on npm/jsDelivr is
// an older version). Loaded only when this page needs it.
const SHEETJS_URL = 'https://cdn.sheetjs.com/xlsx-0.20.3/package/xlsx.mjs';
let XLSX = null;
async function sheetjs() {
  if (!XLSX) XLSX = await import(SHEETJS_URL);
  return XLSX;
}

// Must match import_allowed() in db/schema.sql. This only decides whether the
// restore section is shown; the database enforces it.
const IMPORT_ADMINS = ['minallamohammedsohail@gmail.com'];

const $ = (id) => document.getElementById(id);
const IST_MS = 5.5 * 60 * 60 * 1000;   // India has no daylight saving
const plural = (n, one, many) => `${n} ${n === 1 ? one : many}`;
const DAY_MS = 24 * 60 * 60 * 1000;
const EXCEL_EPOCH = 25569;              // 1970-01-01 as an Excel day number
const UUID = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i;
const MAX_FILE_BYTES = 20 * 1024 * 1024;
const SAFETY_VALID_MS = 30 * 60 * 1000;
const FORMATS = { datetime: 'dd mmm yyyy, h:mm am/pm', date: 'dd mmm yyyy', money: '"₹"#,##0.00' };

// ---------------------------------------------------------------------------
// The file layout. One definition drives both download and import.
// `field` is the database column; `show` builds a read-only display value;
// `ro` columns are written for reading but ignored on import.
// ---------------------------------------------------------------------------
const TABLES = [
  { key: 'leads', title: 'Leads', columns: [
    { h: 'Name', field: 'name', kind: 'text' },
    { h: 'Phone', field: 'phone', kind: 'text' },
    { h: 'Status', field: 'status', kind: 'text' },
    { h: 'Source', field: 'source', kind: 'text' },
    { h: 'Location', field: 'location', kind: 'text' },
    { h: 'Interested product', field: 'interested_product', kind: 'text' },
    { h: 'Requirement', field: 'requirement', kind: 'text' },
    { h: 'Budget', field: 'budget', kind: 'money' },
    { h: 'Notes', field: 'notes', kind: 'text' },
    { h: 'Created', field: 'created_at', kind: 'datetime' },
    { h: 'Last updated', field: 'updated_at', kind: 'datetime', ro: true },
    { h: 'Archived on', field: 'archived_at', kind: 'datetime' },
    { h: 'Converted on', field: 'converted_at', kind: 'datetime' },
    { h: 'ID', field: 'id', kind: 'text' },
  ] },
  { key: 'customers', title: 'Customers', columns: [
    { h: 'Name', field: 'name', kind: 'text' },
    { h: 'Phone', field: 'phone', kind: 'text' },
    { h: 'Location', field: 'location', kind: 'text' },
    { h: 'Notes', field: 'notes', kind: 'text' },
    { h: 'From lead', kind: 'text', ro: true, show: (r, c) => c.leads.get(r.lead_id)?.name },
    { h: 'Created', field: 'created_at', kind: 'datetime' },
    { h: 'Last updated', field: 'updated_at', kind: 'datetime', ro: true },
    { h: 'ID', field: 'id', kind: 'text' },
    { h: 'Lead ID', field: 'lead_id', kind: 'text' },
  ] },
  { key: 'followups', title: 'Follow-ups', columns: [
    { h: 'Due', field: 'scheduled_at', kind: 'datetime' },
    { h: 'Status', field: 'status', kind: 'text' },
    { h: 'For', kind: 'text', ro: true, show: (r, c) => (c.customers.get(r.customer_id) ?? c.leads.get(r.lead_id))?.name },
    { h: 'Type', kind: 'text', ro: true, show: (r) => (r.customer_id ? 'Customer' : 'Lead') },
    { h: 'Phone', kind: 'text', ro: true, show: (r, c) => (c.customers.get(r.customer_id) ?? c.leads.get(r.lead_id))?.phone },
    { h: 'Note', field: 'note', kind: 'text' },
    { h: 'Completed on', field: 'completed_at', kind: 'datetime' },
    { h: 'Created', field: 'created_at', kind: 'datetime' },
    { h: 'Last updated', field: 'updated_at', kind: 'datetime', ro: true },
    { h: 'ID', field: 'id', kind: 'text' },
    { h: 'Lead ID', field: 'lead_id', kind: 'text' },
    { h: 'Customer ID', field: 'customer_id', kind: 'text' },
  ] },
  { key: 'orders', title: 'Orders', columns: [
    { h: 'Order date', field: 'order_date', kind: 'date' },
    { h: 'Customer', kind: 'text', ro: true, show: (r, c) => c.customers.get(r.customer_id)?.name },
    { h: 'Phone', kind: 'text', ro: true, show: (r, c) => c.customers.get(r.customer_id)?.phone },
    { h: 'Description', field: 'description', kind: 'text' },
    { h: 'Quantity', field: 'quantity', kind: 'number' },
    { h: 'Unit', field: 'unit', kind: 'text' },
    { h: 'Total', field: 'total_amount', kind: 'money' },
    { h: 'Paid', field: 'amount_paid', kind: 'money' },
    { h: 'Balance', field: 'balance', kind: 'money', ro: true },
    { h: 'Status', field: 'status', kind: 'text' },
    { h: 'Notes', field: 'notes', kind: 'text' },
    { h: 'Created', field: 'created_at', kind: 'datetime' },
    { h: 'Last updated', field: 'updated_at', kind: 'datetime', ro: true },
    { h: 'ID', field: 'id', kind: 'text' },
    { h: 'Customer ID', field: 'customer_id', kind: 'text' },
    { h: 'Lead ID', field: 'lead_id', kind: 'text' },
  ] },
];
const HISTORY_COLUMNS = ['When', 'Table', 'Action', 'Record', 'Changed fields', 'Changed by', 'Before', 'After', 'Record ID', 'Entry'];

// ---------------------------------------------------------------------------
// Date and value conversion (exported for testing)
// ---------------------------------------------------------------------------
// Timestamp -> Excel day number showing the India wall-clock time.
export function toSerial(iso) {
  return (Date.parse(iso) + IST_MS) / DAY_MS + EXCEL_EPOCH;
}
// "2026-11-30" -> Excel day number for that calendar day.
export function dateToSerial(day) {
  const [y, m, d] = day.split('-').map(Number);
  return Date.UTC(y, m - 1, d) / DAY_MS + EXCEL_EPOCH;
}
// Excel day number (India wall-clock) -> exact timestamp, to the millisecond.
export function serialToIso(serial) {
  return new Date(Math.round((serial - EXCEL_EPOCH) * DAY_MS) - IST_MS).toISOString();
}
export function serialToDay(serial) {
  return new Date(Math.round((Math.floor(serial + 1e-9) - EXCEL_EPOCH) * DAY_MS)).toISOString().slice(0, 10);
}

// A text cell as it should be stored. Undoes the leading apostrophe a
// spreadsheet may keep on text that looks like a formula.
export function cleanText(value) {
  if (value === null || value === undefined) return null;
  let text = typeof value === 'number' ? String(value) : String(value).trim();
  if (/^'[=+\-@]/.test(text)) text = text.slice(1);
  return text === '' ? null : text;
}

function readDateTime(value) {
  if (value === null || value === undefined || value === '') return { ok: true, v: null };
  let iso = null;
  if (typeof value === 'number' && Number.isFinite(value)) iso = serialToIso(value);
  else if (typeof value === 'string' && /^\d{4}-\d{2}-\d{2}[T ]\d{2}:\d{2}/.test(value.trim())) {
    const t = Date.parse(value.trim());
    if (!Number.isNaN(t)) iso = new Date(t).toISOString();
  }
  if (!iso) return { ok: false };
  const year = Number(iso.slice(0, 4));
  return year >= 2000 && year <= 2100 ? { ok: true, v: iso } : { ok: false };
}

function readDay(value) {
  if (value === null || value === undefined || value === '') return { ok: true, v: null };
  if (typeof value === 'number' && Number.isFinite(value)) return { ok: true, v: serialToDay(value) };
  if (typeof value === 'string' && /^\d{4}-\d{2}-\d{2}$/.test(value.trim())) {
    const day = value.trim();
    const check = new Date(`${day}T00:00:00Z`);
    if (!Number.isNaN(check.getTime()) && check.toISOString().slice(0, 10) === day) return { ok: true, v: day };
  }
  return { ok: false };
}

function readMoney(value) {
  if (value === null || value === undefined || value === '') return { ok: true, v: null };
  if (typeof value === 'number') {
    const paise = Math.round(value * 100);
    if (!Number.isFinite(value) || value < 0 || Math.abs(value * 100 - paise) > 1e-6 || value >= 1e10) return { ok: false };
    return { ok: true, v: paise / 100 };
  }
  const text = String(value).trim().replace(/[₹,\s]/g, '');
  return isValidMoney(text) ? { ok: true, v: Number(text) } : { ok: false };
}

// ---------------------------------------------------------------------------
// Download
// ---------------------------------------------------------------------------
async function fetchAll(table, columns, orderBy) {
  const rows = [];
  for (let from = 0; ; from += 1000) {
    let query = supabase.from(table).select(columns);
    for (const col of orderBy) query = query.order(col, { ascending: true });
    const { data, error } = await query.range(from, from + 999);
    if (error) throw error;
    rows.push(...data);
    if (data.length < 1000) break;
  }
  return rows;
}

async function loadEverything() {
  const [leads, customers, followups, orders, history] = await Promise.all([
    fetchAll('leads', '*', ['created_at', 'id']),
    fetchAll('customers', '*', ['created_at', 'id']),
    fetchAll('followups', '*', ['created_at', 'id']),
    fetchAll('orders', '*', ['created_at', 'id']),
    fetchAll('audit_log', 'id, changed_at, table_name, action, record_id, changed_fields, changed_by_email, old_data, new_data', ['id']),
  ]);
  return { leads, customers, followups, orders, history };
}

function cellValue(col, row, ctx) {
  const raw = col.show ? col.show(row, ctx) : row[col.field];
  if (raw === null || raw === undefined || raw === '') return null;
  if (col.kind === 'datetime') return toSerial(raw);
  if (col.kind === 'date') return dateToSerial(raw);
  if (col.kind === 'money' || col.kind === 'number') return Number(raw);
  return String(raw);
}

function makeSheet(X, headers, rows, kinds) {
  const sheet = X.utils.aoa_to_sheet([headers, ...rows]);
  kinds.forEach((kind, c) => {
    if (!FORMATS[kind]) return;
    for (let r = 1; r <= rows.length; r++) {
      const cell = sheet[X.utils.encode_cell({ r, c })];
      if (cell && cell.t === 'n') cell.z = FORMATS[kind];
    }
  });
  sheet['!cols'] = headers.map((h) => ({ wch: Math.min(Math.max(h.length + 2, 14), 40) }));
  return sheet;
}

export async function buildWorkbook(data) {
  const X = await sheetjs();
  const book = X.utils.book_new();
  const ctx = { leads: new Map(data.leads.map((r) => [r.id, r])), customers: new Map(data.customers.map((r) => [r.id, r])) };

  const info = X.utils.aoa_to_sheet([
    ['Dream Home Enterprises CRM backup'],
    ['Downloaded', toSerial(new Date().toISOString())],
    ['Leads', data.leads.length], ['Customers', data.customers.length],
    ['Follow-ups', data.followups.length], ['Orders', data.orders.length], ['History entries', data.history.length],
    [],
    ['To restore: CRM > Backups > Restore from a backup. Do not change the ID columns.'],
  ]);
  info.B2.z = FORMATS.datetime;
  info['!cols'] = [{ wch: 28 }, { wch: 24 }];
  X.utils.book_append_sheet(book, info, 'Info');

  for (const table of TABLES) {
    const rows = data[table.key].map((row) => table.columns.map((col) => cellValue(col, row, ctx)));
    X.utils.book_append_sheet(book, makeSheet(X, table.columns.map((c) => c.h), rows, table.columns.map((c) => c.kind)), table.title);
  }

  const historyRows = data.history.map((a) => [
    toSerial(a.changed_at), a.table_name, a.action,
    a.new_data?.name ?? a.old_data?.name ?? a.new_data?.description ?? a.old_data?.description ?? a.new_data?.note ?? a.old_data?.note ?? null,
    (a.changed_fields || []).join(', ') || null, a.changed_by_email,
    a.old_data ? JSON.stringify(a.old_data) : null, a.new_data ? JSON.stringify(a.new_data) : null,
    a.record_id, a.id,
  ]);
  // Excel reserves the sheet name "History", so this one is "Edit history".
  X.utils.book_append_sheet(book, makeSheet(X, HISTORY_COLUMNS, historyRows, ['datetime']), 'Edit history');
  return book;
}

function backupFileName(prefix) {
  const now = new Date();
  const time = new Intl.DateTimeFormat('en-GB', { timeZone: 'Asia/Kolkata', hour: '2-digit', minute: '2-digit', hourCycle: 'h23' })
    .format(now).replace(':', '');
  return `${prefix} ${istDateString(now)} ${time} IST.xlsx`;
}

async function downloadBackup(prefix) {
  const X = await sheetjs();
  const data = await loadEverything();
  const book = await buildWorkbook(data);
  X.writeFile(book, backupFileName(prefix), { compression: true });
  return data;
}

// ---------------------------------------------------------------------------
// Reading and checking a backup file
// ---------------------------------------------------------------------------
const STATE = { parsed: null, current: null, safetyAt: 0, busy: false };

// "a, b, c." without doubling the full stop when the last item ends in one.
function oneOf(list) {
  const text = list.join(', ');
  return text.endsWith('.') ? text : `${text}.`;
}

// Turns the workbook into rows ready for the database, plus a list of problems.
export async function parseWorkbook(book) {
  const X = await sheetjs();
  const errors = [];
  const out = { leads: [], customers: [], followups: [], orders: [] };
  const problem = (title, rowNumber, message) => errors.push(rowNumber ? `${title}, row ${rowNumber}: ${message}` : `${title}: ${message}`);

  for (const table of TABLES) {
    const sheet = book.Sheets[table.title];
    if (!sheet) { problem(table.title, null, 'this sheet is missing from the file.'); continue; }
    const grid = X.utils.sheet_to_json(sheet, { header: 1, raw: true, defval: null, blankrows: false });
    const header = (grid[0] || []).map((h) => (h === null ? '' : String(h).trim()));
    const index = new Map(header.map((h, i) => [h, i]));
    const missing = table.columns.filter((c) => !c.ro && !index.has(c.h)).map((c) => c.h);
    if (missing.length) { problem(table.title, null, `missing columns: ${missing.join(', ')}.`); continue; }

    const seen = new Set();
    grid.slice(1).forEach((cells, i) => {
      const rowNumber = i + 2;
      if (cells.every((v) => v === null || v === '')) return;
      const get = (h) => cells[index.get(h)];
      const record = {};
      let rowOk = true;
      const bad = (message) => { problem(table.title, rowNumber, message); rowOk = false; };

      for (const col of table.columns) {
        if (col.ro) continue;
        const value = get(col.h);
        if (col.kind === 'datetime') {
          const r = readDateTime(value);
          if (!r.ok) bad(`"${col.h}" is not a valid date and time.`); else record[col.field] = r.v;
        } else if (col.kind === 'date') {
          const r = readDay(value);
          if (!r.ok) bad(`"${col.h}" is not a valid date.`); else record[col.field] = r.v;
        } else if (col.kind === 'money') {
          const r = readMoney(value);
          if (!r.ok) bad(`"${col.h}" must be an amount of zero or more with at most 2 decimals.`); else record[col.field] = r.v;
        } else if (col.kind === 'number') {
          const r = readMoney(value);
          if (!r.ok || r.v === 0) bad(`"${col.h}" must be above zero with at most 2 decimals.`); else record[col.field] = r.v;
        } else {
          record[col.field] = cleanText(value);
        }
      }

      // Identity: a blank ID means "new record".
      if (record.id === null) record.id = crypto.randomUUID();
      else if (!UUID.test(record.id)) bad('the ID has been changed and is no longer valid.');
      else if (seen.has(record.id.toLowerCase())) bad('this ID appears twice in the sheet.');
      seen.add(String(record.id).toLowerCase());
      for (const link of ['lead_id', 'customer_id']) {
        if (link in record && record[link] !== null && !UUID.test(record[link])) {
          bad(`"${link === 'lead_id' ? 'Lead ID' : 'Customer ID'}" is not a valid ID.`);
        }
      }

      if (table.key === 'leads' || table.key === 'customers') {
        if (!record.name) bad('Name is required.');
        if (!record.phone || !isValidIndianMobile(record.phone)) bad('Phone must be a 10-digit Indian mobile number.');
        else record.phone = normalizePhone(record.phone);
      }
      if (table.key === 'leads') {
        if (record.status === null) record.status = 'New';
        if (!LEAD_STATUSES.includes(record.status)) bad(`Status "${record.status}" is not one of: ${oneOf(LEAD_STATUSES)}`);
        if (record.source !== null && !LEAD_SOURCES.includes(record.source)) bad(`Source "${record.source}" is not one of: ${oneOf(LEAD_SOURCES)}`);
      }
      if (table.key === 'followups') {
        if (!record.scheduled_at) bad('Due is required.');
        if (record.status === null) record.status = 'Pending';
        if (!FOLLOWUP_STATUSES.includes(record.status)) bad(`Status "${record.status}" is not one of: ${oneOf(FOLLOWUP_STATUSES)}`);
        if (!record.lead_id && !record.customer_id) bad('a follow-up needs a Lead ID or a Customer ID.');
      }
      if (table.key === 'orders') {
        if (!record.customer_id) bad('Customer ID is required.');
        if (!record.order_date) bad('Order date is required.');
        if (!record.description) bad('Description is required.');
        if (record.total_amount === null || record.total_amount <= 0) bad('Total must be above zero.');
        if (record.amount_paid === null) record.amount_paid = 0;
        if (record.status === null) record.status = 'Pending';
        if (!ORDER_STATUSES.includes(record.status)) bad(`Status "${record.status}" is not one of: ${oneOf(ORDER_STATUSES)}`);
        if ((record.quantity === null) !== (record.unit === null)) bad('Quantity and Unit must be given together.');
        if (record.unit !== null && !ORDER_UNITS.includes(record.unit)) bad(`Unit "${record.unit}" is not one of: ${oneOf(ORDER_UNITS)}`);
      }
      if (rowOk) { record._row = rowNumber; out[table.key].push(record); }
    });
  }
  return { data: out, errors };
}

// What the CRM holds now, for checking links and previewing the result.
async function loadCurrentIds() {
  const [leads, customers, followups, orders] = await Promise.all([
    fetchAll('leads', 'id', ['id']), fetchAll('customers', 'id, phone_norm', ['id']),
    fetchAll('followups', 'id', ['id']), fetchAll('orders', 'id', ['id']),
  ]);
  return {
    leads: new Set(leads.map((r) => r.id)), customers: new Set(customers.map((r) => r.id)),
    followups: new Set(followups.map((r) => r.id)), orders: new Set(orders.map((r) => r.id)),
    customerPhones: new Map(customers.map((r) => [r.id, r.phone_norm])),
  };
}

// Checks that depend on the import mode: links between records, and the
// rule that no two customers may share a phone number afterwards.
export function checkAgainst(data, current, mode) {
  const errors = [];
  const keep = mode === 'update';
  const where = keep ? ' or the CRM' : '';
  const has = (table, id) => data[table].some((r) => r.id === id) || (keep && current[table].has(id));

  for (const c of data.customers) {
    if (c.lead_id && !has('leads', c.lead_id)) errors.push(`Customers, row ${c._row}: "Lead ID" points to a lead that is not in the file${where}.`);
  }
  for (const f of data.followups) {
    if (f.lead_id && !has('leads', f.lead_id)) errors.push(`Follow-ups, row ${f._row}: "Lead ID" points to a lead that is not in the file${where}.`);
    if (f.customer_id && !has('customers', f.customer_id)) errors.push(`Follow-ups, row ${f._row}: "Customer ID" points to a customer that is not in the file${where}.`);
  }
  for (const o of data.orders) {
    if (o.customer_id && !has('customers', o.customer_id)) errors.push(`Orders, row ${o._row}: "Customer ID" points to a customer that is not in the file${where}.`);
    if (o.lead_id && !has('leads', o.lead_id)) errors.push(`Orders, row ${o._row}: "Lead ID" points to a lead that is not in the file${where}.`);
  }

  // Customer phone numbers after the import: the current ones (update mode),
  // overwritten by the file's.
  const finalPhones = new Map(keep ? current.customerPhones : []);
  const rowOf = new Map();
  for (const c of data.customers) { finalPhones.set(c.id, c.phone); rowOf.set(c.id, c._row); }
  const owner = new Map();
  for (const [id, phone] of finalPhones) {
    if (owner.has(phone)) {
      const row = rowOf.get(id) ?? rowOf.get(owner.get(phone));
      errors.push(`Customers${row ? `, row ${row}` : ''}: two customers would share the phone number ${phone}.`);
    } else owner.set(phone, id);
  }
  return errors;
}

function preview(data, current, mode) {
  return TABLES.map((table) => {
    const rows = data[table.key];
    if (mode === 'replace') return `${table.title}: ${current[table.key].size} removed, ${rows.length} restored`;
    const existing = rows.filter((r) => current[table.key].has(r.id)).length;
    return `${table.title}: ${rows.length - existing} added, ${existing} overwritten, ${current[table.key].size - existing} untouched`;
  });
}

// ---------------------------------------------------------------------------
// Page behaviour
// ---------------------------------------------------------------------------
function mode() {
  return document.querySelector('input[name="mode"]:checked').value;
}

function listErrors(errors) {
  const shown = errors.slice(0, 50).map((e) => el('li', null, e));
  if (errors.length > 50) shown.push(el('li', null, `…and ${errors.length - 50} more.`));
  $('file-errors').replaceChildren(...shown);
}

// Re-checks everything for the chosen mode and decides whether Import is allowed.
function refresh() {
  const replace = mode() === 'replace';
  $('replace-confirm').hidden = !replace;
  const p = STATE.parsed;
  let reason = '';
  if (!p) {
    reason = 'Choose a backup file first.';
  } else {
    const errors = [...p.errors, ...checkAgainst(p.data, STATE.current, mode())];
    listErrors(errors);
    const total = TABLES.reduce((n, t) => n + p.data[t.key].length, 0);
    $('preview').replaceChildren(...(errors.length ? [] : [
      el('p', 'preview-title', 'If you import now:'),
      ...preview(p.data, STATE.current, mode()).map((line) => el('p', null, line)),
    ]));
    if (errors.length) reason = `Fix the ${errors.length} problem${errors.length === 1 ? '' : 's'} listed above, then choose the file again.`;
    else if (replace && total === 0) reason = 'The file has no records; replacing would empty the CRM.';
    else if (Date.now() - STATE.safetyAt > SAFETY_VALID_MS) reason = 'Download a safety copy first (step 3).';
    else if (replace && $('replace-word').value.trim() !== 'REPLACE') reason = 'Type REPLACE to confirm.';
  }
  $('import-hint').textContent = reason;
  $('import-btn').disabled = Boolean(reason) || STATE.busy;
}

async function onFile() {
  const file = $('file').files[0];
  STATE.parsed = null;
  $('file-errors').replaceChildren();
  $('preview').replaceChildren();
  $('import-result').replaceChildren();
  if (!file) { $('file-summary').textContent = ''; refresh(); return; }
  if (file.size > MAX_FILE_BYTES) { $('file-summary').textContent = 'That file is too large (over 20 MB).'; refresh(); return; }

  $('file-summary').textContent = 'Reading the file…';
  try {
    const X = await sheetjs();
    const book = X.read(await file.arrayBuffer(), { type: 'array', cellDates: false });
    const [parsed, current] = await Promise.all([parseWorkbook(book), loadCurrentIds()]);
    STATE.parsed = parsed;
    STATE.current = current;
    const d = parsed.data;
    $('file-summary').textContent = `${file.name}: ${plural(d.leads.length, 'lead', 'leads')}, ${plural(d.customers.length, 'customer', 'customers')}, `
      + `${plural(d.followups.length, 'follow-up', 'follow-ups')}, ${plural(d.orders.length, 'order', 'orders')}${parsed.errors.length ? ' (plus rows with problems)' : ''}.`;
  } catch (error) {
    handleError(error, { toast: false });
    $('file-summary').textContent = 'This file could not be read as an Excel backup.';
  }
  refresh();
}

async function onSafety() {
  const button = $('safety-btn');
  if (button.disabled) return;
  button.disabled = true;
  button.textContent = 'Preparing…';
  try {
    await downloadBackup('DHE CRM safety copy');
    STATE.safetyAt = Date.now();
    $('safety-note').textContent = 'Safety copy downloaded. Keep it until you have checked the import.';
  } catch (error) {
    $('safety-note').textContent = handleError(error, { toast: false });
  } finally {
    button.disabled = false;
    button.textContent = 'Download safety copy';
    refresh();
  }
}

function importMessage(error) {
  const code = String(error?.code ?? '');
  if (code === '42501') return 'This account is not allowed to import backups.';
  if (code === '23505') return 'Two customers would share a phone number. Nothing was changed.';
  if (code === '23503') return 'A record refers to a lead or customer that does not exist. Nothing was changed.';
  if (code === '23514') return 'A value is not allowed (for example a status, source or unit). Nothing was changed.';
  if (code === '57014') return 'The import took too long and was stopped. Nothing was changed. Try a smaller file.';
  return null;
}

async function onImport() {
  if (STATE.busy || $('import-btn').disabled) return;
  const chosen = mode();
  const replace = chosen === 'replace';
  const ok = await confirmAction(
    replace ? 'Replace everything?' : 'Import this file?',
    replace
      ? 'All current leads, customers, follow-ups and orders will be deleted and replaced with the file. You have a safety copy to undo this.'
      : 'Matching records will be overwritten and new ones added. You have a safety copy to undo this.',
    replace ? 'Replace everything' : 'Import', replace);
  if (!ok) return;

  STATE.busy = true;
  $('import-btn').disabled = true;
  $('import-btn').textContent = 'Importing…';
  $('import-result').replaceChildren();
  try {
    const payload = {};
    for (const t of TABLES) payload[t.key] = STATE.parsed.data[t.key].map(({ _row, ...rest }) => rest);
    const { data, error } = await supabase.rpc('import_backup', { p_mode: chosen, p_data: payload });
    if (error) throw error;

    const lines = [el('p', 'sync-ok', 'Import finished.')];
    for (const t of TABLES) {
      const r = data[t.key];
      const removed = data.removed ? ` (${data.removed[t.key]} removed first)` : '';
      lines.push(el('p', null, `${t.title}: ${r.added} added, ${r.updated} ${replace ? 'restored' : 'overwritten'}${removed}`));
    }
    $('import-result').replaceChildren(...lines);
    toast('Import finished.', 'success');
    // Start over: the file and the safety copy belonged to that import.
    $('file').value = '';
    $('replace-word').value = '';
    STATE.parsed = null;
    STATE.safetyAt = 0;
    $('safety-note').textContent = '';
    $('file-summary').textContent = '';
    $('preview').replaceChildren();
  } catch (error) {
    const special = importMessage(error);
    if (special) console.error(error);
    const message = special ?? handleError(error, { toast: false });
    const detail = error?.details ? [el('p', 'muted', String(error.details))] : [];
    $('import-result').replaceChildren(el('p', 'sync-warn', message), ...detail);
  } finally {
    STATE.busy = false;
    $('import-btn').textContent = 'Import';
    refresh();
  }
}

// ---------------------------------------------------------------------------
// Start-up
// ---------------------------------------------------------------------------
$('download-btn').addEventListener('click', async () => {
  const button = $('download-btn');
  if (button.disabled) return;
  button.disabled = true;
  button.textContent = 'Preparing…';
  $('download-note').textContent = '';
  try {
    const data = await downloadBackup('DHE CRM backup');
    $('download-note').textContent = `Downloaded: ${plural(data.leads.length, 'lead', 'leads')}, ${plural(data.customers.length, 'customer', 'customers')}, `
      + `${plural(data.followups.length, 'follow-up', 'follow-ups')}, ${plural(data.orders.length, 'order', 'orders')}.`;
  } catch (error) {
    $('download-note').textContent = handleError(error, { toast: false });
  } finally {
    button.disabled = false;
    button.textContent = 'Download backup (.xlsx)';
  }
});
$('file').addEventListener('change', onFile);
$('safety-btn').addEventListener('click', onSafety);
$('import-btn').addEventListener('click', onImport);
$('replace-word').addEventListener('input', refresh);
for (const radio of document.querySelectorAll('input[name="mode"]')) radio.addEventListener('change', refresh);

const user = await requireAuth();
if (user) {
  renderNav(user);
  const allowed = IMPORT_ADMINS.includes(String(user.email).toLowerCase());
  $('restore-card').hidden = !allowed;
  $('restore-locked').hidden = allowed;
  refresh();
}
