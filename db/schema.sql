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
