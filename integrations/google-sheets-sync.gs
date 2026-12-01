/**
 * Dream Home Enterprises CRM -> Google Sheet mirror.
 *
 * Paste this whole file into the Sheet's Extensions > Apps Script editor.
 * It keeps this Google Sheet as a READ-ONLY copy of the CRM:
 *   - syncNow()        every 5 minutes: checks for changes and rewrites the tabs
 *                      only if something changed (and at least once an hour)
 *   - archiveCopy()    around 1 PM and 9 PM India time: saves a dated .xlsx copy
 *                      in the Drive folder "DHE CRM Backups" (latest 60 kept)
 *   - installTriggers() run ONCE by hand after setup: creates the timers above
 *
 * Script properties needed (Project Settings > Script properties):
 *   SUPABASE_URL   e.g. https://xxxx.supabase.co
 *   SUPABASE_KEY   the publishable (anon) key from js/config.js
 *   SYNC_TOKEN     your secret token. Treat it like a password. Anyone who
 *                  can see it can read all CRM data, so share this Sheet
 *                  as VIEW-ONLY (editors can open this script).
 *
 * Edits typed into the Sheet are overwritten on the next sync and never
 * reach the CRM. Use the CRM to change data.
 */

var TIMEZONE = 'Asia/Kolkata';
var PAGE = 500;                          // rows per request
var FULL_REFRESH_MS = 60 * 60 * 1000;    // rewrite at least hourly
var KEEP_ARCHIVES = 60;                  // 30 days at two copies a day
var ARCHIVE_FOLDER = 'DHE CRM Backups';
var ARCHIVE_PREFIX = 'DHE CRM backup ';

var SHEETS = [
  { key: 'leads', title: 'Leads' },
  { key: 'customers', title: 'Customers' },
  { key: 'followups', title: 'Follow-ups' },
  { key: 'orders', title: 'Orders' },
  { key: 'history', title: 'Edit history' },   // Excel reserves the name "History"
];

// How each column is shown. Anything not listed is plain text.
var DATE_TIME_COLUMNS = ['Created', 'Last updated', 'Archived on', 'Converted on', 'Due', 'Completed on', 'When'];
var DATE_COLUMNS = ['Order date'];
var MONEY_COLUMNS = ['Budget', 'Total', 'Paid', 'Balance'];
var NUMBER_COLUMNS = ['Quantity', 'Entry'];

// ---------------------------------------------------------------------------
// Talking to the CRM database
// ---------------------------------------------------------------------------
function config_() {
  var p = PropertiesService.getScriptProperties();
  var c = { url: p.getProperty('SUPABASE_URL'), key: p.getProperty('SUPABASE_KEY'), token: p.getProperty('SYNC_TOKEN') };
  if (!c.url || !c.key || !c.token) {
    throw new Error('Set the script properties SUPABASE_URL, SUPABASE_KEY and SYNC_TOKEN first.');
  }
  return c;
}

function rpc_(name, body) {
  var c = config_();
  var payload = { p_token: c.token };
  for (var k in body) payload[k] = body[k];
  var res = UrlFetchApp.fetch(c.url.replace(/\/+$/, '') + '/rest/v1/rpc/' + name, {
    method: 'post',
    contentType: 'application/json',
    headers: { apikey: c.key, Authorization: 'Bearer ' + c.key },
    payload: JSON.stringify(payload),
    muteHttpExceptions: true,
  });
  var code = res.getResponseCode();
  var text = res.getContentText();
  if (code < 200 || code >= 300) throw new Error(name + ' failed (HTTP ' + code + '): ' + text.slice(0, 300));
  return text ? JSON.parse(text) : null;
}

function fetchAll_(key) {
  var headers = null;
  var rows = [];
  for (var offset = 0; ; offset += PAGE) {
    var page = rpc_('sheet_rows', { p_sheet: key, p_offset: offset, p_limit: PAGE });
    headers = headers || page.headers;
    rows = rows.concat(page.rows);
    if (page.rows.length < PAGE) break;
  }
  return { headers: headers, rows: rows };
}

