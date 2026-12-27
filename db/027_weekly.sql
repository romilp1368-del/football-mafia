-- 027: Family Office, weekly rule (asked 2026-12-27; clean start from Dec 21, 2026).
-- Every Sunday at 11:59 PM New York time each player's week is added up: picks whose result went in that week plus
-- ranked casino rounds. If they're up, half (rounded down to the cent) goes to the Family Office. Even or down: nothing.
-- Each week stands on its own. Prizes, top-ups and transfers between casino and board don't count.
-- The half comes out of whichever side made the money (in proportion when both did):
--   casino part: comes off chips, recorded at wsweeps/w<YYYYMMDD><member> {src:'casino', week}
--   board part:  a deposit {kind:'wealth', week} on the player in pool/main
--   foweeks/<Monday> keeps the week's numbers for every player.
-- This replaces 50% of every casino win, the per-pick cut with its $50 floor, and the one-time 25% catch-up; part 2
-- gives all of those back (a copy of everything it changes is kept in fm.fo_backup).
-- Picks now carry closedAt (ms) from the moment their result goes in; a pick counts in the week it closed.
-- Part 1 (functions) is safe to run again. Part 2 (the clean start) refuses to run twice.

-- ---------- part 1: functions ----------
create table if not exists fm.fo_backup (
  id bigserial primary key,
  taken_at timestamptz not null default now(),
  label text not null,
  kind text not null,
  key text,
  data jsonb
);
revoke all on fm.fo_backup from public;
do $g$ begin
  if exists (select 1 from pg_roles where rolname = 'anon') then execute 'revoke all on fm.fo_backup from anon, authenticated'; end if;
end $g$;

-- the old per-pick cut trigger does nothing now (kept so nothing has to be dropped)
create or replace function fm.bet_cut_trg() returns trigger
language plpgsql security definer set search_path = '' as $$
begin
  return null;
end $$;

-- a pick's close time: set when its result goes in, kept while it stays closed, removed if it's reopened
create or replace function fm.bet_closed_trg() returns trigger
language plpgsql set search_path = '' as $$
declare isc boolean; was boolean := false;
begin
  if new.deleted or coalesce(current_setting('fm.closed_edit', true), '') = 'on' then return new; end if;
  isc := coalesce(new.data->>'status', '') in ('won', 'lost', 'sold');
  if tg_op = 'UPDATE' then was := not old.deleted and coalesce(old.data->>'status', '') in ('won', 'lost', 'sold'); end if;
  if isc then
    if was then
      if old.data ? 'closedAt' then
        if (new.data->'closedAt') is distinct from (old.data->'closedAt') then new.data := jsonb_set(new.data, '{closedAt}', old.data->'closedAt'); end if;
      elsif new.data ? 'closedAt' then
        new.data := new.data - 'closedAt';
      end if;
    else
      new.data := jsonb_set(new.data, '{closedAt}', to_jsonb(fm.now_ms()));
    end if;
  elsif new.data ? 'closedAt' then
    new.data := new.data - 'closedAt';
  end if;
  return new;
end $$;
create or replace trigger bet_closed before insert or update on fm.docs
  for each row when (new.coll = 'bets') execute function fm.bet_closed_trg();

-- when a closed pick counts: its closedAt, or (older picks) the time the board already used: kickoff, else last edit, else creation
create or replace function fm.bet_closed_ms(b jsonb) returns bigint
language sql stable set search_path = '' as $$
  select case when jsonb_typeof(b->'closedAt') = 'number' then (b->>'closedAt')::numeric::bigint
              else least(fm.now_ms(), coalesce(fm.ko_ms(b->>'kickoff'),
                     case when jsonb_typeof(b->'updatedAt') = 'number' then (b->>'updatedAt')::numeric::bigint end,
                     case when jsonb_typeof(b->'createdAt') = 'number' then (b->>'createdAt')::numeric::bigint end,
                     fm.now_ms())) end
$$;

-- weeks run Monday 12:00 AM to the next Monday 12:00 AM, New York time
create or replace function fm.fo_week_of(p_t timestamptz) returns date
language sql stable set search_path = '' as $$
  select date_trunc('week', p_t at time zone 'America/New_York')::date
