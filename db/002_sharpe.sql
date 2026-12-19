-- Sharpe Money: the owner's trading account, shared only with the players the owner picks.
-- Its documents live in fm.docs under sharpe/... but the normal sync (fm_pull) never returns them;
-- only fm_sharpe does, and only for the owner and players whose logins have sharpe = true.

alter table fm.logins add column if not exists sharpe boolean not null default false;

-- the caller's session, now also saying whether they can see Sharpe Money ("s")
create or replace function fm.sess(p_token text) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare h text; r record;
begin
  if p_token is null or p_token !~ '^[0-9a-f]{48}$' then return null; end if;
  h := encode(extensions.digest(p_token, 'sha256'), 'hex');
  select s.member_id as m, l.uid as u, l.role as r, l.sharpe as sh, s.last_seen as seen
    into r
    from fm.sessions s join fm.logins l on l.member_id = s.member_id
   where s.token_hash = h;
  if not found then return null; end if;
  if r.seen < now() - interval '180 days' then
    delete from fm.sessions where token_hash = h;
    return null;
  end if;
  if r.seen < now() - interval '5 minutes' then
    update fm.sessions set last_seen = now() where token_hash = h;
  end if;
  return jsonb_build_object('m', r.m, 'u', r.u, 'r', r.r, 's', (r.r = 'owner' or coalesce(r.sh, false)),
    'n', coalesce((select x->>'name' from jsonb_array_elements(fm.members()) x where x->>'id' = r.m limit 1), 'Player'));
end $$;

create or replace function public.fm_login(p_member text, p_pin text, p_new boolean default false, p_device text default null)
returns jsonb
language plpgsql volatile security definer set search_path = '' as $$
declare mem jsonb; l fm.logins; tok text;
begin
  if p_pin is null or p_pin !~ '^[0-9]{4}$' then return jsonb_build_object('error', 'bad_pin'); end if;
  select x into mem from jsonb_array_elements(fm.members()) x where x->>'id' = p_member limit 1;
  if mem is null then return jsonb_build_object('error', 'no_member'); end if;
  insert into fm.logins (member_id, uid) values (p_member, 'u_fm_' || p_member) on conflict (member_id) do nothing;
  select * into l from fm.logins where member_id = p_member for update;
  if l.locked_until is not null and l.locked_until > now() then
    return jsonb_build_object('error', 'locked', 'minutes', greatest(1, ceil(extract(epoch from (l.locked_until - now())) / 60)::int));
  end if;
  if p_new then
    if l.pin_hash is not null then return jsonb_build_object('error', 'pin_exists'); end if;
    update fm.logins set pin_hash = extensions.crypt(p_pin, extensions.gen_salt('bf', 8)),
                         pin_set_at = now(), fails = 0, locked_until = null
     where member_id = p_member;
  else
    if l.pin_hash is null then return jsonb_build_object('error', 'no_pin'); end if;
    if extensions.crypt(p_pin, l.pin_hash) <> l.pin_hash then
      if l.fails + 1 >= 5 then
        update fm.logins set fails = 0, locked_until = now() + interval '15 minutes' where member_id = p_member;
        return jsonb_build_object('error', 'locked', 'minutes', 15);
      end if;
      update fm.logins set fails = l.fails + 1 where member_id = p_member;
      return jsonb_build_object('error', 'wrong_pin', 'left', 5 - (l.fails + 1));
    end if;
    update fm.logins set fails = 0, locked_until = null where member_id = p_member;
  end if;
  tok := encode(extensions.gen_random_bytes(24), 'hex');
  insert into fm.sessions (token_hash, member_id, device)
  values (encode(extensions.digest(tok, 'sha256'), 'hex'), p_member, left(p_device, 160));
  perform fm.ensure_chat(p_member);
  return jsonb_build_object('token', tok, 'uid', l.uid, 'member', p_member, 'role', l.role,
                            'sharpe', (l.role = 'owner' or l.sharpe),
                            'name', coalesce(mem->>'name', 'Player'));
end $$;

