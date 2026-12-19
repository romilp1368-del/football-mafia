-- Applied Dec 19, 2026 after the owner approved it.
-- Shared tables: several members sit at one table and play the same round, and everyone sees every seat's cards.
-- Two tables: Blackjack (5 seats, one dealer hand for everyone, players act in seat order) and
-- Baccarat (8 seats, everyone bets on the same deal). Same play chips, house bank and rules as the solo games.
-- A round starts 15 seconds after the first bet, or as soon as everyone seated has bet. In blackjack each
-- player has 30 seconds to act; if time runs out the hand stands. Seats left alone for 3 minutes are freed.
-- The table moves forward whenever anyone looks at it, so no background job is needed.
-- New tables and functions. One small change to an existing helper: fm.cas_wallet now takes the house bank's lock
-- before the player's wallet, so every game locks in the same order and two games can never wait on each other.

create table if not exists fm.casino_tables (
  id         text primary key,
  game       text not null check (game in ('blackjack', 'baccarat')),
  phase      text not null default 'betting' check (phase in ('betting', 'playing', 'done')),
  round      int not null default 0,
  deadline   timestamptz,
  shoe       int[],
  pos        int not null default 1,
  dealer     int[] not null default '{}',
  turn       int,
  result     jsonb,
  updated_at timestamptz not null default now()
);
create table if not exists fm.casino_seats (
  table_id  text not null references fm.casino_tables(id),
  seat      int not null,
  member_id text not null,
  bet       numeric(12,2) not null default 0,            -- blackjack bet, or baccarat total
  bets      jsonb not null default '{}'::jsonb,          -- baccarat {player, banker, tie}
  hands     jsonb,                                       -- blackjack [{c, bet, dbl, done, acesSplit}]
  cur       int not null default 0,
  split     boolean not null default false,
  reserve   numeric(12,2) not null default 0,
  wagered   numeric(12,2) not null default 0,
  result    jsonb,
  last_seen timestamptz not null default now(),
  primary key (table_id, seat),
  unique (table_id, member_id)
);
alter table fm.casino_tables enable row level security;
alter table fm.casino_seats  enable row level security;
revoke all on fm.casino_tables, fm.casino_seats from public, anon, authenticated;
insert into fm.casino_tables (id, game) values ('bj', 'blackjack'), ('bac', 'baccarat') on conflict do nothing;

-- lock order for every game: house bank first, then wallets
create or replace function fm.cas_wallet(p_member text) returns fm.casino_wallets
language plpgsql volatile set search_path = '' as $$
declare w fm.casino_wallets;
begin
  perform 1 from fm.casino_house where id = 1 for update;
  insert into fm.casino_wallets (member_id, chips, week_start) values (p_member, 25, fm.cas_week()) on conflict do nothing;
  select * into w from fm.casino_wallets where member_id = p_member for update;
  return w;
end $$;

-- ---------- blackjack table helpers ----------
-- the next seat (and hand) that still has to act, or finish the round
create or replace function fm.tbl_bj_next(p_id text) returns void
language plpgsql volatile set search_path = '' as $$
declare st fm.casino_seats; i int; h jsonb; cs int[];
begin
  for st in select * from fm.casino_seats where table_id = p_id and hands is not null order by seat loop
    for i in 0 .. jsonb_array_length(st.hands) - 1 loop
      h := st.hands -> i;
      cs := array(select jsonb_array_elements_text(h->'c')::int);
      if not coalesce((h->>'done')::boolean, false) then
        if (fm.cas_bj_total(cs)->>'t')::int >= 21 then
          st.hands := jsonb_set(st.hands, array[i::text, 'done'], 'true');
        else
          update fm.casino_seats set hands = st.hands, cur = i where table_id = p_id and seat = st.seat;
          update fm.casino_tables set turn = st.seat, deadline = now() + interval '30 seconds', updated_at = now() where id = p_id;
          return;
        end if;
      end if;
    end loop;
    update fm.casino_seats set hands = st.hands where table_id = p_id and seat = st.seat;
  end loop;
  perform fm.tbl_bj_finish(p_id);
end $$;

-- dealer plays, every seat is paid, the round shows for 8 seconds
create or replace function fm.tbl_bj_finish(p_id text) returns void
language plpgsql volatile set search_path = '' as $$
declare t fm.casino_tables; st fm.casino_seats; h jsonb; cs int[]; pt int; dt int; dbj boolean; anylive boolean := false;
        pay numeric; hp numeric; res jsonb; net numeric; nat boolean;