$$;
create or replace function fm.fo_week_bounds(p_ws date, out ws timestamptz, out we timestamptz, out wsm bigint, out wem bigint)
language sql stable set search_path = '' as $$
  select (p_ws::timestamp at time zone 'America/New_York'),
         ((p_ws + 7)::timestamp at time zone 'America/New_York'),
         floor(extract(epoch from (p_ws::timestamp at time zone 'America/New_York')) * 1000)::bigint,
         floor(extract(epoch from ((p_ws + 7)::timestamp at time zone 'America/New_York')) * 1000)::bigint
$$;

-- each player's week, in cents: gb = picks that closed that week, gc = ranked casino rounds that week.
-- cut = half of a positive total, rounded down; cut_c comes off chips, cut_b off the board, in proportion to what
-- each side made (only the side or sides that are up)
create or replace function fm.fo_week_rows(p_ws date, p_member text default null)
returns table(member text, gb bigint, gc bigint, gain bigint, cut bigint, cut_b bigint, cut_c bigint)
language plpgsql stable set search_path = '' as $$
declare bd record; r record; pb bigint; pc bigint;
begin
  select * into bd from fm.fo_week_bounds(p_ws);
  for r in
    with mem as (
      select x->>'id' as m, o from jsonb_array_elements(fm.members()) with ordinality e(x, o)
       where coalesce(x->>'id', '') <> '' and (p_member is null or x->>'id' = p_member)
    ), b as (
      select bp.member as m, sum(bp.profit)::bigint as p
        from fm.docs x, lateral fm.bet_profits(x.data) bp
       where x.coll = 'bets' and not x.deleted and x.data->>'status' in ('won', 'lost', 'sold')
         and coalesce(x.data->>'fund', '') <> 'slush' and coalesce(x.data->>'covered', '') in ('', 'false', '0', 'null')
         and fm.bet_closed_ms(x.data) >= bd.wsm and fm.bet_closed_ms(x.data) < bd.wem
       group by 1
    ), c as (
      select l.member_id as m, round(sum(l.net) * 100)::bigint as p
        from fm.casino_log l where l.at >= bd.ws and l.at < bd.we group by 1
    )
    select mem.m, coalesce(b.p, 0) as gb, coalesce(c.p, 0) as gc
      from mem left join b on b.m = mem.m left join c on c.m = mem.m order by mem.o
  loop
    member := r.m; gb := r.gb; gc := r.gc; gain := r.gb + r.gc;
    cut := case when gain > 0 then floor(gain / 2.0)::bigint else 0 end;
    pb := greatest(r.gb, 0); pc := greatest(r.gc, 0);
    cut_c := case when cut > 0 and pb + pc > 0 then round(cut::numeric * pc / (pb + pc))::bigint else 0 end;
    cut_b := cut - cut_c;
    return next;
  end loop;
end $$;

-- the week in progress, for the pages ("This week")
create or replace function fm.fo_pending(p_member text default null) returns jsonb
language plpgsql stable set search_path = '' as $$
declare wk date := fm.fo_week_of(to_timestamp(fm.now_ms() / 1000.0)); bd record;
begin
  select * into bd from fm.fo_week_bounds(wk);
  return jsonb_build_object('week', to_char(wk, 'YYYY-MM-DD'), 'start', bd.wsm, 'end', bd.wem, 'at', bd.wem - 60000,
    'rows', case when exists (select 1 from fm.docs where path = 'foweeks/' || to_char(wk, 'YYYY-MM-DD') and not deleted) then '[]'::jsonb
                 else coalesce((select jsonb_agg(jsonb_build_object('m', r.member, 'b', r.gb, 'c', r.gc, 'gain', r.gain, 'cut', r.cut, 'cutB', r.cut_b, 'cutC', r.cut_c))
                        from fm.fo_week_rows(wk, p_member) r), '[]'::jsonb) end);
end $$;