-- the pool's sync never includes Sharpe Money
create or replace function public.fm_pull(p_token text, p_since bigint default 0) returns jsonb
language plpgsql volatile security definer set search_path = '' as $$
declare s jsonb; mx bigint; docs jsonb;
begin
  s := fm.sess(p_token);
  if s is null then return jsonb_build_object('error', 'session'); end if;
  select coalesce(max(seq), 0) into mx from fm.docs;
  if coalesce(p_since, 0) <= 0 or p_since > mx then
    select coalesce(jsonb_agg(jsonb_build_object('p', path, 'd', data, 'v', version) order by seq), '[]'::jsonb)
      into docs from fm.docs where not deleted and coll <> 'sharpe';
    return jsonb_build_object('seq', mx, 'full', true, 'docs', docs, 'me', s);
  end if;
  select coalesce(jsonb_agg(jsonb_build_object('p', path, 'd', data, 'v', version, 'x', deleted) order by seq), '[]'::jsonb)
    into docs from fm.docs
   where coll <> 'sharpe' and (seq > p_since or updated_at > clock_timestamp() - interval '15 seconds');
  return jsonb_build_object('seq', mx, 'docs', docs, 'me', s);
end $$;

-- Sharpe Money's documents, for the people allowed to see them
create or replace function public.fm_sharpe(p_token text, p_since bigint default 0) returns jsonb
language plpgsql volatile security definer set search_path = '' as $$
declare s jsonb; mx bigint; docs jsonb;
begin
  s := fm.sess(p_token);
  if s is null then return jsonb_build_object('error', 'session'); end if;
  if not coalesce((s->>'s')::boolean, false) then return jsonb_build_object('error', 'no_access', 'me', s); end if;
  select coalesce(max(seq), 0) into mx from fm.docs where coll = 'sharpe';
  if coalesce(p_since, 0) <= 0 or p_since > mx then
    select coalesce(jsonb_agg(jsonb_build_object('p', path, 'd', data, 'v', version) order by seq), '[]'::jsonb)
      into docs from fm.docs where coll = 'sharpe' and not deleted;
    return jsonb_build_object('seq', mx, 'full', true, 'docs', docs, 'me', s);
  end if;
  select coalesce(jsonb_agg(jsonb_build_object('p', path, 'd', data, 'v', version, 'x', deleted) order by seq), '[]'::jsonb)
    into docs from fm.docs
   where coll = 'sharpe' and (seq > p_since or updated_at > clock_timestamp() - interval '15 seconds');
  return jsonb_build_object('seq', mx, 'docs', docs, 'me', s);
end $$;

-- the owner's "why" note on a trade (empty text removes it)
create or replace function public.fm_sharpe_note(p_token text, p_id text, p_text text) returns jsonb
language plpgsql volatile security definer set search_path = '' as $$
declare s jsonb; cur jsonb; bymap jsonb; t text; res fm.docs;
begin
  s := fm.sess(p_token);
  if s is null then return jsonb_build_object('error', 'session'); end if;
  if s->>'r' <> 'owner' then return jsonb_build_object('error', 'denied'); end if;
  if p_id is null or p_id !~ '^[A-Za-z0-9_-]{1,100}$' then return jsonb_build_object('error', 'bad_id'); end if;
  t := left(btrim(coalesce(p_text, '')), 600);
  select data into cur from fm.docs where path = 'sharpe/notes' and not deleted for update;
  bymap := coalesce(cur->'byId', '{}'::jsonb);
  if t = '' then bymap := bymap - p_id;
  else bymap := jsonb_set(bymap, array[p_id], jsonb_build_object('text', t, 'at', fm.now_ms()), true);
  end if;
  res := fm.write_doc('sharpe/notes', jsonb_build_object('byId', bymap), s->>'u');
  return jsonb_build_object('ok', true, 'docs', jsonb_build_array(jsonb_build_object('p', res.path, 'd', res.data, 'v', res.version)));
end $$;

