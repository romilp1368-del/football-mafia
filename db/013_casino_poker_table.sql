-- Applied Dec 19, 2026 after the owner approved it.
-- Shared poker table, hidden from people who aren't seated, plus an owner tool to take chips back.
-- Applies after 012_casino_tables.sql.
-- 1) Poker table "pk" (Three Card Poker, up to 6 seats). Everyone seated puts down an Ante (and an optional Pair Plus),
--    then gets three cards against one dealer hand. Each player chooses Play (a bet equal to the Ante) or Fold
--    within 30 seconds; anyone who doesn't choose folds. Same odds, payouts and house bank as solo poker.
--    Only people seated at the table see its cards, bets and results; others see just who is sitting there.
--    Players see each other's cards once the round is over. Its results stay out of the shared "recent games" feed.
-- 2) fm_casino_deduct: owner only. Takes chips from a player's balance (for example when they pay back chips
--    they were loaned) and puts them in the house bank. Logged in the same list as top-ups, as a negative amount.
-- Changes to existing functions: fm.tbl_tick, fm.tbl_view and fm_table_act (from 012) learn the poker table;
-- fm.cas_state leaves other players' poker-table results out of the feed. Blackjack and baccarat tables stay watchable.

alter table fm.casino_tables drop constraint if exists casino_tables_game_check;
alter table fm.casino_tables add constraint casino_tables_game_check check (game in ('blackjack', 'baccarat', 'poker'));
insert into fm.casino_tables (id, game) values ('pk', 'poker') on conflict do nothing;

-- ---------- poker table helpers ----------
-- deal: three cards to every seat that has an Ante down, three to the dealer, one fresh deck
create or replace function fm.tbl_pk_deal(p_id text) returns void
language plpgsql volatile set search_path = '' as $$
declare n int; c int[]; i int := 0; st fm.casino_seats;
begin
  select count(*) into n from fm.casino_seats where table_id = p_id and bet > 0;
  c := fm.cas_deal(1, n * 3 + 3);
  for st in select * from fm.casino_seats where table_id = p_id and bet > 0 order by seat loop
    update fm.casino_seats set hands = jsonb_build_object('c', jsonb_build_array(c[i * 3 + 1], c[i * 3 + 2], c[i * 3 + 3]), 'act', null)
     where table_id = p_id and seat = st.seat;
    i := i + 1;
  end loop;
  update fm.casino_tables set phase = 'playing', dealer = c[n * 3 + 1 : n * 3 + 3], turn = null,
    deadline = now() + interval '30 seconds', updated_at = now() where id = p_id;
end $$;

-- settle: same payouts as solo poker; anyone who didn't choose folds
create or replace function fm.tbl_pk_finish(p_id text) returns void
language plpgsql volatile set search_path = '' as $$
declare t fm.casino_tables; st fm.casino_seats; cs int[]; pk int; dk int; qual boolean; play boolean;
        ante numeric; pp numeric; pay numeric; bonus numeric; ppay numeric; wag numeric; net numeric; res text;