-- close one finished week: take each player's half and record the week (does nothing if it's already closed)
create or replace function fm.fo_close_week(p_ws date) returns jsonb
language plpgsql volatile security definer set search_path = '' as $$
declare bd record; t bigint; wk text := to_char(p_ws, 'YYYY-MM-DD'); lab text; r record; pool jsonb; mems jsonb; i int;
        ch bigint; cc bigint; cb bigint; rows jsonb := '[]'::jsonb; tot bigint := 0;
begin
  if extract(isodow from p_ws) <> 1 then raise exception 'not a Monday: %', p_ws; end if;
  if p_ws < date '2026-12-21' then raise exception 'the Family Office started on Dec 21, 2026'; end if;
  select * into bd from fm.fo_week_bounds(p_ws);
  if fm.now_ms() < bd.wem then raise exception 'week of % is not over yet', wk; end if;
  perform pg_advisory_xact_lock(hashtext('fm.fo_close_week'));
  if exists (select 1 from fm.docs where path = 'foweeks/' || wk and not deleted) then return null; end if;
  t := bd.wem - 60000;   -- Sunday 11:59 PM New York time
  lab := 'Family Office · week of ' || trim(to_char(p_ws, 'Mon FMDD'));
  select d.data into pool from fm.docs d where d.path = 'pool/main' and not d.deleted for update;
  mems := pool->'members';
  for r in select * from fm.fo_week_rows(p_ws) loop
    cc := r.cut_c; cb := r.cut_b;
    if cc > 0 then
      select round(w.chips * 100)::bigint into ch from fm.casino_wallets w where w.member_id = r.member for update;
      ch := greatest(coalesce(ch, 0), 0);
      if ch < cc then cb := cb + (cc - ch); cc := ch; end if;   -- not enough chips: the rest comes off the board
    end if;
    if cc > 0 then
      update fm.casino_wallets set chips = chips - cc / 100.0, updated_at = now() where member_id = r.member;
      perform fm.write_doc('wsweeps/w' || replace(wk, '-', '') || r.member,
        jsonb_build_object('id', 'w' || replace(wk, '-', '') || r.member, 'member', r.member, 'src', 'casino',
                           'amount', round(cc / 100.0, 2), 'at', t, 'week', wk, 'note', lab), 'claude');
    end if;
    if cb > 0 then
      i := null;
      select o - 1 into i from jsonb_array_elements(mems) with ordinality e(x, o) where x->>'id' = r.member;
      if i is not null then
        mems := jsonb_set(mems, array[i::text, 'deposits'],
          coalesce(case when jsonb_typeof(mems->i->'deposits') = 'array' then mems->i->'deposits' end,
                   case when jsonb_typeof(mems->i->'amount') = 'number' and (mems->i->>'amount')::numeric > 0
                        then jsonb_build_array(jsonb_build_object('amount', (mems->i->>'amount')::numeric, 'at', 0)) else '[]'::jsonb end)
          || jsonb_build_array(jsonb_build_object('at', t, 'kind', 'wealth', 'amount', -round(cb / 100.0, 2), 'note', lab, 'week', wk)));
      end if;
    end if;
    rows := rows || jsonb_build_array(jsonb_build_object('m', r.member, 'b', r.gb, 'c', r.gc, 'gain', r.gain, 'cut', cc + cb, 'cutB', cb, 'cutC', cc));
    tot := tot + cc + cb;
  end loop;
  if mems is distinct from pool->'members' then
    perform fm.write_doc('pool/main', jsonb_set(pool, '{members}', mems) || jsonb_build_object('updatedAt', fm.now_ms()), 'claude');
  end if;
  perform fm.write_doc('foweeks/' || wk, jsonb_build_object('id', wk, 'week', wk, 'start', bd.wsm, 'end', bd.wem, 'at', t,
                                                            'closedAt', fm.now_ms(), 'rows', rows, 'total', tot), 'claude');
  return jsonb_build_object('week', wk, 'total', tot, 'rows', rows);
end $$;

