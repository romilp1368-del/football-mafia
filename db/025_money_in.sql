-- Family Office "Money in" tab (2026-12-22): fm_wealth also returns every ranked casino round from the last 45 days
-- that sent money to the Family Office (who, game, win, amount, time), so the page can show what came in each day.

create or replace function public.fm_wealth(p_token text) returns jsonb
language plpgsql security definer stable set search_path = '' as $$
declare s jsonb; t0 bigint := fm.wealth_start_ms();
begin
  s := fm.sess(p_token);
  if s is null then return jsonb_build_object('error', 'session'); end if;
  return jsonb_build_object('ok', true, 'start', t0, 'me', s->>'m', 'owner', s->>'r' = 'owner', 'now', fm.now_ms(),
    'fund', (select d.data from fm.docs d where d.path = 'fo/main' and not d.deleted),
    'rounds', coalesce((select jsonb_agg(jsonb_build_object('m', l.member_id, 'g', l.game, 'net', l.net, 'amt', (l.detail->>'wealth')::numeric,
                                                          'at', floor(extract(epoch from l.at) * 1000)) order by l.at desc)
                          from fm.casino_log l where l.detail ? 'wealth' and l.at >= now() - interval '45 days'), '[]'::jsonb),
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
