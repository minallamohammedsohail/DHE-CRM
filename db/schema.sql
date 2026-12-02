-- =====================================================================
-- Tile Business CRM — database schema
-- =====================================================================
-- Target:   Supabase (PostgreSQL 15+)
-- Timezone: business timezone is Asia/Kolkata; all timestamps stored as
--           timestamptz (UTC) and converted for display/boundaries.
-- Money:    numeric(12,2). Never floating point.
--
-- This file is the authoritative record of the schema. The schema must
-- never exist only inside the Supabase dashboard.
--
-- HOW TO APPLY
--   Supabase dashboard -> SQL Editor -> paste this whole file -> Run.
--   It is idempotent: safe to run more than once.
--
-- ORDER MATTERS: every table has RLS enabled in the same block that
-- creates it, so no table is ever reachable unprotected.
-- =====================================================================


-- ---------------------------------------------------------------------
-- 0. Helper function: maintain updated_at
-- ---------------------------------------------------------------------
-- search_path is pinned to '' so the function cannot be hijacked by a
-- schema placed earlier on a caller's search_path.

create or replace function public.set_updated_at()
returns trigger
language plpgsql
security invoker
set search_path = ''
as $$
begin
  new.updated_at := now();
  return new;
end;
$$;

comment on function public.set_updated_at() is
  'BEFORE UPDATE trigger: stamps updated_at = now(). Clients never set it.';


-- =====================================================================
-- 1. LEADS
-- =====================================================================

create table if not exists public.leads (
  id                 uuid primary key default gen_random_uuid(),
  name               text not null check (length(btrim(name)) > 0),
  phone              text not null check (length(btrim(phone)) > 0),
  -- Normalised digits-only form, maintained by the database.
  -- Used for search and duplicate detection. regexp_replace is immutable,
  -- which a generated column requires.
  phone_norm         text generated always as
                       (regexp_replace(phone, '\D', '', 'g')) stored,
  location           text,
  source             text,
  requirement        text,
  interested_product text,
  budget             numeric(12,2) check (budget is null or budget >= 0),
  status             text not null default 'New'
                       check (status in ('New','Contacted','Interested',
                                         'Site Visit','Negotiation',
                                         'Converted','Lost')),
  notes              text,
  -- Leads are archived, never hard-deleted from the UI. NULL = active.
  archived_at        timestamptz,
  created_at         timestamptz not null default now(),
  created_by         uuid references auth.users(id) on delete set null
                       default auth.uid(),
  updated_at         timestamptz not null default now()
);

comment on table  public.leads             is 'Enquiries and prospects. Archived via archived_at, never deleted.';
comment on column public.leads.phone_norm  is 'Digits only, generated. For search and dedupe.';
comment on column public.leads.archived_at is 'NULL = active. Set by archive, cleared by restore.';

-- Lead source is a fixed list so the filter dropdown stays clean. NULL is
-- allowed (source is optional). The same list lives in LEAD_SOURCES in
-- js/app.js; the two must always agree.
alter table public.leads drop constraint if exists leads_source_check;
alter table public.leads add constraint leads_source_check
  check (source is null or source in ('Walk-in','Referral','Phone',
                                      'WhatsApp','Instagram','Website','Other'));

-- When a lead was converted to a customer. Set by the app at conversion; used
-- by the dashboard's "leads converted this month". NULL for leads that have
-- not been converted. (updated_at cannot be used: it moves on any later edit.)
alter table public.leads add column if not exists converted_at timestamptz;
comment on column public.leads.converted_at is 'Set when the lead is converted to a customer.';
-- Fill in any lead that was already marked Converted before this column existed.
update public.leads set converted_at = updated_at
 where status = 'Converted' and converted_at is null;

drop trigger if exists leads_set_updated_at on public.leads;
create trigger leads_set_updated_at
  before update on public.leads
  for each row execute function public.set_updated_at();

create index if not exists leads_status_idx      on public.leads (status);
create index if not exists leads_created_at_idx  on public.leads (created_at desc);
create index if not exists leads_phone_norm_idx  on public.leads (phone_norm);
-- Partial index for the default list, which always filters to active leads.
create index if not exists leads_active_idx      on public.leads (created_at desc)
  where archived_at is null;

alter table public.leads enable row level security;

drop policy if exists "leads: authenticated full access" on public.leads;
create policy "leads: authenticated full access"
  on public.leads for all
  to authenticated
  using (true) with check (true);


-- =====================================================================
-- 2. CUSTOMERS
-- =====================================================================

