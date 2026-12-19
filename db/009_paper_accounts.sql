-- APPLIED Dec 19, 2026 (migration 009_paper_accounts) on Romil's yes.
-- 009: paper accounts on Sharpe Money (Neel and Shrey to start)
-- Each paper account starts with a dated deposit ($250 each). The real money sits in Romil's
-- MCP account; on the site each person logs their own stock trades (ticker, buy or sell,
-- shares, price) and the page works out cash, holdings, profit and returns.
--
-- Who can do what (checked here in the database, not only on the page):
--   * log, change or remove trades: the person themselves, and the account's manager (Romil)
--   * add or remove deposits: the manager only
--   * see the page: the person, the manager, and anyone the person ticks (fm.page_access, as today)
--   * no trade may spend more cash than the account has, or sell more shares than it holds,
--     at any point in time (an edit or removal that would break a later trade is refused too)
--
-- New tables only, plus a new version of fm_my_page that adds the manager rule and the paper
-- data. Row level security is on with no policies, so the tables can't be read directly.

create table if not exists fm.paper_accounts (
  member_id  text primary key,
  manager    text not null,
  created_at timestamptz not null default now()
);

create table if not exists fm.paper_flows (
  id         bigserial primary key,
  member_id  text not null references fm.paper_accounts (member_id),
  on_date    date not null,
  amount     numeric(12,2) not null check (amount <> 0 and abs(amount) <= 100000),
  note       text check (char_length(note) <= 120),
  added_by   text not null,
  added_at   timestamptz not null default now(),
  deleted    boolean not null default false
);

create table if not exists fm.paper_trades (
  id         bigserial primary key,
  member_id  text not null references fm.paper_accounts (member_id),
  at         timestamptz not null,
  sym        text not null check (sym ~ '^[A-Z][A-Z0-9.]{0,9}$'),
  side       text not null check (side in ('buy', 'sell')),
  qty        numeric(20,6) not null check (qty > 0 and qty <= 10000000),
  price      numeric(14,4) not null check (price > 0 and price <= 1000000),
  note       text check (char_length(note) <= 140),
  added_by   text not null,
  added_at   timestamptz not null default now(),
  edited_by  text,
  edited_at  timestamptz,
  deleted    boolean not null default false
);
create index if not exists paper_trades_member on fm.paper_trades (member_id, at);

-- latest price per ticker and one close per day, written by a Claude run with Robinhood quotes
create table if not exists fm.paper_quotes (
  sym   text primary key,
  price numeric(14,4) not null,
  prev  numeric(14,4),
  at    timestamptz not null default now()
);
create table if not exists fm.paper_closes (
  sym   text not null,
  d     date not null,
  close numeric(14,4) not null,
  primary key (sym, d)
);

alter table fm.paper_accounts enable row level security;
alter table fm.paper_flows    enable row level security;
alter table fm.paper_trades   enable row level security;
alter table fm.paper_quotes   enable row level security;
alter table fm.paper_closes   enable row level security;
revoke all on fm.paper_accounts, fm.paper_flows, fm.paper_trades, fm.paper_quotes, fm.paper_closes from public;
do $$ begin
  if exists (select 1 from pg_roles where rolname = 'anon') then
    execute 'revoke all on fm.paper_accounts, fm.paper_flows, fm.paper_trades, fm.paper_quotes, fm.paper_closes from anon, authenticated';
  end if;
end $$;

insert into fm.paper_accounts (member_id, manager) values ('m6', 'm1'), ('m4', 'm1') on conflict do nothing;
insert into fm.paper_flows (member_id, on_date, amount, note, added_by)
  select x.m, date '2026-12-19', 250, 'Starting balance', 'm1' from (values ('m6'), ('m4')) x(m)
   where not exists (select 1 from fm.paper_flows f where f.member_id = x.m);

