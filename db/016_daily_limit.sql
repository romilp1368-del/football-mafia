-- Ranked casino: at most 10 rounds a day per player (applied 2026-12-21). Fun mode is not affected.
-- A round is one blackjack hand, roulette spin, baccarat deal or poker hand, solo or at a table.
-- The day runs midnight to midnight New York time. Finished rounds come from fm.casino_log; a hand
-- still in play (solo blackjack/poker, or chips down at a table) also counts, so it can't be dodged.
-- Each game gets one check where a new round starts; cas_state returns 'left' for the page.
-- Safe to run again (each part skips itself once applied); it stops with an error if a function has changed since this was written.

create or replace function fm.cas_left(p_member text) returns int
language sql stable set search_path = '' as $$
  select greatest(0, 10
    - (select count(*) from fm.casino_log l
        where l.member_id = p_member
          and (l.at at time zone 'America/New_York')::date = (now() at time zone 'America/New_York')::date)::int
    - (select count(*) from fm.casino_bj b where b.member_id = p_member)::int
    - (select count(*) from fm.casino_poker g where g.member_id = p_member)::int
    - (select count(*) from fm.casino_seats st join fm.casino_tables t on t.id = st.table_id
        where st.member_id = p_member and st.bet > 0 and t.phase in ('betting', 'playing'))::int)
$$;
revoke all on function fm.cas_left(text) from public, anon, authenticated;

do $mig$
declare d text; a text; lim constant text := $x$ if fm.cas_left(m) <= 0 then return jsonb_build_object('error', 'daily_limit', 'left', 0); end if;$x$;
  procedure_sig text;
begin
  if position('cas_left' in pg_get_functiondef('fm.cas_state(text,boolean)'::regprocedure)) > 0 then raise notice 'daily limit already applied'; return; end if;
  -- solo blackjack: check when a new hand is dealt
  d := pg_get_functiondef('public.fm_casino_bj(text,text,numeric)'::regprocedure);
  a := $x$if b.member_id is not null then return jsonb_build_object('error', 'in_hand', 'hand', fm.cas_bj_view(b, false)); end if;$x$;
  if position(a in d) = 0 then raise exception 'fm_casino_bj changed'; end if;
  execute replace(d, a, a || lim);

  -- roulette and baccarat: one call is one round
  foreach procedure_sig in array array['public.fm_casino_roulette(text,jsonb)', 'public.fm_casino_baccarat(text,numeric,numeric,numeric)'] loop
    d := pg_get_functiondef(procedure_sig::regprocedure);
    a := $x$if tot > w.chips then return jsonb_build_object('error', 'chips', 'chips', w.chips); end if;$x$;
    if position(a in d) = 0 then raise exception '% changed', procedure_sig; end if;
    execute replace(d, a, a || lim);
  end loop;

  -- solo poker: check on deal
  d := pg_get_functiondef('public.fm_casino_poker(text,text,numeric,numeric)'::regprocedure);
  a := $x$if g.member_id is not null then return jsonb_build_object('error', 'in_hand'); end if;$x$;
  if position(a in d) = 0 then raise exception 'fm_casino_poker changed'; end if;
  execute replace(d, a, a || lim);

  -- tables: the first chip a seat puts down in a round starts that round
  d := pg_get_functiondef('public.fm_table_act(text,text,text,numeric,text)'::regprocedure);
  a := $x$if t.game = 'poker' and p_action in ('bet', 'play', 'fold') then$x$;
  if position(a in d) = 0 then raise exception 'fm_table_act changed (poker)'; end if;
  d := replace(d, a, a || $x$ if p_action = 'bet' and st.member_id is not null and coalesce(st.bet, 0) = 0 and t.phase = 'betting' and fm.cas_left(m) <= 0 then return jsonb_build_object('error', 'daily_limit', 'left', 0); end if;$x$);
  a := $x$if t.phase <> 'betting' then return jsonb_build_object('error', 'not_betting'); end if;$x$;
  if position(a in d) = 0 then raise exception 'fm_table_act changed (bet)'; end if;
  d := replace(d, a, a || $x$ if coalesce(st.bet, 0) = 0 and fm.cas_left(m) <= 0 then return jsonb_build_object('error', 'daily_limit', 'left', 0); end if;$x$);
  execute d;

  -- page: rounds left today
  d := pg_get_functiondef('fm.cas_state(text,boolean)'::regprocedure);
  a := $x$'all', coalesce(me.all_net, 0), 'out',$x$;
  if position(a in d) = 0 then raise exception 'cas_state changed'; end if;
  execute replace(d, a, $x$'all', coalesce(me.all_net, 0), 'left', fm.cas_left(p_member), 'limit', 10, 'out',$x$);
end $mig$;

-- House edge, a little bigger (asked 2026-12-21): blackjack pays 6 to 5 (was 3 to 2) and the dealer
-- hits soft 17 (was stands on all 17s). Ranked solo and table blackjack; the Rules section says so. (Fun is undone below.)
do $mig$
declare d text; f text; a text; n int;
begin
  if position('* 2.2' in pg_get_functiondef('fm.cas_bj_finish(text)'::regprocedure)) > 0 then raise notice 'house edge already applied'; return; end if;
  foreach f in array array['fm.cas_bj_finish(text)', 'fm.tbl_bj_finish(text)', 'fm.px_bj_finish(text,jsonb)'] loop
    d := pg_get_functiondef(f::regprocedure);
    a := $x$(h->>'bet')::numeric * 2.5$x$;
    if position(a in d) = 0 then raise exception '% changed (payout)', f; end if;
    d := replace(d, a, $x$(h->>'bet')::numeric * 2.2$x$);
    n := length(d);
    d := replace(d, $x$exit when (d->>'t')::int >= 17;$x$,
                    $x$exit when (d->>'t')::int > 17 or ((d->>'t')::int = 17 and not (d->>'soft')::boolean);$x$);
    d := replace(d, $x$while (fm.cas_bj_total(t.dealer)->>'t')::int < 17 loop$x$,
                    $x$while (fm.cas_bj_total(t.dealer)->>'t')::int < 17 or ((fm.cas_bj_total(t.dealer)->>'t')::int = 17 and (fm.cas_bj_total(t.dealer)->>'soft')::boolean) loop$x$);
    d := replace(d, $x$while (fm.cas_bj_total(dl)->>'t')::int < 17 loop$x$,
                    $x$while (fm.cas_bj_total(dl)->>'t')::int < 17 or ((fm.cas_bj_total(dl)->>'t')::int = 17 and (fm.cas_bj_total(dl)->>'soft')::boolean) loop$x$);
    if length(d) = n then raise exception '% changed (dealer)', f; end if;
    execute d;
  end loop;
end $mig$;

-- Fun keeps standard blackjack (asked 2026-12-21): undo the change above for fm.px_bj_finish only.
do $mig$
declare d text;
begin
  d := pg_get_functiondef('fm.px_bj_finish(text,jsonb)'::regprocedure);
  if position('* 2.2' in d) = 0 then raise notice 'Fun already standard'; return; end if;
  d := replace(d, $x$(h->>'bet')::numeric * 2.2$x$, $x$(h->>'bet')::numeric * 2.5$x$);
  d := replace(d, $x$while (fm.cas_bj_total(dl)->>'t')::int < 17 or ((fm.cas_bj_total(dl)->>'t')::int = 17 and (fm.cas_bj_total(dl)->>'soft')::boolean) loop$x$,
                  $x$while (fm.cas_bj_total(dl)->>'t')::int < 17 loop$x$);
  execute d;
end $mig$;