create table if not exists public.customers (
  id          uuid primary key default gen_random_uuid(),
  lead_id     uuid references public.leads(id) on delete set null,
  name        text not null check (length(btrim(name)) > 0),
  phone       text not null check (length(btrim(phone)) > 0),
  phone_norm  text generated always as
                (regexp_replace(phone, '\D', '', 'g')) stored,
  location    text,
  notes       text,
  created_at  timestamptz not null default now(),
  created_by  uuid references auth.users(id) on delete set null
                default auth.uid(),
  updated_at  timestamptz not null default now()
);

comment on table public.customers is
  'Converted leads and manually added customers. Deduplicated by phone_norm.';

drop trigger if exists customers_set_updated_at on public.customers;
create trigger customers_set_updated_at
  before update on public.customers
  for each row execute function public.set_updated_at();

-- Duplicate prevention is enforced by the DATABASE, not by a client-side
-- check, which would race under concurrent submits.
create unique index if not exists customers_phone_norm_key
  on public.customers (phone_norm);

create index if not exists customers_lead_id_idx on public.customers (lead_id);

alter table public.customers enable row level security;

drop policy if exists "customers: authenticated full access" on public.customers;
create policy "customers: authenticated full access"
  on public.customers for all
  to authenticated
  using (true) with check (true);


-- =====================================================================
-- 3. FOLLOWUPS
-- =====================================================================

create table if not exists public.followups (
  id           uuid primary key default gen_random_uuid(),
  lead_id      uuid references public.leads(id)     on delete cascade,
  customer_id  uuid references public.customers(id) on delete cascade,
  scheduled_at timestamptz not null,
  note         text,
  status       text not null default 'Pending'
                 check (status in ('Pending','Completed','Cancelled')),
  completed_at timestamptz,
  created_at   timestamptz not null default now(),
  created_by   uuid references auth.users(id) on delete set null
                 default auth.uid(),
  updated_at   timestamptz not null default now(),
  -- A follow-up without a parent is meaningless.
  constraint followups_has_parent
    check (lead_id is not null or customer_id is not null)
);

comment on table public.followups is
  'Scheduled follow-ups against a lead or a customer. Must have one parent.';

drop trigger if exists followups_set_updated_at on public.followups;
create trigger followups_set_updated_at
  before update on public.followups
  for each row execute function public.set_updated_at();

-- Serves the today / overdue / upcoming queries.
create index if not exists followups_status_scheduled_idx
  on public.followups (status, scheduled_at);
create index if not exists followups_lead_id_idx     on public.followups (lead_id);
create index if not exists followups_customer_id_idx on public.followups (customer_id);

alter table public.followups enable row level security;

drop policy if exists "followups: authenticated full access" on public.followups;
create policy "followups: authenticated full access"
  on public.followups for all
  to authenticated
  using (true) with check (true);


-- =====================================================================
-- 4. ORDERS
-- =====================================================================

create table if not exists public.orders (
  id           uuid primary key default gen_random_uuid(),
  -- RESTRICT: an order must never lose its customer. Revenue history is
  -- protected even against a delete run in the Supabase dashboard.
  customer_id  uuid not null references public.customers(id) on delete restrict,
  lead_id      uuid references public.leads(id) on delete set null,
  order_date   date not null default (now() at time zone 'Asia/Kolkata')::date,
  description  text,
  quantity     numeric(12,2) check (quantity is null or quantity > 0),
  unit         text,
  total_amount numeric(12,2) not null default 0 check (total_amount >= 0),
  amount_paid  numeric(12,2) not null default 0 check (amount_paid  >= 0),
  -- Outstanding amount. Single definition; never recomputed in JavaScript.
  -- No upper bound on amount_paid: advances and overpayments are allowed,
  -- so balance may be negative (open question O2, default applied).
  balance      numeric(12,2) generated always as
                 (total_amount - amount_paid) stored,
  status       text not null default 'Pending'
                 check (status in ('Pending','Confirmed','Delivered','Cancelled')),
  notes        text,
  created_at   timestamptz not null default now(),
  created_by   uuid references auth.users(id) on delete set null
                 default auth.uid(),
  updated_at   timestamptz not null default now()
);

comment on table  public.orders         is 'Customer orders and revenue.';
comment on column public.orders.balance is 'Generated: total_amount - amount_paid. May be negative on overpayment.';

-- Unit is a fixed list so the form dropdown stays clean. NULL is allowed
-- (quantity and unit are optional, but the app requires them together). The
-- same list lives in ORDER_UNITS in js/app.js; the two must always agree.
alter table public.orders drop constraint if exists orders_unit_check;
alter table public.orders add constraint orders_unit_check
  check (unit is null or unit in ('Box','Piece','Sq. ft.'));

