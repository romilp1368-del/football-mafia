-- Players move their own money between the Football Mafia board and ranked casino chips (added 2026-12-21).
-- Floors: the board keeps at least $50 of free cash (cash not in open picks), the casino keeps at least $25 of chips.
-- Transfers are neutral: they change balances, never P/L. On the board a transfer is a deposit with kind 'transfer'
-- (signed: negative to the casino, positive from it), which moves cash and the money-in base together, so P/L stays
-- the same. In the casino only chips change; all_net/week_net (P/L) and "taken out" are untouched.
-- Each transfer is also logged as a doc at xfers/<id> for statements. Safe to run again.

-- cent-exact share of x for the idx-th weight (largest remainder, ties to the earlier backer), as splitW() in index.html
create or replace function fm.split_w(x bigint, ws bigint[], idx int) returns bigint
language plpgsql immutable set search_path = '' as $$
declare k int := array_length(ws, 1); wsum bigint := 0; base bigint[] := array[]::bigint[]; rem bigint[] := array[]::bigint[];
        r bigint; ord int[]; i int;
begin
  for i in 1..k loop wsum := wsum + ws[i]; end loop;
  if wsum <= 0 then return 0; end if;
  for i in 1..k loop rem := rem || ((x * ws[i]) % wsum); base := base || (((x * ws[i]) - ((x * ws[i]) % wsum)) / wsum); end loop;
  r := x; for i in 1..k loop r := r - base[i]; end loop;
  select array_agg(j order by rem[j] desc, j) into ord from generate_series(1, k) j;
  for i in 1..r loop base[ord[i]] := base[ord[i]] + 1; end loop;
  return base[idx];
end $$;
revoke all on function fm.split_w(bigint, bigint[], int) from public, anon, authenticated;

-- a player's free cash on the board, in cents: money in minus what their picks cost plus what closed picks paid back.
-- Mirrors stats() in index.html (backersOf, weightsOf, splitW, cost, value); slush-fund picks and unbought picks don't count.
create or replace function fm.board_cash_c(p_member text) returns bigint
language plpgsql stable set search_path = '' as $$
declare
  m jsonb; d jsonb; inc numeric := 0; spent bigint := 0; back bigint := 0;
  b jsonb; bs text[]; ws bigint[]; i int; k int; idx int; st text; nn bigint; c bigint; v bigint;
  allpos boolean;
begin
  select x into m from jsonb_array_elements(fm.members()) x where x->>'id' = p_member;
  if m is null then return 0; end if;
  if jsonb_typeof(m->'deposits') = 'array' then
    for d in select * from jsonb_array_elements(m->'deposits') loop
      if jsonb_typeof(d->'amount') = 'number' then inc := inc + (d->>'amount')::numeric; end if;
    end loop;
  elsif jsonb_typeof(m->'amount') = 'number' and (m->>'amount')::numeric > 0 then
    inc := (m->>'amount')::numeric;
  end if;

  for b in select x.data from fm.docs x where x.coll = 'bets' and not x.deleted
             and coalesce(x.data->>'status', '') not in ('pending', 'vote') and coalesce(x.data->>'fund', '') <> 'slush' loop
    -- backers in the order they joined; old picks fall back to their single member
    select array_agg(mem order by first_at, mem) into bs from (
      select y.data->>'member' as mem, min(coalesce((y.data->>'at')::numeric, 0)) as first_at
        from fm.docs y where y.coll = 'backs' and not y.deleted and y.data->>'pick' = b->>'id' and coalesce(y.data->>'member', '') <> ''
       group by y.data->>'member') q;
    if bs is null then
      if coalesce(b->>'member', '') = '' then continue; end if;
      bs := array[b->>'member'];
    end if;
    idx := array_position(bs, p_member);
    if idx is null then continue; end if;
    k := array_length(bs, 1);
    -- weights: each backer's contract count when every backer has one, otherwise equal
    ws := array[]::bigint[]; allpos := true;
    for i in 1..k loop
      select round((y.data->>'n')::numeric) into nn from fm.docs y
       where y.coll = 'backs' and not y.deleted and y.data->>'pick' = b->>'id' and y.data->>'member' = bs[i]
         and (y.data->>'n') ~ '^[0-9]+(\.[0-9]+)?$' limit 1;
      if nn is null or nn <= 0 then allpos := false; nn := 0; end if;
      ws := ws || nn;
    end loop;
    if not allpos then ws := array_fill(1::bigint, array[k]); end if;
    st := b->>'status';
    nn := greatest(0, coalesce(trunc((b->>'contracts')::numeric), 0))::bigint;
    -- cost and value in cents
    if coalesce(b->>'covered', '') not in ('', 'false', '0', 'null') then c := 0; v := 0;
    else
      c := case when jsonb_typeof(b->'paidC') = 'number' then (b->>'paidC')::numeric
                else nn * coalesce(trunc((b->>'price')::numeric), 0) end;
      v := case when st = 'lost' then 0
                when st = 'won' then nn * 100
                when st = 'sold' then case when jsonb_typeof(b->'gotC') = 'number' then (b->>'gotC')::numeric else nn * coalesce(trunc((b->>'exit')::numeric), 0) end
                else nn * case when jsonb_typeof(b->'now') = 'number' then (b->>'now')::numeric else coalesce(trunc((b->>'price')::numeric), 0) end end;
    end if;
    spent := spent + fm.split_w(c, ws, idx);
    if st <> 'open' then back := back + fm.split_w(v, ws, idx); end if;
  end loop;
  return round(inc * 100)::bigint - spent + back;