-- replays deposits and trades in time order; returns null if fine, else 'cash' or 'shares'
create or replace function fm.paper_check(p_member text) returns text
language plpgsql stable security definer set search_path = '' as $$
declare e record; cash numeric := 0; held jsonb := '{}'::jsonb; h numeric;
begin
  for e in
    select 0 k, (f.on_date::timestamp at time zone 'America/New_York') t, f.id, null::text sym, null::text side, null::numeric qty, null::numeric price, f.amount
      from fm.paper_flows f where f.member_id = p_member and not f.deleted
    union all
    select 1, p.at, p.id, p.sym, p.side, p.qty, p.price, null
      from fm.paper_trades p where p.member_id = p_member and not p.deleted
    order by 2, 1, 3
  loop
    if e.k = 0 then
      cash := cash + e.amount;
      if cash < -0.005 then return 'cash'; end if;
    else
      h := coalesce((held->>e.sym)::numeric, 0);
      if e.side = 'buy' then
        cash := cash - round(e.qty * e.price, 2);
        if cash < -0.005 then return 'cash'; end if;
        held := held || jsonb_build_object(e.sym, h + e.qty);
      else
        if e.qty > h + 0.000001 then return 'shares'; end if;
        cash := cash + round(e.qty * e.price, 2);
        held := held || jsonb_build_object(e.sym, greatest(h - e.qty, 0));
      end if;
    end if;
  end loop;
  return null;
end $$;

-- 'edit' for the person and the manager, 'view' for people they shared with, else null
create or replace function fm.paper_role(p_me text, p_member text) returns text
language sql stable security definer set search_path = '' as $$
  select case
    when not exists (select 1 from fm.paper_accounts a where a.member_id = p_member) then null
    when p_me = p_member or exists (select 1 from fm.paper_accounts a where a.member_id = p_member and a.manager = p_me) then 'edit'
    when exists (select 1 from fm.page_access a where a.owner_member = p_member and a.viewer_member = p_me) then 'view'
  end
$$;

-- tickers the quote run should fetch
create or replace function fm.paper_symbols() returns text[]
language sql stable security definer set search_path = '' as $$
  select coalesce(array_agg(distinct sym order by sym), '{}') from fm.paper_trades where not deleted
$$;

-- the quote run writes prices here: {"AAPL": {"p": 231.5, "prev": 229.1}, ...}
create or replace function fm.paper_quote_put(p_q jsonb) returns int
language plpgsql security definer set search_path = '' as $$
declare k text; v jsonb; n int := 0; today date := (now() at time zone 'America/New_York')::date;
begin
  for k, v in select * from jsonb_each(p_q) loop
    continue when k !~ '^[A-Z][A-Z0-9.]{0,9}$' or jsonb_typeof(v->'p') <> 'number' or (v->>'p')::numeric <= 0;
    insert into fm.paper_quotes (sym, price, prev, at) values (k, (v->>'p')::numeric, nullif(v->>'prev', '')::numeric, now())
      on conflict (sym) do update set price = excluded.price, prev = excluded.prev, at = excluded.at;
    insert into fm.paper_closes (sym, d, close) values (k, today, (v->>'p')::numeric)
      on conflict (sym, d) do update set close = excluded.close;
    n := n + 1;
  end loop;
  return n;
end $$;

-- everything a paper page needs
create or replace function fm.paper_page(p_me text, p_member text) returns jsonb
language sql stable security definer set search_path = '' as $$
  with syms as (select distinct sym from fm.paper_trades where member_id = p_member and not deleted),
       start as (select min(on_date) d from fm.paper_flows where member_id = p_member and not deleted)
  select jsonb_build_object(
    'manager', a.manager,
    'canEdit', fm.paper_role(p_me, p_member) = 'edit',
    'isManager', a.manager = p_me,
    'flows', coalesce((select jsonb_agg(jsonb_build_object('id', f.id, 'd', f.on_date, 'amt', f.amount, 'note', f.note) order by f.on_date, f.id)
                         from fm.paper_flows f where f.member_id = p_member and not f.deleted), '[]'::jsonb),
    'trades', coalesce((select jsonb_agg(jsonb_build_object('id', t.id, 'at', t.at, 'sym', t.sym, 'side', t.side, 'qty', t.qty, 'price', t.price,
                                                            'note', t.note, 'by', t.added_by, 'edited', t.edited_at is not null) order by t.at, t.id)
                         from fm.paper_trades t where t.member_id = p_member and not t.deleted), '[]'::jsonb),
    'quotes', coalesce((select jsonb_object_agg(q.sym, jsonb_build_object('p', q.price, 'prev', q.prev, 'at', q.at))
                          from fm.paper_quotes q where q.sym in (select sym from syms)), '{}'::jsonb),
    'closes', coalesce((select jsonb_object_agg(c.sym, c.pts) from (
                          select sym, jsonb_agg(jsonb_build_array(d, close) order by d) pts from fm.paper_closes
                           where sym in (select sym from syms) and d >= coalesce((select d from start), current_date) - 7 group by sym) c), '{}'::jsonb))
  from fm.paper_accounts a where a.member_id = p_member
