-- Family Office floor (asked 2026-12-21): the 50% cut never takes anyone below the hard balance.
--   Casino: $25 in chips.  Football Mafia: $50 of free cash on the board.
-- The cut is half of the part of a win that lands above the floor:
--   cut = half of min(win, balance after the win - floor), never below 0.
-- A win that only brings someone back up to the floor isn't cut at all; for anyone well above the floor nothing changes.
-- Football Mafia cuts depend on the player's cash at the moment a pick settles, so from now on they are worked out
-- once, when the pick closes, and kept on the pick as data.wealthCut = {member id: cents}. Picks closed before this
-- (none had a cut yet) keep the old rule (half of the profit).

-- ---------- casino ----------
create or replace function fm.cas_settle(p_member text, p_game text, p_bet numeric, p_net numeric, p_detail jsonb)
returns void language plpgsql set search_path to '' as $$
declare sw numeric := 0; ch numeric;
begin
  if p_net > 0 and fm.now_ms() >= fm.wealth_start_ms() then
    select w.chips into ch from fm.casino_wallets w where w.member_id = p_member for update;   -- already includes this win
    sw := round(least(p_net, greatest(0, coalesce(ch, 0) - 25)) / 2, 2);
  end if;
  update fm.casino_wallets set chips = chips - sw, week_net = week_net + p_net, all_net = all_net + p_net, hands = hands + 1, updated_at = now()
   where member_id = p_member;
  insert into fm.casino_log (member_id, game, bet, net, detail)
  values (p_member, p_game, p_bet, p_net, case when sw > 0 then coalesce(p_detail, '{}'::jsonb) || jsonb_build_object('wealth', sw) else p_detail end);
end $$;

-- ---------- Football Mafia ----------
-- is a closed pick part of the 50% rule? (not slush, not covered, not one the one-time catch-up already counted)
create or replace function fm.sweep_eligible(b jsonb, ids text[]) returns boolean
language plpgsql stable set search_path = '' as $$
declare par jsonb; t0 bigint := fm.wealth_start_ms();
begin
  if coalesce(b->>'status', '') not in ('won', 'lost', 'sold') or coalesce(b->>'fund', '') = 'slush' then return false; end if;
  if coalesce(b->>'covered', '') not in ('', 'false', '0', 'null') then return false; end if;
  if ids is not null and cardinality(ids) > 0 then
    return not ((b->>'id') = any(ids));
  end if;
  if jsonb_typeof(b->'createdAt') <> 'number' or (b->>'createdAt')::numeric < t0 then return false; end if;
  if coalesce(b->>'parent', '') <> '' then
    select y.data into par from fm.docs y where y.path = 'bets/' || (b->>'parent') and not y.deleted;
    if par is null or jsonb_typeof(par->'createdAt') <> 'number' or (par->>'createdAt')::numeric < t0 then return false; end if;
  end if;
  return true;
end $$;
revoke all on function fm.sweep_eligible(jsonb, text[]) from public, anon, authenticated;

create or replace function fm.catchup_ids() returns text[]
language sql stable set search_path = '' as $$
  select array(select jsonb_array_elements_text(d.data->'wealthCatchup'->'ids'))
    from fm.docs d where d.path = 'pool/main' and not d.deleted and jsonb_typeof(d.data->'wealthCatchup'->'ids') = 'array'
$$;
revoke all on function fm.catchup_ids() from public, anon, authenticated;

-- each backer's profit on a closed pick (cents), split the same way the board splits it
create or replace function fm.bet_profits(b jsonb) returns table(member text, profit bigint)
language plpgsql stable set search_path = '' as $$
declare bk record; k int; i int; nn bigint; c bigint; v bigint; st text;
begin
  select * into bk from fm.pick_backers(b);
  if bk.bs is null then return; end if;
  k := array_length(bk.bs, 1);
  st := b->>'status';
  nn := greatest(0, coalesce(trunc((b->>'contracts')::numeric), 0))::bigint;
  c := case when jsonb_typeof(b->'paidC') = 'number' then (b->>'paidC')::numeric else nn * coalesce(trunc((b->>'price')::numeric), 0) end;
  v := case when st = 'won' then nn * 100
            when st = 'sold' then case when jsonb_typeof(b->'gotC') = 'number' then (b->>'gotC')::numeric else nn * coalesce(trunc((b->>'exit')::numeric), 0) end
            else 0 end;
  for i in 1..k loop
    member := bk.bs[i]; profit := fm.split_w(v, bk.ws, i) - fm.split_w(c, bk.ws, i);
    return next;
  end loop;
end $$;
revoke all on function fm.bet_profits(jsonb) from public, anon, authenticated;

