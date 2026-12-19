-- Practice casino: everyone gets $10,000 of practice chips and can claim $500 a day. It's unranked, has no
-- house limit, never touches the ranked casino's wallets, house or history, and has its own leaderboard.
-- The games use the same rules, payouts and card helpers as the ranked tables.

create table if not exists fm.px_wallets (
  member_id text primary key,
  chips numeric(14,2) not null default 10000,
  hands integer not null default 0,
  claimed date,
  updated_at timestamptz not null default now()
);
create table if not exists fm.px_hands (          -- hands in progress; the shoe and hole cards never leave the server
  member_id text not null,
  game text not null,
  st jsonb not null,
  created_at timestamptz not null default now(),
  primary key (member_id, game)
);
create table if not exists fm.px_log (
  id bigserial primary key,
  member_id text not null,
  game text not null,
  bet numeric(14,2) not null,
  net numeric(14,2) not null,
  detail jsonb,
  at timestamptz not null default now()
);
create index if not exists px_log_member_id on fm.px_log (member_id, id desc);
alter table fm.px_wallets enable row level security;
alter table fm.px_hands enable row level security;
alter table fm.px_log enable row level security;
revoke all on fm.px_wallets, fm.px_hands, fm.px_log from public;

create or replace function fm.px_day() returns date language sql stable set search_path to ''
as $$ select (now() at time zone 'America/New_York')::date $$;

create or replace function fm.px_wallet(p_member text) returns fm.px_wallets language plpgsql set search_path to '' as $$
declare w fm.px_wallets;
begin
  insert into fm.px_wallets (member_id) values (p_member) on conflict do nothing;
  select * into w from fm.px_wallets where member_id = p_member for update;
  return w;
end $$;

create or replace function fm.px_settle(p_member text, p_game text, p_bet numeric, p_net numeric, p_detail jsonb) returns void
language plpgsql set search_path to '' as $$
begin
  update fm.px_wallets set hands = hands + 1, updated_at = now() where member_id = p_member;
  insert into fm.px_log (member_id, game, bet, net, detail) values (p_member, p_game, p_bet, p_net, p_detail);
  delete from fm.px_log where member_id = p_member
     and id < (select min(id) from (select id from fm.px_log where member_id = p_member order by id desc limit 30) k);
end $$;

create or replace function fm.px_bj_view(p_member text, b jsonb, p_over boolean) returns jsonb language plpgsql set search_path to '' as $$
declare hs jsonb := '[]'::jsonb; h jsonb; cs int[]; dl int[]; v_chips numeric;
begin
  select w.chips into v_chips from fm.px_wallets w where w.member_id = p_member;
  for h in select * from jsonb_array_elements(b->'hands') loop
    cs := array(select jsonb_array_elements_text(h->'c')::int);
    hs := hs || jsonb_build_array(h || jsonb_build_object('total', fm.cas_bj_total(cs)));
  end loop;
  h := b->'hands'->((b->>'cur')::int);
  cs := array(select jsonb_array_elements_text(h->'c')::int);
  dl := array(select jsonb_array_elements_text(b->'dealer')::int);
  return jsonb_build_object(
    'hands', hs, 'cur', (b->>'cur')::int, 'over', p_over,
    'dealer', case when p_over then b->'dealer' else jsonb_build_array(dl[1], null) end,
    'dealerTotal', case when p_over then fm.cas_bj_total(dl) else fm.cas_bj_total(dl[1:1]) end,
    'can', case when p_over then null else jsonb_build_object(
      'double', jsonb_array_length(h->'c') = 2 and not coalesce((h->>'acesSplit')::boolean, false) and v_chips >= (h->>'bet')::numeric,
      'split', not coalesce((b->>'split')::boolean, false) and jsonb_array_length(h->'c') = 2
               and fm.cas_bj_ten(cs[1]) = fm.cas_bj_ten(cs[2]) and v_chips >= (h->>'bet')::numeric) end);
end $$;

