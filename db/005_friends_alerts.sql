-- 005: friends' features on Sharpe Money (comments, "I copied this", watchlist) and phone alerts for new trades.
-- Same rule as the page: only the owner and the friends he ticks in Logins can read or write any of this.

-- ---------- comments under trades ----------
create or replace function public.fm_sharpe_comment(p_token text, p_trade text, p_text text) returns jsonb
language plpgsql volatile security definer set search_path = '' as $$
declare s jsonb; cur jsonb; bt jsonb; arr jsonb; t text; res fm.docs; recent int;
begin
  s := fm.sess(p_token);
  if s is null then return jsonb_build_object('error', 'session'); end if;
  if not coalesce((s->>'s')::boolean, false) then return jsonb_build_object('error', 'no_access'); end if;
  if p_trade is null or p_trade !~ '^(eq|op|cr)_[A-Za-z0-9-]{4,60}$' then return jsonb_build_object('error', 'bad_id'); end if;
  t := left(btrim(coalesce(p_text, '')), 500);
  if t = '' then return jsonb_build_object('error', 'empty'); end if;
  select data into cur from fm.docs where path = 'sharpe/comments' and not deleted for update;
  bt := coalesce(cur->'byTrade', '{}'::jsonb);
  select count(*) into recent from jsonb_each(bt) e, jsonb_array_elements(e.value) c
   where c->>'m' = s->>'m' and (c->>'at')::bigint > fm.now_ms() - 600000;
  if recent >= 20 then return jsonb_build_object('error', 'slow_down'); end if;
  arr := coalesce(bt->p_trade, '[]'::jsonb);
  if jsonb_array_length(arr) >= 100 then return jsonb_build_object('error', 'full'); end if;
  arr := arr || jsonb_build_array(jsonb_build_object('id', encode(extensions.gen_random_bytes(5), 'hex'), 'm', s->>'m', 'n', s->>'n', 't', t, 'at', fm.now_ms()));
  res := fm.write_doc('sharpe/comments', jsonb_build_object('byTrade', jsonb_set(bt, array[p_trade], arr, true)), s->>'u');
  return jsonb_build_object('ok', true, 'docs', jsonb_build_array(jsonb_build_object('p', res.path, 'd', res.data, 'v', res.version)));
end $$;

-- the writer or the owner can remove a comment
create or replace function public.fm_sharpe_comment_del(p_token text, p_trade text, p_cid text) returns jsonb
language plpgsql volatile security definer set search_path = '' as $$
declare s jsonb; cur jsonb; bt jsonb; arr jsonb; keep jsonb; res fm.docs;
begin
  s := fm.sess(p_token);
  if s is null then return jsonb_build_object('error', 'session'); end if;
  if not coalesce((s->>'s')::boolean, false) then return jsonb_build_object('error', 'no_access'); end if;
  select data into cur from fm.docs where path = 'sharpe/comments' and not deleted for update;
  bt := coalesce(cur->'byTrade', '{}'::jsonb);
  arr := coalesce(bt->p_trade, '[]'::jsonb);
  select coalesce(jsonb_agg(c), '[]'::jsonb) into keep from jsonb_array_elements(arr) c
   where not (c->>'id' = p_cid and (c->>'m' = s->>'m' or s->>'r' = 'owner'));
  if jsonb_array_length(keep) = jsonb_array_length(arr) then return jsonb_build_object('error', 'denied'); end if;
  bt := case when jsonb_array_length(keep) = 0 then bt - p_trade else jsonb_set(bt, array[p_trade], keep, true) end;
  res := fm.write_doc('sharpe/comments', jsonb_build_object('byTrade', bt), s->>'u');
  return jsonb_build_object('ok', true, 'docs', jsonb_build_array(jsonb_build_object('p', res.path, 'd', res.data, 'v', res.version)));
end $$;