-- owner's sign-in controls, now with who can see Sharpe Money
create or replace function public.fm_admin(p_token text, p_action text, p_member text default null, p_value text default null)
returns jsonb
language plpgsql volatile security definer set search_path = '' as $$
declare s jsonb; me text;
begin
  s := fm.sess(p_token);
  if s is null then return jsonb_build_object('error', 'session'); end if;
  if s->>'r' <> 'owner' then return jsonb_build_object('error', 'denied'); end if;
  me := s->>'m';
  if p_action = 'list' then
    return coalesce((
      select jsonb_agg(jsonb_build_object(
               'id', t.m->>'id', 'name', t.m->>'name',
               'hasPin', l.pin_hash is not null,
               'role', coalesce(l.role, 'editor'),
               'sharpe', coalesce(l.role = 'owner' or l.sharpe, false),
               'locked', coalesce(l.locked_until > now(), false),
               'devices', (select count(*) from fm.sessions x where x.member_id = t.m->>'id'),
               'lastSeen', (select (extract(epoch from max(x.last_seen)) * 1000)::bigint from fm.sessions x where x.member_id = t.m->>'id'))
             order by t.ord)
        from jsonb_array_elements(fm.members()) with ordinality as t(m, ord)
        left join fm.logins l on l.member_id = t.m->>'id'), '[]'::jsonb);
  end if;
  if p_member is null or not exists (select 1 from jsonb_array_elements(fm.members()) x where x->>'id' = p_member) then
    return jsonb_build_object('error', 'no_member');
  end if;
  insert into fm.logins (member_id, uid) values (p_member, 'u_fm_' || p_member) on conflict (member_id) do nothing;
  if p_action = 'reset_pin' then
    if p_member = me then return jsonb_build_object('error', 'self'); end if;
    update fm.logins set pin_hash = null, pin_set_at = null, fails = 0, locked_until = null where member_id = p_member;
    delete from fm.sessions where member_id = p_member;
    return '{"ok": true}'::jsonb;
  elsif p_action = 'set_role' then
    if p_member = me then return jsonb_build_object('error', 'self'); end if;
    if p_value not in ('editor', 'player') then return jsonb_build_object('error', 'bad_role'); end if;
    update fm.logins set role = p_value where member_id = p_member;
    return '{"ok": true}'::jsonb;
  elsif p_action = 'sign_out' then
    if p_member = me then return jsonb_build_object('error', 'self'); end if;
    delete from fm.sessions where member_id = p_member;
    return '{"ok": true}'::jsonb;
  elsif p_action = 'sharpe' then
    if p_member = me then return jsonb_build_object('error', 'self'); end if;
    if p_value not in ('on', 'off') then return jsonb_build_object('error', 'bad_value'); end if;
    update fm.logins set sharpe = (p_value = 'on') where member_id = p_member;
    return '{"ok": true}'::jsonb;
  end if;
  return jsonb_build_object('error', 'bad_action');
end $$;

-- ---------- what the daily sync uses (Claude, through SQL) ----------

-- merge trades into sharpe/activity by id, newest first, keeping the latest 500; returns how many were new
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
    limit 500) k;
  perform fm.write_doc('sharpe/activity', jsonb_build_object('items', merged, 'updatedAt', fm.now_ms()), 'claude');
  return added;
end $$;

-- add or replace today's point in sharpe/history. The return index chains each day's gain on the holdings
-- (dayPL) over the previous day's value, so deposits, withdrawals and option assignments don't count as returns.
create or replace function fm.sharpe_history_add(p jsonb) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare cur jsonb; prev jsonb; idx numeric; pt jsonb; pts jsonb;
begin
  select coalesce(data->'points', '[]'::jsonb) into cur from fm.docs where path = 'sharpe/history' and not deleted for update;
  cur := coalesce(cur, '[]'::jsonb);
  select x into prev from jsonb_array_elements(cur) x where x->>'d' < p->>'d' order by x->>'d' desc limit 1;
  if prev is null or coalesce((prev->>'v')::numeric, 0) <= 0 then
    idx := 1;
  else
    idx := (prev->>'idx')::numeric * (1 + coalesce((p->>'dayPL')::numeric, 0) / (prev->>'v')::numeric);
  end if;
  pt := jsonb_build_object('d', p->>'d', 'v', (p->>'v')::numeric, 'dayPL', coalesce((p->>'dayPL')::numeric, 0),
                           'idx', round(idx, 6), 'spy', (p->>'spy')::numeric);
  select coalesce(jsonb_agg(x order by x->>'d'), '[]'::jsonb) into pts from (
    select x from jsonb_array_elements(cur) x where x->>'d' <> p->>'d'
    union all select pt) q;
  if jsonb_array_length(pts) > 1500 then
    select jsonb_agg(x order by o) into pts from jsonb_array_elements(pts) with ordinality as e(x, o)
     where o > jsonb_array_length(pts) - 1500;
  end if;
  perform fm.write_doc('sharpe/history', jsonb_build_object('points', pts, 'updatedAt', fm.now_ms()), 'claude');
  return pt;
end $$;

revoke all on all functions in schema fm from public;
do $$
declare f text;
begin
  foreach f in array array[
    'public.fm_login(text, text, boolean, text)',
    'public.fm_pull(text, bigint)',
    'public.fm_sharpe(text, bigint)',
    'public.fm_sharpe_note(text, text, text)',
    'public.fm_admin(text, text, text, text)'
  ] loop
    execute format('revoke all on function %s from public', f);
    execute format('grant execute on function %s to anon, authenticated, service_role', f);
  end loop;
end $$;
