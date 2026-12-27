-- 029: Family Office weekly sync, for the Monday scheduled task (asked 2026-12-27).
-- fm.fo_sync(holdings, cash) takes the Family Office account as Robinhood shows it
--   holdings: [{"sym": "VOO", "shares": 0.0149, "avg": 673.46, "price": 680.12}, ...]  (avg = average cost per share)
--   cash:     the account's cash in dollars
-- and then:
--   * updates fo/main: holdings (shares, cost, value, price), cash, cashNote, valuedAt, and adds newly bought shares to buys
--   * works out what still has to move in: earned (all closed weeks) - moved (holdings at cost + cash), in $25 lots
--   * sets the value per share: fund value / shares, where fund value = account value + money not moved yet, and the
--     shares are every weekly amount divided by the value per share of its moment; appends {at, nav} to navs
--   * plans this week's buys for the split in fo/main.targets (percent of the account): each fund gets what brings it up
--     to its share; the picks share stays in cash for Romil's own picks (less any picks already bought); buys are scaled
--     down to the cash that's free, rounded down to the cent, and anything under $1 is dropped
-- Returns cents unless the name ends in "Dollars".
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
  moved := round((tot_cost + p_cash) * 100);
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

-- the Family Office account's Robinhood number, read by the Monday task (change it here to switch accounts)
select fm.patch('fo/main', jsonb_build_object('accountNumber', '405405549'));