// ---------------------------------------------------------------------------
// Turning database values into sheet cells
// ---------------------------------------------------------------------------
function kindOf_(header) {
  if (DATE_TIME_COLUMNS.indexOf(header) >= 0) return 'datetime';
  if (DATE_COLUMNS.indexOf(header) >= 0) return 'date';
  if (MONEY_COLUMNS.indexOf(header) >= 0) return 'money';
  if (NUMBER_COLUMNS.indexOf(header) >= 0) return 'number';
  return 'text';
}

function toCell_(value, kind) {
  if (value === null || value === undefined) return '';
  if (kind === 'datetime') return new Date(value);
  if (kind === 'date') return Utilities.parseDate(String(value), TIMEZONE, 'yyyy-MM-dd');
  if (kind === 'money' || kind === 'number') return Number(value);
  var text = String(value);
  // Text that starts like a formula must never run as one in the Sheet.
  if (/^[=+\-@]/.test(text)) return "'" + text;
  return text;
}

var FORMATS = {
  datetime: 'dd mmm yyyy, h:mm am/pm',
  date: 'dd mmm yyyy',
  money: '"₹"#,##0.00',
  number: '0.##',
  text: '@',
};

function writeSheet_(ss, def, data) {
  var sheet = ss.getSheetByName(def.title) || ss.insertSheet(def.title);
  var kinds = data.headers.map(kindOf_);
  var values = [data.headers].concat(data.rows.map(function (row) {
    return row.map(function (v, i) { return toCell_(v, kinds[i]); });
  }));

  sheet.clearContents();
  var height = Math.max(values.length, 2);
  // Formats first, so text such as phone numbers and IDs stays text.
  kinds.forEach(function (kind, i) {
    sheet.getRange(2, i + 1, height - 1, 1).setNumberFormat(FORMATS[kind]);
  });
  sheet.getRange(1, 1, values.length, data.headers.length).setValues(values);
  sheet.getRange(1, 1, 1, data.headers.length).setFontWeight('bold');
  sheet.setFrozenRows(1);

  // Discourage edits: anyone who tries to type is warned the sheet is a copy.
  if (sheet.getProtections(SpreadsheetApp.ProtectionType.SHEET).length === 0) {
    sheet.protect().setDescription('Copy of the CRM. Edit data in the CRM, not here.').setWarningOnly(true);
  }
}

function writeInfo_(ss, state) {
  var sheet = ss.getSheetByName('Info') || ss.insertSheet('Info', 0);
  var c = state.counts;
  var rows = [
    ['Dream Home Enterprises CRM: read-only copy', ''],
    ['Last updated', new Date()],
    ['Leads', c.leads], ['Customers', c.customers], ['Follow-ups', c.followups],
    ['Orders', c.orders], ['History entries', c.history],
    ['', ''],
    ['This Sheet is rewritten automatically from the CRM. Edits made here are overwritten and never reach the CRM.', ''],
  ];
  sheet.clearContents();
  sheet.getRange(1, 1, rows.length, 2).setValues(rows);
  sheet.getRange('B2').setNumberFormat(FORMATS.datetime);
  sheet.getRange('A1').setFontWeight('bold');
}

// ---------------------------------------------------------------------------
// Sync
// ---------------------------------------------------------------------------
function syncNow() {
  var lock = LockService.getScriptLock();
  if (!lock.tryLock(30000)) return 'busy';   // another run is still working
  try {
    return sync_(false);
  } finally {
    lock.releaseLock();
  }
}

function forceFullSync() {
  var lock = LockService.getScriptLock();
  lock.waitLock(60000);
  try {
    return sync_(true);
  } finally {
    lock.releaseLock();
  }
}

