-- Football Mafia floor measured on worth (asked 2026-12-26): the $50 floor counts free cash plus the current value of
-- open picks (the board's "worth"), not free cash alone. Picks closed under the free-cash version (Shrey's and Neel's
-- Aston Villa, Romil's Brighton) were re-closed afterwards so their cut follows this rule.

-- value of a player's open picks on the board, valued the way the board values them (current price if known, else the buy price)
create or replace function fm.board_open_c(p_member text) returns bigint
language plpgsql stable set search_path = '' as $$
declare b jsonb; bk record; idx int; nn bigint; v bigint; tot bigint := 0;
begin
  for b in select x.data from fm.docs x where x.coll = 'bets' and not x.deleted
             and x.data->>'status' = 'open' and coalesce(x.data->>'fund', '') <> 'slush' loop
    select * into bk from fm.pick_backers(b);
    if bk.bs is null then continue; end if;
    idx := array_position(bk.bs, p_member);
    if idx is null then continue; end if;
    if coalesce(b->>'covered', '') not in ('', 'false', '0', 'null') then continue; end if;
    nn := greatest(0, coalesce(trunc((b->>'contracts')::numeric), 0))::bigint;
    v := nn * case when jsonb_typeof(b->'now') = 'number' then (b->>'now')::numeric else coalesce(trunc((b->>'price')::numeric), 0) end;
    tot := tot + fm.split_w(v, bk.ws, idx);
  end loop;
  return tot;
end $$;
revoke all on function fm.board_open_c(text) from public, anon, authenticated;

create or replace function fm.bet_cut_trg() returns trigger
language plpgsql security definer set search_path = '' as $$
declare st text := coalesce(new.data->>'status', ''); ost text; need boolean := false; ids text[]; r record;
        cur bigint; room bigint; cut jsonb := '{}'::jsonb;
begin
  if new.coll <> 'bets' or new.deleted or pg_trigger_depth() > 1 then return null; end if;   -- ignore this trigger's own fix-ups
  ost := case when tg_op = 'UPDATE' then coalesce(old.data->>'status', '') end;
  if st in ('won', 'lost', 'sold') then
    if tg_op = 'UPDATE' and ost = st then
      -- same result as before: keep whatever cut was saved
      if old.data ? 'wealthCut' and (new.data->'wealthCut') is distinct from (old.data->'wealthCut') then
        update fm.docs set data = jsonb_set(data, '{wealthCut}', old.data->'wealthCut'), version = version + 1, seq = nextval('fm.seq'), updated_at = clock_timestamp()
         where path = new.path;
      end if;
      return null;
    end if;
    need := true;   -- just closed, result changed, or a closed pick was added
  elsif new.data ? 'wealthCut' then
    update fm.docs set data = data - 'wealthCut', version = version + 1, seq = nextval('fm.seq'), updated_at = clock_timestamp() where path = new.path;
    return null;
  end if;
  if not need then return null; end if;
  ids := fm.catchup_ids();
  if fm.sweep_eligible(new.data, ids) then
    for r in select * from fm.bet_profits(new.data) loop
      if r.profit <= 1 then continue; end if;
      -- what the board currently counts for this pick (a stale saved cut, or half the profit), added back so the
      -- player's cash is measured right after the payout and before this pick's cut
      cur := case when jsonb_typeof(new.data->'wealthCut') = 'object' then coalesce(trunc((new.data->'wealthCut'->>r.member)::numeric), 0)::bigint
                  else floor(r.profit / 2.0)::bigint end;
      room := greatest(0, fm.board_cash_c(r.member) + fm.board_open_c(r.member) + cur - 5000);   -- worth: free cash + open picks
      cut := cut || jsonb_build_object(r.member, floor(least(r.profit, room) / 2.0)::bigint);
    end loop;
  end if;
  update fm.docs set data = jsonb_set(data, '{wealthCut}', cut), version = version + 1, seq = nextval('fm.seq'), updated_at = clock_timestamp()
   where path = new.path;
  return null;
end $$;
revoke all on function fm.bet_cut_trg() from public, anon, authenticated;