end $$;
revoke all on function fm.board_cash_c(text) from public, anon, authenticated;

-- how much each way: whole dollars above the floors
create or replace function fm.xfer_room(p_member text) returns jsonb
language plpgsql stable set search_path = '' as $$
declare cash bigint; chips numeric;
begin
  cash := fm.board_cash_c(p_member);
  select w.chips into chips from fm.casino_wallets w where w.member_id = p_member;
  chips := coalesce(chips, 25);
  return jsonb_build_object('boardFree', round(cash / 100.0, 2), 'chips', chips,
    'toCasino', greatest(0, floor((cash - 5000) / 100.0)), 'toBoard', greatest(0, floor(chips - 25)),
    'boardFloor', 50, 'casinoFloor', 25);
end $$;
revoke all on function fm.xfer_room(text) from public, anon, authenticated;

create or replace function public.fm_transfer_info(p_token text) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare s jsonb;
begin
  s := fm.sess(p_token);
  if s is null then return jsonb_build_object('error', 'session'); end if;
  perform fm.cas_wallet(s->>'m');
  return jsonb_build_object('ok', true) || fm.xfer_room(s->>'m');
end $$;
revoke all on function public.fm_transfer_info(text) from public;
grant execute on function public.fm_transfer_info(text) to anon, authenticated, service_role;

-- p_dir: 'to_casino' (board cash → chips) or 'to_board' (chips → board cash); p_amount in whole dollars
create or replace function public.fm_transfer(p_token text, p_dir text, p_amount numeric) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare s jsonb; m text; a numeric := coalesce(p_amount, 0); pool jsonb; room jsonb; mems jsonb; i int; t bigint; w fm.casino_wallets;
begin
  s := fm.sess(p_token);
  if s is null then return jsonb_build_object('error', 'session'); end if;
  m := s->>'m';
  if p_dir not in ('to_casino', 'to_board') then return jsonb_build_object('error', 'bad_dir'); end if;
  if a < 1 or a <> trunc(a) or a > 100000 then return jsonb_build_object('error', 'bad_amount'); end if;
  -- lock the pool and the wallet so two transfers can't both pass the floor check
  select d.data into pool from fm.docs d where d.path = 'pool/main' and not d.deleted for update;
  if pool is null then return jsonb_build_object('error', 'no_pool'); end if;
  w := fm.cas_wallet(m);
  select * into w from fm.casino_wallets where member_id = m for update;
  room := fm.xfer_room(m);
  if p_dir = 'to_casino' and a > (room->>'toCasino')::numeric then return jsonb_build_object('error', 'limit') || room; end if;
  if p_dir = 'to_board' and a > (room->>'toBoard')::numeric then return jsonb_build_object('error', 'limit') || room; end if;

  mems := pool->'members';
  select o - 1 into i from jsonb_array_elements(mems) with ordinality e(x, o) where x->>'id' = m;
  if i is null then return jsonb_build_object('error', 'not_member'); end if;
  t := fm.now_ms();
  mems := jsonb_set(mems, array[i::text, 'deposits'],
    coalesce(case when jsonb_typeof(mems->i->'deposits') = 'array' then mems->i->'deposits' end,
             case when jsonb_typeof(mems->i->'amount') = 'number' and (mems->i->>'amount')::numeric > 0
                  then jsonb_build_array(jsonb_build_object('amount', (mems->i->>'amount')::numeric, 'at', 0)) else '[]'::jsonb end)
    || jsonb_build_array(jsonb_build_object('at', t, 'kind', 'transfer', 'amount', case when p_dir = 'to_casino' then -a else a end,
                                            'note', case when p_dir = 'to_casino' then 'To casino' else 'From casino' end)));
  perform fm.write_doc('pool/main', jsonb_set(pool, '{members}', mems) || jsonb_build_object('updatedAt', t), s->>'u');
  update fm.casino_wallets set chips = chips + case when p_dir = 'to_casino' then a else -a end, updated_at = now() where member_id = m;
  perform fm.write_doc('xfers/x' || t || m, jsonb_build_object('id', 'x' || t || m, 'member', m, 'dir', p_dir, 'amount', a, 'at', t), s->>'u');
  return jsonb_build_object('ok', true, 'moved', a, 'dir', p_dir) || fm.xfer_room(m);
end $$;
revoke all on function public.fm_transfer(text, text, numeric) from public;
grant execute on function public.fm_transfer(text, text, numeric) to anon, authenticated, service_role;