create or replace function fm.px_state(p_member text) returns jsonb language plpgsql set search_path to '' as $$
declare me fm.px_wallets; b jsonb; c numeric;
begin
  select * into me from fm.px_wallets where member_id = p_member;
  select st into b from fm.px_hands where member_id = p_member and game = 'bj';
  c := coalesce(me.chips, 10000);
  return jsonb_build_object(
    'practice', true, 'start', 10000, 'owner', false, 'topups', null, 'live', '[]'::jsonb,
    'claim', me.claimed is null or me.claimed < fm.px_day(),
    'me', jsonb_build_object('chips', c, 'all', c - 10000, 'week', c - 10000, 'out', 0),
    'house', jsonb_build_object('chips', 0, 'free', 1000000000, 'start', 0),
    'board', coalesce((
      select jsonb_agg(jsonb_build_object('m', t.m->>'id', 'name', coalesce(t.m->>'name', 'Player'),
               'chips', coalesce(w.chips, 10000), 'all', coalesce(w.chips, 10000) - 10000, 'week', coalesce(w.chips, 10000) - 10000,
               'out', 0, 'hands', coalesce(w.hands, 0)) order by t.ord)
        from jsonb_array_elements(fm.members()) with ordinality as t(m, ord)
        left join fm.px_wallets w on w.member_id = t.m->>'id'
       where coalesce(t.m->>'id', '') <> ''), '[]'::jsonb),
    'recent', coalesce((
      select jsonb_agg(jsonb_build_object('id', l.id, 'm', l.member_id, 'game', l.game, 'bet', l.bet, 'net', l.net, 'at', l.at, 'detail', l.detail) order by l.id desc)
        from (select * from fm.px_log where member_id = p_member order by id desc limit 20) l), '[]'::jsonb),
    'bj', case when b is null then null else fm.px_bj_view(p_member, b, false) end);
end $$;

create or replace function fm.px_bj_finish(p_member text, b jsonb) returns jsonb language plpgsql set search_path to '' as $$
declare h jsonb; cs int[]; dl int[]; shoe int[]; pos int; pt int; dt int; dbj boolean; anylive boolean := false; pay numeric := 0; hp numeric;
        res jsonb := '[]'::jsonb; net numeric; nat boolean; sp boolean := coalesce((b->>'split')::boolean, false); wag numeric := (b->>'wagered')::numeric;
begin
  dl := array(select jsonb_array_elements_text(b->'dealer')::int);
  shoe := array(select jsonb_array_elements_text(b->'shoe')::int);
  pos := (b->>'pos')::int;
  dbj := array_length(dl, 1) = 2 and (fm.cas_bj_total(dl)->>'t')::int = 21;
  for h in select * from jsonb_array_elements(b->'hands') loop
    cs := array(select jsonb_array_elements_text(h->'c')::int);
    if (fm.cas_bj_total(cs)->>'t')::int <= 21 and not (not sp and array_length(cs, 1) = 2 and (fm.cas_bj_total(cs)->>'t')::int = 21)
      then anylive := true; end if;
  end loop;
  if anylive and not dbj then
    while (fm.cas_bj_total(dl)->>'t')::int < 17 loop dl := dl || shoe[pos]; pos := pos + 1; end loop;
  end if;
  dt := (fm.cas_bj_total(dl)->>'t')::int;
  for h in select * from jsonb_array_elements(b->'hands') loop
    cs := array(select jsonb_array_elements_text(h->'c')::int);
    pt := (fm.cas_bj_total(cs)->>'t')::int;
    nat := not sp and array_length(cs, 1) = 2 and pt = 21;
    hp := case when pt > 21 then 0 when nat and dbj then (h->>'bet')::numeric when nat then (h->>'bet')::numeric * 2.5 when dbj then 0
               when dt > 21 or pt > dt then (h->>'bet')::numeric * 2 when pt = dt then (h->>'bet')::numeric else 0 end;
    pay := pay + hp;
    res := res || jsonb_build_array(case when hp = 0 then 'lose' when hp = (h->>'bet')::numeric then 'push' when nat then 'blackjack' else 'win' end);
  end loop;
  net := pay - wag;
  update fm.px_wallets set chips = chips + pay, updated_at = now() where member_id = p_member;
  perform fm.px_settle(p_member, 'blackjack', wag, net, jsonb_build_object('hands', b->'hands', 'dealer', to_jsonb(dl), 'results', res));
  delete from fm.px_hands where member_id = p_member and game = 'bj';
  b := b || jsonb_build_object('dealer', to_jsonb(dl), 'pos', pos);
  return fm.px_bj_view(p_member, b, true) || jsonb_build_object('results', res, 'payout', pay, 'net', net, 'wagered', wag);
