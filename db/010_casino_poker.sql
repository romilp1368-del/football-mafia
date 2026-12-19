-- Applied Dec 19, 2026 after the owner approved it.
-- Three Card Poker against the house, with play chips only (same wallets, house bank and owner-only top-ups as the other games).
-- Ante (and Play, equal to the Ante) against the dealer; optional Pair Plus side bet. One fresh 52-card deck per hand, dealt on the server.
-- Dealer qualifies with queen high or better. Not qualified: Ante pays 1:1, Play is returned. Qualified: higher hand wins Ante and Play 1:1; ties push.
-- Ante bonus (win or lose): straight flush 5:1, three of a kind 4:1, straight 1:1.
-- Pair Plus: straight flush 40:1, three of a kind 30:1, straight 6:1, flush 3:1, pair 1:1.
-- New table and functions only; nothing existing changes.
create table if not exists fm.casino_poker (
  member_id  text primary key,
  player     int[] not null,
  dealer     int[] not null,
  ante       numeric(12,2) not null,
  pp         numeric(12,2) not null default 0,
  reserve    numeric(12,2) not null,
  created_at timestamptz not null default now()
);
alter table fm.casino_poker enable row level security;
revoke all on fm.casino_poker from public, anon, authenticated;

-- a three-card hand's strength: category * 1,000,000 + tiebreak. 5 straight flush, 4 trips, 3 straight, 2 flush, 1 pair, 0 high card
create or replace function fm.cas_p3_rank(cs int[]) returns int
language plpgsql immutable set search_path = '' as $$
declare r int[]; fl boolean; st boolean; top int; cat int; tb int;
begin
  select array_agg(x order by x desc) into r from (select case when c % 13 = 0 then 14 else c % 13 + 1 end x from unnest(cs) c) q;
  fl := (cs[1] / 13) = (cs[2] / 13) and (cs[2] / 13) = (cs[3] / 13);
  st := (r[1] = r[2] + 1 and r[2] = r[3] + 1) or (r[1] = 14 and r[2] = 3 and r[3] = 2);
  top := case when r[1] = 14 and r[2] = 3 then 3 else r[1] end;
  if st and fl then cat := 5; tb := top;
  elsif r[1] = r[3] then cat := 4; tb := r[1];
  elsif st then cat := 3; tb := top;
  elsif fl then cat := 2; tb := r[1] * 10000 + r[2] * 100 + r[3];
  elsif r[1] = r[2] then cat := 1; tb := r[1] * 100 + r[3];
  elsif r[2] = r[3] then cat := 1; tb := r[2] * 100 + r[1];
  else cat := 0; tb := r[1] * 10000 + r[2] * 100 + r[3]; end if;
  return cat * 1000000 + tb;
end $$;

create or replace function fm.cas_p3_name(k int) returns text
language sql immutable set search_path = '' as $$
  select (array['High card','Pair','Flush','Straight','Three of a kind','Straight flush'])[k / 1000000 + 1]
$$;

create or replace function public.fm_casino_poker(p_token text, p_action text, p_ante numeric default null, p_pp numeric default null) returns jsonb
language plpgsql volatile security definer set search_path = '' as $$
declare s jsonb; m text; w fm.casino_wallets; h fm.casino_house; g fm.casino_poker; c int[]; a numeric; pp numeric;
        pk int; dk int; qual boolean; play boolean; pay numeric := 0; wag numeric; net numeric; res text; bonus numeric := 0; ppay numeric := 0;
