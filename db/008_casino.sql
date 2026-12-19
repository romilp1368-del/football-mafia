-- Applied Dec 19, 2026 after the owner approved it.
-- Casino tab: baccarat, blackjack and roulette with PLAY CHIPS ONLY. No real money, no cash value,
-- no way to buy chips. Every member starts with 25 chips once; the house bank starts with 250. There is no refill:
-- only the owner (Romil) can add chips, to a member or to the house, and every top-up is logged.
-- "This week" on the leaderboard is only a view of games since Monday midnight Eastern; it never changes anyone's chips.
-- All cards and spins are dealt here on the server with pgcrypto's random bytes, so nobody can edit
-- chips or outcomes from the browser. New tables only; nothing existing is changed or dropped.
-- Row level security is ON with no policies, so the tables can't be read directly; only the
-- functions below reach them, and each checks the caller's PIN session first (same pattern as fm_my_page).

-- ---------- tables ----------
create table if not exists fm.casino_wallets (
  member_id  text primary key,
  chips      numeric(12,2) not null default 25,
  week_start date not null,
  week_net   numeric(12,2) not null default 0,   -- won or lost in games this week (a view only)
  all_net    numeric(12,2) not null default 0,   -- won or lost in games since the casino opened
  hands      int not null default 0,
  updated_at timestamptz not null default now()
);
create table if not exists fm.casino_house (
  id         int primary key check (id = 1),
  chips      numeric(12,2) not null,             -- free to pay winners
  reserved   numeric(12,2) not null default 0,   -- set aside for blackjack hands still being played
  week_start date not null                       -- not used for any refill
);
create table if not exists fm.casino_topups (   -- chips the owner added
  id        bigserial primary key,
  by_member text not null,
  target    text not null,                       -- a member id, or 'house'
  amount    numeric(12,2) not null,
  at        timestamptz not null default now()
);
create table if not exists fm.casino_bj (       -- a blackjack hand in progress, one per member
  member_id  text primary key,
  shoe       int[] not null,                     -- the rest of this hand's shuffled cards (never sent to the browser)
  pos        int not null default 1,
  hands      jsonb not null,                     -- [{c:[cards], bet, dbl, done}]
  cur        int not null default 0,
  dealer     int[] not null,
  reserve    numeric(12,2) not null,
  wagered    numeric(12,2) not null,
  split      boolean not null default false,
  created_at timestamptz not null default now()
);
create table if not exists fm.casino_log (
  id        bigserial primary key,
  member_id text not null,
  game      text not null,
  bet       numeric(12,2) not null,
  net       numeric(12,2) not null,
  detail    jsonb,
  at        timestamptz not null default now()
);
create index if not exists casino_log_at on fm.casino_log (at desc);
alter table fm.casino_wallets enable row level security;
alter table fm.casino_house   enable row level security;
alter table fm.casino_bj      enable row level security;
alter table fm.casino_log     enable row level security;
alter table fm.casino_topups  enable row level security;
revoke all on fm.casino_wallets, fm.casino_house, fm.casino_bj, fm.casino_log, fm.casino_topups from public, anon, authenticated;
revoke all on sequence fm.casino_log_id_seq, fm.casino_topups_id_seq from public, anon, authenticated;

-- ---------- helpers (schema fm, not callable from the app) ----------
-- Monday 00:00 in New York starts the week
create or replace function fm.cas_week() returns date
language sql volatile set search_path = '' as $$
  select date_trunc('week', (now() at time zone 'America/New_York'))::date
$$;

-- a fair random whole number from 0 to n-1 (rejection sampling on 32 random bits)
create or replace function fm.cas_rand(n int) returns int
language plpgsql volatile set search_path = '' as $$
declare b bytea; x bigint; lim bigint := (4294967296 / n) * n;
begin
  loop
    b := extensions.gen_random_bytes(4);
    x := get_byte(b, 0)::bigint * 16777216 + get_byte(b, 1) * 65536 + get_byte(b, 2) * 256 + get_byte(b, 3);
    if x < lim then return (x % n)::int; end if;
  end loop;
end $$;