function sync_(force) {
  var ss = SpreadsheetApp.getActiveSpreadsheet();
  var props = PropertiesService.getScriptProperties();
  try {
    // Read the change marker BEFORE copying: anything changed during the copy
    // gives a newer marker, so the next run copies again.
    var state = rpc_('sheet_check', {});
    var lastAudit = Number(props.getProperty('LAST_AUDIT_ID') || -1);
    var lastFull = Number(props.getProperty('LAST_FULL_AT') || 0);
    var changed = state.audit_id !== lastAudit;
    var due = Date.now() - lastFull > FULL_REFRESH_MS;

    if (!force && !changed && !due) {
      rpc_('sheet_record_sync', { p_url: ss.getUrl(), p_audit_id: state.audit_id, p_counts: state.counts, p_wrote: false, p_error: null });
      return 'unchanged';
    }

    SHEETS.forEach(function (def) { writeSheet_(ss, def, fetchAll_(def.key)); });
    writeInfo_(ss, state);
    props.setProperties({ LAST_AUDIT_ID: String(state.audit_id), LAST_FULL_AT: String(Date.now()) });
    rpc_('sheet_record_sync', { p_url: ss.getUrl(), p_audit_id: state.audit_id, p_counts: state.counts, p_wrote: true, p_error: null });
    return 'written';
  } catch (error) {
    // Tell the CRM dashboard something is wrong, if the database is reachable.
    try {
      rpc_('sheet_record_sync', { p_url: ss.getUrl(), p_audit_id: null, p_counts: null, p_wrote: false,
                                  p_error: String(error && error.message || error).slice(0, 500) });
    } catch (ignored) { /* nothing more we can do */ }
    throw error;
  }
}

// ---------------------------------------------------------------------------
// Dated .xlsx copies in Google Drive
// ---------------------------------------------------------------------------
function archiveCopy() {
  forceFullSync();
  var ss = SpreadsheetApp.getActiveSpreadsheet();
  var folder = folder_();
  var url = 'https://docs.google.com/spreadsheets/d/' + ss.getId() + '/export?format=xlsx';
  var res = UrlFetchApp.fetch(url, { headers: { Authorization: 'Bearer ' + ScriptApp.getOAuthToken() }, muteHttpExceptions: true });
  if (res.getResponseCode() !== 200) throw new Error('Excel export failed (HTTP ' + res.getResponseCode() + ')');
  var name = ARCHIVE_PREFIX + Utilities.formatDate(new Date(), TIMEZONE, 'yyyy-MM-dd HHmm') + ' IST.xlsx';
  folder.createFile(res.getBlob().setName(name));
  prune_(folder);
  return name;
}

function folder_() {
  var found = DriveApp.getFoldersByName(ARCHIVE_FOLDER);
  return found.hasNext() ? found.next() : DriveApp.createFolder(ARCHIVE_FOLDER);
}

// Keep the newest KEEP_ARCHIVES copies; older ones go to the Drive bin.
function prune_(folder) {
  var files = [];
  var it = folder.getFiles();
  while (it.hasNext()) {
    var f = it.next();
    if (f.getName().indexOf(ARCHIVE_PREFIX) === 0) files.push(f);
  }
  files.sort(function (a, b) { return b.getDateCreated() - a.getDateCreated(); });
  files.slice(KEEP_ARCHIVES).forEach(function (f) { f.setTrashed(true); });
  return files.length;
}

// ---------------------------------------------------------------------------
// One-time setup: run this by hand once
// ---------------------------------------------------------------------------
function installTriggers() {
  ScriptApp.getProjectTriggers().forEach(function (t) { ScriptApp.deleteTrigger(t); });
  ScriptApp.newTrigger('syncNow').timeBased().everyMinutes(5).create();
  ScriptApp.newTrigger('archiveCopy').timeBased().atHour(13).nearMinute(0).everyDays(1).inTimezone(TIMEZONE).create();
  ScriptApp.newTrigger('archiveCopy').timeBased().atHour(21).nearMinute(0).everyDays(1).inTimezone(TIMEZONE).create();
  return forceFullSync();
}
