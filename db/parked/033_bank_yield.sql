-- PARKED, NOT APPLIED (Dec 27, 2026): Romil decided the interest is too small to bother with for now. Apply it (and
-- update the Monday task to call fm.fo_bank, fm.fo_moved and fm.house_interest) if the Bank plan comes back.
-- 033: the games' spare cash earns interest (asked 2026-12-27).
-- Predict keeps about $200 for buying picks. The rest of the games' money (everyone's Football Mafia cash, the slush
-- fund, casino chips and the house) waits in a regular Robinhood account called Bank, which earns the Gold cash rate.
-- Everything in Bank is games money, so its interest goes to the casino house.
--   fo/main.bank     = {account, cash, at, apy, keep}   (keep = dollars Predict holds for buying picks)
--   fo/main.interest = [{at, amount, ref, note}]       (each payment Robinhood made into Bank)
--   fo/main.moves    = [{at, amount, note}]            (money that arrived in the fund's account from the games)
-- Also: the fund now counts what came in from the games by those recorded moves instead of cost + cash, so the
-- fund's own dividends and interest raise its value instead of lowering what the games still owe it.

-- money that arrived in the fund's account from the games (negative: sent back). The Monday task records it once
-- the cash shows up in the account.
create or replace function fm.fo_moved(p_amount numeric, p_note text default null) returns jsonb
language plpgsql volatile security definer set search_path = '' as $$
declare fo jsonb; t bigint := fm.now_ms(); mv jsonb;
begin
  if p_amount is null or p_amount = 0 or abs(p_amount) > 100000 then raise exception 'bad amount'; end if;
  select d.data into fo from fm.docs d where d.path = 'fo/main' and not d.deleted for update;
  mv := coalesce(fo->'moves', '[]'::jsonb) || jsonb_build_array(jsonb_build_object('at', t, 'amount', round(p_amount, 2),
          'note', coalesce(nullif(p_note, ''), case when p_amount > 0 then 'Moved in from Bank' else 'Sent back' end)));
  perform fm.write_doc('fo/main', fo || jsonb_build_object('moves', mv, 'updatedAt', t), 'claude');
  return jsonb_build_object('ok', true, 'moved', (select round(sum((m->>'amount')::numeric) * 100) from jsonb_array_elements(mv) m));
end $$;
revoke all on function fm.fo_moved(numeric, text) from public, anon, authenticated;

-- the games' money, in cents: board cash + slush fund + casino chips + house (open picks not counted)
create or replace function fm.games_money_c() returns bigint
language sql stable set search_path = '' as $$
  select coalesce((select sum(fm.board_cash_c(x->>'id')) from jsonb_array_elements(fm.members()) x), 0)::bigint
       + coalesce((select round(sum((e->>'amount')::numeric) * 100) from fm.docs d,
                     jsonb_array_elements(case when jsonb_typeof(d.data->'slush') = 'array' then d.data->'slush' else '[]'::jsonb end) e
                    where d.path = 'pool/main' and not d.deleted), 0)::bigint
       + coalesce((select round(sum(w.chips) * 100) from fm.casino_wallets w), 0)::bigint
       + coalesce((select round((h.chips + h.reserved) * 100) from fm.casino_house h where h.id = 1), 0)::bigint
$$;
revoke all on function fm.games_money_c() from public, anon, authenticated;

-- what the fund is still owed by the games: closed weeks minus what has arrived
create or replace function fm.fo_owed_c() returns bigint
language sql stable set search_path = '' as $$
  select coalesce((select sum((d.data->>'total')::bigint) from fm.docs d where d.coll = 'foweeks' and not d.deleted), 0)::bigint
       - coalesce((select round(sum((m->>'amount')::numeric) * 100) from fm.docs d, jsonb_array_elements(coalesce(d.data->'moves', '[]'::jsonb)) m
                    where d.path = 'fo/main' and not d.deleted), 0)::bigint
$$;
revoke all on function fm.fo_owed_c() from public, anon, authenticated;

-- the Monday task reports Bank's cash (p_account the first time). Returns what Bank should hold (the games' money
-- above what Predict keeps, plus what the fund is still owed) and the move that gets it there: positive = Predict to
-- Bank (through Sharpe Money), negative = Bank to Predict; nothing under $50.
create or replace function fm.fo_bank(p_cash numeric, p_account text default null) returns jsonb
language plpgsql volatile security definer set search_path = '' as $$
declare fo jsonb; b jsonb; t bigint := fm.now_ms(); g bigint; keep bigint; owed bigint; should bigint; cash bigint; diff bigint; mv bigint := 0;
begin
  if p_cash is null or p_cash < 0 then raise exception 'cash missing'; end if;
  select d.data into fo from fm.docs d where d.path = 'fo/main' and not d.deleted for update;
  b := coalesce(fo->'bank', '{}'::jsonb);
  if p_account is not null then b := b || jsonb_build_object('account', p_account); end if;
  if not (b ? 'apy') then b := b || jsonb_build_object('apy', 3.35); end if;
  if not (b ? 'keep') then b := b || jsonb_build_object('keep', 200); end if;
  if not (b ? 'since') then b := b || jsonb_build_object('since', t); end if;
  cash := round(p_cash * 100);
  g := fm.games_money_c(); keep := round((b->>'keep')::numeric * 100); owed := greatest(fm.fo_owed_c(), 0);
  should := greatest(0, g - keep) + owed;
  diff := should - cash;
  if abs(diff) >= 5000 then mv := (sign(diff) * floor(abs(diff) / 100.0))::bigint; end if;
  b := b || jsonb_build_object('cash', round(p_cash, 2), 'at', t, 'should', round(should / 100.0, 2));
  perform fm.write_doc('fo/main', fo || jsonb_build_object('bank', b, 'updatedAt', t), 'claude');
  return jsonb_build_object('games', g, 'keep', keep, 'owed', owed, 'should', should, 'cash', cash, 'diff', diff, 'moveDollars', mv);
