-- Applied Dec 19, 2026 after the owner approved it.
-- Watch other players in the casino. Changes one function only (fm.cas_state, which builds the casino page):
-- 1) "live": every OTHER member's blackjack hand still being played (their cards, their bet, the dealer's
--    face-up card; the dealer's face-down card and the rest of the shoe stay hidden, exactly as the player sees it)
-- 2) "recent": each finished game now also carries its id and what happened (cards, the roulette number, the result),
--    so the feed can show hands as they're played. No new tables, nothing about chips changes.
create or replace function fm.cas_state(p_member text, p_owner boolean default false) returns jsonb
language plpgsql volatile set search_path = '' as $$
declare h fm.casino_house; me fm.casino_wallets; b fm.casino_bj; wk date := fm.cas_week();
begin
  select * into h from fm.casino_house where id = 1;
  select * into me from fm.casino_wallets where member_id = p_member;
  select * into b from fm.casino_bj where member_id = p_member;
  return jsonb_build_object(
    'me', jsonb_build_object('chips', coalesce(me.chips, 25), 'week', coalesce(me.week_net, 0), 'all', coalesce(me.all_net, 0)),
    'house', jsonb_build_object('chips', h.chips + h.reserved, 'free', h.chips, 'start', 250),
    'weekStart', wk, 'start', 25, 'owner', p_owner,
    'topups', case when p_owner then coalesce((
      select jsonb_agg(jsonb_build_object('target', t.target, 'amount', t.amount, 'at', t.at) order by t.at desc)
        from (select * from fm.casino_topups order by at desc limit 10) t), '[]'::jsonb) end,
    'board', coalesce((
      select jsonb_agg(jsonb_build_object('m', t.m->>'id', 'name', coalesce(t.m->>'name', 'Player'),
               'chips', coalesce(w.chips, 25), 'week', coalesce(w.week_net, 0), 'all', coalesce(w.all_net, 0),
               'hands', coalesce(w.hands, 0)) order by t.ord)
        from jsonb_array_elements(fm.members()) with ordinality as t(m, ord)
        left join fm.casino_wallets w on w.member_id = t.m->>'id'
       where coalesce(t.m->>'id', '') <> ''), '[]'::jsonb),
    'recent', coalesce((
      select jsonb_agg(jsonb_build_object('id', l.id, 'm', l.member_id, 'game', l.game, 'bet', l.bet, 'net', l.net, 'at', l.at, 'detail', l.detail) order by l.at desc)
        from (select * from fm.casino_log order by at desc limit 20) l), '[]'::jsonb),
    'live', coalesce((
      select jsonb_agg(jsonb_build_object('m', o.member_id, 'since', o.created_at, 'hand', fm.cas_bj_view(o, false) - 'can') order by o.created_at)
        from fm.casino_bj o where o.member_id <> p_member), '[]'::jsonb),
    'bj', case when b.member_id is null then null else fm.cas_bj_view(b, false) end);
end $$;
revoke all on function fm.cas_state(text, boolean) from public, anon, authenticated;