drop trigger if exists orders_set_updated_at on public.orders;
create trigger orders_set_updated_at
  before update on public.orders
  for each row execute function public.set_updated_at();

create index if not exists orders_customer_id_idx on public.orders (customer_id);
create index if not exists orders_order_date_idx  on public.orders (order_date desc);

alter table public.orders enable row level security;

drop policy if exists "orders: authenticated full access" on public.orders;
create policy "orders: authenticated full access"
  on public.orders for all
  to authenticated
  using (true) with check (true);


-- =====================================================================
-- 5. LOCK OUT THE anon ROLE
-- =====================================================================
-- RLS with no anon policy already denies everything. This revoke is
-- belt-and-braces: it removes the table grants Supabase gives anon by
-- default, so a future policy added carelessly cannot expose data.

revoke all on public.leads     from anon;
revoke all on public.customers from anon;
revoke all on public.followups from anon;
revoke all on public.orders    from anon;

-- Authenticated users need the grants; RLS policies above do the gating.
grant select, insert, update, delete
  on public.leads, public.customers, public.followups, public.orders
  to authenticated;


-- =====================================================================
-- 6. VERIFICATION
-- =====================================================================
-- Run these after applying. Both must return what the comment says.

-- 6a. Every table must show rowsecurity = true.
--
-- select tablename, rowsecurity
--   from pg_tables
--  where schemaname = 'public'
--    and tablename in ('leads','customers','followups','orders');

-- 6b. Exactly one policy per table, for the authenticated role.
--
-- select tablename, policyname, roles, cmd
--   from pg_policies
--  where schemaname = 'public'
--  order by tablename;

-- 6c. Generated columns and defaults behave as expected.
--     Run inside a transaction and roll back so no test data persists.
--
-- begin;
--   insert into public.leads (name, phone) values ('Test', '+91 98765-43210')
--     returning phone_norm, status, archived_at;   -- 919876543210 | New | null
--   insert into public.customers (name, phone) values ('Test', '098765 43210')
--     returning phone_norm;                        -- 09876543210
-- rollback;
--
-- RULE: the client's normalizePhone() helper runs BEFORE every insert and
-- update, so `phone` always stores the canonical 10-digit Indian mobile
-- number (no +91, no 0, no spaces). phone_norm is then identical to it.
-- The unique index on customers.phone_norm only prevents duplicates while
-- that rule holds: '9876543210' and '+919876543210' would otherwise be two
-- different normalised values and both would be accepted.

-- =====================================================================
-- End of schema.
-- =====================================================================


-- =====================================================================
-- 7. EDIT HISTORY (audit log)
-- =====================================================================
-- Every insert, update and delete on the four business tables is recorded
-- automatically by a trigger: who, when, and the full row before and after.
-- The app can read history but nobody can write, change or delete it through
-- the API; only the trigger adds rows. Changes made directly in the Supabase
-- dashboard are recorded too (with no user attached).

create table if not exists public.audit_log (
  id               bigint generated always as identity primary key,
  table_name       text not null
                     check (table_name in ('leads','customers','followups','orders')),
  record_id        uuid not null,
  action           text not null check (action in ('INSERT','UPDATE','DELETE')),
  changed_at       timestamptz not null default now(),
  changed_by       uuid,   -- auth.uid(); NULL when changed outside the app
  changed_by_email text,   -- copied at the time, so it survives user deletion
  old_data         jsonb,  -- NULL for INSERT
  new_data         jsonb,  -- NULL for DELETE
  changed_fields   text[]  -- for UPDATE: the columns whose value changed
);

comment on table public.audit_log is
  'Append-only edit history for leads, customers, followups and orders. Written only by trigger.';

create index if not exists audit_log_record_idx
  on public.audit_log (table_name, record_id, changed_at desc);
create index if not exists audit_log_changed_at_idx
  on public.audit_log (changed_at desc);

alter table public.audit_log enable row level security;

drop policy if exists "audit_log: authenticated read" on public.audit_log;
create policy "audit_log: authenticated read"
  on public.audit_log for select
  to authenticated
  using (true);

-- Read-only for signed-in users; nothing at all for anon. (Supabase grants
-- all privileges on new tables by default, so revoke explicitly.)
revoke all on public.audit_log from anon;
revoke all on public.audit_log from authenticated;
grant select on public.audit_log to authenticated;

create or replace function public.audit_row_change()
returns trigger
language plpgsql
security definer          -- writes to audit_log, which users cannot write to
set search_path = ''
as $$
declare
  v_old    jsonb;
  v_new    jsonb;
  v_id     uuid;
  v_fields text[];