-- the first k cards of a freshly shuffled shoe of d decks. A card is 0..51: rank = c % 13 + 1 (1 = ace, 11-13 = J Q K), suit = c / 13
create or replace function fm.cas_deal(d int, k int) returns int[]
language plpgsql volatile set search_path = '' as $$
declare s int[]; n int; i int; j int; t int;
begin
  select array_agg(c % 52 order by c) into s from generate_series(0, d * 52 - 1) c;
  n := d * 52;
  for i in 1 .. least(k, n) loop
    j := i + fm.cas_rand(n - i + 1);
    t := s[i]; s[i] := s[j]; s[j] := t;
  end loop;
  return s[1:least(k, n)];
end $$;

-- the house bank starts at 250 the first time; on a new week the "this week" numbers start over (chips are never changed here)
create or replace function fm.cas_tick() returns void
language plpgsql volatile set search_path = '' as $$
declare wk date := fm.cas_week();
begin
  insert into fm.casino_house (id, chips, reserved, week_start) values (1, 250, 0, wk) on conflict do nothing;
  update fm.casino_wallets set week_net = 0, week_start = wk where week_start < wk;
end $$;

-- the member's wallet, made with 25 chips the first time, locked for this game
create or replace function fm.cas_wallet(p_member text) returns fm.casino_wallets
language plpgsql volatile set search_path = '' as $$
declare w fm.casino_wallets;
begin
  insert into fm.casino_wallets (member_id, chips, week_start) values (p_member, 25, fm.cas_week()) on conflict do nothing;
  select * into w from fm.casino_wallets where member_id = p_member for update;
  return w;
end $$;

-- record a finished game: the member's chips change by net, the house's by -net
create or replace function fm.cas_settle(p_member text, p_game text, p_bet numeric, p_net numeric, p_detail jsonb) returns void
language plpgsql volatile set search_path = '' as $$
begin
  update fm.casino_wallets set week_net = week_net + p_net, all_net = all_net + p_net, hands = hands + 1, updated_at = now()
   where member_id = p_member;
  insert into fm.casino_log (member_id, game, bet, net, detail) values (p_member, p_game, p_bet, p_net, p_detail);
  delete from fm.casino_log where at < now() - interval '120 days';
end $$;

create or replace function fm.cas_bacc_val(c int) returns int
language sql immutable set search_path = '' as $$ select case when c % 13 + 1 >= 10 then 0 else c % 13 + 1 end $$;

-- blackjack total of a hand: {"t": total, "soft": true if an ace still counts 11}
create or replace function fm.cas_bj_total(cs int[]) returns jsonb
language plpgsql immutable set search_path = '' as $$
declare t int := 0; aces int := 0; c int; r int;
begin
  foreach c in array coalesce(cs, '{}'::int[]) loop
    r := c % 13 + 1;
    if r = 1 then aces := aces + 1; t := t + 11; elsif r >= 10 then t := t + 10; else t := t + r; end if;
  end loop;
  while t > 21 and aces > 0 loop t := t - 10; aces := aces - 1; end loop;
  return jsonb_build_object('t', t, 'soft', aces > 0);
end $$;

create or replace function fm.cas_bj_ten(c int) returns int
language sql immutable set search_path = '' as $$ select least(c % 13 + 1, 10) $$;

-- what the browser sees of a blackjack hand; the dealer's hole card stays hidden until the hand is over
create or replace function fm.cas_bj_view(b fm.casino_bj, p_over boolean) returns jsonb
language plpgsql volatile set search_path = '' as $$
declare hs jsonb := '[]'::jsonb; h jsonb; i int := 0; cs int[]; me fm.casino_wallets; free numeric;
begin
  select * into me from fm.casino_wallets where member_id = b.member_id;
  select chips into free from fm.casino_house where id = 1;
  for h in select * from jsonb_array_elements(b.hands) loop
    cs := array(select jsonb_array_elements_text(h->'c')::int);
    hs := hs || jsonb_build_array(h || jsonb_build_object('total', fm.cas_bj_total(cs)));
    i := i + 1;
  end loop;
  h := b.hands -> b.cur;
  cs := array(select jsonb_array_elements_text(h->'c')::int);
  return jsonb_build_object(
    'hands', hs, 'cur', b.cur, 'over', p_over,
    'dealer', case when p_over then to_jsonb(b.dealer) else jsonb_build_array(b.dealer[1], null) end,
    'dealerTotal', case when p_over then fm.cas_bj_total(b.dealer) else fm.cas_bj_total(b.dealer[1:1]) end,
    'can', case when p_over then null else jsonb_build_object(
      'double', jsonb_array_length(h->'c') = 2 and not coalesce((h->>'acesSplit')::boolean, false)
                and me.chips >= (h->>'bet')::numeric and free >= (h->>'bet')::numeric,
      'split', not b.split and jsonb_array_length(h->'c') = 2
                and fm.cas_bj_ten(cs[1]) = fm.cas_bj_ten(cs[2])
                and me.chips >= (h->>'bet')::numeric and free >= (h->>'bet')::numeric) end);
