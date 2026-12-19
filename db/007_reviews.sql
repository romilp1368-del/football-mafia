-- Applied Dec 19, 2026 after Romil's yes (migration 007_reviews).
-- Weekly, monthly and yearly reviews on each member's own page (the uploads page).
-- New table only. Row level security ON with no public policies. Members read reviews only through
-- fm_my_page, which already checks the page owner's sharing list. Only the scheduled run writes them,
-- through fm.review_put, which the website cannot call (no grant to anon or authenticated).
-- Reviews of the owner's synced Sharpe Money account need no change: the run writes them to the
-- existing document sharpe/reviews with fm.put, and they show only to members with Sharpe access.

create table if not exists fm.reviews (
  member_id    text not null,
  period       text not null check (period in ('week', 'month', 'year')),
  period_start date not null,
  period_end   date not null,
  data         jsonb not null,
  written_at   timestamptz not null default now(),
  primary key (member_id, period, period_start)
);
alter table fm.reviews enable row level security;

-- the scheduled run's writer: one review per member per period, replacing the same period if run again
create or replace function fm.review_put(p_member text, p_period text, p_start date, p_end date, p_data jsonb) returns void
language sql security definer set search_path = '' as $$
  insert into fm.reviews (member_id, period, period_start, period_end, data)
  values (p_member, p_period, p_start, p_end, p_data)
  on conflict (member_id, period, period_start) do update set period_end = excluded.period_end, data = excluded.data, written_at = now();
$$;
revoke all on function fm.review_put(text, text, date, date, jsonb) from public, anon, authenticated;

-- fm_my_page also returns the latest review for each period (same access check as before)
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
    'reviews', coalesce((select jsonb_agg(jsonb_build_object('period', period, 'start', period_start, 'end', period_end, 'data', data))
                           from (select distinct on (period) * from fm.reviews where member_id = p_member order by period, period_start desc) r), '[]'::jsonb),
    'viewers', case when p_member = me then coalesce((select jsonb_agg(viewer_member) from fm.page_access where owner_member = me), '[]'::jsonb) end,
    'canSee', case when p_member = me then coalesce((select jsonb_agg(owner_member) from fm.page_access where viewer_member = me), '[]'::jsonb) end);
end $$;