begin
  s := fm.sess(p_token);
  if s is null then return jsonb_build_object('error', 'session'); end if;
  m := s->>'m';
  perform fm.cas_tick();
  w := fm.cas_wallet(m);
  select * into h from fm.casino_house where id = 1 for update;
  select * into g from fm.casino_poker where member_id = m for update;

  if p_action = 'state' then
    return jsonb_build_object('ok', true, 'hand', case when g.member_id is null then null else
      jsonb_build_object('player', to_jsonb(g.player), 'ante', g.ante, 'pp', g.pp, 'rank', fm.cas_p3_name(fm.cas_p3_rank(g.player)), 'over', false) end);
  end if;

  if p_action = 'deal' then
    if g.member_id is not null then return jsonb_build_object('error', 'in_hand'); end if;
    a := coalesce(p_ante, 0); pp := coalesce(p_pp, 0);
    if a < 1 or a <> trunc(a) or pp < 0 or pp <> trunc(pp) then return jsonb_build_object('error', 'bad_bet'); end if;
    if a * 2 + pp > w.chips then return jsonb_build_object('error', 'chips', 'chips', w.chips, 'need', a * 2 + pp); end if;
    if a * 7 + pp * 40 > h.chips then return jsonb_build_object('error', 'house', 'house', h.chips); end if;
    c := fm.cas_deal(1, 6);
    update fm.casino_wallets set chips = chips - a - pp where member_id = m;
    update fm.casino_house set chips = chips - (a * 7 + pp * 40), reserved = reserved + (a * 7 + pp * 40) where id = 1;
    insert into fm.casino_poker (member_id, player, dealer, ante, pp, reserve) values (m, array[c[1], c[3], c[5]], array[c[2], c[4], c[6]], a, pp, a * 7 + pp * 40);
    return jsonb_build_object('ok', true, 'hand', jsonb_build_object('player', jsonb_build_array(c[1], c[3], c[5]), 'ante', a, 'pp', pp,
      'rank', fm.cas_p3_name(fm.cas_p3_rank(array[c[1], c[3], c[5]])), 'over', false)) || jsonb_build_object('state', fm.cas_state(m, s->>'r' = 'owner'));
  end if;

  if p_action not in ('play', 'fold') then return jsonb_build_object('error', 'bad_action'); end if;
  if g.member_id is null then return jsonb_build_object('error', 'no_hand'); end if;
  play := p_action = 'play';
  if play and g.ante > w.chips then return jsonb_build_object('error', 'chips', 'chips', w.chips); end if;
  if play then update fm.casino_wallets set chips = chips - g.ante where member_id = m; end if;
  wag := g.ante + g.pp + case when play then g.ante else 0 end;
  pk := fm.cas_p3_rank(g.player); dk := fm.cas_p3_rank(g.dealer);
  qual := dk >= 12 * 10000;   -- queen high or better (any pair or better also qualifies)
  -- Pair Plus stands on its own, whether you play or fold
  if g.pp > 0 then
    ppay := case pk / 1000000 when 5 then 41 when 4 then 31 when 3 then 7 when 2 then 4 when 1 then 2 else 0 end * g.pp;
  end if;
  if play then
    bonus := case pk / 1000000 when 5 then 5 when 4 then 4 when 3 then 1 else 0 end * g.ante;
    if not qual then pay := g.ante * 2 + g.ante; res := 'noqual';
    elsif pk > dk then pay := g.ante * 4; res := 'win';
    elsif pk = dk then pay := g.ante * 2; res := 'push';
    else pay := 0; res := 'lose'; end if;
    pay := pay + bonus;
  else
    res := 'fold';
  end if;
  pay := pay + ppay;
  net := pay - wag;
  update fm.casino_wallets set chips = chips + pay where member_id = m;
  update fm.casino_house set chips = chips + g.reserve - net, reserved = reserved - g.reserve where id = 1;
  perform fm.cas_settle(m, 'poker', wag, net, jsonb_build_object('p', to_jsonb(g.player), 'd', to_jsonb(g.dealer), 'play', play,
    'res', res, 'pr', fm.cas_p3_name(pk), 'dr', fm.cas_p3_name(dk), 'qual', qual));
  delete from fm.casino_poker where member_id = m;
  return jsonb_build_object('ok', true, 'hand', jsonb_build_object('player', to_jsonb(g.player), 'dealer', to_jsonb(g.dealer), 'ante', g.ante, 'pp', g.pp,
      'play', play, 'rank', fm.cas_p3_name(pk), 'dealerRank', fm.cas_p3_name(dk), 'qual', qual, 'res', res,
      'bonus', bonus, 'ppPay', ppay, 'payout', pay, 'wagered', wag, 'net', net, 'over', true))
    || jsonb_build_object('state', fm.cas_state(m, s->>'r' = 'owner'));
end $$;

revoke all on function fm.cas_p3_rank(int[]) from public, anon, authenticated;
revoke all on function fm.cas_p3_name(int) from public, anon, authenticated;
revoke all on function public.fm_casino_poker(text, text, numeric, numeric) from public;
grant execute on function public.fm_casino_poker(text, text, numeric, numeric) to anon, authenticated, service_role;