end $$;

-- finish a blackjack hand: dealer draws to 17 (stands on soft 17), pay 3:2 for a blackjack, 1:1 for a win, stake back on a push
create or replace function fm.cas_bj_finish(p_member text) returns jsonb
language plpgsql volatile set search_path = '' as $$
declare b fm.casino_bj; h jsonb; cs int[]; pt int; dt int; dbj boolean; anylive boolean := false; pay numeric := 0; hp numeric;
        res jsonb := '[]'::jsonb; net numeric; d jsonb; v jsonb; nat boolean;
begin
  select * into b from fm.casino_bj where member_id = p_member for update;
  dbj := array_length(b.dealer, 1) = 2 and (fm.cas_bj_total(b.dealer)->>'t')::int = 21;
  for h in select * from jsonb_array_elements(b.hands) loop
    cs := array(select jsonb_array_elements_text(h->'c')::int);
    if (fm.cas_bj_total(cs)->>'t')::int <= 21 and not (not b.split and array_length(cs, 1) = 2 and (fm.cas_bj_total(cs)->>'t')::int = 21)
      then anylive := true; end if;
  end loop;
  if anylive and not dbj then
    loop
      d := fm.cas_bj_total(b.dealer);
      exit when (d->>'t')::int >= 17;
      b.dealer := b.dealer || b.shoe[b.pos]; b.pos := b.pos + 1;
    end loop;
  end if;
  dt := (fm.cas_bj_total(b.dealer)->>'t')::int;
  for h in select * from jsonb_array_elements(b.hands) loop
    cs := array(select jsonb_array_elements_text(h->'c')::int);
    pt := (fm.cas_bj_total(cs)->>'t')::int;
    nat := not b.split and array_length(cs, 1) = 2 and pt = 21;
    hp := case
      when pt > 21 then 0
      when nat and dbj then (h->>'bet')::numeric
      when nat then (h->>'bet')::numeric * 2.5
      when dbj then 0
      when dt > 21 or pt > dt then (h->>'bet')::numeric * 2
      when pt = dt then (h->>'bet')::numeric
      else 0 end;
    pay := pay + hp;
    res := res || jsonb_build_array(case when hp = 0 then 'lose' when hp = (h->>'bet')::numeric then 'push'
                                         when nat then 'blackjack' else 'win' end);
  end loop;
  net := pay - b.wagered;
  update fm.casino_wallets set chips = chips + pay where member_id = p_member;
  update fm.casino_house set chips = chips + b.reserve - net, reserved = reserved - b.reserve where id = 1;
  perform fm.cas_settle(p_member, 'blackjack', b.wagered, net,
    jsonb_build_object('hands', b.hands, 'dealer', to_jsonb(b.dealer), 'results', res));
  update fm.casino_bj set dealer = b.dealer, pos = b.pos where member_id = p_member;
  select * into b from fm.casino_bj where member_id = p_member;
  v := fm.cas_bj_view(b, true) || jsonb_build_object('results', res, 'payout', pay, 'net', net, 'wagered', b.wagered);
  delete from fm.casino_bj where member_id = p_member;
  return v;
end $$;

-- move to the next unfinished hand, or finish when none is left
create or replace function fm.cas_bj_next(p_member text) returns jsonb
language plpgsql volatile set search_path = '' as $$
declare b fm.casino_bj; i int; h jsonb; cs int[];
begin
  select * into b from fm.casino_bj where member_id = p_member for update;
  for i in 0 .. jsonb_array_length(b.hands) - 1 loop
    h := b.hands -> i;
    cs := array(select jsonb_array_elements_text(h->'c')::int);
    if not coalesce((h->>'done')::boolean, false) then
      if (fm.cas_bj_total(cs)->>'t')::int >= 21 then
        b.hands := jsonb_set(b.hands, array[i::text, 'done'], 'true');
      else
        update fm.casino_bj set hands = b.hands, cur = i where member_id = p_member;
        select * into b from fm.casino_bj where member_id = p_member;
        return fm.cas_bj_view(b, false);
      end if;
    end if;
  end loop;
  update fm.casino_bj set hands = b.hands where member_id = p_member;
  return fm.cas_bj_finish(p_member);
