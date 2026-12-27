-- 032: cash outs (asked 2026-12-27) and the Family Office's new name, Syndicate Fund.
--
-- Cash out: a player asks for part of their Football Mafia cash; Romil sends it himself (Venmo, Zelle, cash) and
-- marks it paid. Nobody can pay money in. Rules:
--   * Football Mafia cash only. Casino chips stay play money, and so does money moved over from the casino
--     (the net of a player's casino transfers, when it's positive, can't be cashed out).
--   * $50 stays on the board (the same floor as transfers to the casino).
--   * This week's Syndicate Fund half is set aside first, so Sunday's close can always take it.
--   * Whole dollars, one waiting request at a time.
-- The money leaves the player's balance the moment they ask: a deposit {kind:'payout', co:<id>, state:'requested'}
-- on their record in pool/main. Paid flips it to state 'paid'; cancelled or declined removes it, so the money is
-- back. A payout doesn't change profit (the board treats it like money taken back out). Each request is also a doc
-- cashouts/<id> {id, member, amount, at, state, doneAt, how} for the list on the board.

create or replace function fm.cashout_room(p_member text) returns jsonb
language plpgsql stable set search_path = '' as $$
declare cash bigint; wk date; cb bigint := 0; cc bigint := 0; ch bigint; fromc bigint := 0; waiting int := 0; mx bigint;
begin
  cash := fm.board_cash_c(p_member);
  -- the week that's still open: this one, or next one if this one was closed early
  wk := fm.fo_week_of(to_timestamp(fm.now_ms() / 1000.0));
  if exists (select 1 from fm.docs where path = 'foweeks/' || to_char(wk, 'YYYY-MM-DD') and not deleted) then wk := wk + 7; end if;
  select coalesce(sum(x.cut_b), 0), coalesce(sum(x.cut_c), 0) into cb, cc from fm.fo_week_rows(wk, p_member) x;
  -- the casino part comes off the board when there aren't enough chips on Sunday
  select round(w.chips * 100)::bigint into ch from fm.casino_wallets w where w.member_id = p_member;
  cb := cb + greatest(0, cc - greatest(coalesce(ch, 0), 0));
  -- money moved over from the casino stays play money
  select greatest(0, coalesce(round(sum((d->>'amount')::numeric) * 100), 0))::bigint into fromc
    from jsonb_array_elements(fm.members()) x,
         jsonb_array_elements(case when jsonb_typeof(x->'deposits') = 'array' then x->'deposits' else '[]'::jsonb end) d
   where x->>'id' = p_member and d->>'kind' = 'transfer';
  select count(*) into waiting from fm.docs
   where coll = 'cashouts' and not deleted and data->>'member' = p_member and data->>'state' = 'requested';
  mx := greatest(0, floor((cash - 5000 - cb - fromc) / 100.0))::bigint;
  return jsonb_build_object('cash', cash, 'floor', 5000, 'weekCut', cb, 'fromCasino', fromc, 'max', mx, 'waiting', waiting);
end $$;
revoke all on function fm.cashout_room(text) from public, anon, authenticated;

create or replace function public.fm_cashout_info(p_token text) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare s jsonb;
begin
  s := fm.sess(p_token);
  if s is null then return jsonb_build_object('error', 'session'); end if;
  if coalesce(s->>'m', '') = '' then return jsonb_build_object('error', 'not_member'); end if;
  return jsonb_build_object('ok', true) || fm.cashout_room(s->>'m');
end $$;
revoke all on function public.fm_cashout_info(text) from public;
grant execute on function public.fm_cashout_info(text) to anon, authenticated, service_role;

-- a player asks for p_amount whole dollars of their Football Mafia cash
create or replace function public.fm_cashout_request(p_token text, p_amount numeric) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare s jsonb; m text; a numeric := coalesce(p_amount, 0); pool jsonb; mems jsonb; i int; nm text; t bigint; id text; room jsonb;
begin
  s := fm.sess(p_token);
  if s is null then return jsonb_build_object('error', 'session'); end if;
  m := s->>'m';
  if coalesce(m, '') = '' then return jsonb_build_object('error', 'not_member'); end if;
  if a < 1 or a <> trunc(a) or a > 100000 then return jsonb_build_object('error', 'bad_amount'); end if;
  -- lock the pool so two requests (or a request and a transfer) can't both pass the check
  select d.data into pool from fm.docs d where d.path = 'pool/main' and not d.deleted for update;
  if pool is null then return jsonb_build_object('error', 'no_pool'); end if;
  room := fm.cashout_room(m);
  if (room->>'waiting')::int > 0 then return jsonb_build_object('error', 'waiting') || room; end if;
  if a > (room->>'max')::numeric then return jsonb_build_object('error', 'limit') || room; end if;
  mems := pool->'members';
  select o - 1, x->>'name' into i, nm from jsonb_array_elements(mems) with ordinality e(x, o) where x->>'id' = m;
  if i is null then return jsonb_build_object('error', 'not_member'); end if;
  t := fm.now_ms(); id := 'c' || t || m;
  mems := jsonb_set(mems, array[i::text, 'deposits'],
    coalesce(case when jsonb_typeof(mems->i->'deposits') = 'array' then mems->i->'deposits' end,
             case when jsonb_typeof(mems->i->'amount') = 'number' and (mems->i->>'amount')::numeric > 0
                  then jsonb_build_array(jsonb_build_object('amount', (mems->i->>'amount')::numeric, 'at', 0)) else '[]'::jsonb end)
    || jsonb_build_array(jsonb_build_object('at', t, 'kind', 'payout', 'amount', -a, 'note', 'Cash out', 'co', id, 'state', 'requested')));
  perform fm.write_doc('pool/main', jsonb_set(pool, '{members}', mems) || jsonb_build_object('updatedAt', t), s->>'u');
  perform fm.write_doc('cashouts/' || id, jsonb_build_object('id', id, 'member', m, 'amount', a, 'at', t, 'state', 'requested'), s->>'u');
  perform fm.bot(coalesce(nm, 'Someone') || ' asked to cash out $' || a::bigint || '.', 'cashout');
  return jsonb_build_object('ok', true, 'id', id) || fm.cashout_room(m);
end $$;
revoke all on function public.fm_cashout_request(text, numeric) from public;
grant execute on function public.fm_cashout_request(text, numeric) to anon, authenticated, service_role;

-- take a waiting request back: the player cancels their own, the owner declines anyone's. The money goes back.
create or replace function public.fm_cashout_cancel(p_token text, p_id text) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare s jsonb; own boolean; co jsonb; pool jsonb; mems jsonb; i int; t bigint; st text;
begin
  s := fm.sess(p_token);
  if s is null then return jsonb_build_object('error', 'session'); end if;
  own := s->>'r' = 'owner';
  select d.data into pool from fm.docs d where d.path = 'pool/main' and not d.deleted for update;
  select d.data into co from fm.docs d where d.path = 'cashouts/' || coalesce(p_id, '') and not d.deleted for update;
  if co is null then return jsonb_build_object('error', 'not_found'); end if;
  if co->>'state' <> 'requested' then return jsonb_build_object('error', 'done', 'state', co->>'state'); end if;
  if not own and co->>'member' is distinct from s->>'m' then return jsonb_build_object('error', 'denied'); end if;
  mems := pool->'members';
  select o - 1 into i from jsonb_array_elements(mems) with ordinality e(x, o) where x->>'id' = co->>'member';
  if i is not null and jsonb_typeof(mems->i->'deposits') = 'array' then
    mems := jsonb_set(mems, array[i::text, 'deposits'],
      coalesce((select jsonb_agg(d order by o) from jsonb_array_elements(mems->i->'deposits') with ordinality e(d, o)
                 where d->>'co' is distinct from p_id), '[]'::jsonb));
  end if;
  t := fm.now_ms();
  if mems is distinct from pool->'members' then
    perform fm.write_doc('pool/main', jsonb_set(pool, '{members}', mems) || jsonb_build_object('updatedAt', t), s->>'u');
  end if;
  st := case when own and co->>'member' is distinct from s->>'m' then 'declined' else 'cancelled' end;
  perform fm.write_doc('cashouts/' || p_id, co || jsonb_build_object('state', st, 'doneAt', t), s->>'u');
  return jsonb_build_object('ok', true, 'state', st);
end $$;
revoke all on function public.fm_cashout_cancel(text, text) from public;
grant execute on function public.fm_cashout_cancel(text, text) to anon, authenticated, service_role;

-- the owner sent the money: mark it paid (p_how: Venmo, Zelle, Cash or anything short)
create or replace function public.fm_cashout_paid(p_token text, p_id text, p_how text) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare s jsonb; co jsonb; pool jsonb; mems jsonb; i int; t bigint; how text; nm text;
begin
  s := fm.sess(p_token);
  if s is null then return jsonb_build_object('error', 'session'); end if;
  if s->>'r' <> 'owner' then return jsonb_build_object('error', 'owner_only'); end if;
  how := left(regexp_replace(coalesce(p_how, ''), '[^A-Za-z0-9 .&+-]', '', 'g'), 24);
  select d.data into pool from fm.docs d where d.path = 'pool/main' and not d.deleted for update;
  select d.data into co from fm.docs d where d.path = 'cashouts/' || coalesce(p_id, '') and not d.deleted for update;
  if co is null then return jsonb_build_object('error', 'not_found'); end if;
  if co->>'state' <> 'requested' then return jsonb_build_object('error', 'done', 'state', co->>'state'); end if;
  t := fm.now_ms();
  mems := pool->'members';
  select o - 1, x->>'name' into i, nm from jsonb_array_elements(mems) with ordinality e(x, o) where x->>'id' = co->>'member';
  if i is null or jsonb_typeof(mems->i->'deposits') <> 'array'
     or not exists (select 1 from jsonb_array_elements(mems->i->'deposits') d where d->>'co' = p_id) then
    return jsonb_build_object('error', 'no_deposit');
  end if;
  mems := jsonb_set(mems, array[i::text, 'deposits'],
    (select jsonb_agg(case when d->>'co' = p_id then d || jsonb_build_object('state', 'paid', 'paidAt', t, 'how', how) else d end order by o)
       from jsonb_array_elements(mems->i->'deposits') with ordinality e(d, o)));
  perform fm.write_doc('pool/main', jsonb_set(pool, '{members}', mems) || jsonb_build_object('updatedAt', t), s->>'u');
  perform fm.write_doc('cashouts/' || p_id, co || jsonb_build_object('state', 'paid', 'doneAt', t, 'how', how), s->>'u');
  perform fm.bot('Paid out $' || (co->>'amount')::numeric::bigint || ' to ' || coalesce(nm, 'a player') || case when how <> '' then ' (' || how || ')' else '' end || '.', 'payout');
  return jsonb_build_object('ok', true, 'state', 'paid');
end $$;
revoke all on function public.fm_cashout_paid(text, text, text) from public;
grant execute on function public.fm_cashout_paid(text, text, text) to anon, authenticated, service_role;

-- the weekly close, unchanged except for the new name in its notes
-- close one week: at its end (Sunday 11:59 PM), or, inside fm.fo_close_now, up to this moment
create or replace function fm.fo_close_week(p_ws date) returns jsonb
language plpgsql volatile security definer set search_path = '' as $$
declare bd record; t bigint; cutoff bigint; early boolean; wk text := to_char(p_ws, 'YYYY-MM-DD'); lab text; r record;
        pool jsonb; mems jsonb; i int; ch bigint; cc bigint; cb bigint; rows jsonb := '[]'::jsonb; tot bigint := 0;
begin
  if extract(isodow from p_ws) <> 1 then raise exception 'not a Monday: %', p_ws; end if;
  if p_ws < date '2026-12-21' then raise exception 'the Syndicate Fund started on Dec 21, 2026'; end if;
  select * into bd from fm.fo_week_bounds(p_ws);
  early := coalesce(current_setting('fm.close_early', true), '') = 'on' and fm.now_ms() < bd.wem;
  if not early and fm.now_ms() < bd.wem then raise exception 'week of % is not over yet', wk; end if;
  perform pg_advisory_xact_lock(hashtext('fm.fo_close_week'));
  if exists (select 1 from fm.docs where path = 'foweeks/' || wk and not deleted) then return null; end if;
  cutoff := case when early then fm.now_ms() else bd.wem end;
  t := case when early then cutoff else bd.wem - 60000 end;   -- Sunday 11:59 PM New York time, or now
  lab := 'Syndicate Fund · week of ' || trim(to_char(p_ws, 'Mon FMDD'));
  select d.data into pool from fm.docs d where d.path = 'pool/main' and not d.deleted for update;
  mems := pool->'members';
  for r in select * from fm.fo_week_rows(p_ws) loop
    cc := r.cut_c; cb := r.cut_b;
    if cc > 0 then
      select round(w.chips * 100)::bigint into ch from fm.casino_wallets w where w.member_id = r.member for update;
      ch := greatest(coalesce(ch, 0), 0);
      if ch < cc then cb := cb + (cc - ch); cc := ch; end if;   -- not enough chips: the rest comes off the board
    end if;
    if cc > 0 then
      update fm.casino_wallets set chips = chips - cc / 100.0, updated_at = now() where member_id = r.member;
      perform fm.write_doc('wsweeps/w' || replace(wk, '-', '') || r.member,
        jsonb_build_object('id', 'w' || replace(wk, '-', '') || r.member, 'member', r.member, 'src', 'casino',
                           'amount', round(cc / 100.0, 2), 'at', t, 'week', wk, 'note', lab), 'claude');
    end if;
    if cb > 0 then
      i := null;
      select o - 1 into i from jsonb_array_elements(mems) with ordinality e(x, o) where x->>'id' = r.member;
      if i is not null then
        mems := jsonb_set(mems, array[i::text, 'deposits'],
          coalesce(case when jsonb_typeof(mems->i->'deposits') = 'array' then mems->i->'deposits' end,
                   case when jsonb_typeof(mems->i->'amount') = 'number' and (mems->i->>'amount')::numeric > 0
                        then jsonb_build_array(jsonb_build_object('amount', (mems->i->>'amount')::numeric, 'at', 0)) else '[]'::jsonb end)
          || jsonb_build_array(jsonb_build_object('at', t, 'kind', 'wealth', 'amount', -round(cb / 100.0, 2), 'note', lab, 'week', wk)));
      end if;
    end if;
    rows := rows || jsonb_build_array(jsonb_build_object('m', r.member, 'b', r.gb, 'c', r.gc, 'gain', r.gain, 'cut', cc + cb, 'cutB', cb, 'cutC', cc));
    tot := tot + cc + cb;
  end loop;
  if mems is distinct from pool->'members' then
    perform fm.write_doc('pool/main', jsonb_set(pool, '{members}', mems) || jsonb_build_object('updatedAt', fm.now_ms()), 'claude');
  end if;
  perform fm.write_doc('foweeks/' || wk, jsonb_build_object('id', wk, 'week', wk, 'start', fm.fo_week_start(p_ws), 'end', cutoff,
                                                            'early', early, 'at', t, 'closedAt', fm.now_ms(), 'rows', rows, 'total', tot), 'claude');
  return jsonb_build_object('week', wk, 'total', tot, 'rows', rows, 'early', early);
end $$;

revoke all on function fm.fo_close_week(date) from public;