begin
  if tg_op = 'INSERT' then
    v_new := to_jsonb(new);
    v_id  := new.id;
  elsif tg_op = 'DELETE' then
    v_old := to_jsonb(old);
    v_id  := old.id;
  else
    v_old := to_jsonb(old);
    v_new := to_jsonb(new);
    v_id  := new.id;
    -- Which columns really changed? updated_at always moves and phone_norm
    -- follows phone, so neither counts as a change on its own.
    select coalesce(array_agg(n.key order by n.key), '{}')
      into v_fields
      from jsonb_each(v_new) as n
     where n.value is distinct from (v_old -> n.key)
       and n.key not in ('updated_at', 'phone_norm');
    if cardinality(v_fields) = 0 then
      return null;  -- a save that changed nothing is not history
    end if;
  end if;

  insert into public.audit_log
    (table_name, record_id, action, changed_by, changed_by_email,
     old_data, new_data, changed_fields)
  values
    (tg_table_name, v_id, tg_op, auth.uid(), auth.jwt() ->> 'email',
     v_old, v_new, v_fields);

  return null;  -- AFTER trigger: return value is ignored
end;
$$;

revoke all on function public.audit_row_change() from public, anon, authenticated;

drop trigger if exists leads_audit on public.leads;
create trigger leads_audit after insert or update or delete on public.leads
  for each row execute function public.audit_row_change();

drop trigger if exists customers_audit on public.customers;
create trigger customers_audit after insert or update or delete on public.customers
  for each row execute function public.audit_row_change();

drop trigger if exists followups_audit on public.followups;
create trigger followups_audit after insert or update or delete on public.followups
  for each row execute function public.audit_row_change();

drop trigger if exists orders_audit on public.orders;
create trigger orders_audit after insert or update or delete on public.orders
  for each row execute function public.audit_row_change();


-- =====================================================================
-- 8. GOOGLE SHEET MIRROR (read-only copy kept in Google Drive)
-- =====================================================================
-- A Google Apps Script inside the shared Sheet calls the three functions
-- below with a long secret token. Only the token's SHA-256 hash is stored
-- here, and it is never readable through the API. With no hash set, every
-- token is refused. To set or replace the token (this also revokes the old
-- one):
--   update public.sync_status set token_hash = '<sha256 hex of the token>' where id = 1;
--
-- Signed-out visitors still cannot read any table directly; the only extra
-- access is through these functions, and only with the token.

create table if not exists public.sync_status (
  id              smallint primary key default 1 check (id = 1),
  token_hash      text,         -- never granted to any API role
  spreadsheet_url text,
  last_checked_at timestamptz,  -- last time the Sheet checked for changes
  last_written_at timestamptz,  -- last time the Sheet was rewritten
  last_audit_id   bigint,       -- newest history entry copied to the Sheet
  row_counts      jsonb,
  last_error      text
);
insert into public.sync_status (id) values (1) on conflict (id) do nothing;

alter table public.sync_status enable row level security;
drop policy if exists "sync_status: authenticated read" on public.sync_status;
create policy "sync_status: authenticated read" on public.sync_status
  for select to authenticated using (true);
revoke all on public.sync_status from anon, authenticated;
-- Column-level grant: token_hash is deliberately left out.
grant select (id, spreadsheet_url, last_checked_at, last_written_at, last_audit_id, row_counts, last_error)
  on public.sync_status to authenticated;

create or replace function public.sheet_token_ok(p_token text)
returns boolean
language sql
stable
security definer
set search_path = ''
as $$
  select coalesce(
    p_token is not null
    and length(p_token) >= 32
    and encode(sha256(convert_to(p_token, 'UTF8')), 'hex')
        = (select token_hash from public.sync_status where id = 1),
    false);
$$;
revoke all on function public.sheet_token_ok(text) from public, anon, authenticated;

-- What has changed? Every change writes an audit_log row, so the newest
-- audit id is an exact "something changed" signal.
create or replace function public.sheet_check(p_token text)
returns json
language plpgsql
stable
security definer
set search_path = ''
as $$
begin
  if not public.sheet_token_ok(p_token) then
    raise exception 'invalid sync token' using errcode = '28000';
  end if;
  return json_build_object(
    'audit_id', (select coalesce(max(id), 0) from public.audit_log),
    'counts', json_build_object(
      'leads',     (select count(*) from public.leads),
      'customers', (select count(*) from public.customers),
      'followups', (select count(*) from public.followups),
      'orders',    (select count(*) from public.orders),
      'history',   (select count(*) from public.audit_log)));
