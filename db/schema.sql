-- Football Mafia backend: a small document store with name + PIN sign-in.
-- Tables live in the private schema "fm" (not exposed by the API). The app talks only to the
-- public.fm_* functions below, and every one of them checks the caller's session token.

create extension if not exists pgcrypto with schema extensions;

create schema if not exists fm;
revoke all on schema fm from public;

create sequence if not exists fm.seq;

create table if not exists fm.docs (
  path text primary key,
  coll text not null,
  data jsonb,
  version integer not null default 1,
  seq bigint not null default nextval('fm.seq'),
  deleted boolean not null default false,
  updated_at timestamptz not null default clock_timestamp(),
  updated_by text
);
create index if not exists docs_seq_idx on fm.docs (seq);
create index if not exists docs_updated_idx on fm.docs (updated_at);

create table if not exists fm.logins (
  member_id text primary key,
  uid text not null unique,
  pin_hash text,
  role text not null default 'editor' check (role in ('owner','editor','player')),
  fails integer not null default 0,
  locked_until timestamptz,
  pin_set_at timestamptz,
  created_at timestamptz not null default now()
);

create table if not exists fm.sessions (
  token_hash text primary key,
  member_id text not null references fm.logins(member_id) on delete cascade,
  device text,
  created_at timestamptz not null default now(),
  last_seen timestamptz not null default now()
);
create index if not exists sessions_member_idx on fm.sessions (member_id);

create table if not exists fm.assets (
  id text primary key,
  mime text not null,
  data bytea not null,
  bytes integer not null,
  created_at timestamptz not null default now(),
  created_by text
);

alter table fm.docs enable row level security;
alter table fm.logins enable row level security;
alter table fm.sessions enable row level security;
alter table fm.assets enable row level security;
revoke all on all tables in schema fm from public;
revoke all on all sequences in schema fm from public;

-- ---------- internal helpers (schema fm, never callable from the app) ----------

create or replace function fm.now_ms() returns bigint
language sql volatile set search_path = '' as $$
  select (extract(epoch from clock_timestamp()) * 1000)::bigint
$$;

create or replace function fm.valid_path(p text) returns boolean
language sql immutable set search_path = '' as $$
  select coalesce(p ~ '^[A-Za-z0-9_-]{1,64}/[A-Za-z0-9_.-]{1,200}$', false)
$$;

create or replace function fm.members() returns jsonb
language sql stable set search_path = '' as $$
  select coalesce((select d.data->'members' from fm.docs d where d.path = 'pool/main' and not d.deleted
                   and jsonb_typeof(d.data->'members') = 'array'), '[]'::jsonb)
$$;