$$;

-- a ticker's latest price, so the entry box can fill in the price for any ticker
create or replace function public.fm_paper_quote(p_token text, p_sym text) returns jsonb
language plpgsql volatile security definer set search_path = '' as $$
declare s jsonb;
begin
  s := fm.sess(p_token);
  if s is null then return jsonb_build_object('error', 'session'); end if;
  return coalesce((select jsonb_build_object('p', price, 'at', at) from fm.paper_quotes where sym = upper(p_sym)), '{}'::jsonb);
end $$;

-- log a new trade (p_id null) or change one
create or replace function public.fm_paper_trade(p_token text, p_member text, p_id bigint, p_sym text, p_side text,
                                                 p_qty numeric, p_price numeric, p_at timestamptz, p_note text) returns jsonb
language plpgsql volatile security definer set search_path = '' as $$
declare s jsonb; me text; err text; nid bigint; t timestamptz := coalesce(p_at, now());
begin
  s := fm.sess(p_token);
  if s is null then return jsonb_build_object('error', 'session'); end if;
  me := s->>'m';
  if fm.paper_role(me, p_member) is distinct from 'edit' then return jsonb_build_object('error', 'not_allowed'); end if;
  if t > now() + interval '5 minutes' then return jsonb_build_object('error', 'future'); end if;
  if upper(coalesce(p_sym, '')) !~ '^[A-Z][A-Z0-9.]{0,9}$' then return jsonb_build_object('error', 'bad_ticker'); end if;
  if p_side not in ('buy', 'sell') or p_qty is null or p_qty <= 0 or p_price is null or p_price <= 0 then return jsonb_build_object('error', 'bad_trade'); end if;
  begin
    if p_id is null then
      insert into fm.paper_trades (member_id, at, sym, side, qty, price, note, added_by)
        values (p_member, t, upper(p_sym), p_side, round(p_qty, 6), round(p_price, 4), nullif(left(trim(coalesce(p_note, '')), 140), ''), me)
        returning id into nid;
    else
      update fm.paper_trades set at = t, sym = upper(p_sym), side = p_side, qty = round(p_qty, 6), price = round(p_price, 4),
             note = nullif(left(trim(coalesce(p_note, '')), 140), ''), edited_by = me, edited_at = now()
       where id = p_id and member_id = p_member and not deleted returning id into nid;
      if nid is null then return jsonb_build_object('error', 'not_found'); end if;
    end if;
    err := fm.paper_check(p_member);
    if err is not null then raise exception 'paper_%', err; end if;
  exception
    when raise_exception then return jsonb_build_object('error', coalesce(err, 'failed'));
    when check_violation or numeric_value_out_of_range then return jsonb_build_object('error', 'bad_trade');
  end;
  return jsonb_build_object('ok', true, 'id', nid);
end $$;

create or replace function public.fm_paper_del(p_token text, p_member text, p_id bigint) returns jsonb
language plpgsql volatile security definer set search_path = '' as $$
declare s jsonb; err text; n int;
begin
  s := fm.sess(p_token);
  if s is null then return jsonb_build_object('error', 'session'); end if;
  if fm.paper_role(s->>'m', p_member) is distinct from 'edit' then return jsonb_build_object('error', 'not_allowed'); end if;
  begin
    update fm.paper_trades set deleted = true, edited_by = s->>'m', edited_at = now() where id = p_id and member_id = p_member and not deleted;
    get diagnostics n = row_count;
    if n = 0 then return jsonb_build_object('error', 'not_found'); end if;
    err := fm.paper_check(p_member);
    if err is not null then raise exception 'paper_%', err; end if;
  exception when raise_exception then
    return jsonb_build_object('error', coalesce(err, 'failed'));
  end;
  return jsonb_build_object('ok', true);
end $$;

-- deposits (positive) and withdrawals (negative): the manager only
create or replace function public.fm_paper_flow(p_token text, p_member text, p_date date, p_amount numeric, p_note text) returns jsonb
language plpgsql volatile security definer set search_path = '' as $$
declare s jsonb; err text; nid bigint;
begin
  s := fm.sess(p_token);
  if s is null then return jsonb_build_object('error', 'session'); end if;
  if not exists (select 1 from fm.paper_accounts where member_id = p_member and manager = s->>'m') then return jsonb_build_object('error', 'not_allowed'); end if;
  if p_date is null or p_date > (now() at time zone 'America/New_York')::date or p_amount is null or p_amount = 0 or abs(p_amount) > 100000 then
    return jsonb_build_object('error', 'bad_amount'); end if;
  begin
    insert into fm.paper_flows (member_id, on_date, amount, note, added_by)
      values (p_member, p_date, round(p_amount, 2), nullif(left(trim(coalesce(p_note, '')), 120), ''), s->>'m') returning id into nid;
    err := fm.paper_check(p_member);
    if err is not null then raise exception 'paper_%', err; end if;
  exception when raise_exception then
    return jsonb_build_object('error', coalesce(err, 'failed'));
  end;
  return jsonb_build_object('ok', true, 'id', nid);