end;
$$;

-- One page of one sheet: { headers: [...], rows: [[...], ...] }.
-- Readable names are included next to raw values; IDs come last so a
-- downloaded copy can be imported back into the CRM.
create or replace function public.sheet_rows(p_token text, p_sheet text, p_offset int, p_limit int)
returns json
language plpgsql
stable
security definer
set search_path = ''
as $$
declare
  v_off int := greatest(coalesce(p_offset, 0), 0);
  v_lim int := least(greatest(coalesce(p_limit, 500), 1), 1000);
  v_rows json;
  v_headers json;
begin
  if not public.sheet_token_ok(p_token) then
    raise exception 'invalid sync token' using errcode = '28000';
  end if;

  if p_sheet = 'leads' then
    v_headers := json_build_array('Name','Phone','Status','Source','Location','Interested product',
      'Requirement','Budget','Notes','Created','Last updated','Archived on','Converted on','ID');
    select json_agg(json_build_array(l.name, l.phone, l.status, l.source, l.location, l.interested_product,
             l.requirement, l.budget, l.notes, l.created_at, l.updated_at, l.archived_at, l.converted_at, l.id)
             order by l.created_at, l.id)
      into v_rows
      from (select * from public.leads order by created_at, id offset v_off limit v_lim) l;

  elsif p_sheet = 'customers' then
    v_headers := json_build_array('Name','Phone','Location','Notes','From lead','Created','Last updated','ID','Lead ID');
    select json_agg(json_build_array(c.name, c.phone, c.location, c.notes, lead.name, c.created_at, c.updated_at,
             c.id, c.lead_id) order by c.created_at, c.id)
      into v_rows
      from (select * from public.customers order by created_at, id offset v_off limit v_lim) c
      left join public.leads lead on lead.id = c.lead_id;

  elsif p_sheet = 'followups' then
    v_headers := json_build_array('Due','Status','For','Type','Phone','Note','Completed on','Created','Last updated',
      'ID','Lead ID','Customer ID');
    select json_agg(json_build_array(f.scheduled_at, f.status, coalesce(cu.name, le.name),
             case when f.customer_id is not null then 'Customer' else 'Lead' end,
             coalesce(cu.phone, le.phone), f.note, f.completed_at, f.created_at, f.updated_at,
             f.id, f.lead_id, f.customer_id) order by f.created_at, f.id)
      into v_rows
      from (select * from public.followups order by created_at, id offset v_off limit v_lim) f
      left join public.customers cu on cu.id = f.customer_id
      left join public.leads le on le.id = f.lead_id;

  elsif p_sheet = 'orders' then
    v_headers := json_build_array('Order date','Customer','Phone','Description','Quantity','Unit','Total','Paid',
      'Balance','Status','Notes','Created','Last updated','ID','Customer ID','Lead ID');
    select json_agg(json_build_array(o.order_date, cu.name, cu.phone, o.description, o.quantity, o.unit,
             o.total_amount, o.amount_paid, o.balance, o.status, o.notes, o.created_at, o.updated_at,
             o.id, o.customer_id, o.lead_id) order by o.created_at, o.id)
      into v_rows
      from (select * from public.orders order by created_at, id offset v_off limit v_lim) o
      left join public.customers cu on cu.id = o.customer_id;

  elsif p_sheet = 'history' then
    v_headers := json_build_array('When','Table','Action','Record','Changed fields','Changed by','Before','After',
      'Record ID','Entry');
    select json_agg(json_build_array(a.changed_at, a.table_name, a.action,
             coalesce(a.new_data ->> 'name', a.old_data ->> 'name',
                      a.new_data ->> 'description', a.old_data ->> 'description',
                      a.new_data ->> 'note', a.old_data ->> 'note'),
             array_to_string(a.changed_fields, ', '), a.changed_by_email,
             a.old_data::text, a.new_data::text, a.record_id, a.id) order by a.id)
      into v_rows
      from (select * from public.audit_log order by id offset v_off limit v_lim) a;

  else
    raise exception 'unknown sheet %', p_sheet using errcode = '22023';
  end if;

  return json_build_object('headers', v_headers, 'rows', coalesce(v_rows, '[]'::json));
end;
$$;

-- The Sheet reports in after every check so the dashboard can show it.
create or replace function public.sheet_record_sync(
  p_token text, p_url text, p_audit_id bigint, p_counts json, p_wrote boolean, p_error text)