end $$;
revoke all on function fm.fo_bank(numeric, text) from public, anon, authenticated;

-- Robinhood paid interest into Bank: it goes into the casino house. p_ref (the payment's date, e.g. '2027-01-31')
-- keeps the same payment from being added twice.
create or replace function fm.house_interest(p_amount numeric, p_ref text, p_at bigint default null) returns jsonb
language plpgsql volatile security definer set search_path = '' as $$
declare fo jsonb; t bigint := coalesce(p_at, fm.now_ms()); lst jsonb;
begin
  if p_amount is null or p_amount <= 0 or p_amount > 10000 then raise exception 'bad amount'; end if;
  if coalesce(p_ref, '') = '' then raise exception 'ref missing'; end if;
  select d.data into fo from fm.docs d where d.path = 'fo/main' and not d.deleted for update;
  lst := coalesce(fo->'interest', '[]'::jsonb);
  if exists (select 1 from jsonb_array_elements(lst) x where x->>'ref' = p_ref) then
    return jsonb_build_object('ok', true, 'skipped', true);
  end if;
  update fm.casino_house set chips = chips + round(p_amount, 2) where id = 1;
  lst := lst || jsonb_build_array(jsonb_build_object('at', t, 'amount', round(p_amount, 2), 'ref', p_ref, 'note', 'To the casino house'));
  perform fm.write_doc('fo/main', fo || jsonb_build_object('interest', lst, 'updatedAt', fm.now_ms()), 'claude');
  return jsonb_build_object('ok', true, 'house', (select round((h.chips + h.reserved), 2) from fm.casino_house h where h.id = 1));
end $$;
revoke all on function fm.house_interest(numeric, text, bigint) from public, anon, authenticated;

-- the fund sync, unchanged except that what arrived from the games is the recorded moves
create or replace function fm.fo_sync(p_holdings jsonb, p_cash numeric) returns jsonb
language plpgsql volatile security definer set search_path = '' as $$
declare fo jsonb; t bigint := fm.now_ms(); h jsonb; old jsonb; nh jsonb := '[]'::jsonb; buys jsonb; sym text;
        sh numeric; av numeric; px numeric; cost numeric; val numeric; ocost numeric; osh numeric;
        tot_cost numeric := 0; tot_val numeric := 0; earned bigint; moved bigint; owed bigint; lots bigint;
        navs jsonb; nav numeric; s numeric := 0; v numeric; e record; tg jsonb; picks_val numeric := 0; total numeric;
        reserve numeric; avail numeric; want jsonb := '{}'::jsonb; wsum numeric := 0; plan jsonb := '{}'::jsonb;
        k text; amt numeric; cur numeric;
begin
  if p_cash is null or p_cash < 0 then raise exception 'cash missing'; end if;
  select d.data into fo from fm.docs d where d.path = 'fo/main' and not d.deleted for update;
  if fo is null then raise exception 'fo/main missing'; end if;
  buys := coalesce(fo->'buys', '[]'::jsonb);
  for h in select * from jsonb_array_elements(coalesce(p_holdings, '[]'::jsonb)) loop
    sym := upper(h->>'sym'); sh := (h->>'shares')::numeric; av := (h->>'avg')::numeric; px := (h->>'price')::numeric;
    if sym is null or sh is null or sh <= 0 then continue; end if;
    if av is null or px is null then raise exception 'avg or price missing for %', sym; end if;
    cost := round(sh * av, 2); val := round(sh * px, 2);
    old := null;
    select x into old from jsonb_array_elements(coalesce(fo->'holdings', '[]'::jsonb)) x where upper(x->>'sym') = sym limit 1;
    ocost := coalesce((old->>'cost')::numeric, 0); osh := coalesce((old->>'shares')::numeric, 0);
    if cost - ocost >= 0.01 and sh > osh then
      buys := buys || jsonb_build_array(jsonb_build_object('at', t, 'sym', sym, 'dollars', round(cost - ocost, 2),
                'shares', round(sh - osh, 6), 'price', round((cost - ocost) / (sh - osh), 4)));
    end if;
    nh := nh || jsonb_build_array(jsonb_build_object('sym', sym, 'shares', sh, 'cost', cost, 'value', val, 'price', px));
    tot_cost := tot_cost + cost; tot_val := tot_val + val;
  end loop;

  earned := coalesce((select sum((d.data->>'total')::bigint) from fm.docs d where d.coll = 'foweeks' and not d.deleted), 0);
  -- what arrived from the games: the recorded moves (older records: holdings at cost + cash)
  moved := coalesce((select round(sum((m->>'amount')::numeric) * 100) from jsonb_array_elements(coalesce(fo->'moves', '[]'::jsonb)) m),
                    round((tot_cost + p_cash) * 100));
  owed := earned - moved;
  lots := case when owed >= 2500 then (owed / 2500) * 2500 else 0 end;

  -- value per share
  navs := coalesce(fo->'navs', '[]'::jsonb);
  for e in
    select (d->>'at')::bigint as at, -(d->>'amount')::numeric as amt
      from jsonb_array_elements(fm.members()) x,
           jsonb_array_elements(case when jsonb_typeof(x->'deposits') = 'array' then x->'deposits' else '[]'::jsonb end) d
     where d->>'kind' = 'wealth'
    union all
    select (w.data->>'at')::bigint, (w.data->>'amount')::numeric from fm.docs w where w.coll = 'wsweeps' and not w.deleted
  loop
    s := s + e.amt / coalesce((select (n->>'nav')::numeric from jsonb_array_elements(navs) n
                                where (n->>'at')::bigint <= e.at order by (n->>'at')::bigint desc limit 1), 1);
  end loop;
  v := tot_val + p_cash + owed / 100.0;
  nav := case when s > 0 and v > 0 then round(v / s, 4) else coalesce((fo->>'nav')::numeric, 1) end;
  navs := navs || jsonb_build_array(jsonb_build_object('at', t, 'nav', nav));

  -- this week's buys for the split
  tg := coalesce(fo->'targets', '{"SGOV": 20, "VOO": 30, "SCHD": 20, "picks": 30}'::jsonb);
  for h in select * from jsonb_array_elements(nh) loop
    if not (tg ? (h->>'sym')) then picks_val := picks_val + (h->>'value')::numeric; end if;
  end loop;
  total := tot_val + p_cash;
  reserve := greatest(0, coalesce((tg->>'picks')::numeric, 0) / 100 * total - picks_val);
  for k in select key from jsonb_each(tg) where key <> 'picks' loop
    cur := coalesce((select (x->>'value')::numeric from jsonb_array_elements(nh) x where x->>'sym' = k limit 1), 0);
    amt := greatest(0, (tg->>k)::numeric / 100 * total - cur);
    want := want || jsonb_build_object(k, amt); wsum := wsum + amt;
  end loop;
  avail := greatest(0, p_cash - reserve);
  for k in select key from jsonb_each(want) loop
    amt := floor((want->>k)::numeric * (case when wsum > avail and wsum > 0 then avail / wsum else 1 end) * 100) / 100;
    if amt >= 1 then plan := plan || jsonb_build_object(k, amt); end if;
  end loop;

  perform fm.write_doc('fo/main', fo || jsonb_build_object('holdings', nh, 'cash', p_cash, 'buys', buys, 'nav', nav, 'navs', navs,
      'cashNote', case when reserve >= 0.01 then 'includes ' || to_char(round(reserve, 2), 'FM$999,990.00') || ' kept for individual picks' else '' end,
      'valuedAt', t, 'updatedAt', t), 'claude');
  return jsonb_build_object('account', fo->>'account', 'accountNumber', fo->>'accountNumber',
    'earned', earned, 'moved', moved, 'owed', owed, 'moveDollars', lots / 100.0,
    'total', round(total * 100), 'cash', round(p_cash * 100), 'reserve', round(reserve * 100), 'nav', nav, 'buyDollars', plan);
end $$;
revoke all on function fm.fo_sync(jsonb, numeric) from public;
