-- 030: a pick that's inserted or restored already closed keeps the close time it comes with (e.g. a restored pick or a
-- copy loaded from a backup); only a pick that closes now gets now. Everything else as in 027.
create or replace function fm.bet_closed_trg() returns trigger
language plpgsql set search_path = '' as $$
declare isc boolean; was boolean := false; has boolean;
begin
  if new.deleted or coalesce(current_setting('fm.closed_edit', true), '') = 'on' then return new; end if;
  isc := coalesce(new.data->>'status', '') in ('won', 'lost', 'sold');
  has := jsonb_typeof(new.data->'closedAt') = 'number';
  if tg_op = 'UPDATE' then was := not old.deleted and coalesce(old.data->>'status', '') in ('won', 'lost', 'sold'); end if;
  if isc then
    if was then
      if old.data ? 'closedAt' then
        if (new.data->'closedAt') is distinct from (old.data->'closedAt') then new.data := jsonb_set(new.data, '{closedAt}', old.data->'closedAt'); end if;
      elsif new.data ? 'closedAt' then
        new.data := new.data - 'closedAt';
      end if;
    elsif has and (tg_op = 'INSERT' or old.deleted) then
      null;   -- inserted or restored already closed: keep its close time
    else
      new.data := jsonb_set(new.data, '{closedAt}', to_jsonb(fm.now_ms()));
    end if;
  elsif new.data ? 'closedAt' then
    new.data := new.data - 'closedAt';
  end if;
  return new;
end $$;