returns void
language plpgsql
security definer
set search_path = ''
as $$
begin
  if not public.sheet_token_ok(p_token) then
    raise exception 'invalid sync token' using errcode = '28000';
  end if;
  -- Only ever link the dashboard to a Google Sheet.
  if p_url is not null and p_url !~ '^https://docs\.google\.com/spreadsheets/d/[A-Za-z0-9_-]+' then
    raise exception 'not a Google Sheets address' using errcode = '22023';
  end if;
  update public.sync_status
     set last_checked_at = now(),
         last_written_at = case when p_wrote then now() else last_written_at end,
         spreadsheet_url = coalesce(p_url, spreadsheet_url),
         last_audit_id   = coalesce(p_audit_id, last_audit_id),
         row_counts      = coalesce(p_counts::jsonb, row_counts),
         last_error      = left(p_error, 500)
   where id = 1;
end;
$$;

revoke all on function public.sheet_check(text) from public, authenticated;
revoke all on function public.sheet_rows(text, text, int, int) from public, authenticated;
revoke all on function public.sheet_record_sync(text, text, bigint, json, boolean, text) from public, authenticated;
grant execute on function public.sheet_check(text) to anon;
grant execute on function public.sheet_rows(text, text, int, int) to anon;
grant execute on function public.sheet_record_sync(text, text, bigint, json, boolean, text) to anon;


-- =====================================================================
-- 9. IMPORT / RESTORE FROM A BACKUP FILE
-- =====================================================================
-- The Backups page reads an Excel backup in the browser, checks it, and sends
-- the rows here. Everything happens in ONE transaction: if any row fails, the
-- database is left exactly as it was. Every change is recorded in audit_log
-- under the importing user, like any other edit.
--
-- Who may import: the emails listed in import_allowed(). To change them,
-- edit the list and re-run that function (and IMPORT_ADMINS in js/backups.js,
-- which only decides whether the import section is shown).
--
-- Note: in this shared-data design every signed-in user can already edit and
-- delete records through the app's normal API. This gate stops other users
-- from running a bulk restore; it is not a full permission system.

create or replace function public.import_allowed()
returns boolean
language sql
stable
security invoker
set search_path = ''
as $$
  select coalesce(lower(auth.jwt() ->> 'email') in ('minallamohammedsohail@gmail.com'), false);
$$;

create or replace function public.import_backup(p_mode text, p_data jsonb)
returns json
language plpgsql
security invoker        -- runs with the importing user's own rights and RLS
set search_path = ''
as $$
declare
  v_removed json;
  v_ins int; v_upd int;
  v_result jsonb := '{}'::jsonb;
  v_total int;