end $$;

create or replace function public.fm_paper_flow_del(p_token text, p_member text, p_id bigint) returns jsonb
language plpgsql volatile security definer set search_path = '' as $$
declare s jsonb; err text; n int;
begin
  s := fm.sess(p_token);
  if s is null then return jsonb_build_object('error', 'session'); end if;
  if not exists (select 1 from fm.paper_accounts where member_id = p_member and manager = s->>'m') then return jsonb_build_object('error', 'not_allowed'); end if;
  begin
    update fm.paper_flows set deleted = true where id = p_id and member_id = p_member and not deleted;
    get diagnostics n = row_count;
    if n = 0 then return jsonb_build_object('error', 'not_found'); end if;
    err := fm.paper_check(p_member);
    if err is not null then raise exception 'paper_%', err; end if;
  exception when raise_exception then
    return jsonb_build_object('error', coalesce(err, 'failed'));
  end;
  return jsonb_build_object('ok', true);
end $$;

-- fm_my_page: same as 007, plus (a) the manager of a paper account may read that person's page,
-- (b) 'paper' holds the paper account, (c) 'manages' lists the paper accounts you manage
create or replace function public.fm_my_page(p_token text, p_member text) returns jsonb
language plpgsql volatile security definer set search_path = '' as $$
declare s jsonb; me text;
begin
  s := fm.sess(p_token);
  if s is null then return jsonb_build_object('error', 'session'); end if;
  me := s->>'m';
  if p_member <> me
     and not exists (select 1 from fm.page_access where owner_member = p_member and viewer_member = me)
     and not exists (select 1 from fm.paper_accounts where member_id = p_member and manager = me)
    then return jsonb_build_object('error', 'private'); end if;
  return jsonb_build_object(
    'trades', coalesce((select jsonb_agg(data) from fm.my_trades where member_id = p_member), '[]'::jsonb),
    'lastUpload', (select max(at) from fm.my_uploads where member_id = p_member),
    'reviews', coalesce((select jsonb_agg(jsonb_build_object('period', period, 'start', period_start, 'end', period_end, 'data', data))
                           from (select distinct on (period) * from fm.reviews where member_id = p_member order by period, period_start desc) r), '[]'::jsonb),
    'viewers', case when p_member = me then coalesce((select jsonb_agg(viewer_member) from fm.page_access where owner_member = me), '[]'::jsonb) end,
    'canSee', case when p_member = me then coalesce((select jsonb_agg(owner_member) from fm.page_access where viewer_member = me), '[]'::jsonb) end,
    'paper', fm.paper_page(me, p_member),
    'manages', case when p_member = me then coalesce((select jsonb_agg(member_id order by member_id) from fm.paper_accounts where manager = me), '[]'::jsonb) end);
end $$;

do $$
declare f text;
begin
  foreach f in array array[
    'fm.paper_check(text)', 'fm.paper_role(text, text)', 'fm.paper_symbols()', 'fm.paper_quote_put(jsonb)', 'fm.paper_page(text, text)'
  ] loop
    execute format('revoke all on function %s from public', f);
    if exists (select 1 from pg_roles where rolname = 'anon') then execute format('revoke all on function %s from anon, authenticated', f); end if;
  end loop;
  foreach f in array array[
    'public.fm_paper_quote(text, text)',
    'public.fm_paper_trade(text, text, bigint, text, text, numeric, numeric, timestamptz, text)',
    'public.fm_paper_del(text, text, bigint)',
    'public.fm_paper_flow(text, text, date, numeric, text)',
    'public.fm_paper_flow_del(text, text, bigint)',
    'public.fm_my_page(text, text)'
  ] loop
    execute format('revoke all on function %s from public', f);
    if exists (select 1 from pg_roles where rolname = 'anon') then execute format('grant execute on function %s to anon, authenticated, service_role', f); end if;
  end loop;
end $$;
