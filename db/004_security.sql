-- Harder PIN guessing. Five wrong PINs in a row still lock a name for 15 minutes; ten wrong within 24 hours now lock it
-- for a whole day. That caps guessing at 10 tries a day per name, so a 4-digit PIN would take well over a year to guess.
-- Signed-in devices stay signed in; the owner can still reset a friend's PIN from Logins.
alter table fm.logins add column if not exists day_fails integer not null default 0;
alter table fm.logins add column if not exists day_start timestamptz;

create or replace function public.fm_login(p_member text, p_pin text, p_new boolean default false, p_device text default null)
returns jsonb
language plpgsql volatile security definer set search_path = '' as $$
declare mem jsonb; l fm.logins; tok text; df int; ds timestamptz;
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
                         pin_set_at = now(), fails = 0, locked_until = null, day_fails = 0, day_start = null
     where member_id = p_member;
  else
    if l.pin_hash is null then return jsonb_build_object('error', 'no_pin'); end if;
    if extensions.crypt(p_pin, l.pin_hash) <> l.pin_hash then
      if l.day_start is null or l.day_start < now() - interval '24 hours' then ds := now(); df := 1;
      else ds := l.day_start; df := l.day_fails + 1;
      end if;
      if df >= 10 then
        update fm.logins set fails = 0, day_fails = df, day_start = ds, locked_until = now() + interval '24 hours' where member_id = p_member;
        return jsonb_build_object('error', 'locked', 'minutes', 1440);
      end if;
      if l.fails + 1 >= 5 then
        update fm.logins set fails = 0, day_fails = df, day_start = ds, locked_until = now() + interval '15 minutes' where member_id = p_member;
        return jsonb_build_object('error', 'locked', 'minutes', 15);
      end if;
      update fm.logins set fails = l.fails + 1, day_fails = df, day_start = ds where member_id = p_member;
      return jsonb_build_object('error', 'wrong_pin', 'left', 5 - (l.fails + 1));
    end if;
    update fm.logins set fails = 0, locked_until = null, day_fails = 0, day_start = null where member_id = p_member;
  end if;
  tok := encode(extensions.gen_random_bytes(24), 'hex');
  insert into fm.sessions (token_hash, member_id, device)
  values (encode(extensions.digest(tok, 'sha256'), 'hex'), p_member, left(p_device, 160));
  perform fm.ensure_chat(p_member);
  return jsonb_build_object('token', tok, 'uid', l.uid, 'member', p_member, 'role', l.role,
                            'sharpe', (l.role = 'owner' or l.sharpe),
                            'name', coalesce(mem->>'name', 'Player'));
end $$;

revoke all on function public.fm_login(text, text, boolean, text) from public;
grant execute on function public.fm_login(text, text, boolean, text) to anon, authenticated, service_role;