-- top-level merge (what the app's update() does); a field set to {"__delete__": true} is removed
create or replace function fm.merge_top(a jsonb, b jsonb) returns jsonb
language sql immutable set search_path = '' as $$
  select coalesce(jsonb_object_agg(e.k, e.v), '{}'::jsonb)
  from jsonb_each(coalesce(a, '{}'::jsonb) || coalesce(b, '{}'::jsonb)) as e(k, v)
  where e.v <> '{"__delete__": true}'::jsonb
$$;

-- deep merge (what Claude's patches do); {"__delete__": true} removes a field at any depth
create or replace function fm.merge_deep(a jsonb, b jsonb) returns jsonb
language plpgsql immutable set search_path = '' as $$
declare k text; v jsonb; r jsonb;
begin
  if jsonb_typeof(b) is distinct from 'object' then return b; end if;
  r := case when jsonb_typeof(a) = 'object' then a else '{}'::jsonb end;
  for k, v in select e.key, e.value from jsonb_each(b) e loop
    if v = '{"__delete__": true}'::jsonb then
      r := r - k;
    elsif jsonb_typeof(v) = 'object' then
      r := jsonb_set(r, array[k], fm.merge_deep(r->k, v), true);
    else
      r := jsonb_set(r, array[k], v, true);
    end if;
  end loop;
  return r;
end $$;

create or replace function fm.write_doc(p_path text, p_data jsonb, p_by text) returns fm.docs
language plpgsql security definer set search_path = '' as $$
declare r fm.docs;
begin
  insert into fm.docs as d (path, coll, data, version, seq, deleted, updated_at, updated_by)
  values (p_path, split_part(p_path, '/', 1), p_data, 1, nextval('fm.seq'), false, clock_timestamp(), p_by)
  on conflict (path) do update
    set data = excluded.data, version = d.version + 1, seq = nextval('fm.seq'),
        deleted = false, updated_at = clock_timestamp(), updated_by = excluded.updated_by
  returning * into r;
  return r;
end $$;

create or replace function fm.delete_doc(p_path text, p_by text) returns fm.docs
language plpgsql security definer set search_path = '' as $$
declare r fm.docs;
begin
  update fm.docs
     set data = null, deleted = true, version = version + 1, seq = nextval('fm.seq'),
         updated_at = clock_timestamp(), updated_by = p_by
   where path = p_path and not deleted
  returning * into r;
  return r;
end $$;

-- the caller's session: {"m": member id, "u": chat uid, "r": role, "n": name} or null
create or replace function fm.sess(p_token text) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare h text; r record;
begin
  if p_token is null or p_token !~ '^[0-9a-f]{48}$' then return null; end if;
  h := encode(extensions.digest(p_token, 'sha256'), 'hex');
  select s.member_id as m, l.uid as u, l.role as r, s.last_seen as seen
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
  return jsonb_build_object('m', r.m, 'u', r.u, 'r', r.r,
    'n', coalesce((select x->>'name' from jsonb_array_elements(fm.members()) x where x->>'id' = r.m limit 1), 'Player'));
end $$;

-- make sure a player's chat document exists and is linked to them
create or replace function fm.ensure_chat(p_member text) returns void
language plpgsql security definer set search_path = '' as $$
declare l fm.logins; d fm.docs; p text; want jsonb;
begin
  select * into l from fm.logins where member_id = p_member;
  if not found then return; end if;
  p := 'chat/' || l.uid;
  select * into d from fm.docs where path = p;
  if not found or d.deleted then
    want := jsonb_build_object('uid', l.uid, 'player', p_member, 'msgs', '[]'::jsonb, 'bot', '[]'::jsonb, 'updatedAt', fm.now_ms());
    if l.role = 'owner' then want := want || '{"owner": true}'::jsonb; end if;
    perform fm.write_doc(p, want, 'system');
  elsif coalesce(d.data->>'player', '') <> p_member
     or (l.role = 'owner') is distinct from coalesce((d.data->>'owner')::boolean, false) then
    want := d.data || jsonb_build_object('uid', l.uid, 'player', p_member);
    want := case when l.role = 'owner' then want || '{"owner": true}'::jsonb else want - 'owner' end;
    perform fm.write_doc(p, want, 'system');
  end if;
end $$;

-- ---------- what Claude uses (through SQL, never the app) ----------

create or replace view fm.live as
  select path, coll, split_part(path, '/', 2) as id, data, version, seq, updated_at
    from fm.docs where not deleted;
revoke all on fm.live from public;

-- replace a whole document
create or replace function fm.put(p_path text, p_data jsonb) returns integer
language plpgsql security definer set search_path = '' as $$
begin
  if not fm.valid_path(p_path) then raise exception 'bad path %', p_path; end if;
  return (fm.write_doc(p_path, p_data, 'claude')).version;
end $$;

-- deep-merge fields into a document (creates it if missing)
create or replace function fm.patch(p_path text, p_patch jsonb) returns integer
language plpgsql security definer set search_path = '' as $$
declare cur jsonb;
begin
  if not fm.valid_path(p_path) then raise exception 'bad path %', p_path; end if;
  select data into cur from fm.docs where path = p_path and not deleted for update;
  return (fm.write_doc(p_path, fm.merge_deep(cur, p_patch), 'claude')).version;
end $$;

create or replace function fm.del(p_path text) returns boolean
language plpgsql security definer set search_path = '' as $$
begin
  return (fm.delete_doc(p_path, 'claude')).path is not null;
end $$;

-- post a line in the Results room as the board ("t" is win, loss or sold)
create or replace function fm.bot(p_text text, p_t text default '') returns integer
language plpgsql security definer set search_path = '' as $$
declare ou text; p text; cur jsonb; arr jsonb; n int;
begin
  select uid into ou from fm.logins where role = 'owner' order by created_at limit 1;
  if ou is null then raise exception 'no owner login'; end if;
  p := 'chat/' || ou;
  select data into cur from fm.docs where path = p and not deleted for update;
  arr := coalesce(cur->'bot', '[]'::jsonb) || jsonb_build_array(jsonb_build_object(
           'id', substr(md5(random()::text || clock_timestamp()::text), 1, 10),
           'text', p_text, 'at', fm.now_ms(), 'ch', 'news', 't', coalesce(p_t, '')));
  n := jsonb_array_length(arr);
  if n > 150 then
    select jsonb_agg(e order by o) into arr
      from jsonb_array_elements(arr) with ordinality as x(e, o) where o > n - 150;
  end if;
  return (fm.write_doc(p, coalesce(cur, jsonb_build_object('uid', ou, 'player', (select member_id from fm.logins where uid = ou), 'owner', true, 'msgs', '[]'::jsonb))
           || jsonb_build_object('bot', arr, 'updatedAt', fm.now_ms()), 'claude')).version;
end $$;

-- ---------- the app's API (public schema, callable with the publishable key) ----------

-- who can sign in: names only, before anyone has a session
create or replace function public.fm_roster() returns jsonb
language sql stable security definer set search_path = '' as $$
  select jsonb_build_object(
    'name', coalesce((select d.data->>'name' from fm.docs d where d.path = 'pool/main' and not d.deleted), 'Football Mafia'),
    'members', coalesce((
      select jsonb_agg(jsonb_build_object(
               'id', t.m->>'id',
               'name', coalesce(t.m->>'name', 'Player'),
               'hasPin', l.pin_hash is not null,
               'owner', coalesce(l.role = 'owner', false)) order by t.ord)
        from jsonb_array_elements(fm.members()) with ordinality as t(m, ord)
        left join fm.logins l on l.member_id = t.m->>'id'
       where coalesce(t.m->>'id', '') <> ''), '[]'::jsonb))
$$;

-- sign in with a 4-digit PIN, or set it the first time (p_new). Five wrong tries locks that name for 15 minutes.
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
                            'name', coalesce(mem->>'name', 'Player'));
end $$;

create or replace function public.fm_me(p_token text) returns jsonb
language plpgsql volatile security definer set search_path = '' as $$
declare s jsonb;
begin
  s := fm.sess(p_token);
  if s is null then return jsonb_build_object('error', 'session'); end if;
  return s;
end $$;

create or replace function public.fm_logout(p_token text) returns jsonb
language plpgsql volatile security definer set search_path = '' as $$
begin
  if p_token ~ '^[0-9a-f]{48}$' then
    delete from fm.sessions where token_hash = encode(extensions.digest(p_token, 'sha256'), 'hex');
  end if;
  return '{"ok": true}'::jsonb;
end $$;

-- everything changed since p_since (0 = everything). Recent writes are repeated for a few seconds so none is missed.
create or replace function public.fm_pull(p_token text, p_since bigint default 0) returns jsonb
language plpgsql volatile security definer set search_path = '' as $$
declare s jsonb; mx bigint; docs jsonb;
begin
  s := fm.sess(p_token);
  if s is null then return jsonb_build_object('error', 'session'); end if;
  select coalesce(max(seq), 0) into mx from fm.docs;
  if coalesce(p_since, 0) <= 0 or p_since > mx then
    select coalesce(jsonb_agg(jsonb_build_object('p', path, 'd', data, 'v', version) order by seq), '[]'::jsonb)
      into docs from fm.docs where not deleted;
    return jsonb_build_object('seq', mx, 'full', true, 'docs', docs, 'me', s);
  end if;
  select coalesce(jsonb_agg(jsonb_build_object('p', path, 'd', data, 'v', version, 'x', deleted) order by seq), '[]'::jsonb)
    into docs from fm.docs
   where seq > p_since or updated_at > clock_timestamp() - interval '15 seconds';
  return jsonb_build_object('seq', mx, 'docs', docs, 'me', s);
end $$;

-- writes: [{"op": "set"|"update"|"delete", "path": "bets/b1", "data": {...}}], all or nothing
create or replace function public.fm_write(p_token text, p_ops jsonb) returns jsonb
language plpgsql volatile security definer set search_path = '' as $$
declare
  s jsonb; op jsonb; i int := 0; kind text; pth text; c text; docid text; dat jsonb; newd jsonb;
  cur fm.docs; res fm.docs; tgt fm.logins; role text; me text; myuid text; outd jsonb := '[]'::jsonb;
begin
  s := fm.sess(p_token);
  if s is null then return jsonb_build_object('error', 'session'); end if;
  role := s->>'r'; me := s->>'m'; myuid := s->>'u';
  if jsonb_typeof(p_ops) is distinct from 'array' or jsonb_array_length(p_ops) not between 1 and 50 then
    return jsonb_build_object('error', 'bad_ops');
  end if;
  begin
    for op in select x from jsonb_array_elements(p_ops) x loop
      i := i + 1;
      kind := op->>'op'; pth := op->>'path'; dat := op->'data';
      if kind is null or kind not in ('set', 'update', 'delete') or not fm.valid_path(pth) then
        raise exception 'fm:bad_op:%', i;
      end if;
      c := split_part(pth, '/', 1); docid := split_part(pth, '/', 2);
      if c not in ('pool', 'bets', 'backs', 'sells', 'hist', 'chat') then raise exception 'fm:denied:%', i; end if;
      if c = 'chat' and docid <> myuid and role <> 'owner' then raise exception 'fm:denied:%', i; end if;
      if role = 'player' and not (
           (c = 'chat' and docid = myuid)
        or (c in ('backs', 'sells') and right(docid, length(me) + 2) = '__' || me)) then
        raise exception 'fm:denied:%', i;
      end if;
      if kind <> 'delete' then
        if jsonb_typeof(dat) is distinct from 'object' then raise exception 'fm:bad_data:%', i; end if;
        if octet_length(dat::text) > 262144 then raise exception 'fm:too_big:%', i; end if;
      end if;
      select * into cur from fm.docs where path = pth for update;
      if kind = 'delete' then
        if cur.path is not null and not cur.deleted then
          res := fm.delete_doc(pth, myuid);
          outd := outd || jsonb_build_array(jsonb_build_object('p', pth, 'd', null, 'v', res.version, 'x', true));
        end if;
        continue;
      end if;
      if kind = 'update' then
        if cur.path is null or cur.deleted then raise exception 'fm:not_found:%', i; end if;
        newd := fm.merge_top(cur.data, dat);
      else
        newd := dat;
      end if;
      if c = 'chat' then
        -- a chat document always stays linked to the player who owns it
        select * into tgt from fm.logins where uid = docid;
        newd := newd || jsonb_build_object('uid', docid);
        if tgt.member_id is not null then newd := newd || jsonb_build_object('player', tgt.member_id); end if;
        newd := case when tgt.role = 'owner' then newd || '{"owner": true}'::jsonb else newd - 'owner' end;
      end if;
      res := fm.write_doc(pth, newd, myuid);
      outd := outd || jsonb_build_array(jsonb_build_object('p', pth, 'd', res.data, 'v', res.version));
    end loop;
  exception when others then
    if sqlerrm like 'fm:%' then
      return jsonb_build_object('error', split_part(sqlerrm, ':', 2), 'op', split_part(sqlerrm, ':', 3)::int);
    end if;
    raise;
  end;
  return jsonb_build_object('ok', true, 'docs', outd);
end $$;

-- proof screenshots
create or replace function public.fm_asset_put(p_token text, p_mime text, p_b64 text) returns jsonb
language plpgsql volatile security definer set search_path = '' as $$
declare s jsonb; b bytea; nid text;
begin
  s := fm.sess(p_token);
  if s is null then return jsonb_build_object('error', 'session'); end if;
  if s->>'r' not in ('owner', 'editor') then return jsonb_build_object('error', 'denied'); end if;
  if p_mime is null or p_mime !~ '^image/(png|jpeg|webp|gif)$' then
    return jsonb_build_object('error', 'unsupported_type', 'message', 'Use a PNG, JPEG, WebP or GIF picture.');
  end if;
  b := decode(p_b64, 'base64');
  if octet_length(b) > 4194304 then return jsonb_build_object('error', 'too_big', 'message', 'That picture is over 4 MB.'); end if;
  nid := encode(extensions.gen_random_bytes(16), 'hex');
  insert into fm.assets (id, mime, data, bytes, created_by) values (nid, p_mime, b, octet_length(b), s->>'u');
  return jsonb_build_object('id', nid);
end $$;

create or replace function public.fm_asset_get(p_token text, p_id text) returns jsonb
language plpgsql volatile security definer set search_path = '' as $$
declare s jsonb; a fm.assets;
begin
  s := fm.sess(p_token);
  if s is null then return jsonb_build_object('error', 'session'); end if;
  select * into a from fm.assets where id = p_id;
  if not found then return jsonb_build_object('error', 'not_found'); end if;
  return jsonb_build_object('mime', a.mime, 'b64', translate(encode(a.data, 'base64'), E'\n', ''));
end $$;

create or replace function public.fm_asset_del(p_token text, p_id text) returns jsonb
language plpgsql volatile security definer set search_path = '' as $$
declare s jsonb;
begin
  s := fm.sess(p_token);
  if s is null then return jsonb_build_object('error', 'session'); end if;
  if s->>'r' not in ('owner', 'editor') then return jsonb_build_object('error', 'denied'); end if;
  delete from fm.assets where id = p_id;
  return '{"ok": true}'::jsonb;
end $$;

-- the owner's sign-in controls: list, reset a PIN, change a role, sign someone out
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
  end if;
  return jsonb_build_object('error', 'bad_action');
end $$;

-- lock everything down, then open only the app's API to the publishable key
revoke all on all functions in schema fm from public;
alter default privileges in schema fm revoke execute on functions from public;
do $$
declare f text;
begin
  foreach f in array array[
    'public.fm_roster()',
    'public.fm_login(text, text, boolean, text)',
    'public.fm_me(text)',
    'public.fm_logout(text)',
    'public.fm_pull(text, bigint)',
    'public.fm_write(text, jsonb)',
    'public.fm_asset_put(text, text, text)',
    'public.fm_asset_get(text, text)',
    'public.fm_asset_del(text, text)',
    'public.fm_admin(text, text, text, text)'
  ] loop
    execute format('revoke all on function %s from public', f);
    execute format('grant execute on function %s to anon, authenticated, service_role', f);
  end loop;
end $$;