-- ---------- "I copied this" ----------
create or replace function public.fm_sharpe_copy(p_token text, p_trade text, p_on boolean, p_price numeric default null, p_amount numeric default null)
returns jsonb
language plpgsql volatile security definer set search_path = '' as $$
declare s jsonb; it jsonb; cur jsonb; bm jsonb; mine jsonb; names jsonb; res fm.docs;
begin
  s := fm.sess(p_token);
  if s is null then return jsonb_build_object('error', 'session'); end if;
  if not coalesce((s->>'s')::boolean, false) then return jsonb_build_object('error', 'no_access'); end if;
  if p_trade is null or p_trade !~ '^(eq|op|cr)_[A-Za-z0-9-]{4,60}$' then return jsonb_build_object('error', 'bad_id'); end if;
  if p_price is not null and (p_price <= 0 or p_price > 10000000) then return jsonb_build_object('error', 'bad_price'); end if;
  if p_amount is not null and (p_amount <= 0 or p_amount > 100000000) then return jsonb_build_object('error', 'bad_amount'); end if;
  select x into it from fm.docs d, jsonb_array_elements(d.data->'items') x
   where d.path = 'sharpe/activity' and not d.deleted and x->>'id' = p_trade limit 1;
  if it is null then return jsonb_build_object('error', 'no_trade'); end if;
  select data into cur from fm.docs where path = 'sharpe/copies' and not deleted for update;
  bm := coalesce(cur->'byMember', '{}'::jsonb);
  names := coalesce(cur->'names', '{}'::jsonb) || jsonb_build_object(s->>'m', s->>'n');
  mine := coalesce(bm->(s->>'m'), '{}'::jsonb);
  if p_on then
    if not (mine ? p_trade) and (select count(*) from jsonb_object_keys(mine)) >= 300 then return jsonb_build_object('error', 'full'); end if;
    mine := jsonb_set(mine, array[p_trade], jsonb_strip_nulls(jsonb_build_object('at', fm.now_ms(), 'price', p_price, 'amount', p_amount,
                                                                                 'sym', it->>'sym', 'kind', it->>'kind')), true);
  else
    mine := mine - p_trade;
  end if;
  bm := case when mine = '{}'::jsonb then bm - (s->>'m') else jsonb_set(bm, array[s->>'m'], mine, true) end;
  res := fm.write_doc('sharpe/copies', jsonb_build_object('byMember', bm, 'names', names), s->>'u');
  return jsonb_build_object('ok', true, 'docs', jsonb_build_array(jsonb_build_object('p', res.path, 'd', res.data, 'v', res.version)));
end $$;

-- ---------- watchlist (owner edits; everyone with access sees it) ----------
create or replace function public.fm_sharpe_watch(p_token text, p_items jsonb) returns jsonb
language plpgsql volatile security definer set search_path = '' as $$
declare s jsonb; clean jsonb := '[]'::jsonb; x jsonb; sym text; tgt numeric; res fm.docs;
begin
  s := fm.sess(p_token);
  if s is null then return jsonb_build_object('error', 'session'); end if;
  if s->>'r' <> 'owner' then return jsonb_build_object('error', 'denied'); end if;
  if p_items is null or jsonb_typeof(p_items) <> 'array' or jsonb_array_length(p_items) > 40 then return jsonb_build_object('error', 'bad_items'); end if;
  for x in select * from jsonb_array_elements(p_items) loop
    sym := upper(btrim(coalesce(x->>'sym', '')));
    if sym !~ '^[A-Z][A-Z0-9.]{0,9}$' then return jsonb_build_object('error', 'bad_symbol', 'sym', sym); end if;
    begin
      tgt := nullif(x->>'target', '')::numeric;
    exception when others then return jsonb_build_object('error', 'bad_target', 'sym', sym);
    end;
    if tgt is not null and (tgt <= 0 or tgt > 10000000) then return jsonb_build_object('error', 'bad_target', 'sym', sym); end if;
    clean := clean || jsonb_build_array(jsonb_strip_nulls(jsonb_build_object('sym', sym, 'target', tgt,
                                                           'note', nullif(left(btrim(coalesce(x->>'note', '')), 200), ''), 'at', fm.now_ms())));
  end loop;
  res := fm.write_doc('sharpe/watch', jsonb_build_object('items', clean), s->>'u');
  return jsonb_build_object('ok', true, 'docs', jsonb_build_array(jsonb_build_object('p', res.path, 'd', res.data, 'v', res.version)));