-- close every finished week that isn't closed yet (run every few minutes by pg_cron; safe to run any time)
create or replace function fm.fo_close_due() returns int
language plpgsql volatile security definer set search_path = '' as $$
declare wk date := date '2026-12-21'; cur date := fm.fo_week_of(to_timestamp(fm.now_ms() / 1000.0)); n int := 0;
begin
  while wk < cur loop
    if not exists (select 1 from fm.docs where path = 'foweeks/' || to_char(wk, 'YYYY-MM-DD') and not deleted) then
      perform fm.fo_close_week(wk); n := n + 1;
    end if;
    wk := wk + 7;
  end loop;
  return n;
end $$;
revoke all on function fm.fo_close_week(date) from public;
revoke all on function fm.fo_close_due() from public;

-- casino: wins pay in full now (the weekly close takes the Family Office's half)
create or replace function fm.cas_settle(p_member text, p_game text, p_bet numeric, p_net numeric, p_detail jsonb)
returns void language plpgsql set search_path = '' as $$
begin
  update fm.casino_wallets set week_net = week_net + p_net, all_net = all_net + p_net, hands = hands + 1, updated_at = now()
   where member_id = p_member;
  insert into fm.casino_log (member_id, game, bet, net, detail) values (p_member, p_game, p_bet, p_net, p_detail);
end $$;

-- no per-pick cuts any more: the board's Family Office money is the weekly deposits {kind:'wealth'}
create or replace function fm.fm_sweep_rows() returns table(member text, bet text, amt bigint, at bigint, match text, pick text, profit bigint)
language plpgsql stable set search_path = '' as $$
begin
  return;
end $$;

-- casino page: what this player's casino has sent to the Family Office, this week so far, and each player's total for the leaderboard
create or replace function fm.cas_state(p_member text, p_owner boolean default false) returns jsonb
language plpgsql set search_path = '' as $$
declare h fm.casino_house; me fm.casino_wallets; b fm.casino_bj; wk date := fm.cas_week(); pw record;
begin
  select * into h from fm.casino_house where id = 1;
  select * into me from fm.casino_wallets where member_id = p_member;
  select * into b from fm.casino_bj where member_id = p_member;
  select * into pw from fm.fo_week_rows(fm.fo_week_of(clock_timestamp()), p_member) r
   where not exists (select 1 from fm.docs d where d.path = 'foweeks/' || to_char(fm.fo_week_of(clock_timestamp()), 'YYYY-MM-DD') and not d.deleted)
   limit 1;
  return jsonb_build_object(
    'me', jsonb_build_object('chips', coalesce(me.chips, 25), 'week', coalesce(me.week_net, 0), 'all', coalesce(me.all_net, 0), 'left', fm.cas_left(p_member),
      'wealth', coalesce((select sum((w.data->>'amount')::numeric) from fm.docs w where w.coll = 'wsweeps' and not w.deleted and w.data->>'src' = 'casino' and w.data->>'member' = p_member), 0),
      'weekGain', coalesce(pw.gain, 0) / 100.0, 'weekB', coalesce(pw.gb, 0) / 100.0, 'weekC', coalesce(pw.gc, 0) / 100.0,
      'weekCut', coalesce(pw.cut, 0) / 100.0, 'weekCutC', coalesce(pw.cut_c, 0) / 100.0,
      'limit', 10, 'out', coalesce((select -sum(x.amount) from fm.casino_topups x where x.target = p_member and x.amount < 0), 0)),
    'house', jsonb_build_object('chips', h.chips + h.reserved, 'free', h.chips, 'start', 250),
    'weekStart', wk, 'start', 25, 'owner', p_owner,
    'topups', case when p_owner then coalesce((
      select jsonb_agg(jsonb_build_object('target', t.target, 'amount', t.amount, 'at', t.at) order by t.at desc)
        from (select * from fm.casino_topups order by at desc limit 10) t), '[]'::jsonb) end,
    'board', coalesce((
      select jsonb_agg(jsonb_build_object('m', t.m->>'id', 'name', coalesce(t.m->>'name', 'Player'),
               'chips', coalesce(w.chips, 25), 'week', coalesce(w.week_net, 0), 'all', coalesce(w.all_net, 0),
               'fo', coalesce((select sum((s.data->>'amount')::numeric) from fm.docs s where s.coll = 'wsweeps' and not s.deleted and s.data->>'src' = 'casino' and s.data->>'member' = t.m->>'id'), 0),
               'hands', coalesce(w.hands, 0), 'out', coalesce((select -sum(x.amount) from fm.casino_topups x where x.target = t.m->>'id' and x.amount < 0), 0)) order by t.ord)
        from jsonb_array_elements(fm.members()) with ordinality as t(m, ord)
        left join fm.casino_wallets w on w.member_id = t.m->>'id'
       where coalesce(t.m->>'id', '') <> ''), '[]'::jsonb),
    'recent', coalesce((
      select jsonb_agg(jsonb_build_object('id', l.id, 'm', l.member_id, 'game', l.game, 'bet', l.bet, 'net', l.net, 'at', l.at, 'detail', l.detail) order by l.at desc)
        from (select * from fm.casino_log where not (game = 'poker' and detail ? 'table' and member_id <> p_member) order by at desc limit 20) l), '[]'::jsonb),
    'live', coalesce((
      select jsonb_agg(jsonb_build_object('m', o.member_id, 'since', o.created_at, 'hand', fm.cas_bj_view(o, false) - 'can') order by o.created_at)
        from fm.casino_bj o where o.member_id <> p_member), '[]'::jsonb),
    'bj', case when b.member_id is null then null else fm.cas_bj_view(b, false) end);
end $$;

-- statements: casino weeks as before (the weekly casino part is a wsweeps doc in its week), plus the week in progress
create or replace function public.fm_statements(p_token text) returns jsonb
language plpgsql stable security definer set search_path = '' as $$
declare s jsonb; rs timestamptz;
begin
  s := fm.sess(p_token);
  if s is null then return jsonb_build_object('error', 'session'); end if;
  select max(at) into rs from fm.casino_reset_backup;
  rs := coalesce(rs, '-infinity'::timestamptz);
  return jsonb_build_object('ok', true, 'wealthStart', fm.wealth_start_ms(), 'pending', fm.fo_pending(null),
    'reset', case when rs = '-infinity'::timestamptz then null else floor(extract(epoch from rs) * 1000) end,
    'chips', coalesce((select jsonb_object_agg(w.member_id, w.chips) from fm.casino_wallets w), '{}'::jsonb),
    'weeks', coalesce((select jsonb_agg(jsonb_build_object('m', g.m, 'wk', g.wk, 'rounds', g.rounds, 'net', g.net, 'add', g.addc,
                                                           'take', g.take, 'xin', g.xin, 'xout', g.xout, 'swept', g.swept) order by g.wk, g.m)
      from (select e.m, e.wk, sum(e.rounds) as rounds, sum(e.net) as net, sum(e.addc) as addc, sum(e.take) as take,
                   sum(e.xin) as xin, sum(e.xout) as xout, sum(e.swept) as swept
      from (
        select l.member_id as m, date_trunc('week', l.at at time zone 'America/New_York')::date as wk,
               1 as rounds, l.net, 0::numeric as addc, 0::numeric as take, 0::numeric as xin, 0::numeric as xout,
               coalesce((l.detail->>'wealth')::numeric, 0) as swept
          from fm.casino_log l where l.at > rs
        union all
        select t.target, date_trunc('week', t.at at time zone 'America/New_York')::date,
               0, 0, greatest(t.amount, 0), greatest(-t.amount, 0), 0, 0, 0
          from fm.casino_topups t where t.at > rs and t.target <> 'house'
        union all
        select d.data->>'member', date_trunc('week', to_timestamp((d.data->>'at')::numeric / 1000) at time zone 'America/New_York')::date,
               0, 0, 0, 0,
               case when d.data->>'dir' = 'to_casino' then (d.data->>'amount')::numeric else 0 end,
               case when d.data->>'dir' = 'to_board' then (d.data->>'amount')::numeric else 0 end, 0
          from fm.docs d where d.coll = 'xfers' and not d.deleted
        union all
        select w.data->>'member', date_trunc('week', to_timestamp((w.data->>'at')::numeric / 1000) at time zone 'America/New_York')::date,
               0, 0, 0, 0, 0, 0, (w.data->>'amount')::numeric
          from fm.docs w where w.coll = 'wsweeps' and not w.deleted and w.data->>'src' = 'casino'
      ) e group by e.m, e.wk) g), '[]'::jsonb));
end $$;
revoke all on function public.fm_statements(text) from public;
grant execute on function public.fm_statements(text) to anon, authenticated, service_role;

-- the Family Office page: the weekly amounts (board deposits {kind:'wealth'} and casino wsweeps), the closed weeks,
-- the week in progress, and for the owner what each account should hold. Amounts in cents unless noted.
create or replace function public.fm_wealth(p_token text) returns jsonb
language plpgsql stable security definer set search_path = '' as $$
declare s jsonb; own boolean; wl jsonb;
begin
  s := fm.sess(p_token);
  if s is null then return jsonb_build_object('error', 'session'); end if;
  own := s->>'r' = 'owner';
  wl := coalesce((select jsonb_agg(q.c order by (q.c->>'at')::numeric desc, q.c->>'m') from (
      select jsonb_build_object('m', x->>'id', 'src', 'fm', 'amt', round(-(d->>'amount')::numeric * 100), 'at', (d->>'at')::numeric, 'note', d->>'note', 'week', d->>'week') as c
        from jsonb_array_elements(fm.members()) x,
             jsonb_array_elements(case when jsonb_typeof(x->'deposits') = 'array' then x->'deposits' else '[]'::jsonb end) d
       where d->>'kind' = 'wealth'
      union all
      select jsonb_build_object('m', w.data->>'member', 'src', 'casino', 'amt', round((w.data->>'amount')::numeric * 100), 'at', (w.data->>'at')::numeric, 'note', w.data->>'note', 'week', w.data->>'week')
        from fm.docs w where w.coll = 'wsweeps' and not w.deleted
    ) q), '[]'::jsonb);
  return jsonb_build_object('ok', true, 'rule', 'weekly', 'start', fm.wealth_start_ms(), 'me', s->>'m', 'owner', own, 'now', fm.now_ms(),
    'fund', (select d.data from fm.docs d where d.path = 'fo/main' and not d.deleted),
    'members', coalesce((select jsonb_agg(jsonb_build_object('id', x->>'id', 'name', x->>'name')) from jsonb_array_elements(fm.members()) x), '[]'::jsonb),
    'weekly', wl, 'catchup', wl, 'fm', '[]'::jsonb, 'casino', '[]'::jsonb, 'rounds', '[]'::jsonb,
    'weeks', coalesce((select jsonb_agg(d.data order by d.path desc) from fm.docs d where d.coll = 'foweeks' and not d.deleted), '[]'::jsonb),
    'pending', fm.fo_pending(null),
    'accounts', case when own then jsonb_build_object(
      'boardCash', coalesce((select sum(fm.board_cash_c(x->>'id')) from jsonb_array_elements(fm.members()) x), 0),
      'slush', coalesce((select round(sum((e->>'amount')::numeric) * 100) from fm.docs d,
                           jsonb_array_elements(case when jsonb_typeof(d.data->'slush') = 'array' then d.data->'slush' else '[]'::jsonb end) e
                          where d.path = 'pool/main' and not d.deleted), 0),
      'casinoPlayers', coalesce((select round(sum(w.chips) * 100) from fm.casino_wallets w), 0),
      'house', coalesce((select round((h.chips + h.reserved) * 100) from fm.casino_house h where h.id = 1), 0)) end);
end $$;
revoke all on function public.fm_wealth(text) from public;
grant execute on function public.fm_wealth(text) to anon, authenticated, service_role;

-- ---------- part 2: the clean start (Dec 21 onward), one time ----------
do $clean$
declare t bigint := fm.now_ms(); pool jsonb; mems jsonb; i int; nb int; nl int; nw int;
begin
  if exists (select 1 from fm.fo_backup where label = 'clean-start' and kind = 'done') then
    raise notice 'clean start already done'; return;
  end if;
  -- a copy of everything this changes
  insert into fm.fo_backup (label, kind, key, data) select 'clean-start', 'casino_wallet', w.member_id, to_jsonb(w) from fm.casino_wallets w;
  insert into fm.fo_backup (label, kind, key, data)
    select 'clean-start', 'casino_log_wealth', l.id::text, jsonb_build_object('member', l.member_id, 'wealth', l.detail->'wealth', 'at', l.at, 'game', l.game, 'net', l.net)
      from fm.casino_log l where l.detail ? 'wealth';
  insert into fm.fo_backup (label, kind, key, data)
    select 'clean-start', 'doc', d.path, to_jsonb(d) from fm.docs d
     where d.path = 'pool/main' or d.coll = 'wsweeps' or (d.coll = 'bets' and (d.data ? 'wealthCut' or d.data->>'status' in ('won', 'lost', 'sold')));

  -- casino: give back the half taken from each win, and the catch-up
  update fm.casino_wallets w set chips = w.chips + s.amt, updated_at = now()
    from (select l.member_id as m, sum((l.detail->>'wealth')::numeric) as amt from fm.casino_log l where l.detail ? 'wealth' group by 1) s
   where w.member_id = s.m;
  update fm.casino_log set detail = detail - 'wealth' where detail ? 'wealth';
  get diagnostics nl = row_count;
  update fm.casino_wallets w set chips = w.chips + s.amt, updated_at = now()
    from (select d.data->>'member' as m, sum((d.data->>'amount')::numeric) as amt from fm.docs d
           where d.coll = 'wsweeps' and not d.deleted and d.data->>'src' = 'casino' group by 1) s
   where w.member_id = s.m;
  update fm.docs set deleted = true, version = version + 1, seq = nextval('fm.seq'), updated_at = clock_timestamp(), updated_by = 'claude'
   where coll = 'wsweeps' and not deleted;
  get diagnostics nw = row_count;

  -- board: drop the catch-up deposits ({kind:'wealth'}) and the catch-up list
  select d.data into pool from fm.docs d where d.path = 'pool/main' and not d.deleted for update;
  mems := pool->'members';
  for i in 0 .. coalesce(jsonb_array_length(mems), 0) - 1 loop
    if jsonb_typeof(mems->i->'deposits') = 'array' then
      mems := jsonb_set(mems, array[i::text, 'deposits'],
        coalesce((select jsonb_agg(e order by o) from jsonb_array_elements(mems->i->'deposits') with ordinality x(e, o)
                   where coalesce(e->>'kind', '') <> 'wealth'), '[]'::jsonb));
    end if;
  end loop;
  perform fm.write_doc('pool/main', (jsonb_set(pool, '{members}', mems) - 'wealthCatchup') || jsonb_build_object('updatedAt', t), 'claude');

  -- picks: drop the saved cuts; every closed pick gets the close time the board already used for it
  perform set_config('fm.closed_edit', 'on', true);
  update fm.docs d set data = jsonb_set(d.data - 'wealthCut', '{closedAt}', to_jsonb(fm.bet_closed_ms(d.data))),
         version = d.version + 1, seq = nextval('fm.seq'), updated_at = clock_timestamp(), updated_by = 'claude'
   where d.coll = 'bets' and not d.deleted and d.data->>'status' in ('won', 'lost', 'sold') and not (d.data ? 'closedAt');
  get diagnostics nb = row_count;
  update fm.docs d set data = d.data - 'wealthCut', version = d.version + 1, seq = nextval('fm.seq'), updated_at = clock_timestamp(), updated_by = 'claude'
   where d.coll = 'bets' and d.data ? 'wealthCut';
  perform set_config('fm.closed_edit', 'off', true);

  insert into fm.fo_backup (label, kind, key, data) values ('clean-start', 'done', null,
    jsonb_build_object('at', t, 'casinoRounds', nl, 'catchupDocs', nw, 'picksStamped', nb));
  raise notice 'clean start: % casino rounds, % catch-up docs, % picks stamped', nl, nw, nb;
end $clean$;
