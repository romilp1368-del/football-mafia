-- Wealth Creation (added 2026-12-21): half of every win is set aside automatically, from 3:46 AM New York time
-- on Dec 21, 2026 (1797842760000 ms). Earlier picks and rounds are never touched.
--   Football Mafia: each pick bought (created) from then on; when it closes up for a backer (won, or sold for more than
--     it cost), half of that backer's profit, rounded down to the cent, moves to Wealth. Nothing is stored: it is worked
--     out from the picks, here and in index.html, the same way, so it can't be skipped or forgotten.
--   Casino (ranked): every round that wins sends half the win to Wealth straight away (cas_settle); it is recorded on
--     the round in casino_log.detail.wealth. Fun mode is not included.
-- Moving money to Wealth never changes P/L. Casino rounds are no longer deleted after 120 days (Wealth and the
-- statements read them). Safe to run again.

create or replace function fm.wealth_start_ms() returns bigint
language sql immutable set search_path = '' as $$ select 1797842760000::bigint $$;

-- kickoff text ("2026-12-21T15:00" New York time, or a date with no time yet = 3 PM) as ms, like koMs() in index.html
create or replace function fm.ko_ms(k text) returns bigint
language plpgsql stable set search_path = '' as $$
begin
  k := btrim(coalesce(k, ''));
  if k ~ '^\d{4}-\d{2}-\d{2}$' then k := k || 'T15:00'; end if;
  if k !~ '^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}' then return null; end if;
  return floor(extract(epoch from (left(k, 16)::timestamp at time zone 'America/New_York')) * 1000);
exception when others then return null;
end $$;

-- backers of a pick in the order they joined, and their weights (contract counts when everyone has one, else equal)
create or replace function fm.pick_backers(b jsonb, out bs text[], out ws bigint[])
language plpgsql stable set search_path = '' as $$
declare i int; k int; nn bigint; allpos boolean := true;
begin
  select array_agg(mem order by first_at, mem) into bs from (
    select y.data->>'member' as mem, min(coalesce((y.data->>'at')::numeric, 0)) as first_at
      from fm.docs y where y.coll = 'backs' and not y.deleted and y.data->>'pick' = b->>'id' and coalesce(y.data->>'member', '') <> ''
     group by y.data->>'member') q;
  if bs is null then
    if coalesce(b->>'member', '') = '' then return; end if;
    bs := array[b->>'member'];
  end if;
  k := array_length(bs, 1); ws := array[]::bigint[];
  for i in 1..k loop
    select round((y.data->>'n')::numeric) into nn from fm.docs y
     where y.coll = 'backs' and not y.deleted and y.data->>'pick' = b->>'id' and y.data->>'member' = bs[i]
       and (y.data->>'n') ~ '^[0-9]+(\.[0-9]+)?$' limit 1;
    if nn is null or nn <= 0 then allpos := false; nn := 0; end if;
    ws := ws || nn;
  end loop;
  if not allpos then ws := array_fill(1::bigint, array[k]); end if;
end $$;

-- every Football Mafia sweep: one row per backer per closed pick that made them money
create or replace function fm.fm_sweep_rows() returns table(member text, bet text, amt bigint, at bigint, match text, pick text, profit bigint)
language plpgsql stable set search_path = '' as $$
declare b jsonb; par jsonb; bk record; k int; i int; nn bigint; c bigint; v bigint; st text; p bigint; t0 bigint := fm.wealth_start_ms(); sat bigint;
begin
  for b in select x.data from fm.docs x where x.coll = 'bets' and not x.deleted
             and coalesce(x.data->>'status', '') in ('won', 'lost', 'sold') and coalesce(x.data->>'fund', '') <> 'slush'
             and jsonb_typeof(x.data->'createdAt') = 'number' and (x.data->>'createdAt')::numeric >= t0 loop
    if coalesce(b->>'parent', '') <> '' then
      par := null;
      select y.data into par from fm.docs y where y.path = 'bets/' || (b->>'parent') and not y.deleted;
      if par is null or jsonb_typeof(par->'createdAt') <> 'number' or (par->>'createdAt')::numeric < t0 then continue; end if;
    end if;
    if coalesce(b->>'covered', '') not in ('', 'false', '0', 'null') then continue; end if;
    select * into bk from fm.pick_backers(b);
    if bk.bs is null then continue; end if;
    k := array_length(bk.bs, 1);
    st := b->>'status';
    nn := greatest(0, coalesce(trunc((b->>'contracts')::numeric), 0))::bigint;
    c := case when jsonb_typeof(b->'paidC') = 'number' then (b->>'paidC')::numeric else nn * coalesce(trunc((b->>'price')::numeric), 0) end;
    v := case when st = 'won' then nn * 100
              when st = 'sold' then case when jsonb_typeof(b->'gotC') = 'number' then (b->>'gotC')::numeric else nn * coalesce(trunc((b->>'exit')::numeric), 0) end
              else 0 end;
    sat := least(fm.now_ms(), coalesce(fm.ko_ms(b->>'kickoff'),
                 case when jsonb_typeof(b->'updatedAt') = 'number' then (b->>'updatedAt')::numeric::bigint end,
                 (b->>'createdAt')::numeric::bigint));
    for i in 1..k loop
      p := fm.split_w(v, bk.ws, i) - fm.split_w(c, bk.ws, i);
      if p > 1 then
        member := bk.bs[i]; bet := b->>'id'; amt := floor(p / 2.0); at := sat; match := b->>'match'; pick := b->>'pick'; profit := p;
        return next;
      end if;
    end loop;
  end loop;
