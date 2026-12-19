-- Applied Dec 19, 2026 after the owner approved it.
-- The casino's own chat, separate from the Football Mafia chat. Members sign in the same way (PIN session).
-- New table and functions only; nothing existing changes.
create table if not exists fm.casino_chat (
  id        bigserial primary key,
  member_id text not null,
  body      text not null check (char_length(body) between 1 and 300),
  at        timestamptz not null default now()
);
create index if not exists casino_chat_at on fm.casino_chat (at desc);
alter table fm.casino_chat enable row level security;
revoke all on fm.casino_chat from public, anon, authenticated;
revoke all on sequence fm.casino_chat_id_seq from public, anon, authenticated;

-- read: the last 60 messages, or only those after p_since
create or replace function public.fm_casino_chat(p_token text, p_since bigint default 0) returns jsonb
language plpgsql volatile security definer set search_path = '' as $$
declare s jsonb;
begin
  s := fm.sess(p_token);
  if s is null then return jsonb_build_object('error', 'session'); end if;
  return jsonb_build_object('me', s->>'m', 'owner', s->>'r' = 'owner', 'msgs', coalesce((
    select jsonb_agg(jsonb_build_object('id', c.id, 'm', c.member_id, 't', c.body, 'at', c.at) order by c.id)
      from (select * from fm.casino_chat where id > coalesce(p_since, 0) order by id desc limit 60) c), '[]'::jsonb),
    'gone', coalesce((select jsonb_agg(x) from generate_series(greatest(coalesce(p_since,0) - 200, 0), coalesce(p_since, 0)) x
                       where p_since > 0 and not exists (select 1 from fm.casino_chat where id = x)
                         and x >= (select coalesce(min(id), 0) from (select id from fm.casino_chat order by id desc limit 60) q)), '[]'::jsonb));
end $$;

-- send: 1 to 300 characters, at most one message a second per member
create or replace function public.fm_casino_chat_send(p_token text, p_text text) returns jsonb
language plpgsql volatile security definer set search_path = '' as $$
declare s jsonb; t text := btrim(coalesce(p_text, ''));
begin
  s := fm.sess(p_token);
  if s is null then return jsonb_build_object('error', 'session'); end if;
  if char_length(t) < 1 or char_length(t) > 300 then return jsonb_build_object('error', 'bad_text'); end if;
  if exists (select 1 from fm.casino_chat where member_id = s->>'m' and at > now() - interval '1 second') then return jsonb_build_object('error', 'slow'); end if;
  insert into fm.casino_chat (member_id, body) values (s->>'m', t);
  delete from fm.casino_chat where at < now() - interval '60 days';
  return jsonb_build_object('ok', true);
end $$;

-- delete one message: your own, or any message if you're the owner
create or replace function public.fm_casino_chat_del(p_token text, p_id bigint) returns jsonb
language plpgsql volatile security definer set search_path = '' as $$
declare s jsonb;
begin
  s := fm.sess(p_token);
  if s is null then return jsonb_build_object('error', 'session'); end if;
  delete from fm.casino_chat where id = p_id and (member_id = s->>'m' or s->>'r' = 'owner');
  return jsonb_build_object('ok', found);
end $$;

do $$
declare f text;
begin
  foreach f in array array['public.fm_casino_chat(text, bigint)', 'public.fm_casino_chat_send(text, text)', 'public.fm_casino_chat_del(text, bigint)'] loop
    execute format('revoke all on function %s from public', f);
    execute format('grant execute on function %s to anon, authenticated, service_role', f);
  end loop;
end $$;