begin
  if not public.import_allowed() then
    raise exception 'This account is not allowed to import backups.' using errcode = '42501';
  end if;
  if p_mode not in ('update', 'replace') then
    raise exception 'unknown import mode %', p_mode using errcode = '22023';
  end if;
  -- "is distinct from" (not <>): a MISSING section gives NULL, and NULL <> 'array'
  -- is not true, which would let incomplete data through.
  if jsonb_typeof(p_data -> 'leads') is distinct from 'array'
     or jsonb_typeof(p_data -> 'customers') is distinct from 'array'
     or jsonb_typeof(p_data -> 'followups') is distinct from 'array'
     or jsonb_typeof(p_data -> 'orders') is distinct from 'array' then
    raise exception 'backup data is incomplete' using errcode = '22023';
  end if;

  v_total := jsonb_array_length(p_data -> 'leads') + jsonb_array_length(p_data -> 'customers')
           + jsonb_array_length(p_data -> 'followups') + jsonb_array_length(p_data -> 'orders');
  if p_mode = 'replace' and coalesce(v_total, 0) = 0 then
    raise exception 'The file has no records; replacing would empty the CRM.' using errcode = '22023';
  end if;

  if p_mode = 'replace' then
    select json_build_object(
      'leads', (select count(*) from public.leads), 'customers', (select count(*) from public.customers),
      'followups', (select count(*) from public.followups), 'orders', (select count(*) from public.orders))
      into v_removed;
    -- Orders first: an order must never be left without its customer.
    delete from public.orders where true;
    delete from public.followups where true;
    delete from public.customers where true;
    delete from public.leads where true;
  end if;

  -- Parents before children, so every link points at something that exists.
  with r as (
    insert into public.leads (id, name, phone, location, source, requirement, interested_product,
                              budget, status, notes, created_at, archived_at, converted_at)
    select id, name, phone, location, source, requirement, interested_product,
           budget, coalesce(status, 'New'), notes, coalesce(created_at, now()), archived_at, converted_at
      from jsonb_to_recordset(p_data -> 'leads') as x(
        id uuid, name text, phone text, location text, source text, requirement text,
        interested_product text, budget numeric, status text, notes text,
        created_at timestamptz, archived_at timestamptz, converted_at timestamptz)
    on conflict (id) do update set
      name = excluded.name, phone = excluded.phone, location = excluded.location,
      source = excluded.source, requirement = excluded.requirement,
      interested_product = excluded.interested_product, budget = excluded.budget,
      status = excluded.status, notes = excluded.notes, created_at = excluded.created_at,
      archived_at = excluded.archived_at, converted_at = excluded.converted_at
    returning (xmax = 0) as inserted)
  select count(*) filter (where inserted), count(*) filter (where not inserted) into v_ins, v_upd from r;
  v_result := v_result || jsonb_build_object('leads', jsonb_build_object('added', v_ins, 'updated', v_upd));

  with r as (
    insert into public.customers (id, lead_id, name, phone, location, notes, created_at)
    select id, lead_id, name, phone, location, notes, coalesce(created_at, now())
      from jsonb_to_recordset(p_data -> 'customers') as x(
        id uuid, lead_id uuid, name text, phone text, location text, notes text, created_at timestamptz)
    on conflict (id) do update set
      lead_id = excluded.lead_id, name = excluded.name, phone = excluded.phone,
      location = excluded.location, notes = excluded.notes, created_at = excluded.created_at
    returning (xmax = 0) as inserted)
  select count(*) filter (where inserted), count(*) filter (where not inserted) into v_ins, v_upd from r;
  v_result := v_result || jsonb_build_object('customers', jsonb_build_object('added', v_ins, 'updated', v_upd));

  with r as (
    insert into public.followups (id, lead_id, customer_id, scheduled_at, note, status, completed_at, created_at)
    select id, lead_id, customer_id, scheduled_at, note, coalesce(status, 'Pending'), completed_at,
           coalesce(created_at, now())
      from jsonb_to_recordset(p_data -> 'followups') as x(
        id uuid, lead_id uuid, customer_id uuid, scheduled_at timestamptz, note text, status text,
        completed_at timestamptz, created_at timestamptz)
    on conflict (id) do update set
      lead_id = excluded.lead_id, customer_id = excluded.customer_id, scheduled_at = excluded.scheduled_at,
      note = excluded.note, status = excluded.status, completed_at = excluded.completed_at,
      created_at = excluded.created_at
    returning (xmax = 0) as inserted)
  select count(*) filter (where inserted), count(*) filter (where not inserted) into v_ins, v_upd from r;
  v_result := v_result || jsonb_build_object('followups', jsonb_build_object('added', v_ins, 'updated', v_upd));

  with r as (
    insert into public.orders (id, customer_id, lead_id, order_date, description, quantity, unit,
                               total_amount, amount_paid, status, notes, created_at)
    select id, customer_id, lead_id, order_date, description, quantity, unit,
           total_amount, coalesce(amount_paid, 0), coalesce(status, 'Pending'), notes, coalesce(created_at, now())
      from jsonb_to_recordset(p_data -> 'orders') as x(
        id uuid, customer_id uuid, lead_id uuid, order_date date, description text, quantity numeric,
        unit text, total_amount numeric, amount_paid numeric, status text, notes text, created_at timestamptz)
    on conflict (id) do update set
      customer_id = excluded.customer_id, lead_id = excluded.lead_id, order_date = excluded.order_date,
      description = excluded.description, quantity = excluded.quantity, unit = excluded.unit,
      total_amount = excluded.total_amount, amount_paid = excluded.amount_paid,
      status = excluded.status, notes = excluded.notes, created_at = excluded.created_at
    returning (xmax = 0) as inserted)
  select count(*) filter (where inserted), count(*) filter (where not inserted) into v_ins, v_upd from r;
  v_result := v_result || jsonb_build_object('orders', jsonb_build_object('added', v_ins, 'updated', v_upd));

  return (v_result || jsonb_build_object('mode', p_mode, 'removed', v_removed))::json;
end;
$$;

revoke all on function public.import_allowed() from public, anon;
revoke all on function public.import_backup(text, jsonb) from public, anon;
grant execute on function public.import_allowed() to authenticated;
grant execute on function public.import_backup(text, jsonb) to authenticated;


-- =====================================================================
-- 10. FOLLOW-UP REMINDERS (sent by the Apps Script to Telegram / WhatsApp)
-- =====================================================================
-- The same Apps Script (and the same secret token) as the Sheet mirror asks
-- for the pending follow-ups that are due and sends them as a message. These
-- two functions are the only access it gets: read pending follow-ups, and
-- report back what it sent. Dates use India time, like the Follow-ups page:
-- "today" is the IST calendar day, "overdue" is before the start of today.