-- every Football Mafia sweep: one row per backer per closed pick that sent money to the Family Office.
-- Uses the cut saved on the pick (wealthCut); picks closed before the floor rule fall back to half of the profit.
create or replace function fm.fm_sweep_rows() returns table(member text, bet text, amt bigint, at bigint, match text, pick text, profit bigint)
language plpgsql stable set search_path = '' as $$
declare b jsonb; ids text[] := fm.catchup_ids(); r record; a bigint; sat bigint;
begin
  for b in select x.data from fm.docs x where x.coll = 'bets' and not x.deleted
             and coalesce(x.data->>'status', '') in ('won', 'lost', 'sold') and coalesce(x.data->>'fund', '') <> 'slush' loop
    if not fm.sweep_eligible(b, ids) then continue; end if;
    sat := least(fm.now_ms(), coalesce(fm.ko_ms(b->>'kickoff'),
                 case when jsonb_typeof(b->'updatedAt') = 'number' then (b->>'updatedAt')::numeric::bigint end,
                 (b->>'createdAt')::numeric::bigint));
    for r in select * from fm.bet_profits(b) loop
      if r.profit <= 1 then continue; end if;
      a := case when jsonb_typeof(b->'wealthCut') = 'object' then coalesce(trunc((b->'wealthCut'->>r.member)::numeric), 0)::bigint
                else floor(r.profit / 2.0)::bigint end;
      if a <= 0 then continue; end if;
      member := r.member; bet := b->>'id'; amt := a; at := sat; match := b->>'match'; pick := b->>'pick'; profit := r.profit;
      return next;
    end loop;
  end loop;
end $$;
revoke all on function fm.fm_sweep_rows() from public, anon, authenticated;

-- When a pick closes (or its result is changed), work out each backer's cut with their free cash at that moment and
-- save it on the pick. A later save of the same result that drops or changes the saved cut gets the saved cut back.
-- A pick that is reopened loses its cut.
create or replace function fm.bet_cut_trg() returns trigger
language plpgsql security definer set search_path = '' as $$
declare st text := coalesce(new.data->>'status', ''); ost text; need boolean := false; ids text[]; r record;
        cur bigint; room bigint; cut jsonb := '{}'::jsonb;
begin
  if new.coll <> 'bets' or new.deleted or pg_trigger_depth() > 1 then return null; end if;   -- ignore this trigger's own fix-ups
  ost := case when tg_op = 'UPDATE' then coalesce(old.data->>'status', '') end;
  if st in ('won', 'lost', 'sold') then
    if tg_op = 'UPDATE' and ost = st then
      -- same result as before: keep whatever cut was saved
      if old.data ? 'wealthCut' and (new.data->'wealthCut') is distinct from (old.data->'wealthCut') then
        update fm.docs set data = jsonb_set(data, '{wealthCut}', old.data->'wealthCut'), version = version + 1, seq = nextval('fm.seq'), updated_at = clock_timestamp()
         where path = new.path;
      end if;
      return null;
    end if;
    need := true;   -- just closed, result changed, or a closed pick was added
  elsif new.data ? 'wealthCut' then
    update fm.docs set data = data - 'wealthCut', version = version + 1, seq = nextval('fm.seq'), updated_at = clock_timestamp() where path = new.path;
    return null;
  end if;
  if not need then return null; end if;
  ids := fm.catchup_ids();
  if fm.sweep_eligible(new.data, ids) then
    for r in select * from fm.bet_profits(new.data) loop
      if r.profit <= 1 then continue; end if;
      -- what the board currently counts for this pick (a stale saved cut, or half the profit), added back so the
      -- player's cash is measured right after the payout and before this pick's cut
      cur := case when jsonb_typeof(new.data->'wealthCut') = 'object' then coalesce(trunc((new.data->'wealthCut'->>r.member)::numeric), 0)::bigint
                  else floor(r.profit / 2.0)::bigint end;
      room := greatest(0, fm.board_cash_c(r.member) + cur - 5000);
      cut := cut || jsonb_build_object(r.member, floor(least(r.profit, room) / 2.0)::bigint);
    end loop;
  end if;
  update fm.docs set data = jsonb_set(data, '{wealthCut}', cut), version = version + 1, seq = nextval('fm.seq'), updated_at = clock_timestamp()
   where path = new.path;
  return null;
end $$;
revoke all on function fm.bet_cut_trg() from public, anon, authenticated;

create or replace trigger bet_cut after insert or update on fm.docs
  for each row when (new.coll = 'bets') execute function fm.bet_cut_trg();

-- 2026-12-21 11:50 PM: casino floor removed at Romil's request. The casino takes half of every ranked win again,
-- whatever the balance (fm.cas_settle as in 019). No ranked round was played while the casino floor was live, so
-- nothing needed to be collected afterwards. The Football Mafia $50 floor stays.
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
