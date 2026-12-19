-- Only the owner can move money: putting money in, taking it out, bonuses, payouts, the slush fund and prizes.
-- Friends can still change everything else on the board.
create or replace function public.fm_write(p_token text, p_ops jsonb) returns jsonb
language plpgsql security definer set search_path = '' as $function$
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
      if c = 'pool' and kind = 'delete' and role <> 'owner' then raise exception 'fm:owner_only:%', i; end if;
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
      if c = 'pool' and role <> 'owner' then
        if (select coalesce(jsonb_object_agg(m->>'id', coalesce(m->'deposits', '[]'::jsonb)), '{}'::jsonb)
              from jsonb_array_elements(case when jsonb_typeof(cur.data->'members') = 'array' then cur.data->'members' else '[]'::jsonb end) m)
           is distinct from
           (select coalesce(jsonb_object_agg(m->>'id', coalesce(m->'deposits', '[]'::jsonb)), '{}'::jsonb)
              from jsonb_array_elements(case when jsonb_typeof(newd->'members') = 'array' then newd->'members' else '[]'::jsonb end) m)
          or coalesce(cur.data->'slush', '[]'::jsonb) is distinct from coalesce(newd->'slush', '[]'::jsonb)
          or coalesce(cur.data->'prizes', '[]'::jsonb) is distinct from coalesce(newd->'prizes', '[]'::jsonb) then
          raise exception 'fm:owner_only:%', i;
        end if;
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
end $function$;
revoke all on function public.fm_write(text, jsonb) from public;
grant execute on function public.fm_write(text, jsonb) to anon, authenticated, service_role;