end $$;

create or replace function fm.px_bj_next(p_member text, b jsonb) returns jsonb language plpgsql set search_path to '' as $$
declare i int; h jsonb; cs int[];
begin
  for i in 0 .. jsonb_array_length(b->'hands') - 1 loop
    h := b->'hands'->i;
    if not coalesce((h->>'done')::boolean, false) then
      cs := array(select jsonb_array_elements_text(h->'c')::int);
      if (fm.cas_bj_total(cs)->>'t')::int >= 21 then
        b := jsonb_set(b, array['hands', i::text, 'done'], 'true');
      else
        b := jsonb_set(b, '{cur}', to_jsonb(i));
        update fm.px_hands set st = b where member_id = p_member and game = 'bj';
        return fm.px_bj_view(p_member, b, false);
      end if;
    end if;
  end loop;
  return fm.px_bj_finish(p_member, b);
end $$;

create or replace function public.fm_px(p_token text) returns jsonb language plpgsql security definer set search_path to '' as $$
declare s jsonb;
begin
  s := fm.sess(p_token);
  if s is null then return jsonb_build_object('error', 'session'); end if;
  return fm.px_state(s->>'m');
end $$;

create or replace function public.fm_px_claim(p_token text) returns jsonb language plpgsql security definer set search_path to '' as $$
declare s jsonb; m text; w fm.px_wallets;
begin
  s := fm.sess(p_token);
  if s is null then return jsonb_build_object('error', 'session'); end if;
  m := s->>'m';
  w := fm.px_wallet(m);
  if w.claimed is not null and w.claimed >= fm.px_day() then return jsonb_build_object('error', 'claimed', 'state', fm.px_state(m)); end if;
  update fm.px_wallets set chips = chips + 500, claimed = fm.px_day(), updated_at = now() where member_id = m;
  return jsonb_build_object('ok', true, 'state', fm.px_state(m));
end $$;

create or replace function public.fm_px_reset(p_token text) returns jsonb language plpgsql security definer set search_path to '' as $$
declare s jsonb; m text;
begin
  s := fm.sess(p_token);
  if s is null then return jsonb_build_object('error', 'session'); end if;
  m := s->>'m';
  perform fm.px_wallet(m);
  if exists (select 1 from fm.px_hands where member_id = m) then return jsonb_build_object('error', 'in_hand'); end if;
  update fm.px_wallets set chips = 10000, hands = 0, updated_at = now() where member_id = m;
  delete from fm.px_log where member_id = m;
  return jsonb_build_object('ok', true, 'state', fm.px_state(m));
end $$;

