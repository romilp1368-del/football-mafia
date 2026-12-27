-- 034: cash outs are Football Mafia winnings only (asked 2026-12-27: "they can only cash out football mafia winnings
-- and nothing else"). Winnings are what the board counts as profit (picks, slush-fund prizes and money Romil adds as
-- profit, after the Syndicate Fund's half), but only the part sitting in free cash. Never the money a player put in
-- themselves (their $50 start, or any plain deposit), never casino chips, never money moved over from the casino.
--   cashable = board cash - own money put in - net money moved over from the casino (if positive)
--              - this week's Syndicate Fund half (board part, plus the casino part chips can't cover)
-- Earlier cash outs are already out of board cash. Same as 032 for everyone today (all started with $50, no
-- other plain deposits); this just stops assuming the $50.
create or replace function fm.cashout_room(p_member text) returns jsonb
language plpgsql stable set search_path = '' as $$
declare cash bigint; own bigint := 0; wk date; cb bigint := 0; cc bigint := 0; ch bigint; fromc bigint := 0; waiting int := 0; mx bigint;
begin
  cash := fm.board_cash_c(p_member);
  -- the player's own money: plain deposits (the start, money put in); everything else is profit, a cut, a cash out or a transfer
  select coalesce(round(sum((d->>'amount')::numeric) * 100), 0)::bigint into own
    from jsonb_array_elements(fm.members()) x,
         jsonb_array_elements(case when jsonb_typeof(x->'deposits') = 'array' then x->'deposits' else '[]'::jsonb end) d
   where x->>'id' = p_member and coalesce(d->>'kind', '') not in ('bonus', 'profit', 'wealth', 'payout', 'transfer');
  -- older records keep the start as "amount" on the member
  if not exists (select 1 from jsonb_array_elements(fm.members()) x where x->>'id' = p_member and jsonb_typeof(x->'deposits') = 'array') then
    select coalesce(round((x->>'amount')::numeric * 100), 0)::bigint into own from jsonb_array_elements(fm.members()) x
     where x->>'id' = p_member and jsonb_typeof(x->'amount') = 'number';
  end if;
  -- the week that's still open: this one, or next one if this one was closed early
  wk := fm.fo_week_of(to_timestamp(fm.now_ms() / 1000.0));
  if exists (select 1 from fm.docs where path = 'foweeks/' || to_char(wk, 'YYYY-MM-DD') and not deleted) then wk := wk + 7; end if;
  select coalesce(sum(x.cut_b), 0), coalesce(sum(x.cut_c), 0) into cb, cc from fm.fo_week_rows(wk, p_member) x;
  select round(w.chips * 100)::bigint into ch from fm.casino_wallets w where w.member_id = p_member;
  cb := cb + greatest(0, cc - greatest(coalesce(ch, 0), 0));
  -- money moved over from the casino stays play money
  select greatest(0, coalesce(round(sum((d->>'amount')::numeric) * 100), 0))::bigint into fromc
    from jsonb_array_elements(fm.members()) x,
         jsonb_array_elements(case when jsonb_typeof(x->'deposits') = 'array' then x->'deposits' else '[]'::jsonb end) d
   where x->>'id' = p_member and d->>'kind' = 'transfer';
  select count(*) into waiting from fm.docs
   where coll = 'cashouts' and not deleted and data->>'member' = p_member and data->>'state' = 'requested';
  mx := greatest(0, floor((cash - own - fromc - cb) / 100.0))::bigint;
  return jsonb_build_object('cash', cash, 'own', own, 'floor', own, 'winnings', greatest(0, cash - own - fromc),
                            'weekCut', cb, 'fromCasino', fromc, 'max', mx, 'waiting', waiting);
end $$;
revoke all on function fm.cashout_room(text) from public, anon, authenticated;