end $$;

-- symbols the daily sync should also quote (watchlist + stocks friends copied)
create or replace function fm.sharpe_extra_symbols() returns text
language sql stable security definer set search_path = '' as $$
  select coalesce(string_agg(distinct q.s, ','), '') from (
    select x->>'sym' as s from fm.docs d, jsonb_array_elements(d.data->'items') x where d.path = 'sharpe/watch' and not d.deleted
    union
    select v->>'sym' from fm.docs d, jsonb_each(d.data->'byMember') bm, jsonb_each(bm.value) t(k, v)
     where d.path = 'sharpe/copies' and not d.deleted and v->>'kind' = 'stock'
  ) q where q.s ~ '^[A-Z][A-Z0-9.]{0,9}$';
$$;

-- ---------- phone alerts ----------
create table if not exists fm.push_subs (
  endpoint text primary key,
  member_id text not null,
  sub jsonb not null,
  created_at timestamptz not null default now()
);
alter table fm.push_subs enable row level security;
create table if not exists fm.settings (k text primary key, v text not null);
alter table fm.settings enable row level security;
insert into fm.settings (k, v) values ('push_secret', encode(extensions.gen_random_bytes(32), 'hex')) on conflict (k) do nothing;
insert into fm.settings (k, v) values ('push_url', 'https://qlswlduxyvayiiyqrqmf.supabase.co/functions/v1/sharpe-push') on conflict (k) do nothing;
insert into fm.settings (k, v) values ('push_subject', 'https://romilp1368-del.github.io/football-mafia/') on conflict (k) do nothing;

-- turn alerts on or off for this device
create or replace function public.fm_push_sub(p_token text, p_sub jsonb, p_on boolean default true) returns jsonb
language plpgsql volatile security definer set search_path = '' as $$
declare s jsonb; ep text;
begin
  s := fm.sess(p_token);
  if s is null then return jsonb_build_object('error', 'session'); end if;
  ep := p_sub->>'endpoint';
  if ep is null or ep !~ '^https://\S+$' or length(ep) not between 20 and 1000 then return jsonb_build_object('error', 'bad_sub'); end if;
  if not p_on then
    delete from fm.push_subs where endpoint = ep and member_id = s->>'m';
    return jsonb_build_object('ok', true, 'on', false);
  end if;
  if not coalesce((s->>'s')::boolean, false) then return jsonb_build_object('error', 'no_access'); end if;
  if coalesce(p_sub->'keys'->>'p256dh', '') = '' or coalesce(p_sub->'keys'->>'auth', '') = '' then return jsonb_build_object('error', 'bad_sub'); end if;
  insert into fm.push_subs (endpoint, member_id, sub) values (ep, s->>'m', jsonb_build_object('endpoint', ep, 'keys', p_sub->'keys'))
  on conflict (endpoint) do update set member_id = excluded.member_id, sub = excluded.sub, created_at = now();
  delete from fm.push_subs where member_id = s->>'m' and endpoint in (
    select endpoint from fm.push_subs where member_id = s->>'m' order by created_at desc offset 10);
  return jsonb_build_object('ok', true, 'on', true);
end $$;

-- the public half of the alert key, for the browser
create or replace function public.fm_push_public() returns text
language sql stable security definer set search_path = '' as $$
  select v from fm.settings where k = 'vapid_public';
$$;

-- for the alert function only (service role): keys, its shared secret and who should get alerts
create or replace function public.fm_push_config() returns jsonb
language sql stable security definer set search_path = '' as $$
  select jsonb_build_object(
    'secret', (select v from fm.settings where k = 'push_secret'),
    'public', (select v from fm.settings where k = 'vapid_public'),
    'private', (select v from fm.settings where k = 'vapid_private'),
    'subject', (select v from fm.settings where k = 'push_subject'),
    'subs', coalesce((select jsonb_agg(jsonb_build_object('endpoint', p.endpoint, 'sub', p.sub))
                        from fm.push_subs p join fm.logins l on l.member_id = p.member_id
                       where l.role = 'owner' or l.sharpe), '[]'::jsonb));
