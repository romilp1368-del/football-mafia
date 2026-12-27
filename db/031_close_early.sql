-- 031: close a week early (asked 2026-12-27: close the week of Dec 21 right away instead of at 11:59 PM).
-- select fm.fo_close_now('2026-12-21') closes the week up to this moment. The week's record (foweeks/<Monday>) keeps
-- start and end in ms; when a week ended early, the next week starts at that moment instead of Monday 12:00 AM, so
-- nothing played in between is missed. Normal closes (pg_cron, fm.fo_close_due) work as before.

-- when a week starts: Monday 12:00 AM New York time, or earlier if the week before was closed early
create or replace function fm.fo_week_start(p_ws date) returns bigint
language sql stable set search_path = '' as $$
  select least(b.wsm, coalesce((select (d.data->>'end')::bigint from fm.docs d
                                 where d.path = 'foweeks/' || to_char(p_ws - 7, 'YYYY-MM-DD') and not d.deleted), b.wsm))
    from fm.fo_week_bounds(p_ws) b
$$;

create or replace function fm.fo_week_rows(p_ws date, p_member text default null)
returns table(member text, gb bigint, gc bigint, gain bigint, cut bigint, cut_b bigint, cut_c bigint)
language plpgsql stable set search_path = '' as $$
declare bd record; sm bigint; em bigint; st timestamptz; en timestamptz; r record; pb bigint; pc bigint;
begin
  select * into bd from fm.fo_week_bounds(p_ws);
  sm := fm.fo_week_start(p_ws);
  -- a closed week ends where its record says (earlier than Monday if it was closed early)
  em := coalesce((select (d.data->>'end')::bigint from fm.docs d where d.path = 'foweeks/' || to_char(p_ws, 'YYYY-MM-DD') and not d.deleted), bd.wem);
  st := to_timestamp(sm / 1000.0); en := to_timestamp(em / 1000.0);
  for r in
    with mem as (
      select x->>'id' as m, o from jsonb_array_elements(fm.members()) with ordinality e(x, o)
       where coalesce(x->>'id', '') <> '' and (p_member is null or x->>'id' = p_member)
    ), b as (
      select bp.member as m, sum(bp.profit)::bigint as p
        from fm.docs x, lateral fm.bet_profits(x.data) bp
       where x.coll = 'bets' and not x.deleted and x.data->>'status' in ('won', 'lost', 'sold')
         and coalesce(x.data->>'fund', '') <> 'slush' and coalesce(x.data->>'covered', '') in ('', 'false', '0', 'null')
         and fm.bet_closed_ms(x.data) >= sm and fm.bet_closed_ms(x.data) < em
       group by 1
    ), c as (
      select l.member_id as m, round(sum(l.net) * 100)::bigint as p
        from fm.casino_log l where l.at >= st and l.at < en group by 1
    )
    select mem.m, coalesce(b.p, 0) as gb, coalesce(c.p, 0) as gc
      from mem left join b on b.m = mem.m left join c on c.m = mem.m order by mem.o
  loop
    member := r.m; gb := r.gb; gc := r.gc; gain := r.gb + r.gc;
    cut := case when gain > 0 then floor(gain / 2.0)::bigint else 0 end;
    pb := greatest(r.gb, 0); pc := greatest(r.gc, 0);
    cut_c := case when cut > 0 and pb + pc > 0 then round(cut::numeric * pc / (pb + pc))::bigint else 0 end;
    cut_b := cut - cut_c;
    return next;
  end loop;
end $$;

-- close one week: at its end (Sunday 11:59 PM), or, inside fm.fo_close_now, up to this moment
create or replace function fm.fo_close_week(p_ws date) returns jsonb
language plpgsql volatile security definer set search_path = '' as $$
declare bd record; t bigint; cutoff bigint; early boolean; wk text := to_char(p_ws, 'YYYY-MM-DD'); lab text; r record;
        pool jsonb; mems jsonb; i int; ch bigint; cc bigint; cb bigint; rows jsonb := '[]'::jsonb; tot bigint := 0;
begin
  if extract(isodow from p_ws) <> 1 then raise exception 'not a Monday: %', p_ws; end if;
  if p_ws < date '2026-12-21' then raise exception 'the Family Office started on Dec 21, 2026'; end if;
  select * into bd from fm.fo_week_bounds(p_ws);
  early := coalesce(current_setting('fm.close_early', true), '') = 'on' and fm.now_ms() < bd.wem;
  if not early and fm.now_ms() < bd.wem then raise exception 'week of % is not over yet', wk; end if;
  perform pg_advisory_xact_lock(hashtext('fm.fo_close_week'));
  if exists (select 1 from fm.docs where path = 'foweeks/' || wk and not deleted) then return null; end if;
  cutoff := case when early then fm.now_ms() else bd.wem end;
  t := case when early then cutoff else bd.wem - 60000 end;   -- Sunday 11:59 PM New York time, or now
  lab := 'Family Office · week of ' || trim(to_char(p_ws, 'Mon FMDD'));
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

create or replace function fm.fo_close_now(p_ws date) returns jsonb
language plpgsql volatile security definer set search_path = '' as $$
begin
  perform set_config('fm.close_early', 'on', true);
  return fm.fo_close_week(p_ws);
end $$;
revoke all on function fm.fo_close_week(date) from public;
revoke all on function fm.fo_close_now(date) from public;