create table if not exists public.reminder_status (
  id           smallint primary key default 1 check (id = 1),
  last_run_at  timestamptz,  -- last time a reminder job ran (even if it sent nothing)
  last_sent_at timestamptz,  -- last time a message was actually sent
  last_kind    text,         -- 'morning' or 'afternoon'
  last_count   int,          -- follow-ups listed in the last message
  last_channel text,         -- 'telegram' or 'whatsapp'
  last_error   text
);
insert into public.reminder_status (id) values (1) on conflict (id) do nothing;

alter table public.reminder_status enable row level security;
drop policy if exists "reminder_status: authenticated read" on public.reminder_status;
create policy "reminder_status: authenticated read" on public.reminder_status
  for select to authenticated using (true);
revoke all on public.reminder_status from anon, authenticated;
grant select on public.reminder_status to authenticated;

-- Pending follow-ups due today or earlier, oldest first. At most 100 of each
-- list are returned; the counts are always the true totals.
create or replace function public.reminder_due(p_token text)
returns json
language plpgsql
stable
security definer
set search_path = ''
as $$
declare
  v_start timestamptz := (date_trunc('day', now() at time zone 'Asia/Kolkata')) at time zone 'Asia/Kolkata';
  v_end   timestamptz := v_start + interval '1 day';
  v_today_ist date := (now() at time zone 'Asia/Kolkata')::date;
  v_overdue json;
  v_today json;
  v_n_overdue int;
  v_n_today int;
begin
  if not public.sheet_token_ok(p_token) then
    raise exception 'invalid sync token' using errcode = '28000';
  end if;

  select count(*) filter (where f.scheduled_at < v_start),
         count(*) filter (where f.scheduled_at >= v_start and f.scheduled_at < v_end)
    into v_n_overdue, v_n_today
    from public.followups f
   where f.status = 'Pending' and f.scheduled_at < v_end;

  select json_agg(x order by x.due) into v_overdue from (
    select f.scheduled_at as due,
           coalesce(cu.name, le.name) as name,
           case when f.customer_id is not null then 'Customer' else 'Lead' end as kind,
           coalesce(cu.phone, le.phone) as phone,
           f.note,
           v_today_ist - (f.scheduled_at at time zone 'Asia/Kolkata')::date as days_late
      from public.followups f
      left join public.customers cu on cu.id = f.customer_id
      left join public.leads le on le.id = f.lead_id
     where f.status = 'Pending' and f.scheduled_at < v_start
     order by f.scheduled_at limit 100) x;

  select json_agg(x order by x.due) into v_today from (
    select f.scheduled_at as due,
           coalesce(cu.name, le.name) as name,
           case when f.customer_id is not null then 'Customer' else 'Lead' end as kind,
           coalesce(cu.phone, le.phone) as phone,
           f.note,
           0 as days_late
      from public.followups f
      left join public.customers cu on cu.id = f.customer_id
      left join public.leads le on le.id = f.lead_id
     where f.status = 'Pending' and f.scheduled_at >= v_start and f.scheduled_at < v_end
     order by f.scheduled_at limit 100) x;

  return json_build_object(
    'date', v_today_ist,
    'overdue_count', v_n_overdue,
    'today_count', v_n_today,
    'overdue', coalesce(v_overdue, '[]'::json),
    'today', coalesce(v_today, '[]'::json));
end;
$$;

-- The script reports every run so the dashboard can show it.
create or replace function public.reminder_record(
  p_token text, p_kind text, p_sent boolean, p_count int, p_channel text, p_error text)
returns void
language plpgsql
security definer
set search_path = ''
as $$
begin
  if not public.sheet_token_ok(p_token) then
    raise exception 'invalid sync token' using errcode = '28000';
  end if;
  update public.reminder_status
     set last_run_at  = now(),
         last_sent_at = case when p_sent then now() else last_sent_at end,
         last_kind    = case when p_sent then left(p_kind, 20) else last_kind end,
         last_count   = case when p_sent then p_count else last_count end,
         last_channel = case when p_sent then left(p_channel, 20) else last_channel end,
         last_error   = left(p_error, 500)
   where id = 1;
end;
$$;

revoke all on function public.reminder_due(text) from public, authenticated;
revoke all on function public.reminder_record(text, text, boolean, int, text, text) from public, authenticated;
grant execute on function public.reminder_due(text) to anon;
grant execute on function public.reminder_record(text, text, boolean, int, text, text) to anon;