end $$;

-- the casino page: my chips, the house bank, both leaderboards, recent games, and any blackjack hand still open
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
      select jsonb_agg(jsonb_build_object('m', l.member_id, 'game', l.game, 'bet', l.bet, 'net', l.net, 'at', l.at) order by l.at desc)
        from (select * from fm.casino_log order by at desc limit 12) l), '[]'::jsonb),
    'bj', case when b.member_id is null then null else fm.cas_bj_view(b, false) end);
end $$;

-- ---------- the app's API ----------
create or replace function public.fm_casino(p_token text) returns jsonb
language plpgsql volatile security definer set search_path = '' as $$
declare s jsonb;
begin
  s := fm.sess(p_token);
  if s is null then return jsonb_build_object('error', 'session'); end if;
  perform fm.cas_tick();
  return fm.cas_state(s->>'m', s->>'r' = 'owner');
end $$;

-- only the owner can add play chips: to one member (p_target = member id) or to the house bank (p_target = 'house')
create or replace function public.fm_casino_add(p_token text, p_target text, p_amount numeric) returns jsonb
language plpgsql volatile security definer set search_path = '' as $$
declare s jsonb;
begin
  s := fm.sess(p_token);
  if s is null then return jsonb_build_object('error', 'session'); end if;
  if s->>'r' is distinct from 'owner' then return jsonb_build_object('error', 'denied'); end if;
  if p_amount is null or p_amount < 1 or p_amount > 10000 or p_amount <> trunc(p_amount) then return jsonb_build_object('error', 'bad_amount'); end if;
  perform fm.cas_tick();
  if p_target = 'house' then
    update fm.casino_house set chips = chips + p_amount where id = 1;
  elsif exists (select 1 from jsonb_array_elements(fm.members()) x where x->>'id' = p_target) then
    perform fm.cas_wallet(p_target);
    update fm.casino_wallets set chips = chips + p_amount, updated_at = now() where member_id = p_target;
  else
    return jsonb_build_object('error', 'bad_member');
  end if;
  insert into fm.casino_topups (by_member, target, amount) values (s->>'m', p_target, p_amount);
  return jsonb_build_object('ok', true) || jsonb_build_object('state', fm.cas_state(s->>'m', true));
end $$;

-- baccarat: bets on Player (1:1), Banker (1:1 less 5% commission) and Tie (8:1, Player and Banker bets push on a tie). 8 decks, standard drawing rules.
create or replace function public.fm_casino_baccarat(p_token text, p_player numeric, p_banker numeric, p_tie numeric) returns jsonb
language plpgsql volatile security definer set search_path = '' as $$
declare s jsonb; m text; w fm.casino_wallets; h fm.casino_house; pb numeric := coalesce(p_player, 0); bb numeric := coalesce(p_banker, 0);
        tb numeric := coalesce(p_tie, 0); tot numeric; need numeric; c int[]; pc int[]; bc int[]; pt int; bt int; x int; i int := 5;
        win text; pay numeric; net numeric;
