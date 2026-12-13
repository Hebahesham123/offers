-- =====================================================================
--  Landing pages + QR tracking — run this in Supabase:
--  Dashboard → SQL Editor → New query → paste everything → Run.
--  Safe to run again. At the end it shows your secret admin link.
--
--  No login: the dashboard is opened with a secret link
--     https://offers-gilt.vercel.app/admin#key=<secret>
--  Every admin action goes through a function that checks the secret,
--  so the public site key alone can read active pages and log visits,
--  nothing more.
-- =====================================================================

create extension if not exists pgcrypto;

-- ---------- 0. Clean up the earlier login-based version, if it was run ----------
do $$ begin
  if to_regclass('public.landing_pages') is not null then
    drop policy if exists "admins insert pages" on public.landing_pages;
    drop policy if exists "admins update pages" on public.landing_pages;
    drop policy if exists "admins delete pages" on public.landing_pages;
    drop policy if exists "public reads active pages" on public.landing_pages;
  end if;
  if to_regclass('public.page_visits') is not null then
    drop policy if exists "admins read visits" on public.page_visits;
  end if;
end $$;
drop policy if exists "admins upload landing images" on storage.objects;
drop policy if exists "admins update landing images" on storage.objects;
drop policy if exists "admins delete landing images" on storage.objects;
drop function if exists public.page_stats();
drop function if exists public.page_daily(uuid, int);
drop function if exists public.is_admin();
drop table if exists public.admins;

-- ---------- 1. The secret ----------
create table if not exists public.admin_secret (
  id     int primary key default 1 check (id = 1),
  secret text not null
);
alter table public.admin_secret enable row level security;   -- no policies: unreadable from the site
insert into public.admin_secret (secret)
values (encode(gen_random_bytes(24), 'hex'))
on conflict (id) do nothing;

create or replace function public.check_key(p_key text)
returns void language plpgsql stable security definer set search_path = public as $$
begin
  if p_key is null or not exists (select 1 from public.admin_secret where secret = p_key) then
    raise exception 'wrong admin key' using errcode = '28000';
  end if;
end $$;
revoke all on function public.check_key(text) from public, anon, authenticated;

-- ---------- 2. Landing pages ----------
create table if not exists public.landing_pages (
  id          uuid primary key default gen_random_uuid(),
  slug        text not null unique check (slug ~ '^[a-z0-9][a-z0-9-]{0,60}$'),
  name        text not null,
  is_active   boolean not null default true,
  content     jsonb not null default '{}'::jsonb,
  created_at  timestamptz not null default now(),
  updated_at  timestamptz not null default now()
);
alter table public.landing_pages enable row level security;
create policy "public reads active pages" on public.landing_pages
  for select using (is_active);

create or replace function public.touch_updated_at() returns trigger
language plpgsql as $$ begin new.updated_at = now(); return new; end $$;
drop trigger if exists landing_pages_touch on public.landing_pages;
create trigger landing_pages_touch before update on public.landing_pages
  for each row execute function public.touch_updated_at();

-- ---------- 3. Visits ----------
create table if not exists public.page_visits (
  id          bigint generated always as identity primary key,
  page_id     uuid not null references public.landing_pages(id) on delete cascade,
  source      text not null default 'direct' check (source in ('qr','direct')),
  visitor_id  text,
  referrer    text,
  user_agent  text,
  created_at  timestamptz not null default now()
);
create index if not exists page_visits_page_time on public.page_visits (page_id, created_at desc);
alter table public.page_visits enable row level security;   -- no policies: write via log_visit only

create or replace function public.log_visit(
  p_slug text, p_source text, p_visitor text, p_referrer text, p_ua text)
returns void language plpgsql security definer set search_path = public as $$
declare v_id uuid;
begin
  select id into v_id from public.landing_pages where slug = p_slug and is_active;
  if v_id is null then return; end if;
  insert into public.page_visits (page_id, source, visitor_id, referrer, user_agent)
  values (v_id, case when p_source = 'qr' then 'qr' else 'direct' end,
          left(p_visitor, 64), left(p_referrer, 500), left(p_ua, 400));
end $$;
grant execute on function public.log_visit(text,text,text,text,text) to anon, authenticated;

-- ---------- 4. Admin functions (all need the secret) ----------
create or replace function public.admin_list_pages(p_key text)
returns setof public.landing_pages language plpgsql security definer set search_path = public as $$
begin
  perform public.check_key(p_key);
  return query select * from public.landing_pages order by created_at desc;
end $$;

create or replace function public.admin_save_page(
  p_key text, p_id uuid, p_slug text, p_name text, p_active boolean, p_content jsonb)
returns public.landing_pages language plpgsql security definer set search_path = public as $$
declare r public.landing_pages;
begin
  perform public.check_key(p_key);
  if p_id is null then
    insert into public.landing_pages (slug, name, is_active, content)
    values (lower(trim(p_slug)), p_name, coalesce(p_active, true), coalesce(p_content, '{}'))
    returning * into r;
  else
    update public.landing_pages
       set slug = lower(trim(p_slug)), name = p_name, is_active = coalesce(p_active, true),
           content = coalesce(p_content, '{}')
     where id = p_id returning * into r;
  end if;
  return r;
end $$;

create or replace function public.admin_delete_page(p_key text, p_id uuid)
returns void language plpgsql security definer set search_path = public as $$
begin
  perform public.check_key(p_key);
  delete from public.landing_pages where id = p_id;
end $$;

