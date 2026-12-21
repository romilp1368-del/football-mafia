-- Family Office fund numbers (added 2026-12-21): fm_wealth also returns the fund record at fo/main, if it exists.
-- fo/main = {nav: current value per share, navs: [{at, nav}] history, holdings: [{sym, shares, cost, value}], cash, valuedAt}.
-- It is written once something is bought (and when prices are synced). Until then the page uses a value per share of
-- $1.00, so a member's shares equal the dollars they have put in.

create or replace function public.fm_wealth(p_token text) returns jsonb
language plpgsql security definer stable set search_path = '' as $$
declare s jsonb; t0 bigint := fm.wealth_start_ms();
begin
  s := fm.sess(p_token);
  if s is null then return jsonb_build_object('error', 'session'); end if;
  return jsonb_build_object('ok', true, 'start', t0, 'me', s->>'m', 'owner', s->>'r' = 'owner', 'now', fm.now_ms(),
    'fund', (select d.data from fm.docs d where d.path = 'fo/main' and not d.deleted),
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