begin
  s := fm.sess(p_token);
  if s is null then return jsonb_build_object('error', 'session'); end if;
  m := s->>'m';
  if pb < 0 or bb < 0 or tb < 0 or pb <> trunc(pb) or bb <> trunc(bb) or tb <> trunc(tb) then return jsonb_build_object('error', 'bad_bet'); end if;
  tot := pb + bb + tb;
  if tot < 1 then return jsonb_build_object('error', 'bad_bet'); end if;
  perform fm.cas_tick();
  w := fm.cas_wallet(m);
  select * into h from fm.casino_house where id = 1 for update;
  if tot > w.chips then return jsonb_build_object('error', 'chips', 'chips', w.chips); end if;
  need := greatest(0, pb - bb - tb, bb * 0.95 - pb - tb, tb * 8);
  if need > h.chips then return jsonb_build_object('error', 'house', 'house', h.chips); end if;

  c := fm.cas_deal(8, 6);
  pc := array[c[1], c[3]]; bc := array[c[2], c[4]];
  pt := (fm.cas_bacc_val(c[1]) + fm.cas_bacc_val(c[3])) % 10;
  bt := (fm.cas_bacc_val(c[2]) + fm.cas_bacc_val(c[4])) % 10;
  if pt < 8 and bt < 8 then
    if pt <= 5 then
      pc := pc || c[i]; x := fm.cas_bacc_val(c[i]); i := i + 1;
      pt := (pt + x) % 10;
      if bt <= 2 or (bt = 3 and x <> 8) or (bt = 4 and x between 2 and 7) or (bt = 5 and x between 4 and 7) or (bt = 6 and x between 6 and 7) then
        bc := bc || c[i]; bt := (bt + fm.cas_bacc_val(c[i])) % 10; i := i + 1;
      end if;
    elsif bt <= 5 then
      bc := bc || c[i]; bt := (bt + fm.cas_bacc_val(c[i])) % 10; i := i + 1;
    end if;
  end if;
  win := case when pt > bt then 'player' when bt > pt then 'banker' else 'tie' end;
  pay := case win when 'player' then pb * 2 when 'banker' then bb * 1.95 else tb * 9 + pb + bb end;
  net := pay - tot;
  update fm.casino_wallets set chips = chips + net where member_id = m;
  update fm.casino_house set chips = chips - net where id = 1;
  perform fm.cas_settle(m, 'baccarat', tot, net, jsonb_build_object('p', to_jsonb(pc), 'b', to_jsonb(bc), 'win', win));
  return jsonb_build_object('ok', true, 'player', to_jsonb(pc), 'banker', to_jsonb(bc), 'pt', pt, 'bt', bt, 'win', win,
    'bet', tot, 'payout', pay, 'net', net) || jsonb_build_object('state', fm.cas_state(m, s->>'r' = 'owner'));
end $$;

-- roulette, single zero (37 pockets). Bets: [{"t":"n","v":17,"a":5}, {"t":"red","a":2}, ...]
-- n 35:1 · red black odd even low high 1:1 · dozen (v 1-3) and col (v 1-3) 2:1. Zero loses every outside bet.
create or replace function fm.cas_rl_pay(p_bets jsonb, n int) returns numeric
language plpgsql immutable set search_path = '' as $$
declare b jsonb; t text; v int; a numeric; pay numeric := 0;
        red boolean := n = any(array[1,3,5,7,9,12,14,16,18,19,21,23,25,27,30,32,34,36]);
begin
  for b in select * from jsonb_array_elements(p_bets) loop
    t := b->>'t'; v := nullif(b->>'v', '')::int; a := (b->>'a')::numeric;
    if (t = 'n' and v = n)
      then pay := pay + a * 36;
    elsif n > 0 and ((t = 'red' and red) or (t = 'black' and not red) or (t = 'odd' and n % 2 = 1) or (t = 'even' and n % 2 = 0)
                     or (t = 'low' and n <= 18) or (t = 'high' and n >= 19))
      then pay := pay + a * 2;
    elsif n > 0 and ((t = 'dozen' and (n - 1) / 12 + 1 = v) or (t = 'col' and ((n - 1) % 3) + 1 = v))
      then pay := pay + a * 3;
    end if;
  end loop;
  return pay;
end $$;

create or replace function public.fm_casino_roulette(p_token text, p_bets jsonb) returns jsonb
language plpgsql volatile security definer set search_path = '' as $$
declare s jsonb; m text; w fm.casino_wallets; h fm.casino_house; b jsonb; tot numeric := 0; need numeric := 0; n int; pay numeric; net numeric;
        t text; v int; a numeric;
