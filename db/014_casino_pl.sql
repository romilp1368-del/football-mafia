-- Casino P/L counts from the $25 everyone starts with (applied 2026-12-19; run once, it is not repeatable).
-- Chips the owner adds count as profit and chips he takes back come off it, so a player's
-- all-time P/L always equals their balance minus $25. cas_state also returns each player's
-- total taken back ("out"), so the leaderboard can show P/L with take-outs added back.
do $mig$
declare d text; a text; b text;
begin
  -- 1. count every earlier top-up and take-back in P/L
  update fm.casino_wallets w
     set all_net = w.all_net + t.s,
         week_net = w.week_net + coalesce(t.sw, 0)
    from (select target, sum(amount) as s,
                 sum(amount) filter (where (at at time zone 'America/New_York')::date >= fm.cas_week()) as sw
            from fm.casino_topups where target <> 'house' group by target) t
   where t.target = w.member_id;

  -- 2. adding chips counts as profit, taking them back comes off it
  d := pg_get_functiondef('public.fm_casino_add(text,text,numeric)'::regprocedure);
  a := 'update fm.casino_wallets set chips = chips + p_amount, updated_at = now() where member_id = p_target;';
  if position(a in d) = 0 then raise exception 'fm_casino_add changed'; end if;
  execute replace(d, a, 'update fm.casino_wallets set chips = chips + p_amount, week_net = week_net + p_amount, all_net = all_net + p_amount, updated_at = now() where member_id = p_target;');

  d := pg_get_functiondef('public.fm_casino_deduct(text,text,numeric)'::regprocedure);
  a := 'update fm.casino_wallets set chips = chips - p_amount, updated_at = now() where member_id = p_member;';
  if position(a in d) = 0 then raise exception 'fm_casino_deduct changed'; end if;
  execute replace(d, a, 'update fm.casino_wallets set chips = chips - p_amount, week_net = week_net - p_amount, all_net = all_net - p_amount, updated_at = now() where member_id = p_member;');

  -- 3. everyone's total taken back, for the "Incl. taken out" leaderboard
  d := pg_get_functiondef('fm.cas_state(text,boolean)'::regprocedure);
  a := $x$'all', coalesce(me.all_net, 0))$x$;
  b := $x$'hands', coalesce(w.hands, 0)) order by t.ord)$x$;
  if position(a in d) = 0 or position(b in d) = 0 then raise exception 'cas_state changed'; end if;
  d := replace(d, a, $x$'all', coalesce(me.all_net, 0), 'out', coalesce((select -sum(x.amount) from fm.casino_topups x where x.target = p_member and x.amount < 0), 0))$x$);
  d := replace(d, b, $x$'hands', coalesce(w.hands, 0), 'out', coalesce((select -sum(x.amount) from fm.casino_topups x where x.target = t.m->>'id' and x.amount < 0), 0)) order by t.ord)$x$);
  execute d;
end $mig$;