begin
  select * into t from fm.casino_tables where id = p_id for update;
  dbj := array_length(t.dealer, 1) = 2 and (fm.cas_bj_total(t.dealer)->>'t')::int = 21;
  for st in select * from fm.casino_seats where table_id = p_id and hands is not null loop
    for h in select * from jsonb_array_elements(st.hands) loop
      cs := array(select jsonb_array_elements_text(h->'c')::int);
      if (fm.cas_bj_total(cs)->>'t')::int <= 21 and not (not st.split and array_length(cs, 1) = 2 and (fm.cas_bj_total(cs)->>'t')::int = 21)
        then anylive := true; end if;
    end loop;
  end loop;
  if anylive and not dbj then
    while (fm.cas_bj_total(t.dealer)->>'t')::int < 17 loop
      t.dealer := t.dealer || t.shoe[t.pos]; t.pos := t.pos + 1;
    end loop;
  end if;
  dt := (fm.cas_bj_total(t.dealer)->>'t')::int;
  for st in select * from fm.casino_seats where table_id = p_id and hands is not null order by seat loop
    pay := 0; res := '[]'::jsonb;
    for h in select * from jsonb_array_elements(st.hands) loop
      cs := array(select jsonb_array_elements_text(h->'c')::int);
      pt := (fm.cas_bj_total(cs)->>'t')::int;
      nat := not st.split and array_length(cs, 1) = 2 and pt = 21;
      hp := case
        when pt > 21 then 0
        when nat and dbj then (h->>'bet')::numeric
        when nat then (h->>'bet')::numeric * 2.5
        when dbj then 0
        when dt > 21 or pt > dt then (h->>'bet')::numeric * 2
        when pt = dt then (h->>'bet')::numeric
        else 0 end;
      pay := pay + hp;
      res := res || jsonb_build_array(case when hp = 0 then 'lose' when hp = (h->>'bet')::numeric then 'push' when nat then 'blackjack' else 'win' end);
    end loop;
    net := pay - st.wagered;
    update fm.casino_wallets set chips = chips + pay where member_id = st.member_id;
    update fm.casino_house set chips = chips + st.reserve - net, reserved = reserved - st.reserve where id = 1;
    perform fm.cas_settle(st.member_id, 'blackjack', st.wagered, net,
      jsonb_build_object('hands', st.hands, 'dealer', to_jsonb(t.dealer), 'results', res, 'table', p_id));
    update fm.casino_seats set result = jsonb_build_object('results', res, 'net', net, 'payout', pay), reserve = 0 where table_id = p_id and seat = st.seat;
  end loop;
  update fm.casino_tables set phase = 'done', dealer = t.dealer, pos = t.pos, turn = null,
    deadline = now() + interval '8 seconds', result = jsonb_build_object('dealer', to_jsonb(t.dealer)), updated_at = now() where id = p_id;
end $$;

create or replace function fm.tbl_bj_deal(p_id text) returns void
language plpgsql volatile set search_path = '' as $$
declare c int[]; st fm.casino_seats; n int := 0; k int; d int[];
begin
  c := fm.cas_deal(6, 160);
  -- first card to each seat, dealer, second card to each seat, dealer
  for st in select * from fm.casino_seats where table_id = p_id and bet > 0 order by seat loop
    n := n + 1;
    update fm.casino_seats set hands = jsonb_build_array(jsonb_build_object('c', jsonb_build_array(c[n]), 'bet', st.bet, 'dbl', false, 'done', false)),
      cur = 0, split = false, wagered = st.bet, result = null where table_id = p_id and seat = st.seat;
  end loop;
  d := array[c[n + 1]]; k := n + 2;
  for st in select * from fm.casino_seats where table_id = p_id and bet > 0 order by seat loop
    update fm.casino_seats set hands = jsonb_set(hands, '{0,c}', (hands->0->'c') || to_jsonb(c[k])) where table_id = p_id and seat = st.seat;
    k := k + 1;
  end loop;
  d := d || c[k]; k := k + 1;
  update fm.casino_seats set hands = null, wagered = 0, result = null where table_id = p_id and bet = 0;
  update fm.casino_tables set phase = 'playing', round = round + 1, shoe = c, pos = k, dealer = d, turn = null, result = null, updated_at = now() where id = p_id;
  if (fm.cas_bj_total(d)->>'t')::int = 21 then
    perform fm.tbl_bj_finish(p_id);
  else
    perform fm.tbl_bj_next(p_id);
  end if;
end $$;