begin
  s := fm.sess(p_token);
  if s is null then return jsonb_build_object('error', 'session'); end if;
  m := s->>'m';
  if jsonb_typeof(p_bets) <> 'array' or jsonb_array_length(p_bets) < 1 or jsonb_array_length(p_bets) > 60 then return jsonb_build_object('error', 'bad_bet'); end if;
  for b in select * from jsonb_array_elements(p_bets) loop
    if jsonb_typeof(b) <> 'object' or jsonb_typeof(b->'a') <> 'number' then return jsonb_build_object('error', 'bad_bet'); end if;
    t := b->>'t'; a := (b->>'a')::numeric;
    v := case when jsonb_typeof(b->'v') = 'number' then (b->>'v')::numeric::int end;
    if a < 1 or a <> trunc(a)
       or not (t in ('red','black','odd','even','low','high') or (t = 'n' and v between 0 and 36) or (t in ('dozen','col') and v between 1 and 3))
      then return jsonb_build_object('error', 'bad_bet'); end if;
    tot := tot + a;
  end loop;
  perform fm.cas_tick();
  w := fm.cas_wallet(m);
  select * into h from fm.casino_house where id = 1 for update;
  if tot > w.chips then return jsonb_build_object('error', 'chips', 'chips', w.chips); end if;
  select max(fm.cas_rl_pay(p_bets, x)) - tot into need from generate_series(0, 36) x;
  if need > h.chips then return jsonb_build_object('error', 'house', 'house', h.chips); end if;

  n := fm.cas_rand(37);
  pay := fm.cas_rl_pay(p_bets, n);
  net := pay - tot;
  update fm.casino_wallets set chips = chips + net where member_id = m;
  update fm.casino_house set chips = chips - net where id = 1;
  perform fm.cas_settle(m, 'roulette', tot, net, jsonb_build_object('n', n, 'bets', p_bets));
  return jsonb_build_object('ok', true, 'n', n, 'bet', tot, 'payout', pay, 'net', net) || jsonb_build_object('state', fm.cas_state(m, s->>'r' = 'owner'));
end $$;