create or replace function public.admin_page_stats(p_key text)
returns table (page_id uuid, total bigint, qr bigint, direct bigint, unique_visitors bigint,
               unique_qr bigint, today bigint, last_7d bigint, last_visit timestamptz)
language plpgsql security definer set search_path = public as $$
begin
  perform public.check_key(p_key);
  return query
  select p.id,
    count(v.id),
    count(v.id) filter (where v.source = 'qr'),
    count(v.id) filter (where v.source = 'direct'),
    count(distinct v.visitor_id),
    count(distinct v.visitor_id) filter (where v.source = 'qr'),
    count(v.id) filter (where v.created_at >= (date_trunc('day', now() at time zone 'Africa/Cairo') at time zone 'Africa/Cairo')),
    count(v.id) filter (where v.created_at >= now() - interval '7 days'),
    max(v.created_at)
  from public.landing_pages p
  left join public.page_visits v on v.page_id = p.id
  group by p.id;
end $$;

create or replace function public.admin_page_daily(p_key text, p_page uuid, p_days int default 30)
returns table (day date, qr bigint, direct bigint)
language plpgsql security definer set search_path = public as $$
begin
  perform public.check_key(p_key);
  return query
  select d::date,
    count(v.id) filter (where v.source = 'qr'),
    count(v.id) filter (where v.source = 'direct')
  from generate_series((now() at time zone 'Africa/Cairo')::date - (greatest(p_days,1) - 1),
                       (now() at time zone 'Africa/Cairo')::date, interval '1 day') d
  left join public.page_visits v
    on v.page_id = p_page and (v.created_at at time zone 'Africa/Cairo')::date = d::date
  group by d order by d;
end $$;

grant execute on function public.admin_list_pages(text) to anon, authenticated;
grant execute on function public.admin_save_page(text,uuid,text,text,boolean,jsonb) to anon, authenticated;
grant execute on function public.admin_delete_page(text,uuid) to anon, authenticated;
grant execute on function public.admin_page_stats(text) to anon, authenticated;
grant execute on function public.admin_page_daily(text,uuid,int) to anon, authenticated;

-- ---------- 5. Image uploads ----------
-- Public bucket, images only, max 5 MB. Uploading is open (no login), but
-- files can't be overwritten or deleted from the site.
insert into storage.buckets (id, name, public, file_size_limit, allowed_mime_types)
values ('landing-images', 'landing-images', true, 5242880,
        array['image/jpeg','image/png','image/webp','image/avif','image/gif'])
on conflict (id) do update set public = true, file_size_limit = 5242880,
  allowed_mime_types = array['image/jpeg','image/png','image/webp','image/avif','image/gif'];

drop policy if exists "anyone uploads landing images" on storage.objects;
create policy "anyone uploads landing images" on storage.objects
  for insert to anon, authenticated with check (bucket_id = 'landing-images');

-- ---------- 6. The current page, as the first landing page ----------
insert into public.landing_pages (slug, name, content) values (
  'zayed', 'افتتاح تريڤيوم مول زايد',
  jsonb_build_object(
    'meta_title',   'نجيب سليم | عروض لفترة محدودة',
    'marquee',      jsonb_build_array('نَجيب سَليم الآن في تريڤيوم مول زايد','خصم ١٥٪ لعملاء الشيخ زايد','أحدث مجموعة أقمشة وصلت','قسّط مع فاليو · سهولة · سيمبل'),
    'kicker',       'افتتاح جديد · تريڤيوم مول زايد',
    'headline_1',   'نَجيب سَليم الآن في',
    'headline_2',   'تريڤيوم مول زايد',
    'description',  'اكتشف أحدث مجموعتنا من الأقمشة واستمتع بخصم ١٥٪ لعملاء الشيخ زايد.',
    'image',        '/images/offer-zayed.jpg',
    'badge_label',  'خصم',
    'badge_value',  '15%',
    'section_title','عرض الافتتاح… لفترة محدودة',
    'section_text', 'اكتشف أحدث مجموعتنا من الأقمشة في فرعنا الجديد بتريڤيوم مول زايد. تطبق الشروط والأحكام.',
    'card_code',    'ZAYED',
    'card_tag',     'افتتاح جديد',
    'card_title',   'خصم ١٥٪ لعملاء الشيخ زايد',
    'card_text',    'نَجيب سَليم الآن في تريڤيوم مول زايد — اكتشف أحدث مجموعتنا من الأقمشة واستمتع بخصم ١٥٪.',
    'card_cta',     'اعرف التفاصيل',
    'wa_message',   'السلام عليكم 👋 مهتم بعرض «خصم ١٥٪ لعملاء الشيخ زايد» في فرع تريڤيوم مول زايد. ممكن التفاصيل؟',
    'final_title',  'زورنا في تريڤيوم مول زايد',
    'final_text',   'كلّمنا دلوقتي أو عدّي على الفرع — فريقنا يساعدك تختار قماشك.',
    'footer_note',  'تطبق الشروط والأحكام · الخصم لعملاء فرع تريڤيوم مول زايد'
  )
) on conflict (slug) do nothing;

-- ---------- 7. YOUR ADMIN LINK (shown in the results below) ----------
-- Bookmark it. To change it later (e.g. if it leaked), run:
--   update public.admin_secret set secret = encode(gen_random_bytes(24), 'hex');
-- then run this select again to see the new link.
select 'https://offers-gilt.vercel.app/admin#key=' || secret as admin_link from public.admin_secret;