create or replace function public.fm_px_bj(p_token text, p_action text, p_bet numeric default null) returns jsonb
language plpgsql security definer set search_path to '' as $$
declare s jsonb; m text; w fm.px_wallets; b jsonb; c int[]; hd jsonb; cs int[]; bet numeric; r jsonb; aces boolean; shoe int[]; pos int; cur int;
begin
  s := fm.sess(p_token);
  if s is null then return jsonb_build_object('error', 'session'); end if;
  m := s->>'m';
  w := fm.px_wallet(m);
  select st into b from fm.px_hands where member_id = m and game = 'bj' for update;
  if p_action = 'deal' then
    if b is not null then return jsonb_build_object('error', 'in_hand', 'hand', fm.px_bj_view(m, b, false)); end if;
    bet := coalesce(p_bet, 0);
    if bet < 1 or bet <> trunc(bet) then return jsonb_build_object('error', 'bad_bet'); end if;
    if bet > w.chips then return jsonb_build_object('error', 'chips', 'chips', w.chips); end if;
    c := fm.cas_deal(6, 80);
    update fm.px_wallets set chips = chips - bet, updated_at = now() where member_id = m;
    b := jsonb_build_object('shoe', to_jsonb(c), 'pos', 5, 'cur', 0, 'split', false, 'wagered', bet,
           'dealer', jsonb_build_array(c[2], c[4]),
           'hands', jsonb_build_array(jsonb_build_object('c', jsonb_build_array(c[1], c[3]), 'bet', bet, 'dbl', false, 'done', false)));
    insert into fm.px_hands (member_id, game, st) values (m, 'bj', b);
    if (fm.cas_bj_total(array[c[2], c[4]])->>'t')::int = 21 or (fm.cas_bj_total(array[c[1], c[3]])->>'t')::int = 21
      then r := fm.px_bj_finish(m, b); else r := fm.px_bj_view(m, b, false); end if;
    return jsonb_build_object('ok', true, 'hand', r, 'state', fm.px_state(m));
  end if;
  if b is null then return jsonb_build_object('error', 'no_hand'); end if;
  cur := (b->>'cur')::int;
  hd := b->'hands'->cur;
  cs := array(select jsonb_array_elements_text(hd->'c')::int);
  shoe := array(select jsonb_array_elements_text(b->'shoe')::int);
  pos := (b->>'pos')::int;
  bet := (hd->>'bet')::numeric;
  if p_action = 'hit' then
    hd := jsonb_set(hd, '{c}', (hd->'c') || to_jsonb(shoe[pos]));
    b := jsonb_set(jsonb_set(b, array['hands', cur::text], hd), '{pos}', to_jsonb(pos + 1));
    r := fm.px_bj_next(m, b);
  elsif p_action = 'stand' then
    b := jsonb_set(b, array['hands', cur::text, 'done'], 'true');
    r := fm.px_bj_next(m, b);
  elsif p_action = 'double' then
    if jsonb_array_length(hd->'c') <> 2 or coalesce((hd->>'acesSplit')::boolean, false) then return jsonb_build_object('error', 'not_allowed'); end if;
    if bet > w.chips then return jsonb_build_object('error', 'chips', 'chips', w.chips); end if;
    update fm.px_wallets set chips = chips - bet where member_id = m;
    hd := jsonb_set(hd, '{c}', (hd->'c') || to_jsonb(shoe[pos])) || jsonb_build_object('bet', bet * 2, 'dbl', true, 'done', true);
    b := jsonb_set(jsonb_set(b, array['hands', cur::text], hd), '{pos}', to_jsonb(pos + 1)) || jsonb_build_object('wagered', (b->>'wagered')::numeric + bet);
    r := fm.px_bj_next(m, b);
  elsif p_action = 'split' then
    if coalesce((b->>'split')::boolean, false) or jsonb_array_length(hd->'c') <> 2 or fm.cas_bj_ten(cs[1]) <> fm.cas_bj_ten(cs[2])
      then return jsonb_build_object('error', 'not_allowed'); end if;
    if bet > w.chips then return jsonb_build_object('error', 'chips', 'chips', w.chips); end if;
    aces := cs[1] % 13 = 0;
    update fm.px_wallets set chips = chips - bet where member_id = m;
    b := b || jsonb_build_object('split', true, 'pos', pos + 2, 'cur', 0, 'wagered', (b->>'wagered')::numeric + bet,
      'hands', jsonb_build_array(
        jsonb_build_object('c', jsonb_build_array(cs[1], shoe[pos]), 'bet', bet, 'dbl', false, 'done', aces, 'acesSplit', aces),
        jsonb_build_object('c', jsonb_build_array(cs[2], shoe[pos + 1]), 'bet', bet, 'dbl', false, 'done', aces, 'acesSplit', aces)));
    r := fm.px_bj_next(m, b);
  else
    return jsonb_build_object('error', 'bad_action');
  end if;
  return jsonb_build_object('ok', true, 'hand', r, 'state', fm.px_state(m));
