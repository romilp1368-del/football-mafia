-- Open picks from before the 50% rule (asked 2026-12-21): they are swept at 50% when they settle too.
-- The picks the one-time 25% catch-up covered are listed in pool/main.wealthCatchup = {at, ids}; every other closed pick
-- (not slush, not covered) is swept at 50%. Same rule in index.html (sweepsMap). Safe to run again; the list is only
-- written if it isn't there yet.

-- every Football Mafia sweep: one row per backer per closed pick that made them money
create or replace function fm.fm_sweep_rows() returns table(member text, bet text, amt bigint, at bigint, match text, pick text, profit bigint)
language plpgsql stable set search_path = '' as $$
declare b jsonb; par jsonb; bk record; k int; i int; nn bigint; c bigint; v bigint; st text; p bigint; t0 bigint := fm.wealth_start_ms(); sat bigint;
        ids text[];
begin
  -- picks the one-time 25% catch-up already covered (pool/main.wealthCatchup.ids); every other closed pick is swept at 50%.
  -- If that list is ever missing, fall back to the original rule (only picks bought from 3:46 AM Dec 21) so old wins
  -- can never be taken twice.
  select array(select jsonb_array_elements_text(d.data->'wealthCatchup'->'ids')) into ids
    from fm.docs d where d.path = 'pool/main' and not d.deleted and jsonb_typeof(d.data->'wealthCatchup'->'ids') = 'array';
  for b in select x.data from fm.docs x where x.coll = 'bets' and not x.deleted
             and coalesce(x.data->>'status', '') in ('won', 'lost', 'sold') and coalesce(x.data->>'fund', '') <> 'slush' loop
    if ids is not null and cardinality(ids) > 0 then
      if (b->>'id') = any(ids) then continue; end if;
    else
      if jsonb_typeof(b->'createdAt') <> 'number' or (b->>'createdAt')::numeric < t0 then continue; end if;
      if coalesce(b->>'parent', '') <> '' then
        par := null;
        select y.data into par from fm.docs y where y.path = 'bets/' || (b->>'parent') and not y.deleted;
        if par is null or jsonb_typeof(par->'createdAt') <> 'number' or (par->>'createdAt')::numeric < t0 then continue; end if;
      end if;
    end if;
    if coalesce(b->>'covered', '') not in ('', 'false', '0', 'null') then continue; end if;
    select * into bk from fm.pick_backers(b);
    if bk.bs is null then continue; end if;
    k := array_length(bk.bs, 1);
    st := b->>'status';
    nn := greatest(0, coalesce(trunc((b->>'contracts')::numeric), 0))::bigint;
    c := case when jsonb_typeof(b->'paidC') = 'number' then (b->>'paidC')::numeric else nn * coalesce(trunc((b->>'price')::numeric), 0) end;
    v := case when st = 'won' then nn * 100
              when st = 'sold' then case when jsonb_typeof(b->'gotC') = 'number' then (b->>'gotC')::numeric else nn * coalesce(trunc((b->>'exit')::numeric), 0) end
              else 0 end;
    sat := least(fm.now_ms(), coalesce(fm.ko_ms(b->>'kickoff'),
                 case when jsonb_typeof(b->'updatedAt') = 'number' then (b->>'updatedAt')::numeric::bigint end,
                 (b->>'createdAt')::numeric::bigint));
    for i in 1..k loop
      p := fm.split_w(v, bk.ws, i) - fm.split_w(c, bk.ws, i);
      if p > 1 then
        member := bk.bs[i]; bet := b->>'id'; amt := floor(p / 2.0); at := sat; match := b->>'match'; pick := b->>'pick'; profit := p;
        return next;
      end if;
    end loop;
  end loop;
end $$;
revoke all on function fm.fm_sweep_rows() from public, anon, authenticated;

-- the 47 picks the catch-up covered (closed and bought before 3:46 AM when it ran at 1797844395454)
do $m$
begin
  if exists (select 1 from fm.docs d where d.path = 'pool/main' and not d.deleted and jsonb_typeof(d.data->'wealthCatchup'->'ids') = 'array') then
    raise notice 'wealthCatchup already stored'; return;
  end if;
  perform fm.patch('pool/main', jsonb_build_object('wealthCatchup', jsonb_build_object('at', 1797844395454,
    'ids', (select jsonb_agg(x.data->>'id' order by x.data->>'id') from fm.docs x where x.coll = 'bets' and not x.deleted
              and x.data->>'status' in ('won', 'lost', 'sold') and coalesce(x.data->>'fund', '') <> 'slush'
              and not (jsonb_typeof(x.data->'createdAt') = 'number' and (x.data->>'createdAt')::numeric >= 1797842760000)))));
end $m$;
