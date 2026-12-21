-- Weekly statements (added 2026-12-21): the casino side of every player's week, for everyone signed in to see.
-- The board side is worked out in the page from the board's own data. Weeks run Monday to Sunday, New York time.
-- The casino restarted at $25 each on the last reset (fm.casino_reset_backup), so its ledger starts there:
-- chips at any moment = 25 + owner adds/take-backs + round results + transfers in − transfers out, all after the reset.
-- That ledger matches casino_wallets.chips exactly (checked 2026-12-21), except while a hand is still being played.
create or replace function public.fm_statements(p_token text) returns jsonb
language plpgsql security definer stable set search_path = '' as $$
declare s jsonb; rs timestamptz;
begin
  s := fm.sess(p_token);
  if s is null then return jsonb_build_object('error', 'session'); end if;
  select max(at) into rs from fm.casino_reset_backup;
  rs := coalesce(rs, '-infinity'::timestamptz);
  return jsonb_build_object('ok', true,
    'reset', case when rs = '-infinity'::timestamptz then null else floor(extract(epoch from rs) * 1000) end,
    'chips', coalesce((select jsonb_object_agg(w.member_id, w.chips) from fm.casino_wallets w), '{}'::jsonb),
    'weeks', coalesce((select jsonb_agg(jsonb_build_object('m', g.m, 'wk', g.wk, 'rounds', g.rounds, 'net', g.net, 'add', g.addc,
                                                           'take', g.take, 'xin', g.xin, 'xout', g.xout) order by g.wk, g.m)
      from (select e.m, e.wk, sum(e.rounds) as rounds, sum(e.net) as net, sum(e.addc) as addc, sum(e.take) as take, sum(e.xin) as xin, sum(e.xout) as xout
      from (
        select l.member_id as m, date_trunc('week', l.at at time zone 'America/New_York')::date as wk,
               1 as rounds, l.net, 0::numeric as addc, 0::numeric as take, 0::numeric as xin, 0::numeric as xout
          from fm.casino_log l where l.at > rs
        union all
        select t.target, date_trunc('week', t.at at time zone 'America/New_York')::date,
               0, 0, greatest(t.amount, 0), greatest(-t.amount, 0), 0, 0
          from fm.casino_topups t where t.at > rs and t.target <> 'house'
        union all
        select d.data->>'member', date_trunc('week', to_timestamp((d.data->>'at')::numeric / 1000) at time zone 'America/New_York')::date,
               0, 0, 0, 0,
               case when d.data->>'dir' = 'to_casino' then (d.data->>'amount')::numeric else 0 end,
               case when d.data->>'dir' = 'to_board' then (d.data->>'amount')::numeric else 0 end
          from fm.docs d where d.coll = 'xfers' and not d.deleted
      ) e group by e.m, e.wk) g), '[]'::jsonb));
end $$;
revoke all on function public.fm_statements(text) from public;
grant execute on function public.fm_statements(text) to anon, authenticated, service_role;