end $$;

create or replace function public.fm_px_baccarat(p_token text, p_player numeric, p_banker numeric, p_tie numeric) returns jsonb
language plpgsql security definer set search_path to '' as $$
declare s jsonb; m text; w fm.px_wallets; pb numeric := coalesce(p_player, 0); bb numeric := coalesce(p_banker, 0); tb numeric := coalesce(p_tie, 0);
        tot numeric; c int[]; pc int[]; bc int[]; pt int; bt int; x int; i int := 5; win text; pay numeric; net numeric;
begin
  s := fm.sess(p_token);
  if s is null then return jsonb_build_object('error', 'session'); end if;
  m := s->>'m';
  if pb < 0 or bb < 0 or tb < 0 or pb <> trunc(pb) or bb <> trunc(bb) or tb <> trunc(tb) then return jsonb_build_object('error', 'bad_bet'); end if;
  tot := pb + bb + tb;
  if tot < 1 then return jsonb_build_object('error', 'bad_bet'); end if;
  w := fm.px_wallet(m);
  if tot > w.chips then return jsonb_build_object('error', 'chips', 'chips', w.chips); end if;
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
  update fm.px_wallets set chips = chips + net, updated_at = now() where member_id = m;
  perform fm.px_settle(m, 'baccarat', tot, net, jsonb_build_object('p', to_jsonb(pc), 'b', to_jsonb(bc), 'win', win));
  return jsonb_build_object('ok', true, 'player', to_jsonb(pc), 'banker', to_jsonb(bc), 'pt', pt, 'bt', bt, 'win', win,
    'bet', tot, 'payout', pay, 'net', net, 'state', fm.px_state(m));
end $$;

create or replace function public.fm_px_roulette(p_token text, p_bets jsonb) returns jsonb language plpgsql security definer set search_path to '' as $$
declare s jsonb; m text; w fm.px_wallets; b jsonb; tot numeric := 0; n int; pay numeric; net numeric; t text; v int; a numeric;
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
  w := fm.px_wallet(m);
  if tot > w.chips then return jsonb_build_object('error', 'chips', 'chips', w.chips); end if;
  n := fm.cas_rand(37);
  pay := fm.cas_rl_pay(p_bets, n);
  net := pay - tot;
  update fm.px_wallets set chips = chips + net, updated_at = now() where member_id = m;
  perform fm.px_settle(m, 'roulette', tot, net, jsonb_build_object('n', n, 'bets', p_bets));
  return jsonb_build_object('ok', true, 'n', n, 'bet', tot, 'payout', pay, 'net', net, 'state', fm.px_state(m));
end $$;

create or replace function public.fm_px_poker(p_token text, p_action text, p_ante numeric default null, p_pp numeric default null) returns jsonb
language plpgsql security definer set search_path to '' as $$
declare s jsonb; m text; w fm.px_wallets; g jsonb; c int[]; a numeric; pp numeric; pl int[]; dl int[]; ante numeric; ppb numeric;
        pk int; dk int; qual boolean; play boolean; pay numeric := 0; wag numeric; net numeric; res text; bonus numeric := 0; ppay numeric := 0;