-- ---------- baccarat table helper: one deal, every seat paid ----------
create or replace function fm.tbl_bac_deal(p_id text) returns void
language plpgsql volatile set search_path = '' as $$
declare c int[]; pc int[]; bc int[]; pt int; bt int; x int; i int := 5; win text; st fm.casino_seats; pb numeric; bb numeric; tb numeric; pay numeric; net numeric;
begin
  c := fm.cas_deal(8, 6);
  pc := array[c[1], c[3]]; bc := array[c[2], c[4]];
  pt := (fm.cas_bacc_val(c[1]) + fm.cas_bacc_val(c[3])) % 10;
  bt := (fm.cas_bacc_val(c[2]) + fm.cas_bacc_val(c[4])) % 10;
  if pt < 8 and bt < 8 then
    if pt <= 5 then
      pc := pc || c[i]; x := fm.cas_bacc_val(c[i]); i := i + 1; pt := (pt + x) % 10;
      if bt <= 2 or (bt = 3 and x <> 8) or (bt = 4 and x between 2 and 7) or (bt = 5 and x between 4 and 7) or (bt = 6 and x between 6 and 7) then
        bc := bc || c[i]; bt := (bt + fm.cas_bacc_val(c[i])) % 10; i := i + 1;
      end if;
    elsif bt <= 5 then
      bc := bc || c[i]; bt := (bt + fm.cas_bacc_val(c[i])) % 10; i := i + 1;
    end if;
  end if;
  win := case when pt > bt then 'player' when bt > pt then 'banker' else 'tie' end;
  for st in select * from fm.casino_seats where table_id = p_id and bet > 0 loop
    pb := coalesce((st.bets->>'player')::numeric, 0); bb := coalesce((st.bets->>'banker')::numeric, 0); tb := coalesce((st.bets->>'tie')::numeric, 0);
    pay := case win when 'player' then pb * 2 when 'banker' then bb * 1.95 else tb * 9 + pb + bb end;
    net := pay - st.bet;
    update fm.casino_wallets set chips = chips + pay where member_id = st.member_id;
    update fm.casino_house set chips = chips + st.reserve - net, reserved = reserved - st.reserve where id = 1;
    perform fm.cas_settle(st.member_id, 'baccarat', st.bet, net, jsonb_build_object('p', to_jsonb(pc), 'b', to_jsonb(bc), 'win', win, 'table', p_id));
    update fm.casino_seats set result = jsonb_build_object('net', net, 'payout', pay), wagered = st.bet, reserve = 0 where table_id = p_id and seat = st.seat;
  end loop;
  update fm.casino_tables set phase = 'done', round = round + 1, deadline = now() + interval '9 seconds',
    result = jsonb_build_object('p', to_jsonb(pc), 'b', to_jsonb(bc), 'pt', pt, 'bt', bt, 'win', win), updated_at = now() where id = p_id;
end $$;

-- ---------- move a table forward: start a round, time out a turn, clear a finished round, free idle seats ----------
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
        if t.game = 'blackjack' then perform fm.tbl_bj_deal(p_id); else perform fm.tbl_bac_deal(p_id); end if;
      end if;
      exit;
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

-- what everyone sees of a table; the dealer's face-down card stays hidden until the round ends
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

-- ---------- the app's API ----------
create or replace function public.fm_table(p_token text, p_table text) returns jsonb
language plpgsql volatile security definer set search_path = '' as $$
declare s jsonb;
begin
  s := fm.sess(p_token);
  if s is null then return jsonb_build_object('error', 'session'); end if;
  if not exists (select 1 from fm.casino_tables where id = p_table) then return jsonb_build_object('error', 'no_table'); end if;
  perform fm.cas_tick();
  perform 1 from fm.casino_house where id = 1 for update;
  update fm.casino_seats set last_seen = now() where table_id = p_table and member_id = s->>'m';
  perform fm.tbl_tick(p_table);
  return jsonb_build_object('table', fm.tbl_view(p_table, s->>'m'), 'chips', (select chips from fm.casino_wallets where member_id = s->>'m'));
end $$;

-- join, leave, bet (p_amount, and p_spot for baccarat), clear, hit, stand, double, split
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

  if p_action = 'join' then
    if st.member_id is null then
      select min(x) into n from generate_series(1, case when t.game = 'blackjack' then 5 else 8 end) x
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

do $$
declare f text;
begin
  foreach f in array array['fm.tbl_bj_next(text)', 'fm.tbl_bj_finish(text)', 'fm.tbl_bj_deal(text)', 'fm.tbl_bac_deal(text)', 'fm.tbl_tick(text)', 'fm.tbl_view(text, text)'] loop
    execute format('revoke all on function %s from public, anon, authenticated', f);
  end loop;
  foreach f in array array['public.fm_table(text, text)', 'public.fm_table_act(text, text, text, numeric, text)'] loop
    execute format('revoke all on function %s from public', f);
    execute format('grant execute on function %s to anon, authenticated, service_role', f);
  end loop;
end $$;
