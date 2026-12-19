-- Applied Dec 19, 2026 after the owner approved it. fm_my_page runs as volatile (fm.sess updates last_seen).
-- 1) Per-trade view counts on Sharpe Money (idea 19)
-- 2) Friend Robinhood CSV uploads, each friend's own page, and who-can-see-it lists
-- New tables only. Nothing existing is changed or dropped. Row level security is ON with no
-- public policies, so the tables can't be read directly; only the functions below reach them,
-- and each checks the caller's PIN session first (same pattern as fm_sharpe).
-- The account switcher at the top of Sharpe Money uses fm_my_page: it lists your own account plus the accounts whose owners put you on their list (canSee).

-- 1) VIEW COUNTS -----------------------------------------------------------
create table if not exists fm.trade_views (
  trade_id  text not null,
  member_id text not null,
  first_seen timestamptz not null default now(),
  primary key (trade_id, member_id)
);
alter table fm.trade_views enable row level security;

-- the page reports which trades the signed-in member has looked at; only members with Sharpe access
create or replace function public.fm_sharpe_seen(p_token text, p_ids text[]) returns jsonb
language plpgsql volatile security definer set search_path = '' as $$
declare s jsonb;
begin
  s := fm.sess(p_token);
  if s is null then return jsonb_build_object('error', 'session'); end if;
  if not coalesce((s->>'s')::boolean, false) then return jsonb_build_object('error', 'no_access'); end if;
  insert into fm.trade_views (trade_id, member_id)
    select x, s->>'m' from unnest(p_ids[1:200]) x where x ~ '^[A-Za-z0-9_-]{1,100}$'
    on conflict do nothing;
  -- counts only; the owner also gets names
  return jsonb_build_object('views', coalesce((
    select jsonb_object_agg(trade_id, case when s->>'r' = 'owner' then to_jsonb(names) else to_jsonb(n) end)
      from (select trade_id, count(*) n, array_agg(member_id) names from fm.trade_views group by trade_id) t), '{}'::jsonb));
end $$;

-- 2) FRIEND UPLOADS ---------------------------------------------------------
create table if not exists fm.my_trades (
  member_id text not null,
  trade_key text not null,          -- hash of date+symbol+code+qty+amount(+repeat number), so re-uploads don't duplicate
  data      jsonb not null,         -- one CSV row, already parsed on the phone
  primary key (member_id, trade_key)
);
create table if not exists fm.my_uploads (
  member_id text not null,
  at        timestamptz not null default now(),
  rows_in   int not null,
  rows_new  int not null
);
create table if not exists fm.page_access (
  owner_member  text not null,
  viewer_member text not null,
  primary key (owner_member, viewer_member)
);
alter table fm.my_trades   enable row level security;
alter table fm.my_uploads  enable row level security;
alter table fm.page_access enable row level security;

-- upload: always into the caller's own page, never anyone else's
create or replace function public.fm_my_upload(p_token text, p_rows jsonb) returns jsonb
language plpgsql volatile security definer set search_path = '' as $$
declare s jsonb; n_in int; n_new int;
begin
  s := fm.sess(p_token);
  if s is null then return jsonb_build_object('error', 'session'); end if;
  if jsonb_typeof(p_rows) <> 'array' or jsonb_array_length(p_rows) > 5000 then return jsonb_build_object('error', 'bad_rows'); end if;
  n_in := jsonb_array_length(p_rows);
  with ins as (
    insert into fm.my_trades (member_id, trade_key, data)
      select s->>'m', r->>'k', r->'d' from jsonb_array_elements(p_rows) r
       where (r->>'k') ~ '^[0-9a-f]{16,64}$' and jsonb_typeof(r->'d') = 'object'
      on conflict do nothing returning 1)
  select count(*) into n_new from ins;
  insert into fm.my_uploads (member_id, rows_in, rows_new) values (s->>'m', n_in, n_new);
  return jsonb_build_object('ok', true, 'in', n_in, 'new', n_new);
end $$;

-- read a page: your own, or one whose owner put you on its list. Private by default (empty list).
create or replace function public.fm_my_page(p_token text, p_member text) returns jsonb
language plpgsql volatile security definer set search_path = '' as $$
declare s jsonb; me text;
begin
  s := fm.sess(p_token);
  if s is null then return jsonb_build_object('error', 'session'); end if;
  me := s->>'m';
  if p_member <> me and not exists (select 1 from fm.page_access where owner_member = p_member and viewer_member = me)
    then return jsonb_build_object('error', 'private'); end if;
  return jsonb_build_object(
    'trades', coalesce((select jsonb_agg(data) from fm.my_trades where member_id = p_member), '[]'::jsonb),
    'lastUpload', (select max(at) from fm.my_uploads where member_id = p_member),
    'viewers', case when p_member = me then coalesce((select jsonb_agg(viewer_member) from fm.page_access where owner_member = me), '[]'::jsonb) end,
    'canSee', case when p_member = me then coalesce((select jsonb_agg(owner_member) from fm.page_access where viewer_member = me), '[]'::jsonb) end);
end $$;

-- each member sets who can see their own page, and only their own
create or replace function public.fm_my_share(p_token text, p_viewer text, p_on boolean) returns jsonb
language plpgsql volatile security definer set search_path = '' as $$
declare s jsonb;
begin
  s := fm.sess(p_token);
  if s is null then return jsonb_build_object('error', 'session'); end if;
  if p_viewer = s->>'m' or not exists (select 1 from jsonb_array_elements(fm.members()) x where x->>'id' = p_viewer)
    then return jsonb_build_object('error', 'bad_member'); end if;
  if p_on then insert into fm.page_access values (s->>'m', p_viewer) on conflict do nothing;
  else delete from fm.page_access where owner_member = s->>'m' and viewer_member = p_viewer; end if;
  return jsonb_build_object('ok', true);
end $$;

-- delete everything you uploaded
create or replace function public.fm_my_clear(p_token text) returns jsonb
language plpgsql volatile security definer set search_path = '' as $$
declare s jsonb;
begin
  s := fm.sess(p_token);
  if s is null then return jsonb_build_object('error', 'session'); end if;
  delete from fm.my_trades where member_id = s->>'m';
  delete from fm.my_uploads where member_id = s->>'m';
  return jsonb_build_object('ok', true);
end $$;

do $$
declare f text;
begin
  foreach f in array array[
    'public.fm_sharpe_seen(text, text[])',
    'public.fm_my_upload(text, jsonb)',
    'public.fm_my_page(text, text)',
    'public.fm_my_share(text, text, boolean)',
    'public.fm_my_clear(text)'
  ] loop
    execute format('revoke all on function %s from public', f);
    execute format('grant execute on function %s to anon, authenticated, service_role', f);
  end loop;
end $$;
