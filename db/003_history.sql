-- Sharpe Money keeps the account's whole trade history (it used to keep only the latest 500 trades).
create or replace function fm.sharpe_activity_add(p_items jsonb) returns integer
language plpgsql security definer set search_path = '' as $$
declare cur jsonb; merged jsonb; added int;
begin
  select coalesce(data->'items', '[]'::jsonb) into cur from fm.docs where path = 'sharpe/activity' and not deleted for update;
  cur := coalesce(cur, '[]'::jsonb);
  select count(*) into added from jsonb_array_elements(coalesce(p_items, '[]'::jsonb)) n
   where not exists (select 1 from jsonb_array_elements(cur) o where o->>'id' = n->>'id');
  select coalesce(jsonb_agg(x order by (x->>'at')::bigint desc nulls last), '[]'::jsonb) into merged from (
    select x from (
      select distinct on (u.x->>'id') u.x
        from (select n as x, 1 as pri from jsonb_array_elements(coalesce(p_items, '[]'::jsonb)) n
              union all
              select o as x, 2 as pri from jsonb_array_elements(cur) o) u
       order by u.x->>'id', u.pri) d
    order by (x->>'at')::bigint desc nulls last
    limit 5000) k;
  perform fm.write_doc('sharpe/activity', jsonb_build_object('items', merged, 'updatedAt', fm.now_ms()), 'claude');
  return added;
end $$;
revoke all on function fm.sharpe_activity_add(jsonb) from public;