begin
  select * into t from fm.casino_tables where id = p_id;
  dk := fm.cas_p3_rank(t.dealer);
  qual := dk >= 12 * 10000;   -- queen high or better
  for st in select * from fm.casino_seats where table_id = p_id and hands is not null loop
    cs := array(select jsonb_array_elements_text(st.hands->'c')::int);
    pk := fm.cas_p3_rank(cs);
    play := st.hands->>'act' = 'play';
    ante := coalesce((st.bets->>'ante')::numeric, 0); pp := coalesce((st.bets->>'pp')::numeric, 0);
    pay := 0; bonus := 0; ppay := 0;
    if pp > 0 then
      ppay := case pk / 1000000 when 5 then 41 when 4 then 31 when 3 then 7 when 2 then 4 when 1 then 2 else 0 end * pp;
    end if;
    if play then
      bonus := case pk / 1000000 when 5 then 5 when 4 then 4 when 3 then 1 else 0 end * ante;
      if not qual then pay := ante * 3; res := 'noqual';
      elsif pk > dk then pay := ante * 4; res := 'win';
      elsif pk = dk then pay := ante * 2; res := 'push';
      else pay := 0; res := 'lose'; end if;
      pay := pay + bonus;
    else
      res := 'fold';
    end if;
    pay := pay + ppay;
    wag := ante + pp + case when play then ante else 0 end;
    net := pay - wag;
    update fm.casino_wallets set chips = chips + pay where member_id = st.member_id;
    update fm.casino_house set chips = chips + st.reserve - net, reserved = reserved - st.reserve where id = 1;
    perform fm.cas_settle(st.member_id, 'poker', wag, net, jsonb_build_object('p', to_jsonb(cs), 'd', to_jsonb(t.dealer), 'play', play,
      'res', res, 'pr', fm.cas_p3_name(pk), 'dr', fm.cas_p3_name(dk), 'qual', qual, 'table', p_id));
    update fm.casino_seats set hands = hands || jsonb_build_object('act', case when play then 'play' else 'fold' end),
      result = jsonb_build_object('net', net, 'payout', pay, 'res', res, 'pr', fm.cas_p3_name(pk), 'bonus', bonus, 'ppPay', ppay),
      wagered = wag, reserve = 0
     where table_id = p_id and seat = st.seat;
  end loop;
  update fm.casino_tables set phase = 'done', round = round + 1, deadline = now() + interval '9 seconds',
    result = jsonb_build_object('d', to_jsonb(t.dealer), 'dr', fm.cas_p3_name(dk), 'qual', qual), updated_at = now() where id = p_id;
end $$;

-- what someone sees of the poker table. Not seated: only who is sitting there. Seated: your own cards,
-- everyone's bets and choices, and everyone's cards once the round is over.
create or replace function fm.tbl_pk_view(t fm.casino_tables, me fm.casino_seats, w numeric) returns jsonb
language plpgsql volatile set search_path = '' as $$
declare seated boolean := me.member_id is not null; done boolean := t.phase = 'done';
begin
  return jsonb_build_object(
    'id', t.id, 'game', t.game, 'phase', t.phase, 'round', t.round, 'turn', null, 'private', not seated,
    'secs', case when t.deadline is null then null else greatest(0, ceil(extract(epoch from t.deadline - now())))::int end,
    'dealer', case when t.phase = 'betting' or not seated then '[]'::jsonb when done then to_jsonb(t.dealer) else '[null, null, null]'::jsonb end,
    'result', case when done and seated then t.result end,
    'mySeat', me.seat,
    'seats', coalesce((select jsonb_agg(
        case when seated then jsonb_build_object(
          'seat', s.seat, 'm', s.member_id,
          'name', coalesce((select x->>'name' from jsonb_array_elements(fm.members()) x where x->>'id' = s.member_id limit 1), 'Player'),
          'bet', s.bet, 'bets', s.bets, 'result', case when done then s.result end,
          'hands', case when s.hands is null then null
                        when s.member_id = me.member_id or done then jsonb_build_array(s.hands || jsonb_build_object('rank',
                             fm.cas_p3_name(fm.cas_p3_rank(array(select jsonb_array_elements_text(s.hands->'c')::int)))))
                        else jsonb_build_array(jsonb_build_object('c', '[null, null, null]'::jsonb, 'act', s.hands->'act')) end)
        else jsonb_build_object('seat', s.seat, 'm', s.member_id,
          'name', coalesce((select x->>'name' from jsonb_array_elements(fm.members()) x where x->>'id' = s.member_id limit 1), 'Player')) end
      order by s.seat) from fm.casino_seats s where s.table_id = t.id), '[]'::jsonb),
    'can', case when seated and t.phase = 'playing' and me.hands is not null and me.hands->>'act' is null
                then jsonb_build_object('play', coalesce(w, 0) >= coalesce((me.bets->>'ante')::numeric, 0)) end,
    'seatsMax', 6);
end $$;