-- blackjack, 6 decks: deal (with p_bet), hit, stand, double, split. Dealer stands on soft 17 and checks for blackjack;
-- blackjack pays 3:2; double on any first two cards; one split; split aces get one card each.
create or replace function public.fm_casino_bj(p_token text, p_action text, p_bet numeric default null) returns jsonb
language plpgsql volatile security definer set search_path = '' as $$
declare s jsonb; m text; w fm.casino_wallets; h fm.casino_house; b fm.casino_bj; c int[]; hd jsonb; cs int[]; bet numeric; r jsonb; aces boolean;
begin
  s := fm.sess(p_token);
  if s is null then return jsonb_build_object('error', 'session'); end if;
  m := s->>'m';
  perform fm.cas_tick();
  w := fm.cas_wallet(m);
  select * into h from fm.casino_house where id = 1 for update;
  select * into b from fm.casino_bj where member_id = m for update;

  if p_action = 'deal' then
    if b.member_id is not null then return jsonb_build_object('error', 'in_hand', 'hand', fm.cas_bj_view(b, false)); end if;
    bet := coalesce(p_bet, 0);
    if bet < 1 or bet <> trunc(bet) then return jsonb_build_object('error', 'bad_bet'); end if;
    if bet > w.chips then return jsonb_build_object('error', 'chips', 'chips', w.chips); end if;
    if bet * 1.5 > h.chips then return jsonb_build_object('error', 'house', 'house', h.chips); end if;
    c := fm.cas_deal(6, 80);
    update fm.casino_wallets set chips = chips - bet where member_id = m;
    update fm.casino_house set chips = chips - bet * 1.5, reserved = reserved + bet * 1.5 where id = 1;
    insert into fm.casino_bj (member_id, shoe, pos, hands, cur, dealer, reserve, wagered)
      values (m, c, 5, jsonb_build_array(jsonb_build_object('c', jsonb_build_array(c[1], c[3]), 'bet', bet, 'dbl', false, 'done', false)),
              0, array[c[2], c[4]], bet * 1.5, bet);
    -- dealer checks for blackjack; a blackjack on either side ends the hand now
    if (fm.cas_bj_total(array[c[2], c[4]])->>'t')::int = 21 or (fm.cas_bj_total(array[c[1], c[3]])->>'t')::int = 21 then
      r := fm.cas_bj_finish(m);
    else
      select * into b from fm.casino_bj where member_id = m;
      r := fm.cas_bj_view(b, false);
    end if;
    return jsonb_build_object('ok', true, 'hand', r) || jsonb_build_object('state', fm.cas_state(m, s->>'r' = 'owner'));
  end if;

  if b.member_id is null then return jsonb_build_object('error', 'no_hand'); end if;
  hd := b.hands -> b.cur;
  cs := array(select jsonb_array_elements_text(hd->'c')::int);
  bet := (hd->>'bet')::numeric;

  if p_action = 'hit' then
    hd := jsonb_set(hd, '{c}', (hd->'c') || to_jsonb(b.shoe[b.pos]));
    update fm.casino_bj set hands = jsonb_set(hands, array[cur::text], hd), pos = pos + 1 where member_id = m;
    r := fm.cas_bj_next(m);
  elsif p_action = 'stand' then
    update fm.casino_bj set hands = jsonb_set(hands, array[cur::text, 'done'], 'true') where member_id = m;
    r := fm.cas_bj_next(m);
  elsif p_action = 'double' then
    if jsonb_array_length(hd->'c') <> 2 or coalesce((hd->>'acesSplit')::boolean, false) then return jsonb_build_object('error', 'not_allowed'); end if;
    if bet > w.chips then return jsonb_build_object('error', 'chips', 'chips', w.chips); end if;
    if bet > h.chips then return jsonb_build_object('error', 'house', 'house', h.chips); end if;
    update fm.casino_wallets set chips = chips - bet where member_id = m;
    update fm.casino_house set chips = chips - bet, reserved = reserved + bet where id = 1;
    hd := jsonb_set(hd, '{c}', (hd->'c') || to_jsonb(b.shoe[b.pos]));
    hd := hd || jsonb_build_object('bet', bet * 2, 'dbl', true, 'done', true);
    update fm.casino_bj set hands = jsonb_set(hands, array[cur::text], hd), pos = pos + 1,
           reserve = reserve + bet, wagered = wagered + bet where member_id = m;
    r := fm.cas_bj_next(m);
  elsif p_action = 'split' then
    if b.split or jsonb_array_length(hd->'c') <> 2 or fm.cas_bj_ten(cs[1]) <> fm.cas_bj_ten(cs[2]) then return jsonb_build_object('error', 'not_allowed'); end if;
    if bet > w.chips then return jsonb_build_object('error', 'chips', 'chips', w.chips); end if;
    if bet > h.chips then return jsonb_build_object('error', 'house', 'house', h.chips); end if;
    aces := cs[1] % 13 = 0;
    update fm.casino_wallets set chips = chips - bet where member_id = m;
    update fm.casino_house set chips = chips - bet, reserved = reserved + bet where id = 1;
    -- a blackjack's extra half no longer applies after a split, but the reserve stays generous until the hand ends
    update fm.casino_bj set split = true, pos = pos + 2, reserve = reserve + bet, wagered = wagered + bet,
      hands = jsonb_build_array(
        jsonb_build_object('c', jsonb_build_array(cs[1], b.shoe[b.pos]), 'bet', bet, 'dbl', false, 'done', aces, 'acesSplit', aces),
        jsonb_build_object('c', jsonb_build_array(cs[2], b.shoe[b.pos + 1]), 'bet', bet, 'dbl', false, 'done', aces, 'acesSplit', aces)),
      cur = 0
     where member_id = m;
    r := fm.cas_bj_next(m);
  else
    return jsonb_build_object('error', 'bad_action');
  end if;
  return jsonb_build_object('ok', true, 'hand', r) || jsonb_build_object('state', fm.cas_state(m, s->>'r' = 'owner'));
end $$;

do $$
declare f text;
begin
  foreach f in array array[
    'fm.cas_week()', 'fm.cas_rand(int)', 'fm.cas_deal(int, int)', 'fm.cas_tick()', 'fm.cas_wallet(text)',
    'fm.cas_settle(text, text, numeric, numeric, jsonb)', 'fm.cas_bacc_val(int)', 'fm.cas_bj_total(int[])', 'fm.cas_bj_ten(int)',
    'fm.cas_bj_view(fm.casino_bj, boolean)', 'fm.cas_bj_finish(text)', 'fm.cas_bj_next(text)', 'fm.cas_state(text, boolean)', 'fm.cas_rl_pay(jsonb, int)'
  ] loop
    execute format('revoke all on function %s from public, anon, authenticated', f);
  end loop;
  foreach f in array array[
    'public.fm_casino(text)',
    'public.fm_casino_add(text, text, numeric)',
    'public.fm_casino_baccarat(text, numeric, numeric, numeric)',
    'public.fm_casino_roulette(text, jsonb)',
    'public.fm_casino_bj(text, text, numeric)'
  ] loop
    execute format('revoke all on function %s from public', f);
    execute format('grant execute on function %s to anon, authenticated, service_role', f);
  end loop;
end $$;