end $$;
revoke all on function fm.fm_sweep_rows() from public, anon, authenticated;

-- board free cash now leaves out what went to Wealth (same as stats() in index.html)
create or replace function fm.board_cash_c(p_member text) returns bigint
language plpgsql stable set search_path = '' as $$
declare
  m jsonb; d jsonb; inc numeric := 0; spent bigint := 0; back bigint := 0;
  b jsonb; bk record; idx int; st text; nn bigint; c bigint; v bigint;
begin
  select x into m from jsonb_array_elements(fm.members()) x where x->>'id' = p_member;
  if m is null then return 0; end if;
  if jsonb_typeof(m->'deposits') = 'array' then
    for d in select * from jsonb_array_elements(m->'deposits') loop
      if jsonb_typeof(d->'amount') = 'number' then inc := inc + (d->>'amount')::numeric; end if;
    end loop;
  elsif jsonb_typeof(m->'amount') = 'number' and (m->>'amount')::numeric > 0 then
    inc := (m->>'amount')::numeric;
  end if;
  for b in select x.data from fm.docs x where x.coll = 'bets' and not x.deleted
             and coalesce(x.data->>'status', '') not in ('pending', 'vote') and coalesce(x.data->>'fund', '') <> 'slush' loop
    select * into bk from fm.pick_backers(b);
    if bk.bs is null then continue; end if;
    idx := array_position(bk.bs, p_member);
    if idx is null then continue; end if;
    st := b->>'status';
    nn := greatest(0, coalesce(trunc((b->>'contracts')::numeric), 0))::bigint;
    if coalesce(b->>'covered', '') not in ('', 'false', '0', 'null') then c := 0; v := 0;
    else
      c := case when jsonb_typeof(b->'paidC') = 'number' then (b->>'paidC')::numeric
                else nn * coalesce(trunc((b->>'price')::numeric), 0) end;
      v := case when st = 'lost' then 0
                when st = 'won' then nn * 100
                when st = 'sold' then case when jsonb_typeof(b->'gotC') = 'number' then (b->>'gotC')::numeric else nn * coalesce(trunc((b->>'exit')::numeric), 0) end
                else nn * case when jsonb_typeof(b->'now') = 'number' then (b->>'now')::numeric else coalesce(trunc((b->>'price')::numeric), 0) end end;
    end if;
    spent := spent + fm.split_w(c, bk.ws, idx);
    if st <> 'open' then back := back + fm.split_w(v, bk.ws, idx); end if;
  end loop;
  return round(inc * 100)::bigint - spent + back
         - coalesce((select sum(s.amt) from fm.fm_sweep_rows() s where s.member = p_member), 0);
end $$;
revoke all on function fm.board_cash_c(text) from public, anon, authenticated;

-- casino: half of every winning ranked round goes to Wealth; the round's P/L still counts in full
create or replace function fm.cas_settle(p_member text, p_game text, p_bet numeric, p_net numeric, p_detail jsonb)
returns void language plpgsql set search_path to '' as $$
declare sw numeric := 0;
begin
  if p_net > 0 and fm.now_ms() >= fm.wealth_start_ms() then sw := round(p_net / 2, 2); end if;
  update fm.casino_wallets set chips = chips - sw, week_net = week_net + p_net, all_net = all_net + p_net, hands = hands + 1, updated_at = now()
   where member_id = p_member;
  insert into fm.casino_log (member_id, game, bet, net, detail)
  values (p_member, p_game, p_bet, p_net, case when sw > 0 then coalesce(p_detail, '{}'::jsonb) || jsonb_build_object('wealth', sw) else p_detail end);
end $$;

-- casino page: what this player's wins have sent to Wealth
do $mig$
declare d text; a text;
begin
  d := pg_get_functiondef('fm.cas_state(text,boolean)'::regprocedure);
  if position('''wealth''' in d) > 0 then raise notice 'cas_state already has wealth'; return; end if;
  a := $x$'left', fm.cas_left(p_member),$x$;
  if position(a in d) = 0 then raise exception 'cas_state changed'; end if;
  execute replace(d, a, a || $x$ 'wealth', coalesce((select sum((l.detail->>'wealth')::numeric) from fm.casino_log l where l.member_id = p_member and l.detail ? 'wealth'), 0),$x$);
end $mig$;

-- statements: the casino side now also reports what went to Wealth each week ('swept')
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
      ) e group by e.m, e.wk) g), '[]'::jsonb));
end $$;
revoke all on function public.fm_statements(text) from public;
grant execute on function public.fm_statements(text) to anon, authenticated, service_role;

-- the Wealth page: everyone's balance (Football Mafia and casino parts) and recent sweeps; everyone signed in can see it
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
                                from fm.casino_log l where l.detail ? 'wealth' group by 1, 2) c), '[]'::jsonb));
end $$;
revoke all on function public.fm_wealth(text) from public;
grant execute on function public.fm_wealth(text) to anon, authenticated, service_role;