begin
  s := fm.sess(p_token);
  if s is null then return jsonb_build_object('error', 'session'); end if;
  m := s->>'m';
  w := fm.px_wallet(m);
  select st into g from fm.px_hands where member_id = m and game = 'pk' for update;
  if p_action = 'state' then
    if g is null then return jsonb_build_object('ok', true, 'hand', null); end if;
    pl := array(select jsonb_array_elements_text(g->'player')::int);
    return jsonb_build_object('ok', true, 'hand', jsonb_build_object('player', g->'player', 'ante', g->'ante', 'pp', g->'pp',
      'rank', fm.cas_p3_name(fm.cas_p3_rank(pl)), 'over', false));
  end if;
  if p_action = 'deal' then
    if g is not null then return jsonb_build_object('error', 'in_hand'); end if;
    a := coalesce(p_ante, 0); pp := coalesce(p_pp, 0);
    if a < 1 or a <> trunc(a) or pp < 0 or pp <> trunc(pp) then return jsonb_build_object('error', 'bad_bet'); end if;
    if a * 2 + pp > w.chips then return jsonb_build_object('error', 'chips', 'chips', w.chips, 'need', a * 2 + pp); end if;
    c := fm.cas_deal(1, 6);
    update fm.px_wallets set chips = chips - a - pp, updated_at = now() where member_id = m;
    insert into fm.px_hands (member_id, game, st) values (m, 'pk', jsonb_build_object('player', jsonb_build_array(c[1], c[3], c[5]),
      'dealer', jsonb_build_array(c[2], c[4], c[6]), 'ante', a, 'pp', pp));
    return jsonb_build_object('ok', true, 'hand', jsonb_build_object('player', jsonb_build_array(c[1], c[3], c[5]), 'ante', a, 'pp', pp,
      'rank', fm.cas_p3_name(fm.cas_p3_rank(array[c[1], c[3], c[5]])), 'over', false), 'state', fm.px_state(m));
  end if;
  if p_action not in ('play', 'fold') then return jsonb_build_object('error', 'bad_action'); end if;
  if g is null then return jsonb_build_object('error', 'no_hand'); end if;
  ante := (g->>'ante')::numeric; ppb := (g->>'pp')::numeric;
  pl := array(select jsonb_array_elements_text(g->'player')::int);
  dl := array(select jsonb_array_elements_text(g->'dealer')::int);
  play := p_action = 'play';
  if play and ante > w.chips then return jsonb_build_object('error', 'chips', 'chips', w.chips); end if;
  if play then update fm.px_wallets set chips = chips - ante where member_id = m; end if;
  wag := ante + ppb + case when play then ante else 0 end;
  pk := fm.cas_p3_rank(pl); dk := fm.cas_p3_rank(dl);
  qual := dk >= 12 * 10000;
  if ppb > 0 then
    ppay := case pk / 1000000 when 5 then 41 when 4 then 31 when 3 then 7 when 2 then 4 when 1 then 2 else 0 end * ppb;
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
  net := pay - wag;
  update fm.px_wallets set chips = chips + pay, updated_at = now() where member_id = m;
  perform fm.px_settle(m, 'poker', wag, net, jsonb_build_object('p', g->'player', 'd', g->'dealer', 'play', play,
    'res', res, 'pr', fm.cas_p3_name(pk), 'dr', fm.cas_p3_name(dk), 'qual', qual));
  delete from fm.px_hands where member_id = m and game = 'pk';
  return jsonb_build_object('ok', true, 'hand', jsonb_build_object('player', g->'player', 'dealer', g->'dealer', 'ante', ante, 'pp', ppb,
      'play', play, 'rank', fm.cas_p3_name(pk), 'dealerRank', fm.cas_p3_name(dk), 'qual', qual, 'res', res,
      'bonus', bonus, 'ppPay', ppay, 'payout', pay, 'wagered', wag, 'net', net, 'over', true), 'state', fm.px_state(m));
end $$;

-- only the session-checked entry points can be called from the site
revoke all on function fm.px_day(), fm.px_wallet(text), fm.px_settle(text, text, numeric, numeric, jsonb), fm.px_bj_view(text, jsonb, boolean),
  fm.px_state(text), fm.px_bj_finish(text, jsonb), fm.px_bj_next(text, jsonb) from public;
grant execute on function public.fm_px(text), public.fm_px_claim(text), public.fm_px_reset(text), public.fm_px_bj(text, text, numeric),
  public.fm_px_baccarat(text, numeric, numeric, numeric), public.fm_px_roulette(text, jsonb), public.fm_px_poker(text, text, numeric, numeric)
  to anon, authenticated;