-- poker actions: bet (p_spot 'ante' or 'pp'), play, fold. Returns an error, or null to carry on.
create or replace function fm.tbl_pk_act(t fm.casino_tables, st fm.casino_seats, w fm.casino_wallets, h fm.casino_house,
                                         p_action text, p_amount numeric, p_spot text) returns jsonb
language plpgsql volatile set search_path = '' as $$
declare a numeric; ante numeric; pp numeric; need numeric;
begin
  if st.member_id is null then return jsonb_build_object('error', 'not_seated'); end if;
  if p_action = 'bet' then
    if t.phase <> 'betting' then return jsonb_build_object('error', 'not_betting'); end if;
    a := coalesce(p_amount, 0);
    if a < 1 or a <> trunc(a) or p_spot not in ('ante', 'pp') then return jsonb_build_object('error', 'bad_bet'); end if;
    ante := coalesce((st.bets->>'ante')::numeric, 0) + case when p_spot = 'ante' then a else 0 end;
    pp := coalesce((st.bets->>'pp')::numeric, 0) + case when p_spot = 'pp' then a else 0 end;
    if ante = 0 then return jsonb_build_object('error', 'ante_first'); end if;
    -- keep enough back for the Play bet, as in solo poker
    if a + ante > w.chips then return jsonb_build_object('error', 'chips', 'chips', w.chips, 'need', a + ante); end if;
    need := ante * 7 + pp * 40 - st.reserve;
    if need > h.chips then return jsonb_build_object('error', 'house', 'house', h.chips); end if;
    update fm.casino_seats x set bet = ante + pp, bets = jsonb_build_object('ante', ante, 'pp', pp), reserve = x.reserve + need
     where table_id = t.id and seat = st.seat;
    update fm.casino_wallets set chips = chips - a where member_id = st.member_id;
    update fm.casino_house set chips = chips - need, reserved = reserved + need where id = 1;
    if t.deadline is null then update fm.casino_tables set deadline = now() + interval '15 seconds', updated_at = now() where id = t.id; end if;
    return null;
  end if;
  if t.phase <> 'playing' or st.hands is null or st.hands->>'act' is not null then return jsonb_build_object('error', 'not_allowed'); end if;
  ante := coalesce((st.bets->>'ante')::numeric, 0);
  if p_action = 'play' then
    if ante > w.chips then return jsonb_build_object('error', 'chips', 'chips', w.chips); end if;
    update fm.casino_wallets set chips = chips - ante where member_id = st.member_id;
    update fm.casino_seats set hands = hands || jsonb_build_object('act', 'play') where table_id = t.id and seat = st.seat;
  else
    update fm.casino_seats set hands = hands || jsonb_build_object('act', 'fold') where table_id = t.id and seat = st.seat;
  end if;
  return null;
end $$;

-- ---------- owner: take chips back from a player (for example a loan being paid back); they go to the house bank ----------
create or replace function public.fm_casino_deduct(p_token text, p_member text, p_amount numeric) returns jsonb
language plpgsql volatile security definer set search_path = '' as $$
declare s jsonb; w fm.casino_wallets;
begin
  s := fm.sess(p_token);
  if s is null then return jsonb_build_object('error', 'session'); end if;
  if s->>'r' is distinct from 'owner' then return jsonb_build_object('error', 'denied'); end if;
  if p_amount is null or p_amount < 1 or p_amount > 10000 or p_amount <> trunc(p_amount) then return jsonb_build_object('error', 'bad_amount'); end if;
  if not exists (select 1 from jsonb_array_elements(fm.members()) x where x->>'id' = p_member) then return jsonb_build_object('error', 'bad_member'); end if;
  perform fm.cas_tick();
  w := fm.cas_wallet(p_member);
  if p_amount > w.chips then return jsonb_build_object('error', 'chips', 'chips', w.chips); end if;
  update fm.casino_wallets set chips = chips - p_amount, updated_at = now() where member_id = p_member;
  -- take-backs remove the chips entirely (they used to go to the house)
  insert into fm.casino_topups (by_member, target, amount) values (s->>'m', p_member, -p_amount);
  return jsonb_build_object('ok', true) || jsonb_build_object('state', fm.cas_state(s->>'m', true));