$$;
create or replace function public.fm_push_set_keys(p_public text, p_private text) returns boolean
language plpgsql volatile security definer set search_path = '' as $$
begin
  if exists (select 1 from fm.settings where k = 'vapid_public') then return false; end if;
  if p_public !~ '^[A-Za-z0-9_-]{80,100}$' or p_private !~ '^[A-Za-z0-9_-]{40,50}$' then return false; end if;
  insert into fm.settings (k, v) values ('vapid_public', p_public), ('vapid_private', p_private);
  return true;
end $$;
create or replace function public.fm_push_drop(p_endpoint text) returns void
language sql volatile security definer set search_path = '' as $$
  delete from fm.push_subs where endpoint = p_endpoint;
$$;

-- send an alert for trades from the last 3 days that the sync just added (never for old history being filled in)
create or replace function fm.notify_trades(p_new jsonb) returns void
language plpgsql security definer set search_path = '' as $$
declare url text; sec text; recent jsonb; n int; first jsonb; title text; body text;
begin
  select coalesce(jsonb_agg(x order by (x->>'at')::bigint desc), '[]'::jsonb) into recent
    from jsonb_array_elements(coalesce(p_new, '[]'::jsonb)) x where (x->>'at')::bigint > fm.now_ms() - 3 * 86400000;
  n := jsonb_array_length(recent);
  if n = 0 then return; end if;
  select v into url from fm.settings where k = 'push_url';
  select v into sec from fm.settings where k = 'push_secret';
  if url is null or sec is null or not exists (select 1 from fm.push_subs) then return; end if;
  first := recent->0;
  title := case when n = 1 then 'New trade on Sharpe Money' else n || ' new trades on Sharpe Money' end;
  body := coalesce(first->>'title', 'Open the app to see it') || case when n > 1 then ' (+' || (n - 1) || ' more)' else '' end;
  perform net.http_post(url := url, body := jsonb_build_object('title', title, 'body', body),
                        headers := jsonb_build_object('Content-Type', 'application/json', 'x-push-secret', sec),
                        timeout_milliseconds := 10000);
exception when others then
  null;  -- an alert problem must never break the daily sync
end $$;

-- the daily sync's merge, now also sending the alert
create or replace function fm.sharpe_activity_add(p_items jsonb) returns integer
language plpgsql security definer set search_path = '' as $$
declare cur jsonb; merged jsonb; added int; fresh jsonb;
begin
  select coalesce(data->'items', '[]'::jsonb) into cur from fm.docs where path = 'sharpe/activity' and not deleted for update;
  cur := coalesce(cur, '[]'::jsonb);
  select coalesce(jsonb_agg(n), '[]'::jsonb), count(*) into fresh, added from jsonb_array_elements(coalesce(p_items, '[]'::jsonb)) n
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
  perform fm.notify_trades(fresh);
  return added;
end $$;

revoke all on all functions in schema fm from public;
do $$
declare f text;
begin
  foreach f in array array[
    'public.fm_sharpe_comment(text, text, text)', 'public.fm_sharpe_comment_del(text, text, text)',
    'public.fm_sharpe_copy(text, text, boolean, numeric, numeric)', 'public.fm_sharpe_watch(text, jsonb)',
    'public.fm_push_sub(text, jsonb, boolean)', 'public.fm_push_public()'
  ] loop
    execute format('revoke all on function %s from public', f);
    execute format('grant execute on function %s to anon, authenticated, service_role', f);
  end loop;
  foreach f in array array['public.fm_push_config()', 'public.fm_push_set_keys(text, text)', 'public.fm_push_drop(text)'] loop
    execute format('revoke all on function %s from public, anon, authenticated', f);
    execute format('grant execute on function %s to service_role', f);
  end loop;
end $$;
