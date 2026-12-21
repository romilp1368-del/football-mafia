-- Family Office catch-up (asked 2026-12-21): a one-time 25% of everyone's net game profit from before the 50% rule
-- started (3:46 AM New York time, Dec 21, 2026). The board began on Dec 8, so this covers the last 3 weeks.
--   Football Mafia: closed picks the 50% rule doesn't cover (bought before 3:46 AM). Net profit = wins minus losses;
--     anyone down overall pays nothing. 25%, rounded down to the cent, recorded as a deposit {kind:'wealth'} on the
--     player in pool/main, so the board, statements and transfers all see it.
--   Casino: ranked rounds since the Dec 19 reset and before 3:46 AM (that includes Romil's four rounds at 3:06–3:12 AM).
--     25% of net, rounded down to the cent, comes off chips and is recorded as a doc at wsweeps/<id> {src:'casino'}.
--   Bonuses and money the owner added are not included. P/L does not change.
-- Part 1 updates functions (safe to run again); part 2 is the one-time catch-up and refuses to run twice.

-- casino page: chips sent to the Family Office now include catch-ups
do $mig$
declare d text; a text;
begin
  d := pg_get_functiondef('fm.cas_state(text,boolean)'::regprocedure);
  if position('wsweeps' in d) > 0 then raise notice 'cas_state already counts catch-ups'; return; end if;
  a := $x$'wealth', coalesce((select sum((l.detail->>'wealth')::numeric) from fm.casino_log l where l.member_id = p_member and l.detail ? 'wealth'), 0),$x$;
  if position(a in d) = 0 then raise exception 'cas_state changed'; end if;
  execute replace(d, a, $x$'wealth', coalesce((select sum((l.detail->>'wealth')::numeric) from fm.casino_log l where l.member_id = p_member and l.detail ? 'wealth'), 0) + coalesce((select sum((w.data->>'amount')::numeric) from fm.docs w where w.coll = 'wsweeps' and not w.deleted and w.data->>'src' = 'casino' and w.data->>'member' = p_member), 0),$x$);
end $mig$;

-- statements: casino catch-ups count as chips sent to the Family Office ('swept') in the week they happened
create or replace function public.fm_statements(p_token text) returns jsonb
language plpgsql security definer stable set search_path = '' as $$
declare s jsonb; rs timestamptz;
begin
  s := fm.sess(p_token);
  if s is null then return jsonb_build_object('error', 'session'); end if;
  select max(at) into rs from fm.casino_reset_backup;
  rs := coalesce(rs, '-infinity'::timestamptz);
  return jsonb_build_object('ok', true, 'wealthStart', fm.wealth_start_ms(),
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

-- the Family Office page: also lists catch-ups (board deposits of kind 'wealth' and casino wsweeps), amounts in cents
create or replace function public.fm_wealth(p_token text) returns jsonb
language plpgsql security definer stable set search_path = '' as $$
declare s jsonb; t0 bigint := fm.wealth_start_ms();
begin
  s := fm.sess(p_token);
  if s is null then return jsonb_build_object('error', 'session'); end if;
  return jsonb_build_object('ok', true, 'start', t0, 'me', s->>'m', 'owner', s->>'r' = 'owner', 'now', fm.now_ms(),
    'members', coalesce((select jsonb_agg(jsonb_build_object('id', x->>'id', 'name', x->>'name')) from jsonb_array_elements(fm.members()) x), '[]'::jsonb),
    'fm', coalesce((select jsonb_agg(jsonb_build_object('m', r.member, 'bet', r.bet, 'amt', r.amt, 'at', r.at, 'match', r.match, 'pick', r.pick, 'profit', r.profit) order by r.at desc)
                    from fm.fm_sweep_rows() r), '[]'::jsonb),
    'casino', coalesce((select jsonb_agg(jsonb_build_object('m', c.m, 'day', c.day, 'amt', c.amt, 'wins', c.wins) order by c.day desc, c.m)
                        from (select l.member_id as m, (l.at at time zone 'America/New_York')::date as day,
                                     sum((l.detail->>'wealth')::numeric) as amt, count(*) as wins
                                from fm.casino_log l where l.detail ? 'wealth' group by 1, 2) c), '[]'::jsonb),
    'catchup', coalesce((select jsonb_agg(q.c order by (q.c->>'at')::numeric desc, q.c->>'m') from (
        select jsonb_build_object('m', x->>'id', 'src', 'fm', 'amt', round(-(d->>'amount')::numeric * 100), 'at', (d->>'at')::numeric, 'note', d->>'note') as c
          from jsonb_array_elements(fm.members()) x,
               jsonb_array_elements(case when jsonb_typeof(x->'deposits') = 'array' then x->'deposits' else '[]'::jsonb end) d
         where d->>'kind' = 'wealth'
        union all
        select jsonb_build_object('m', w.data->>'member', 'src', 'casino', 'amt', round((w.data->>'amount')::numeric * 100), 'at', (w.data->>'at')::numeric, 'note', w.data->>'note')
          from fm.docs w where w.coll = 'wsweeps' and not w.deleted
      ) q), '[]'::jsonb));
end $$;
revoke all on function public.fm_wealth(text) from public;
grant execute on function public.fm_wealth(text) to anon, authenticated, service_role;

-- ---------- part 2: the one-time catch-up ----------
do $catch$
declare
  t bigint := fm.now_ms(); t0 bigint := fm.wealth_start_ms(); pool jsonb; mems jsonb; i int; r record; rs timestamptz;
  note constant text := 'Catch-up: 25% of profit from the last 3 weeks';
begin
  select d.data into pool from fm.docs d where d.path = 'pool/main' and not d.deleted for update;
  if exists (select 1 from jsonb_array_elements(pool->'members') x,
                    jsonb_array_elements(case when jsonb_typeof(x->'deposits') = 'array' then x->'deposits' else '[]'::jsonb end) d
              where d->>'note' = note)
     or exists (select 1 from fm.docs w where w.coll = 'wsweeps' and not w.deleted and w.data->>'note' = note) then
    raise exception 'catch-up already done';
  end if;

  -- Football Mafia: net profit on closed picks the 50% rule doesn't cover
  mems := pool->'members';
  for r in
    with closed as (
      select x.data b from fm.docs x where x.coll = 'bets' and not x.deleted
        and x.data->>'status' in ('won', 'lost', 'sold') and coalesce(x.data->>'fund', '') <> 'slush'
        and coalesce(x.data->>'covered', '') in ('', 'false', '0', 'null')
        and not (jsonb_typeof(x.data->'createdAt') = 'number' and (x.data->>'createdAt')::numeric >= t0
                 and (coalesce(x.data->>'parent', '') = '' or exists (select 1 from fm.docs y where y.path = 'bets/' || (x.data->>'parent')
                        and not y.deleted and jsonb_typeof(y.data->'createdAt') = 'number' and (y.data->>'createdAt')::numeric >= t0)))
    ), cv as (
      select b,
        (case when jsonb_typeof(b->'paidC') = 'number' then (b->>'paidC')::numeric
              else greatest(0, coalesce(trunc((b->>'contracts')::numeric), 0)) * coalesce(trunc((b->>'price')::numeric), 0) end)::bigint c,
        (case when b->>'status' = 'won' then greatest(0, coalesce(trunc((b->>'contracts')::numeric), 0)) * 100
              when b->>'status' = 'sold' then case when jsonb_typeof(b->'gotC') = 'number' then (b->>'gotC')::numeric
                   else greatest(0, coalesce(trunc((b->>'contracts')::numeric), 0)) * coalesce(trunc((b->>'exit')::numeric), 0) end
              else 0 end)::bigint v
      from closed
    ), shares as (
      select bk.bs[j] m, fm.split_w(cv.v, bk.ws, j) - fm.split_w(cv.c, bk.ws, j) p
      from cv, lateral fm.pick_backers(cv.b) bk, lateral generate_subscripts(bk.bs, 1) j
      where bk.bs is not null
    )
    select m, floor(sum(p) / 4.0)::bigint take_c from shares group by m having sum(p) > 0
  loop
    if r.take_c > 0 then
      i := null;
      select o - 1 into i from jsonb_array_elements(mems) with ordinality e(x, o) where x->>'id' = r.m;
      if i is null then continue; end if;
      mems := jsonb_set(mems, array[i::text, 'deposits'],
        coalesce(case when jsonb_typeof(mems->i->'deposits') = 'array' then mems->i->'deposits' end,
                 case when jsonb_typeof(mems->i->'amount') = 'number' and (mems->i->>'amount')::numeric > 0
                      then jsonb_build_array(jsonb_build_object('amount', (mems->i->>'amount')::numeric, 'at', 0)) else '[]'::jsonb end)
        || jsonb_build_array(jsonb_build_object('at', t, 'kind', 'wealth', 'amount', -(r.take_c / 100.0), 'note', note)));
      raise notice 'board %: %', r.m, r.take_c;
    end if;
  end loop;
  perform fm.write_doc('pool/main', jsonb_set(pool, '{members}', mems) || jsonb_build_object('updatedAt', t), 'claude');

  -- casino: net of ranked rounds after the reset and before 3:46 AM
  select max(at) into rs from fm.casino_reset_backup;
  for r in
    select l.member_id m, floor(sum(l.net) * 25) / 100.0 take
      from fm.casino_log l where l.at > coalesce(rs, '-infinity'::timestamptz) and l.at < to_timestamp(t0 / 1000.0)
     group by l.member_id having sum(l.net) > 0
  loop
    if r.take > 0 then
      update fm.casino_wallets set chips = chips - r.take, updated_at = now() where member_id = r.m;
      perform fm.write_doc('wsweeps/c' || t || r.m,
        jsonb_build_object('id', 'c' || t || r.m, 'member', r.m, 'src', 'casino', 'amount', r.take, 'at', t, 'note', note), 'claude');
      raise notice 'casino %: %', r.m, r.take;
    end if;
  end loop;
end $catch$;