end $$;


-- ---------- existing functions, now aware of the poker table ----------
create or replace function fm.tbl_tick(p_id text) returns void
language plpgsql volatile set search_path = '' as $$
declare t fm.casino_tables; st fm.casino_seats; ready boolean; guard int := 0;
begin
  perform fm.cas_tick();
  loop
    guard := guard + 1; exit when guard > 20;
    select * into t from fm.casino_tables where id = p_id for update;
    if t.phase = 'done' and t.deadline <= now() then
      update fm.casino_seats set bet = 0, bets = '{}'::jsonb, hands = null, cur = 0, split = false, wagered = 0, result = null where table_id = p_id;
      update fm.casino_tables set phase = 'betting', deadline = null, dealer = '{}', shoe = null, pos = 1, turn = null, updated_at = now() where id = p_id;
      continue;
    end if;
    if t.phase in ('betting', 'done') then
      -- free seats nobody has looked at for 3 minutes (their bet, if any, goes back to them)
      for st in select * from fm.casino_seats where table_id = p_id and last_seen < now() - interval '3 minutes' and t.phase = 'betting' loop
        if st.bet > 0 then
          update fm.casino_wallets set chips = chips + st.bet where member_id = st.member_id;
          update fm.casino_house set chips = chips + st.reserve, reserved = reserved - st.reserve where id = 1;
        end if;
        delete from fm.casino_seats where table_id = p_id and seat = st.seat;
      end loop;
    end if;
    if t.phase = 'betting' then
      select exists (select 1 from fm.casino_seats where table_id = p_id and bet > 0)
         and (t.deadline <= now() or not exists (select 1 from fm.casino_seats where table_id = p_id and bet = 0)) into ready;
      if ready then
        if t.game = 'blackjack' then perform fm.tbl_bj_deal(p_id); elsif t.game = 'baccarat' then perform fm.tbl_bac_deal(p_id); else perform fm.tbl_pk_deal(p_id); end if;
      end if;
      exit;
    end if;
    if t.phase = 'playing' and t.game = 'poker' and (t.deadline <= now() or not exists (
         select 1 from fm.casino_seats where table_id = p_id and hands is not null and hands->>'act' is null)) then
      -- everyone has chosen, or time ran out (anyone who hasn't chosen folds)
      perform fm.tbl_pk_finish(p_id);
      continue;
    end if;
    if t.phase = 'playing' and t.game = 'blackjack' and t.deadline <= now() and t.turn is not null then
      -- time ran out: the current hand stands
      update fm.casino_seats set hands = jsonb_set(hands, array[cur::text, 'done'], 'true') where table_id = p_id and seat = t.turn;
      perform fm.tbl_bj_next(p_id);
      continue;
    end if;
    exit;
  end loop;
end $$;

create or replace function fm.tbl_view(p_id text, p_member text) returns jsonb
language plpgsql volatile set search_path = '' as $$
declare t fm.casino_tables; me fm.casino_seats; free numeric; w numeric; h jsonb; cs int[];
begin
  select * into t from fm.casino_tables where id = p_id;
  select * into me from fm.casino_seats where table_id = p_id and member_id = p_member;
  select chips into free from fm.casino_house where id = 1;
  select chips into w from fm.casino_wallets where member_id = p_member;
  if t.game = 'blackjack' and t.phase = 'playing' and me.member_id is not null and t.turn = me.seat then
    h := me.hands -> me.cur; cs := array(select jsonb_array_elements_text(h->'c')::int);
  end if;
  if t.game = 'poker' then
    return fm.tbl_pk_view(t, me, w);
  end if;
  return jsonb_build_object(
    'id', t.id, 'game', t.game, 'phase', t.phase, 'round', t.round, 'turn', t.turn,
    'secs', case when t.deadline is null then null else greatest(0, ceil(extract(epoch from t.deadline - now())))::int end,
    'dealer', case when t.game <> 'blackjack' or t.phase = 'betting' then '[]'::jsonb when t.phase = 'done' then to_jsonb(t.dealer) else jsonb_build_array(t.dealer[1], null) end,
    'dealerTotal', case when t.game <> 'blackjack' or t.phase = 'betting' then null when t.phase = 'done' then fm.cas_bj_total(t.dealer) else fm.cas_bj_total(t.dealer[1:1]) end,
    'result', case when t.phase = 'done' then t.result end,
    'mySeat', me.seat,
    'seats', coalesce((select jsonb_agg(jsonb_build_object(
        'seat', s.seat, 'm', s.member_id,
        'name', coalesce((select x->>'name' from jsonb_array_elements(fm.members()) x where x->>'id' = s.member_id limit 1), 'Player'),
        'bet', s.bet, 'bets', s.bets, 'cur', s.cur, 'result', s.result,
        'hands', (select jsonb_agg(hh || jsonb_build_object('total', fm.cas_bj_total(array(select jsonb_array_elements_text(hh->'c')::int)))) from jsonb_array_elements(s.hands) hh)
      ) order by s.seat) from fm.casino_seats s where s.table_id = p_id), '[]'::jsonb),
    'can', case when h is null then null else jsonb_build_object(
      'double', jsonb_array_length(h->'c') = 2 and not coalesce((h->>'acesSplit')::boolean, false) and w >= (h->>'bet')::numeric and free >= (h->>'bet')::numeric,
      'split', not me.split and jsonb_array_length(h->'c') = 2 and fm.cas_bj_ten(cs[1]) = fm.cas_bj_ten(cs[2]) and w >= (h->>'bet')::numeric and free >= (h->>'bet')::numeric) end,
    'seatsMax', case when t.game = 'blackjack' then 5 else 8 end);
end $$;

create or replace function public.fm_table_act(p_token text, p_table text, p_action text, p_amount numeric default null, p_spot text default null) returns jsonb
language plpgsql volatile security definer set search_path = '' as $$
declare s jsonb; m text; t fm.casino_tables; st fm.casino_seats; w fm.casino_wallets; h fm.casino_house; a numeric; n int;
        hd jsonb; cs int[]; bet numeric; aces boolean; pb numeric; bb numeric; tb numeric; need numeric;
begin
  s := fm.sess(p_token);
  if s is null then return jsonb_build_object('error', 'session'); end if;
  m := s->>'m';
  perform fm.cas_tick();
  perform 1 from fm.casino_house where id = 1 for update;
  perform fm.tbl_tick(p_table);
  select * into t from fm.casino_tables where id = p_table for update;
  if t.id is null then return jsonb_build_object('error', 'no_table'); end if;
  w := fm.cas_wallet(m);
  select * into h from fm.casino_house where id = 1 for update;
  select * into st from fm.casino_seats where table_id = p_table and member_id = m for update;
  if st.member_id is not null then update fm.casino_seats set last_seen = now() where table_id = p_table and seat = st.seat; end if;

  if t.game = 'poker' and p_action in ('bet', 'play', 'fold') then
    hd := fm.tbl_pk_act(t, st, w, h, p_action, p_amount, p_spot);
    if hd is not null then return hd; end if;
  elsif p_action = 'join' then
    if st.member_id is null then
      select min(x) into n from generate_series(1, case t.game when 'blackjack' then 5 when 'poker' then 6 else 8 end) x
        where not exists (select 1 from fm.casino_seats where table_id = p_table and seat = x);
      if n is null then return jsonb_build_object('error', 'full'); end if;
      insert into fm.casino_seats (table_id, seat, member_id) values (p_table, n, m);
    end if;

  elsif p_action = 'leave' then
    if st.member_id is null then return jsonb_build_object('error', 'not_seated'); end if;
    if t.phase = 'playing' and st.hands is not null then return jsonb_build_object('error', 'in_round'); end if;
    if t.phase = 'betting' and st.bet > 0 then
      update fm.casino_wallets set chips = chips + st.bet where member_id = m;
      update fm.casino_house set chips = chips + st.reserve, reserved = reserved - st.reserve where id = 1;
    end if;
    delete from fm.casino_seats where table_id = p_table and seat = st.seat;

  elsif p_action = 'clear' then
    if st.member_id is null or t.phase <> 'betting' then return jsonb_build_object('error', 'not_allowed'); end if;
    update fm.casino_wallets set chips = chips + st.bet where member_id = m;
    update fm.casino_house set chips = chips + st.reserve, reserved = reserved - st.reserve where id = 1;
    update fm.casino_seats set bet = 0, bets = '{}'::jsonb, reserve = 0 where table_id = p_table and seat = st.seat;

  elsif p_action = 'bet' then
    if st.member_id is null then return jsonb_build_object('error', 'not_seated'); end if;
    if t.phase <> 'betting' then return jsonb_build_object('error', 'not_betting'); end if;
    a := coalesce(p_amount, 0);
    if a < 1 or a <> trunc(a) then return jsonb_build_object('error', 'bad_bet'); end if;
    if a > w.chips then return jsonb_build_object('error', 'chips', 'chips', w.chips); end if;
    if t.game = 'blackjack' then
      need := (st.bet + a) * 1.5 - st.reserve;
      if need > h.chips then return jsonb_build_object('error', 'house', 'house', h.chips); end if;
      update fm.casino_seats x set bet = x.bet + a, reserve = x.reserve + need where table_id = p_table and seat = st.seat;
    else
      if p_spot not in ('player', 'banker', 'tie') then return jsonb_build_object('error', 'bad_bet'); end if;
      pb := coalesce((st.bets->>'player')::numeric, 0) + case when p_spot = 'player' then a else 0 end;
      bb := coalesce((st.bets->>'banker')::numeric, 0) + case when p_spot = 'banker' then a else 0 end;
      tb := coalesce((st.bets->>'tie')::numeric, 0) + case when p_spot = 'tie' then a else 0 end;
      need := greatest(0, pb - bb - tb, bb * 0.95 - pb - tb, tb * 8) - st.reserve;
      if need > h.chips then return jsonb_build_object('error', 'house', 'house', h.chips); end if;
      update fm.casino_seats x set bet = x.bet + a, bets = jsonb_build_object('player', pb, 'banker', bb, 'tie', tb), reserve = x.reserve + need
       where table_id = p_table and seat = st.seat;
    end if;
    update fm.casino_wallets set chips = chips - a where member_id = m;
    update fm.casino_house set chips = chips - need, reserved = reserved + need where id = 1;
    if t.deadline is null then update fm.casino_tables set deadline = now() + interval '15 seconds', updated_at = now() where id = p_table; end if;

  elsif p_action in ('hit', 'stand', 'double', 'split') then
    if t.game <> 'blackjack' or t.phase <> 'playing' or st.member_id is null or t.turn is distinct from st.seat then return jsonb_build_object('error', 'not_your_turn'); end if;
    hd := st.hands -> st.cur;
    cs := array(select jsonb_array_elements_text(hd->'c')::int);
    bet := (hd->>'bet')::numeric;
    if p_action = 'hit' then
      hd := jsonb_set(hd, '{c}', (hd->'c') || to_jsonb(t.shoe[t.pos]));
      update fm.casino_seats set hands = jsonb_set(hands, array[cur::text], hd) where table_id = p_table and seat = st.seat;
      update fm.casino_tables set pos = pos + 1 where id = p_table;
    elsif p_action = 'stand' then
      update fm.casino_seats set hands = jsonb_set(hands, array[cur::text, 'done'], 'true') where table_id = p_table and seat = st.seat;
    elsif p_action = 'double' then
      if jsonb_array_length(hd->'c') <> 2 or coalesce((hd->>'acesSplit')::boolean, false) then return jsonb_build_object('error', 'not_allowed'); end if;
      if bet > w.chips then return jsonb_build_object('error', 'chips', 'chips', w.chips); end if;
      if bet > h.chips then return jsonb_build_object('error', 'house', 'house', h.chips); end if;
      update fm.casino_wallets set chips = chips - bet where member_id = m;
      update fm.casino_house set chips = chips - bet, reserved = reserved + bet where id = 1;
      hd := jsonb_set(hd, '{c}', (hd->'c') || to_jsonb(t.shoe[t.pos])) || jsonb_build_object('bet', bet * 2, 'dbl', true, 'done', true);
      update fm.casino_seats x set hands = jsonb_set(x.hands, array[x.cur::text], hd), reserve = x.reserve + bet, wagered = x.wagered + bet where table_id = p_table and seat = st.seat;
      update fm.casino_tables set pos = pos + 1 where id = p_table;
    else
      if st.split or jsonb_array_length(hd->'c') <> 2 or fm.cas_bj_ten(cs[1]) <> fm.cas_bj_ten(cs[2]) then return jsonb_build_object('error', 'not_allowed'); end if;
      if bet > w.chips then return jsonb_build_object('error', 'chips', 'chips', w.chips); end if;
      if bet > h.chips then return jsonb_build_object('error', 'house', 'house', h.chips); end if;
      aces := cs[1] % 13 = 0;
      update fm.casino_wallets set chips = chips - bet where member_id = m;
      update fm.casino_house set chips = chips - bet, reserved = reserved + bet where id = 1;
      update fm.casino_seats x set split = true, reserve = x.reserve + bet, wagered = x.wagered + bet, cur = 0,
        hands = jsonb_build_array(
          jsonb_build_object('c', jsonb_build_array(cs[1], t.shoe[t.pos]), 'bet', bet, 'dbl', false, 'done', aces, 'acesSplit', aces),
          jsonb_build_object('c', jsonb_build_array(cs[2], t.shoe[t.pos + 1]), 'bet', bet, 'dbl', false, 'done', aces, 'acesSplit', aces))
       where table_id = p_table and seat = st.seat;
      update fm.casino_tables set pos = pos + 2 where id = p_table;
    end if;
    perform fm.tbl_bj_next(p_table);
  else
    return jsonb_build_object('error', 'bad_action');
  end if;

  perform fm.tbl_tick(p_table);
  return jsonb_build_object('ok', true, 'table', fm.tbl_view(p_table, m), 'chips', (select chips from fm.casino_wallets where member_id = m));
end $$;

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
        from (select * from fm.casino_log where not (game = 'poker' and detail ? 'table' and member_id <> p_member) order by at desc limit 20) l), '[]'::jsonb),
    'live', coalesce((
      select jsonb_agg(jsonb_build_object('m', o.member_id, 'since', o.created_at, 'hand', fm.cas_bj_view(o, false) - 'can') order by o.created_at)
        from fm.casino_bj o where o.member_id <> p_member), '[]'::jsonb),
    'bj', case when b.member_id is null then null else fm.cas_bj_view(b, false) end);
end $$;

do $$
declare f text;
begin
  foreach f in array array['fm.tbl_pk_deal(text)', 'fm.tbl_pk_finish(text)', 'fm.tbl_pk_view(fm.casino_tables, fm.casino_seats, numeric)',
                           'fm.tbl_pk_act(fm.casino_tables, fm.casino_seats, fm.casino_wallets, fm.casino_house, text, numeric, text)',
                           'fm.tbl_tick(text)', 'fm.tbl_view(text, text)', 'fm.cas_state(text, boolean)'] loop
    execute format('revoke all on function %s from public, anon, authenticated', f);
  end loop;
  foreach f in array array['public.fm_table_act(text, text, text, numeric, text)', 'public.fm_casino_deduct(text, text, numeric)'] loop
    execute format('revoke all on function %s from public', f);
    execute format('grant execute on function %s to anon, authenticated, service_role', f);
  end loop;
end $$;
