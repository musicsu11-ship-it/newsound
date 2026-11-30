-- ============================================================================
--  새소리단 활동 플랫폼 — Supabase 스키마
--  Supabase 대시보드 > SQL Editor 에 이 파일 전체를 붙여넣고 실행하세요.
--  (여러 번 실행해도 안전하도록 작성되어 있습니다)
-- ============================================================================

create extension if not exists pgcrypto with schema extensions;

-- ============================================================================
--  1. 사용자 프로필 / 권한
--     권한은 반드시 서버(DB)에만 저장합니다. 브라우저에서 보내는 값은 믿지 않습니다.
--     visitor : 로그인만 한 일반 방문자 (익명 포함)
--     member  : 새소리단 단원
--     officer : 혁신행정담당관
--     admin   : 운영 관리자
-- ============================================================================
create table if not exists public.profiles (
  id          uuid primary key references auth.users on delete cascade,
  name        text not null default '',
  team        text default '',
  role        text not null default 'visitor'
              check (role in ('visitor','member','officer','admin')),
  created_at  timestamptz not null default now()
);

-- 가입 시 프로필 자동 생성 (권한은 항상 visitor로 시작)
create or replace function public.handle_new_user()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  insert into public.profiles (id, name)
  values (new.id, coalesce(new.raw_user_meta_data->>'name', ''))
  on conflict (id) do nothing;
  return new;
end $$;

drop trigger if exists on_auth_user_created on auth.users;
create trigger on_auth_user_created
  after insert on auth.users
  for each row execute function public.handle_new_user();

-- 내 권한 조회 (security definer — profiles RLS 재귀를 피하기 위함)
create or replace function public.my_role()
returns text language sql stable security definer set search_path = public as $$
  select coalesce((select role from public.profiles where id = auth.uid()), 'visitor')
$$;

-- 단원 이상인가?
create or replace function public.is_inner()
returns boolean language sql stable security definer set search_path = public as $$
  select public.my_role() in ('member','officer','admin')
$$;

-- 담당관 이상인가? (영수증·보고서 전체 열람 권한)
create or replace function public.is_officer()
returns boolean language sql stable security definer set search_path = public as $$
  select public.my_role() in ('officer','admin')
$$;

create or replace function public.is_admin()
returns boolean language sql stable security definer set search_path = public as $$
  select public.my_role() = 'admin'
$$;

-- ---------------------------------------------------------------------------
--  1-1. 첫 관리자 자동 등록
--       관리자가 한 명도 없을 때만, 로그인한 본인을 관리자로 올립니다.
--       한 명이라도 생기면 이 함수는 영원히 아무 일도 하지 않습니다.
-- ---------------------------------------------------------------------------
create or replace function public.admin_exists()
returns boolean language sql stable security definer set search_path = public as $$
  select exists(select 1 from public.profiles where role = 'admin')
$$;
grant execute on function public.admin_exists() to anon, authenticated;

create or replace function public.claim_first_admin(display_name text default null)
returns text language plpgsql security definer set search_path = public as $$
begin
  if auth.uid() is null then
    return 'not-logged-in';
  end if;
  -- 익명 방문자는 관리자가 될 수 없습니다
  if coalesce((auth.jwt() ->> 'is_anonymous')::boolean, false) then
    return 'anonymous';
  end if;
  if exists(select 1 from public.profiles where role = 'admin') then
    return 'already-exists';
  end if;

  update public.profiles
     set role = 'admin',
         name = coalesce(nullif(trim(display_name), ''), nullif(name, ''), '운영 관리자')
   where id = auth.uid();
  return 'ok';
end $$;
grant execute on function public.claim_first_admin(text) to authenticated;

-- ============================================================================
--  2. 익명 별칭 — 실제 접속 IP 기준으로 '새소리1, 새소리2 …' 순서대로 부여
--     PostgREST가 넘겨주는 요청 헤더에서 IP를 읽어 해시로만 보관합니다.
--     (원본 IP는 저장하지 않습니다)
-- ============================================================================
create table if not exists public.ip_alias (
  ip_hash    text primary key,
  n          int  not null,
  created_at timestamptz not null default now()
);
alter table public.ip_alias enable row level security;
-- 클라이언트는 이 표를 직접 읽거나 쓸 수 없습니다. my_alias() 함수로만 접근합니다.

create or replace function public.client_ip()
returns text language sql stable as $$
  select nullif(
    split_part(
      coalesce(current_setting('request.headers', true)::json ->> 'x-forwarded-for', ''),
    ',', 1),
  '')
$$;

-- 접속 IP를 되돌릴 수 없는 해시로 바꿉니다. 원본 IP는 저장하지 않습니다.
-- IP를 모르는 경우(로컬 테스트 등)에는 사용자 uid로 대체합니다.
create or replace function public.visitor_hash()
returns text language sql stable security definer set search_path = public, extensions as $$
  select encode(extensions.digest(
    coalesce(public.client_ip(), auth.uid()::text, 'unknown') || '::saesori', 'sha256'), 'hex')
$$;

-- 이 방문자의 순번을 얻습니다. 처음 보는 IP면 새 번호를 발급합니다.
create or replace function public.visitor_no(h text)
returns int language plpgsql security definer set search_path = public as $$
declare num int;
begin
  select n into num from public.ip_alias where ip_hash = h;
  if num is null then
    insert into public.ip_alias(ip_hash, n)
    values (h, (select coalesce(max(n), 0) + 1 from public.ip_alias))
    on conflict (ip_hash) do nothing;
    select n into num from public.ip_alias where ip_hash = h;
  end if;
  return num;
end $$;

create or replace function public.my_alias()
returns text language plpgsql security definer set search_path = public as $$
begin
  return '새소리' || public.visitor_no(public.visitor_hash());
end $$;

grant execute on function public.my_alias() to anon, authenticated;

-- ---------------------------------------------------------------------------
--  2-1. 방문자 집계 — IP가 다르면 다른 방문자로 셉니다
--       ip_alias 를 고유 방문자 명부로 함께 쓰고, 날짜별 집계는 visit_daily 에 쌓습니다.
-- ---------------------------------------------------------------------------
alter table public.ip_alias add column if not exists first_seen timestamptz not null default now();
alter table public.ip_alias add column if not exists last_seen  timestamptz not null default now();
alter table public.ip_alias add column if not exists visits     integer     not null default 0;

create table if not exists public.visit_daily (
  day      date    not null,
  ip_hash  text    not null,
  hits     integer not null default 1,
  primary key (day, ip_hash)
);
alter table public.visit_daily enable row level security;
-- 클라이언트는 이 표에 직접 접근할 수 없습니다. 아래 함수로만 읽고 씁니다.

-- 페이지를 열 때 한 번 호출합니다. 같은 IP가 하루에 여러 번 와도 고유 방문자는 1로 셉니다.
create or replace function public.track_visit()
returns json language plpgsql security definer set search_path = public as $$
declare h text; d date := (now() at time zone 'Asia/Seoul')::date;
begin
  h := public.visitor_hash();
  perform public.visitor_no(h);                        -- 명부에 없으면 등록
  update public.ip_alias
     set last_seen = now(), visits = visits + 1
   where ip_hash = h;
  insert into public.visit_daily(day, ip_hash, hits)
  values (d, h, 1)
  on conflict (day, ip_hash) do update set hits = visit_daily.hits + 1;
  return public.visit_stats();
end $$;

-- 요약 숫자 (개인정보 없음 · 합계만)
--   today / week / month / total : 서로 다른 IP 수 (같은 IP는 하루에 1명)
--   *_hits                       : 페이지를 연 횟수 (같은 IP가 다시 와도 계속 올라감)
create or replace function public.visit_stats()
returns json language sql stable security definer set search_path = public as $$
  select json_build_object(
    'today',      (select count(*) from public.visit_daily
                    where day = (now() at time zone 'Asia/Seoul')::date),
    'today_hits', (select coalesce(sum(hits), 0) from public.visit_daily
                    where day = (now() at time zone 'Asia/Seoul')::date),
    'week',       (select count(distinct ip_hash) from public.visit_daily
                    where day > (now() at time zone 'Asia/Seoul')::date - 7),
    'week_hits',  (select coalesce(sum(hits), 0) from public.visit_daily
                    where day > (now() at time zone 'Asia/Seoul')::date - 7),
    'month',      (select count(distinct ip_hash) from public.visit_daily
                    where day > (now() at time zone 'Asia/Seoul')::date - 30),
    'total',      (select count(*) from public.ip_alias),
    'hits',       (select coalesce(sum(visits), 0) from public.ip_alias)
  )
$$;

-- 최근 N일 추이 (관리자 콘솔 그래프용)
create or replace function public.visit_series(days int default 14)
-- 반환 컬럼 이름을 d 로 둔 이유: day 로 두면 visit_daily.day 와 이름이 겹쳐 모호해질 수 있습니다.
returns table(d date, uniques bigint, hits bigint)
language sql stable security definer set search_path = public as $$
  select g::date,
         count(v.ip_hash),
         coalesce(sum(v.hits), 0)
    from generate_series(
           (now() at time zone 'Asia/Seoul')::date - (greatest(days,1) - 1),
           (now() at time zone 'Asia/Seoul')::date,
           interval '1 day') g
    left join public.visit_daily v on v.day = g::date
   group by g
   order by g
$$;

grant execute on function public.track_visit()   to anon, authenticated;
grant execute on function public.visit_stats()   to anon, authenticated;
grant execute on function public.visit_series(int) to authenticated;

-- ============================================================================
--  3. 게시판 (소식 / 공지사항 / 자유방 / 활동 공유방 / 활동)
--     게시판을 새로 늘릴 때는 아래 board 목록과 posts_select 를 함께 고치고,
--     이미 만들어진 데이터베이스용으로 20절처럼 규칙을 다시 거는 절도 넣어 주세요.
--     (create table if not exists 는 표가 이미 있으면 건너뛰어서 여기만 고치면 반영이 안 됩니다)
-- ============================================================================
create table if not exists public.posts (
  id          uuid primary key default gen_random_uuid(),
  board       text not null check (board in ('news','notice','free','share','activity')),
  title       text not null,
  body        text not null,
  images      jsonb not null default '[]'::jsonb,   -- media 버킷의 파일 경로 배열
  pinned      boolean not null default false,
  author_id   uuid not null default auth.uid() references auth.users on delete cascade,
  author_name text not null default '',
  created_at  timestamptz not null default now()
);
create index if not exists posts_board_created_idx on public.posts (board, created_at desc);

alter table public.posts enable row level security;

drop policy if exists posts_select on public.posts;
create policy posts_select on public.posts for select
  using ( board in ('news','activity') or public.is_inner() );   -- 소식·활동은 누구나, 나머지는 단원 이상

drop policy if exists posts_insert on public.posts;
create policy posts_insert on public.posts for insert
  with check (
    author_id = auth.uid()
    and case when board = 'notice' then public.is_officer() else public.is_inner() end
  );

drop policy if exists posts_update on public.posts;
create policy posts_update on public.posts for update
  using ( author_id = auth.uid() or public.is_admin() );

drop policy if exists posts_delete on public.posts;
create policy posts_delete on public.posts for delete
  using ( author_id = auth.uid() or public.is_admin() );

-- ============================================================================
--  4. 의견함 — 익명 기본, 전체 공개, 댓글
--     별칭은 서버에서 강제로 채웁니다 (클라이언트가 위조할 수 없음)
-- ============================================================================
create table if not exists public.opinions (
  id         uuid primary key default gen_random_uuid(),
  cat        text not null default '일반 의견',
  body       text not null,
  alias      text not null default '',
  author_id  uuid not null default auth.uid() references auth.users on delete cascade,
  created_at timestamptz not null default now()
);
create index if not exists opinions_created_idx on public.opinions (created_at desc);

create table if not exists public.opinion_comments (
  id         uuid primary key default gen_random_uuid(),
  opinion_id uuid not null references public.opinions on delete cascade,
  body       text not null,
  alias      text not null default '',
  author_id  uuid not null default auth.uid() references auth.users on delete cascade,
  created_at timestamptz not null default now()
);
create index if not exists opinion_comments_op_idx on public.opinion_comments (opinion_id, created_at);

-- 별칭 자동 부여
create or replace function public.set_alias()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  new.alias := public.my_alias();
  return new;
end $$;

drop trigger if exists opinions_set_alias on public.opinions;
create trigger opinions_set_alias before insert on public.opinions
  for each row execute function public.set_alias();

drop trigger if exists opinion_comments_set_alias on public.opinion_comments;
create trigger opinion_comments_set_alias before insert on public.opinion_comments
  for each row execute function public.set_alias();

alter table public.opinions enable row level security;
alter table public.opinion_comments enable row level security;

drop policy if exists opinions_select on public.opinions;
create policy opinions_select on public.opinions for select using ( true );

drop policy if exists opinions_insert on public.opinions;
create policy opinions_insert on public.opinions for insert
  with check ( author_id = auth.uid() );

drop policy if exists opinions_delete on public.opinions;
create policy opinions_delete on public.opinions for delete
  using ( author_id = auth.uid() or public.is_admin() );

drop policy if exists opc_select on public.opinion_comments;
create policy opc_select on public.opinion_comments for select using ( true );

drop policy if exists opc_insert on public.opinion_comments;
create policy opc_insert on public.opinion_comments for insert
  with check ( author_id = auth.uid() );

drop policy if exists opc_delete on public.opinion_comments;
create policy opc_delete on public.opinion_comments for delete
  using ( author_id = auth.uid() or public.is_admin() );

-- ============================================================================
--  5. 결과보고서
-- ============================================================================
create table if not exists public.reports (
  id          uuid primary key default gen_random_uuid(),
  title       text not null,
  act_date    date not null,
  team        text default '',
  overview    text not null default '',
  content     text default '',
  result      text default '',
  improve     text default '',
  files       jsonb not null default '[]'::jsonb,   -- docs 버킷 경로
  status      text not null default '접수' check (status in ('접수','검토중','승인','반려')),
  officer_comment text default '',
  author_id   uuid not null default auth.uid() references auth.users on delete cascade,
  author_name text not null default '',
  created_at  timestamptz not null default now()
);
alter table public.reports enable row level security;

drop policy if exists reports_select on public.reports;
create policy reports_select on public.reports for select
  using ( author_id = auth.uid() or public.is_officer() );

drop policy if exists reports_insert on public.reports;
create policy reports_insert on public.reports for insert
  with check ( author_id = auth.uid() and public.is_inner() );

-- 담당관만 상태·코멘트를 바꿀 수 있습니다
drop policy if exists reports_update on public.reports;
create policy reports_update on public.reports for update
  using ( public.is_officer() ) with check ( public.is_officer() );

drop policy if exists reports_delete on public.reports;
create policy reports_delete on public.reports for delete
  using ( public.is_admin() );

-- ============================================================================
--  6. 활동비 정산 — 영수증은 본인과 혁신행정담당관만 열람
-- ============================================================================
create table if not exists public.expenses (
  id          uuid primary key default gen_random_uuid(),
  act_date    date not null,
  activity    text not null,
  item        text not null,
  amount      integer not null check (amount >= 0),
  pay_method  text default '개인카드',
  bank        text default '',
  contact     text default '',
  note        text default '',
  receipts    jsonb not null default '[]'::jsonb,   -- docs 버킷 경로 (비공개)
  status      text not null default '접수' check (status in ('접수','검토중','승인','반려')),
  officer_comment text default '',
  author_id   uuid not null default auth.uid() references auth.users on delete cascade,
  author_name text not null default '',
  created_at  timestamptz not null default now()
);
alter table public.expenses enable row level security;

-- 핵심 요구사항: 단원이 올린 영수증을 혁신행정담당관이 볼 수 있게, 그 외에는 못 보게
drop policy if exists expenses_select on public.expenses;
create policy expenses_select on public.expenses for select
  using ( author_id = auth.uid() or public.is_officer() );

drop policy if exists expenses_insert on public.expenses;
create policy expenses_insert on public.expenses for insert
  with check ( author_id = auth.uid() and public.is_inner() );

drop policy if exists expenses_update on public.expenses;
create policy expenses_update on public.expenses for update
  using ( public.is_officer() ) with check ( public.is_officer() );

drop policy if exists expenses_delete on public.expenses;
create policy expenses_delete on public.expenses for delete
  using ( public.is_admin() );

-- ============================================================================
--  7. 일정 (캘린더)
-- ============================================================================
-- end_date · color 는 50절에서 더했습니다. 새로 만드는 경우를 위해 여기에도
-- 함께 적어 둡니다. (이미 쓰고 있는 데이터베이스는 50절이 처리합니다)
create table if not exists public.events (
  id          uuid primary key default gen_random_uuid(),
  ev_date     date not null,                     -- 시작일
  end_date    date,                              -- 종료일(비우면 하루짜리)
  ev_time     text default '',
  title       text not null,
  place       text default '',
  descr       text default '',
  color       text not null default 'blue',      -- 달력 띠 색
  author_id   uuid not null default auth.uid() references auth.users on delete cascade,
  author_name text not null default '',
  created_at  timestamptz not null default now()
);
create index if not exists events_date_idx on public.events (ev_date);
alter table public.events enable row level security;

drop policy if exists events_select on public.events;
create policy events_select on public.events for select using ( true );   -- 누구나 열람

drop policy if exists events_insert on public.events;
create policy events_insert on public.events for insert
  with check ( author_id = auth.uid() and public.is_inner() );

-- 관리자 콘솔의 "일정 관리"는 담당관·관리자 모두 접근하는 화면이라
-- (admin.html MENUS: roles:['officer','admin']) 삭제/수정 권한도 그에 맞춥니다.
-- is_admin() 만 허용했을 때는 담당관이 남이 등록한 일정을 지우려 하면
-- 버튼은 보이는데 DB 정책에 막혀 조용히 실패했습니다.
drop policy if exists events_update on public.events;
create policy events_update on public.events for update
  using ( author_id = auth.uid() or public.is_officer() );

drop policy if exists events_delete on public.events;
create policy events_delete on public.events for delete
  using ( author_id = auth.uid() or public.is_officer() );

-- ============================================================================
--  8. 사이트 설정 / 새소리단 소개 (단일 행)
-- ============================================================================
create table if not exists public.site (
  id         int primary key default 1 check (id = 1),
  intro      jsonb not null default '{}'::jsonb,
  game_url   text default '',
  game_html  text default '',
  updated_at timestamptz not null default now()
);
insert into public.site (id) values (1) on conflict (id) do nothing;

alter table public.site enable row level security;

drop policy if exists site_select on public.site;
create policy site_select on public.site for select using ( true );

drop policy if exists site_update on public.site;
create policy site_update on public.site for update
  using ( public.is_admin() ) with check ( public.is_admin() );

-- ============================================================================
--  9. 프로필 RLS
--     단원 이상은 서로의 이름을 볼 수 있고, 권한 변경은 관리자만 가능합니다.
-- ============================================================================
alter table public.profiles enable row level security;

drop policy if exists profiles_select on public.profiles;
create policy profiles_select on public.profiles for select
  using ( id = auth.uid() or public.is_officer() );

drop policy if exists profiles_update_self on public.profiles;
create policy profiles_update_self on public.profiles for update
  using ( id = auth.uid() ) with check ( id = auth.uid() and role = public.my_role() );

drop policy if exists profiles_update_admin on public.profiles;
create policy profiles_update_admin on public.profiles for update
  using ( public.is_admin() ) with check ( public.is_admin() );

-- ============================================================================
-- 10. 파일 저장소 (Storage)
--     media : 소식·활동공유방 사진 (공개)
--     docs  : 영수증·보고서 첨부 (비공개 — 본인과 담당관만)
-- ============================================================================
insert into storage.buckets (id, name, public)
values ('media','media', true)
on conflict (id) do update set public = true;

insert into storage.buckets (id, name, public)
values ('docs','docs', false)
on conflict (id) do update set public = false;

-- 파일 경로는 항상  <폴더>/<올린사람 uid>/<파일명>  형태입니다.
-- owner 컬럼 대신 경로에서 소유자를 읽습니다 (owner 컬럼은 향후 제거 예정이라 안전하지 않음).
create or replace function public.storage_owner(object_name text)
returns uuid language sql immutable as $$
  select nullif((storage.foldername(object_name))[2], '')::uuid
$$;

-- media: 누구나 보기, 단원 이상만 업로드
drop policy if exists media_read on storage.objects;
create policy media_read on storage.objects for select
  using ( bucket_id = 'media' );

drop policy if exists media_write on storage.objects;
create policy media_write on storage.objects for insert
  with check (
    bucket_id = 'media' and public.is_inner()
    and public.storage_owner(name) = auth.uid()   -- 남의 폴더에 못 올림
  );

drop policy if exists media_delete on storage.objects;
create policy media_delete on storage.objects for delete
  using ( bucket_id = 'media'
          and (public.storage_owner(name) = auth.uid() or public.is_admin()) );

-- docs: 올린 본인과 혁신행정담당관·관리자만 열람  ★영수증 보호의 핵심
drop policy if exists docs_read on storage.objects;
create policy docs_read on storage.objects for select
  using ( bucket_id = 'docs'
          and (public.storage_owner(name) = auth.uid() or public.is_officer()) );

drop policy if exists docs_write on storage.objects;
create policy docs_write on storage.objects for insert
  with check (
    bucket_id = 'docs' and public.is_inner()
    and public.storage_owner(name) = auth.uid()
  );

drop policy if exists docs_delete on storage.objects;
create policy docs_delete on storage.objects for delete
  using ( bucket_id = 'docs'
          and (public.storage_owner(name) = auth.uid() or public.is_admin()) );

-- ============================================================================
-- 11. 실시간 반영 (선택) — 켜두면 다른 사람이 올린 글이 즉시 보입니다
-- ============================================================================
do $$
begin
  alter publication supabase_realtime add table public.posts;
exception when duplicate_object then null; end $$;
do $$
begin
  alter publication supabase_realtime add table public.opinions;
exception when duplicate_object then null; end $$;
do $$
begin
  alter publication supabase_realtime add table public.opinion_comments;
exception when duplicate_object then null; end $$;
do $$
begin
  alter publication supabase_realtime add table public.events;
exception when duplicate_object then null; end $$;
-- 권한이 바뀌면 해당 사용자 화면에 즉시 반영되도록
do $$
begin
  alter publication supabase_realtime add table public.profiles;
exception when duplicate_object then null; end $$;
-- 관리자 콘솔에서 소개·게임을 바꾸면 홈페이지에 즉시 반영되도록
do $$
begin
  alter publication supabase_realtime add table public.site;
exception when duplicate_object then null; end $$;

-- ============================================================================
-- 12. 첫 관리자 지정
--     회원가입을 한 번 한 뒤, 아래 줄의 이메일을 본인 것으로 바꿔 실행하세요.
-- ============================================================================
-- update public.profiles set role = 'admin', name = '운영 관리자'
--   where id = (select id from auth.users where email = 'you@example.com');

-- ---------------------------------------------------------------------------
--  의견함은 의견을 받기만 하는 공간입니다. 처리 상태는 두지 않습니다.
--  따라서 수정(update) 정책도 만들지 않습니다 — 남기기·읽기·삭제만 가능합니다.
--  (예전 버전에서 만들어진 것이 있다면 정리합니다)
-- ---------------------------------------------------------------------------
drop policy if exists opinions_update on public.opinions;

-- ---------------------------------------------------------------------------
--  조회수는 혁신행정담당관·운영 관리자만 볼 수 있습니다.
--  집계는 계속 쌓되(track_visit), 숫자를 읽는 것은 담당관 이상으로 제한합니다.
-- ---------------------------------------------------------------------------
create or replace function public.visit_stats()
returns json language sql stable security definer set search_path = public as $$
  select case when public.is_officer() then
    json_build_object(
      'today',      (select count(*) from public.visit_daily
                      where day = (now() at time zone 'Asia/Seoul')::date),
      'today_hits', (select coalesce(sum(hits), 0) from public.visit_daily
                      where day = (now() at time zone 'Asia/Seoul')::date),
      'week',       (select count(distinct ip_hash) from public.visit_daily
                      where day > (now() at time zone 'Asia/Seoul')::date - 7),
      'week_hits',  (select coalesce(sum(hits), 0) from public.visit_daily
                      where day > (now() at time zone 'Asia/Seoul')::date - 7),
      'month',      (select count(distinct ip_hash) from public.visit_daily
                      where day > (now() at time zone 'Asia/Seoul')::date - 30),
      'total',      (select count(*) from public.ip_alias),
      'hits',       (select coalesce(sum(visits), 0) from public.ip_alias)
    )
  else null end
$$;

-- 추이 그래프도 담당관 이상만
create or replace function public.visit_series(days int default 14)
returns table(d date, uniques bigint, hits bigint)
language sql stable security definer set search_path = public as $$
  select g::date, count(v.ip_hash), coalesce(sum(v.hits), 0)
    from generate_series(
           (now() at time zone 'Asia/Seoul')::date - (greatest(days,1) - 1),
           (now() at time zone 'Asia/Seoul')::date,
           interval '1 day') g
    left join public.visit_daily v on v.day = g::date
   where public.is_officer()
   group by g
   order by g
$$;

-- ============================================================================
--  13. 추가 컬럼 (나중에 붙인 기능들)
--      이미 있으면 그냥 넘어가므로 몇 번을 다시 실행해도 안전합니다.
-- ============================================================================

-- 정산 신청: 소속 팀 (결제수단은 더 이상 입력받지 않습니다)
alter table public.expenses add column if not exists team text default '';

-- 게시글 작성자 표기: 팀 또는 "혁신행정담당관", 그리고 소속청·부서
alter table public.posts add column if not exists author_team text default '';
alter table public.posts add column if not exists author_dept text default '';

-- ============================================================================
--  14. 익명 별칭 바로잡기
--
--  증상 : 서로 다른 사람이 똑같이 '새소리16' 을 받았습니다.
--
--  원인이 둘 있었고, 둘 다 같은 증상을 만듭니다.
--
--  (가) 사무실이 같으면 밖에서 보이는 IP 도 하나입니다.
--       지금까지는 '접속 IP' 로 사람을 구분했습니다. 그런데 같은 청·과에서
--       접속하면 IP 가 하나로 묶여 그 사무실 전체가 한 사람이 됩니다.
--       반대로 한 사람이 사무실에서 쓰다가 휴대폰 데이터로 옮기면 IP 가 바뀌어
--       다른 번호를 받습니다. IP 로는 사람을 제대로 나눌 수 없습니다.
--
--       -> 이 사이트는 처음 들어온 사람에게도 익명 계정을 자동으로 만들어 주고
--          그 계정이 브라우저에 그대로 남습니다. 그래서 '접속 계정' 을 기준으로
--          바꿉니다. 계정이 없을 때만 예전처럼 IP 를 씁니다.
--
--  (나) 번호를 '지금까지 최대 번호 + 1' 로 뽑고 있었습니다.
--       두 사람이 거의 동시에 처음 들어오면 둘 다 최대값을 15 로 읽고
--       둘 다 16 번을 가져갑니다. 번호에 중복 금지가 없어 그대로 저장됩니다.
--
--       -> 번호를 시퀀스에서 뽑고 번호 자체에 중복 금지를 겁니다.
--          시퀀스는 동시에 불러도 같은 값을 두 번 주지 않습니다.
--
--  방문자 수 집계는 예전처럼 IP 기준으로 둡니다(별칭과 목적이 다릅니다).
--  이 절은 여러 번 다시 실행해도 안전합니다.
-- ============================================================================

-- 별칭 번호 발급기. 동시에 여러 명이 요청해도 같은 번호가 나오지 않습니다.
create sequence if not exists public.alias_seq;

-- 별칭 명부. 방문자 집계용 ip_alias 와 목적이 달라 표를 나눴습니다.
--   key_hash : 누구인지 가린 값(계정 id 또는 IP 를 되돌릴 수 없게 해시한 것)
--   n        : 별칭 번호. unique 라 두 사람이 같은 번호를 가질 수 없습니다.
create table if not exists public.alias_no (
  key_hash   text primary key,
  n          int  not null unique,
  created_at timestamptz not null default now()
);
alter table public.alias_no enable row level security;
-- 클라이언트는 이 표를 직접 읽거나 쓸 수 없습니다. 아래 함수로만 접근합니다.

-- 별칭 기준 신원 — 계정을 먼저 보고, 계정이 없을 때만 IP 를 봅니다.
create or replace function public.alias_hash()
returns text language sql stable security definer set search_path = public, extensions as $$
  select encode(extensions.digest(
    coalesce(auth.uid()::text, public.client_ip(), 'unknown') || '::saesori-alias', 'sha256'), 'hex')
$$;

-- 번호 발급. 처음 보는 사람이면 시퀀스에서 새 번호를 꺼내 줍니다.
create or replace function public.alias_n(h text)
returns int language plpgsql security definer set search_path = public as $$
declare num int;
begin
  select n into num from public.alias_no where key_hash = h;
  if num is null then
    insert into public.alias_no(key_hash, n) values (h, nextval('public.alias_seq'))
    on conflict (key_hash) do nothing;
    select n into num from public.alias_no where key_hash = h;
  end if;
  return num;
end $$;

-- 이미 쓰인 번호 다음부터 발급되도록 시작점을 맞춥니다.
-- 옛 글의 '새소리16' 과 새로 들어온 사람의 번호가 겹치면 안 되기 때문입니다.
-- setval 은 0 을 받지 못하므로 '최대값 + 1, 아직 안 쓴 상태' 로 지정합니다.
do $$
declare m int; cur bigint;
begin
  select greatest(
    coalesce((select max(n) from public.alias_no), 0),
    coalesce((select max(n) from public.ip_alias), 0),
    coalesce((select max(nullif(regexp_replace(alias, '[^0-9]', '', 'g'), ''))::int
                from public.opinions), 0),
    coalesce((select max(nullif(regexp_replace(alias, '[^0-9]', '', 'g'), ''))::int
                from public.opinion_comments), 0)
  ) into m;
  -- 이미 더 앞서 있으면 되돌리지 않습니다(다시 실행해도 번호가 되감기지 않게)
  select last_value into cur from public.alias_seq;
  if cur < m + 1 then
    perform setval('public.alias_seq', m + 1, false);
  end if;
end $$;

-- 별칭 만들기 — 앞으로 올라오는 글은 이 함수로 이름이 붙습니다.
create or replace function public.my_alias()
returns text language plpgsql security definer set search_path = public as $$
begin
  return '새소리' || public.alias_n(public.alias_hash());
end $$;
grant execute on function public.my_alias() to anon, authenticated;

-- 이미 올라온 글·댓글의 별칭도 계정 기준으로 다시 매깁니다.
-- 같은 사람이 쓴 글은 같은 번호로, 다른 사람이 쓴 글은 다른 번호로 갈라집니다.
-- author_id 가 비어 있는 글은 누가 썼는지 알 수 없으므로 손대지 않습니다.
do $$
declare uid uuid; h text; num int;
begin
  for uid in
    select author_id from public.opinions where author_id is not null
    union
    select author_id from public.opinion_comments where author_id is not null
  loop
    h   := encode(extensions.digest(uid::text || '::saesori-alias', 'sha256'), 'hex');
    num := public.alias_n(h);
    update public.opinions         set alias = '새소리' || num where author_id = uid;
    update public.opinion_comments set alias = '새소리' || num where author_id = uid;
  end loop;
end $$;

-- 예전 IP 명부에 남아 있던 중복 번호도 정리합니다(방문자 수에는 영향 없음).
-- 같은 번호를 가진 행 중 먼저 만들어진 것만 남기고 나머지에 새 번호를 줍니다.
-- 고칠 대상을 먼저 배열에 담아 둡니다 — 훑는 도중에 같은 표를 고치면
-- 어디까지 봤는지가 흔들릴 수 있기 때문입니다.
do $$
declare dup text[]; k text;
begin
  select coalesce(array_agg(a.ip_hash), '{}'::text[])
    into dup
    from public.ip_alias a
   where exists (select 1 from public.ip_alias b
                  where b.n = a.n and b.ip_hash <> a.ip_hash
                    and (b.created_at, b.ip_hash) < (a.created_at, a.ip_hash));
  foreach k in array dup loop
    update public.ip_alias set n = nextval('public.alias_seq') where ip_hash = k;
  end loop;
end $$;

-- 중복 금지를 겁니다. 혹시 위에서 못 잡은 중복이 남아 있어도 이 한 줄 때문에
-- schema.sql 전체가 되돌아가면 곤란하므로, 실패하면 알림만 남기고 넘어갑니다.
-- (별칭은 아래 alias_no 표에서 나오므로 이 인덱스가 없어도 별칭은 안 겹칩니다)
do $$
begin
  create unique index if not exists ip_alias_n_key on public.ip_alias(n);
exception when others then
  raise notice 'ip_alias 번호에 중복이 남아 있어 중복 금지를 걸지 못했습니다: %', sqlerrm;
end $$;

-- 방문자 집계용 번호 발급도 시퀀스로 바꿔 같은 번호가 두 번 나오지 않게 합니다.
create or replace function public.visitor_no(h text)
returns int language plpgsql security definer set search_path = public as $$
declare num int;
begin
  select n into num from public.ip_alias where ip_hash = h;
  if num is null then
    insert into public.ip_alias(ip_hash, n) values (h, nextval('public.alias_seq'))
    on conflict (ip_hash) do nothing;
    select n into num from public.ip_alias where ip_hash = h;
  end if;
  return num;
end $$;

-- ---------------------------------------------------------------------------
--  점검용 — 실행 후 확인해 보고 싶을 때 아래를 SQL Editor 에 따로 붙여 넣으세요.
--
--  -- 같은 번호를 두 사람이 쓰고 있는지 (0줄이면 정상)
--  select n, count(*) from public.alias_no group by n having count(*) > 1;
--
--  -- 지금 의견함에 붙어 있는 별칭 (서로 다른 사람이면 번호가 달라야 합니다)
--  select alias, author_id, created_at from public.opinions order by created_at;
-- ---------------------------------------------------------------------------

-- ============================================================================
--  15. 익명 접속은 회원 명부에 넣지 않기
--
--  이 사이트는 로그인하지 않은 사람에게도 익명 계정을 자동으로 만들어 줍니다
--  (글을 못 써도 화면은 볼 수 있어야 하고, 의견함 별칭도 그 계정으로 나눕니다).
--  그런데 auth.users 에 한 줄 생길 때마다 profiles 에도 한 줄이 생기다 보니,
--  관리자 콘솔 '회원 · 권한 관리' 명부가 이름 없는 익명 접속으로 가득 찹니다.
--
--  -> 앞으로는 익명 계정이면 profiles 를 만들지 않습니다.
--     화면 쪽은 이미 프로필이 없어도 '방문자' 로 처리하게 되어 있어 문제없습니다.
--     이미 쌓여 있던 익명 프로필도 아래에서 지웁니다.
--
--  지우는 대상은 세 조건을 모두 만족하는 행뿐입니다.
--    · 권한이 '일반 방문자' 이고           (단원·담당관·관리자는 절대 안 지웁니다)
--    · 이름이 비어 있고                    (가입할 때 이름은 필수라 가입자는 이름이 있습니다)
--    · auth.users 에서 익명으로 표시된 계정
--  profiles 를 참조하는 다른 표가 없어서 지워도 다른 자료는 그대로입니다.
-- ============================================================================

create or replace function public.handle_new_user()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  -- 익명 계정이면 회원 명부에 넣지 않습니다.
  -- to_jsonb 로 꺼내는 이유: is_anonymous 칸이 없는 예전 프로젝트에서도 오류가 안 나게.
  if coalesce((to_jsonb(new) ->> 'is_anonymous')::boolean, false) then
    return new;
  end if;

  insert into public.profiles (id, name)
  values (new.id, coalesce(new.raw_user_meta_data->>'name', ''))
  on conflict (id) do nothing;
  return new;
end $$;

-- 이미 쌓여 있던 익명 프로필 정리
delete from public.profiles p
 where p.role = 'visitor'
   and coalesce(p.name, '') = ''
   and exists (
     select 1 from auth.users u
      where u.id = p.id
        and coalesce((to_jsonb(u) ->> 'is_anonymous')::boolean, false)
   );

-- ============================================================================
--  16. 의견함 '공감해요'
--
--  한 계정이 한 의견에 한 번만 누를 수 있습니다(다시 누르면 취소).
--  기본키가 (의견, 사람) 이라 같은 사람이 두 번 저장되는 것 자체가 막힙니다.
--
--  누가 눌렀는지는 남에게 보이지 않게 했습니다.
--  의견함이 익명인데 '누가 어디에 공감했는지' 가 보이면 익명이 아니게 됩니다.
--    · 공감 표는 '내가 누른 것' 만 읽을 수 있습니다 (하트를 칠할지 판단용)
--    · 전체 개수는 opinions.likes 칸에 숫자로만 쌓아 두고 그걸 보여 줍니다
-- ============================================================================

alter table public.opinions add column if not exists likes int not null default 0;

create table if not exists public.opinion_likes (
  opinion_id uuid not null references public.opinions on delete cascade,
  user_id    uuid not null default auth.uid() references auth.users on delete cascade,
  created_at timestamptz not null default now(),
  primary key (opinion_id, user_id)          -- 한 사람이 한 의견에 한 번만
);
alter table public.opinion_likes enable row level security;

drop policy if exists oplike_select on public.opinion_likes;
create policy oplike_select on public.opinion_likes for select
  using ( user_id = auth.uid() );            -- 내가 누른 것만 보입니다

drop policy if exists oplike_insert on public.opinion_likes;
create policy oplike_insert on public.opinion_likes for insert
  with check ( user_id = auth.uid() );

drop policy if exists oplike_delete on public.opinion_likes;
create policy oplike_delete on public.opinion_likes for delete
  using ( user_id = auth.uid() );            -- 자기가 누른 것만 취소

-- 공감 개수를 opinions.likes 에 반영합니다.
-- security definer 로 두어 공감 표를 못 읽는 사람도 개수는 정확히 쌓이게 합니다.
create or replace function public.bump_like()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  if tg_op = 'INSERT' then
    update public.opinions set likes = likes + 1 where id = new.opinion_id;
    return new;
  else
    update public.opinions set likes = greatest(likes - 1, 0) where id = old.opinion_id;
    return old;
  end if;
end $$;

drop trigger if exists opinion_likes_bump on public.opinion_likes;
create trigger opinion_likes_bump
  after insert or delete on public.opinion_likes
  for each row execute function public.bump_like();

-- 이미 눌린 공감이 있다면 개수를 다시 세어 맞춥니다(다시 실행해도 안전).
update public.opinions o
   set likes = (select count(*) from public.opinion_likes l where l.opinion_id = o.id);

-- ============================================================================
--  17. 댓글에도 '공감해요'
--      16절 의견 공감과 똑같은 방식입니다.
--      한 계정이 한 댓글에 한 번만, 누가 눌렀는지는 남에게 보이지 않습니다.
-- ============================================================================

alter table public.opinion_comments add column if not exists likes int not null default 0;

create table if not exists public.comment_likes (
  comment_id uuid not null references public.opinion_comments on delete cascade,
  user_id    uuid not null default auth.uid() references auth.users on delete cascade,
  created_at timestamptz not null default now(),
  primary key (comment_id, user_id)          -- 한 사람이 한 댓글에 한 번만
);
alter table public.comment_likes enable row level security;

drop policy if exists cmtlike_select on public.comment_likes;
create policy cmtlike_select on public.comment_likes for select
  using ( user_id = auth.uid() );            -- 내가 누른 것만 보입니다

drop policy if exists cmtlike_insert on public.comment_likes;
create policy cmtlike_insert on public.comment_likes for insert
  with check ( user_id = auth.uid() );

drop policy if exists cmtlike_delete on public.comment_likes;
create policy cmtlike_delete on public.comment_likes for delete
  using ( user_id = auth.uid() );

create or replace function public.bump_comment_like()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  if tg_op = 'INSERT' then
    update public.opinion_comments set likes = likes + 1 where id = new.comment_id;
    return new;
  else
    update public.opinion_comments set likes = greatest(likes - 1, 0) where id = old.comment_id;
    return old;
  end if;
end $$;

drop trigger if exists comment_likes_bump on public.comment_likes;
create trigger comment_likes_bump
  after insert or delete on public.comment_likes
  for each row execute function public.bump_comment_like();

-- 개수를 다시 세어 맞춥니다(다시 실행해도 안전).
update public.opinion_comments c
   set likes = (select count(*) from public.comment_likes l where l.comment_id = c.id);

-- ============================================================================
--  18. 정산 입금 계좌를 칸 세 개로
--
--  전에는 bank 칸 하나에 "은행 / 계좌번호 / 예금주" 를 몰아 적었습니다.
--  담당관이 그 값을 보고 그대로 이체하는데, 한 줄에 붙어 있으면
--  계좌번호만 골라 복사하기가 번거롭습니다.
--
--  이제 bank 는 은행명만 담고, 계좌번호와 예금주는 새 칸에 따로 담습니다.
--  칸을 나누기 전에 올라온 신청서는 bank 에 다 적혀 있는데,
--  화면에서는 적힌 그대로 보여 주므로 옛 신청서도 그대로 읽힙니다.
-- ============================================================================

alter table public.expenses add column if not exists acct_no text default '';
alter table public.expenses add column if not exists holder  text default '';

-- ============================================================================
--  19. 댓글에 대댓글(답글)
--
--  댓글 표에 '어느 댓글에 달린 답글인지' 를 적는 칸 하나만 더합니다.
--  비어 있으면 원래 댓글, 값이 있으면 그 댓글에 달린 답글입니다.
--  원래 댓글을 지우면 거기 달린 답글도 함께 지워집니다(on delete cascade).
--
--  답글도 결국 같은 표의 댓글이라, 16·17절에서 만든 공감 기능이 그대로 됩니다.
--  별칭을 붙이는 방식도 기존 댓글과 같습니다.
-- ============================================================================

alter table public.opinion_comments
  add column if not exists parent_id uuid references public.opinion_comments(id) on delete cascade;

create index if not exists opinion_comments_parent_idx
  on public.opinion_comments (parent_id, created_at);

-- ============================================================================
--  20. '활동' 게시판 — 일반 직원(방문자)도 읽을 수 있게
--
--  게시판을 늘리려면 두 군데를 같이 풀어야 합니다.
--    ① 게시판 이름 목록 : posts.board 에 들어갈 수 있는 값이 정해져 있어서,
--                        'activity' 를 넣지 않으면 글 저장 자체가 거절됩니다.
--    ② 읽기 권한        : 지금까지는 '소식' 만 누구나 읽고 나머지는 단원 이상만
--                        읽을 수 있었습니다. '활동' 도 누구나 읽게 엽니다.
--  글쓰기 권한은 그대로입니다. 공지사항은 담당관 이상, 나머지(활동 포함)는 단원 이상.
-- ============================================================================

-- ① 게시판 이름 목록 다시 걸기
--    원래 규칙의 이름을 몰라도 되도록, posts 에 걸린 규칙 중 board 를 검사하는
--    것을 찾아 지우고 새로 겁니다. 다시 실행해도 같은 결과가 됩니다.
do $$
declare c text;
begin
  for c in
    select conname from pg_constraint
     where conrelid = 'public.posts'::regclass
       and contype  = 'c'
       and pg_get_constraintdef(oid) ilike '%board%'
  loop
    execute format('alter table public.posts drop constraint %I', c);
  end loop;
end $$;

alter table public.posts add constraint posts_board_check
  check (board in ('news','notice','free','share','activity'));

-- ② 읽기 권한 — 소식과 활동은 누구나, 나머지는 단원 이상
drop policy if exists posts_select on public.posts;
create policy posts_select on public.posts for select
  using ( board in ('news','activity') or public.is_inner() );

-- ============================================================================
--  21. '활동' 게시판을 1~6팀 게시판으로 나누기
--
--  글마다 '몇 팀 게시판에 올린 글인지' 를 번호로 적는 칸을 더합니다.
--  팀 순서는 소개 페이지에 등록된 팀 순서와 같습니다(1팀 = 첫 번째 팀).
--
--  이름이 아니라 번호로 적는 이유: 소개 페이지에서 팀 이름을 고쳐도
--  이미 쓴 글이 엉뚱한 팀으로 가거나 어느 팀에도 안 보이게 되는 일이 없습니다.
--  활동 게시판이 아닌 글은 이 칸을 비워 둡니다.
-- ============================================================================

alter table public.posts add column if not exists team_no int;
create index if not exists posts_activity_team_idx
  on public.posts (team_no, created_at desc) where board = 'activity';

-- ============================================================================
--  22. 회원 삭제 (운영 관리자만) — 계정만 지우고 그 사람이 남긴 기록은 보존
--
--  지금까지는 계정을 지우면 그 사람이 쓴 게시글·의견·댓글·일정·결과보고서·
--  활동비 정산이 전부 함께 지워지게 걸려 있었습니다(on delete cascade).
--  정산·보고서처럼 나중에 확인해야 하는 기록이 사라지면 안 되므로 바꿉니다.
--
--  ① 기록을 담는 표 6개의 author_id 를 '계정이 지워지면 비워 두기'
--     (on delete set null) 로 바꿉니다. 글에는 작성자 이름(author_name)이
--     따로 적혀 있어서 계정이 없어져도 누가 썼는지는 그대로 보입니다.
--     주인이 없어진 글은 담당관·관리자만 고치거나 지울 수 있습니다.
--  ② 운영 관리자만 부를 수 있는 삭제 함수를 만듭니다.
--     브라우저에는 계정 삭제 권한(서비스 키)을 절대 두지 않고, 데이터베이스
--     안에서 '부른 사람이 운영 관리자인지' 를 확인한 뒤에만 지웁니다.
--
--  공감(좋아요) 기록은 그대로 함께 지워집니다 — 그만큼 공감 수가 1씩 줄어듭니다.
--  위쪽 create table 들에는 옛 규칙(not null, cascade)이 적혀 있지만,
--  이 절이 뒤에 실행되며 덮어씁니다.
-- ============================================================================

-- ① 기록 보존으로 바꾸기
do $$
declare t text; c record;
begin
  foreach t in array array['posts','opinions','opinion_comments','reports','expenses','events'] loop
    -- 계정이 지워지면 비워 둘 수 있게 '반드시 채움' 을 풉니다
    execute format('alter table public.%I alter column author_id drop not null', t);
    -- 이 표에서 auth.users 를 가리키는 규칙을 찾아 지우고
    for c in
      select conname from pg_constraint
       where conrelid  = format('public.%I', t)::regclass
         and contype   = 'f'
         and confrelid = 'auth.users'::regclass
    loop
      execute format('alter table public.%I drop constraint %I', t, c.conname);
    end loop;
    -- '계정이 지워지면 비워 두기' 로 다시 겁니다
    execute format(
      'alter table public.%I add constraint %I foreign key (author_id) references auth.users(id) on delete set null',
      t, t || '_author_id_fkey');
  end loop;
end $$;

-- ② 회원 삭제 함수 — 운영 관리자만, 자기 자신은 못 지움
create or replace function public.admin_delete_user(target uuid)
returns text language plpgsql security definer set search_path = public as $$
begin
  if not public.is_admin()   then return 'forbidden'; end if;   -- 운영 관리자만
  if target is null          then return 'no-target'; end if;
  if target = auth.uid()     then return 'self';      end if;   -- 본인 삭제 금지(관리자가 0명이 되는 것 방지)

  -- 안전장치: 기록을 담는 표 중에 아직 '계정과 함께 지우기' 로 걸린 곳이 하나라도 있으면
  -- 지우지 않습니다. ① 이 어떤 이유로든 반영되지 않았을 때 기록이 날아가는 일을 막습니다.
  if exists (
    select 1 from pg_constraint
     where contype = 'f'
       and confrelid = 'auth.users'::regclass
       and confdeltype = 'c'                                 -- c = cascade
       and conrelid in ('public.posts'::regclass, 'public.opinions'::regclass,
                        'public.opinion_comments'::regclass, 'public.reports'::regclass,
                        'public.expenses'::regclass, 'public.events'::regclass)
  ) then
    return 'records-not-protected';
  end if;

  delete from auth.users where id = target;
  if not found then return 'not-found'; end if;
  return 'ok';
exception when others then
  return 'error: ' || sqlerrm;
end $$;

revoke all on function public.admin_delete_user(uuid) from public, anon;
grant execute on function public.admin_delete_user(uuid) to authenticated;

-- ============================================================================
--  23. 투표 게시판 (카카오톡 투표처럼)
--
--  · 누구나 볼 수 있습니다.
--  · 투표 만들기: 가입해서 로그인한 사람 (일반 직원·단원 모두). 익명 방문자는
--    만들 수 없습니다(아무나 마구 만드는 것을 막기 위해).
--  · 투표 하기  : 익명 투표는 누구나(로그인 안 해도), 실명 투표는 로그인한 사람만.
--  · 한 사람 한 표. 마감 전에는 다시 투표해서 고를 수 있습니다.
--
--  익명 투표는 '누가 무엇을 골랐는지' 를 투표한 본인 말고는 아무도 볼 수 없습니다.
--  관리자도 화면에서는 볼 수 없고, 사람들에게는 항목별 표 수만 보여 줍니다.
--  실명 투표는 투표할 때 서버가 계정의 이름을 붙이므로 이름을 꾸며 넣을 수 없습니다.
--
--  회원이 삭제되면 그 사람이 올린 투표는 남고(작성자 이름 그대로), 그 사람이 던진
--  표는 함께 지워져 표 수가 그만큼 줄어듭니다(공감과 같은 방식).
-- ============================================================================

create table if not exists public.polls (
  id          uuid primary key default gen_random_uuid(),
  title       text not null,
  options     text[] not null,                     -- 항목들 (2~10개)
  multi       boolean not null default false,      -- 복수 선택
  anonymous   boolean not null default true,       -- 익명 투표 (끄면 실명)
  closes_at   timestamptz,                         -- 마감 시각 (비우면 직접 마감할 때까지)
  closed      boolean not null default false,      -- 만든 사람이 직접 마감
  author_id   uuid default auth.uid() references auth.users on delete set null,
  author_name text not null default '',
  created_at  timestamptz not null default now(),
  constraint polls_options_count check (array_length(options, 1) between 2 and 10)
);
create index if not exists polls_created_idx on public.polls (created_at desc);

create table if not exists public.poll_ballots (
  poll_id    uuid not null references public.polls on delete cascade,
  user_id    uuid not null default auth.uid() references auth.users on delete cascade,
  choices    int[] not null,                       -- 고른 항목 번호 (0부터)
  voter_name text not null default '',             -- 실명 투표일 때만 서버가 채움
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  primary key (poll_id, user_id)                   -- 한 사람 한 표
);

alter table public.polls        enable row level security;
alter table public.poll_ballots enable row level security;

-- 가입한 계정인가? (익명 방문자 계정이 아닌가)
create or replace function public.is_member_account()
returns boolean language sql stable as $$
  select auth.uid() is not null
     and not coalesce((auth.jwt() ->> 'is_anonymous')::boolean, false)
$$;

drop policy if exists polls_select on public.polls;
create policy polls_select on public.polls for select using ( true );

drop policy if exists polls_insert on public.polls;
create policy polls_insert on public.polls for insert
  with check ( public.is_member_account() and author_id = auth.uid() );

drop policy if exists polls_update on public.polls;            -- 마감하기
create policy polls_update on public.polls for update
  using ( author_id = auth.uid() or public.is_admin() );

drop policy if exists polls_delete on public.polls;
create policy polls_delete on public.polls for delete
  using ( author_id = auth.uid() or public.is_admin() );

-- 표: 내 표는 언제나, 실명 투표의 표는 모두에게 보입니다(누가 뭘 골랐는지 보여 주려고).
--     익명 투표의 남의 표는 아무도 못 봅니다.
drop policy if exists ballots_select on public.poll_ballots;
create policy ballots_select on public.poll_ballots for select
  using ( user_id = auth.uid()
          or exists (select 1 from public.polls p where p.id = poll_id and not p.anonymous) );

drop policy if exists ballots_insert on public.poll_ballots;
create policy ballots_insert on public.poll_ballots for insert with check ( user_id = auth.uid() );

drop policy if exists ballots_update on public.poll_ballots;
create policy ballots_update on public.poll_ballots for update using ( user_id = auth.uid() );

drop policy if exists ballots_delete on public.poll_ballots;
create policy ballots_delete on public.poll_ballots for delete using ( user_id = auth.uid() );

-- 표를 넣거나 바꿀 때 서버에서 확인합니다 (화면을 거치지 않고 보내도 똑같이 막힙니다)
create or replace function public.check_ballot()
returns trigger language plpgsql security definer set search_path = public as $$
declare p public.polls; n int; nm text;
begin
  select * into p from public.polls where id = new.poll_id;
  if not found then raise exception '없는 투표입니다'; end if;
  if p.closed or (p.closes_at is not null and p.closes_at <= now()) then
    raise exception '마감된 투표입니다';
  end if;

  n := array_length(p.options, 1);
  if new.choices is null or coalesce(array_length(new.choices, 1), 0) = 0 then
    raise exception '항목을 하나 이상 골라 주세요';
  end if;
  if (select count(*) from unnest(new.choices) c where c < 0 or c >= n) > 0 then
    raise exception '없는 항목이 들어 있습니다';
  end if;
  if (select count(distinct c) from unnest(new.choices) c) <> array_length(new.choices, 1) then
    raise exception '같은 항목을 두 번 고를 수 없습니다';
  end if;
  if not p.multi and array_length(new.choices, 1) <> 1 then
    raise exception '이 투표는 하나만 고를 수 있습니다';
  end if;

  if p.anonymous then
    new.voter_name := '';                           -- 익명 투표는 이름을 아예 남기지 않습니다
  else
    if not public.is_member_account() then
      raise exception '실명 투표는 로그인한 회원만 참여할 수 있습니다';
    end if;
    select name into nm from public.profiles where id = auth.uid();
    if coalesce(trim(nm), '') = '' then
      raise exception '이름이 등록된 계정만 실명 투표에 참여할 수 있습니다';
    end if;
    new.voter_name := trim(nm);                     -- 이름은 서버가 붙입니다(꾸밀 수 없음)
  end if;

  new.user_id    := auth.uid();
  new.updated_at := now();
  return new;
end $$;

drop trigger if exists poll_ballots_check on public.poll_ballots;
create trigger poll_ballots_check before insert or update on public.poll_ballots
  for each row execute function public.check_ballot();

-- 결과 — 항목별 표 수와 참여 인원만 돌려줍니다(익명 투표도 이 숫자는 모두에게 공개)
create or replace function public.poll_results()
returns table(poll_id uuid, tally int[], voters int)
language sql stable security definer set search_path = public as $$
  select p.id,
         array(select (select count(*) from public.poll_ballots b
                        where b.poll_id = p.id and (i - 1) = any(b.choices))::int
                 from generate_series(1, array_length(p.options, 1)) i
                order by i),
         (select count(*)::int from public.poll_ballots b where b.poll_id = p.id)
    from public.polls p
$$;
grant execute on function public.poll_results() to anon, authenticated;

-- 투표를 올린 뒤에는 항목·익명 여부·복수 선택을 바꿀 수 없게 합니다.
-- 특히 '익명 → 실명' 으로 바꾸면 이미 익명으로 들어온 표가 드러날 수 있어서 막습니다.
-- (마감하기, 마감 시각 조정만 허용. 작성자 계정이 삭제되어 author_id 가 비워지는 것도 허용)
create or replace function public.guard_poll_update()
returns trigger language plpgsql as $$
begin
  if new.anonymous is distinct from old.anonymous
     or new.options is distinct from old.options
     or new.multi   is distinct from old.multi
     or (new.author_id is distinct from old.author_id and new.author_id is not null) then
    raise exception '투표를 올린 뒤에는 항목과 익명 여부를 바꿀 수 없습니다';
  end if;
  return new;
end $$;

drop trigger if exists polls_guard on public.polls;
create trigger polls_guard before update on public.polls
  for each row execute function public.guard_poll_update();

-- ============================================================================
--  24. 투표 항목 사진
--
--  · 투표를 만들 때 항목마다 사진을 한 장씩 붙일 수 있습니다(안 붙여도 됩니다).
--  · 사진은 공개 저장소 media 의  polls/<올린 사람 uid>/  폴더에 올라갑니다.
--    투표는 누구나 보는 게시판이라 사진도 공개입니다.
--    (영수증·보고서가 들어 있는 비공개 저장소 docs 와는 완전히 다른 곳입니다)
--  · 일반 직원도 투표를 만들 수 있으므로, 가입한 회원이면 polls 폴더의
--    jpg 사진만 올릴 수 있게 좁게 열어 둡니다. 다른 폴더는 지금처럼 단원 이상만.
--  · 투표를 올린 뒤에는 항목 사진도 바꿀 수 없습니다(투표 도중 사진 바꿔치기 방지).
-- ============================================================================

-- 항목별 사진 경로. 항목 순서와 같고, 사진이 없는 항목은 '' 입니다.
alter table public.polls add column if not exists option_images text[] not null default '{}';

-- 사진 칸 수는 0(사진 없는 투표)이거나 항목 수와 같아야 합니다.
do $$
begin
  if not exists (select 1 from pg_constraint where conname = 'polls_option_images_count') then
    alter table public.polls add constraint polls_option_images_count
      check (cardinality(option_images) = 0 or cardinality(option_images) = cardinality(options));
  end if;
end $$;

-- 가입한 회원: media 저장소의  polls/<내 uid>/…jpg  에만 올릴 수 있습니다.
-- (정책이 여러 개면 하나만 맞아도 되므로, 단원의 기존 업로드 권한은 그대로입니다)
drop policy if exists media_write_polls on storage.objects;
create policy media_write_polls on storage.objects for insert
  with check (
    bucket_id = 'media'
    and (storage.foldername(name))[1] = 'polls'
    and public.is_member_account()
    and public.storage_owner(name) = auth.uid()   -- 남의 폴더에 못 올림
    and lower(name) like '%.jpg'
  );

-- 23절의 '올린 뒤에는 못 바꿈' 규칙에 항목 사진을 더합니다.
create or replace function public.guard_poll_update()
returns trigger language plpgsql as $$
begin
  if new.anonymous is distinct from old.anonymous
     or new.options       is distinct from old.options
     or new.option_images is distinct from old.option_images
     or new.multi         is distinct from old.multi
     or (new.author_id is distinct from old.author_id and new.author_id is not null) then
    raise exception '투표를 올린 뒤에는 항목과 익명 여부를 바꿀 수 없습니다';
  end if;
  return new;
end $$;

-- ============================================================================
--  25. 밸런스 게임 (투표 게시판 안의 'A vs B' 코너)
--
--  · 투표와 같은 표·같은 규칙(한 사람 한 표, 익명/실명, 마감)을 그대로 씁니다.
--    다른 점은 종류(kind)가 'balance' 이고, 선택지가 딱 두 개(A·B)라는 것뿐입니다.
--  · 올린 뒤에는 종류도 바꿀 수 없습니다(23·24절 규칙에 더함).
-- ============================================================================

alter table public.polls add column if not exists kind text not null default 'poll';

do $$
begin
  -- 종류는 '투표(poll)' 아니면 '밸런스 게임(balance)'
  if not exists (select 1 from pg_constraint where conname = 'polls_kind_check') then
    alter table public.polls add constraint polls_kind_check check (kind in ('poll', 'balance'));
  end if;
  -- 밸런스 게임은 선택지 두 개, 하나만 고르기
  if not exists (select 1 from pg_constraint where conname = 'polls_balance_shape') then
    alter table public.polls add constraint polls_balance_shape
      check (kind <> 'balance' or (cardinality(options) = 2 and not multi));
  end if;
end $$;

create or replace function public.guard_poll_update()
returns trigger language plpgsql as $$
begin
  if new.anonymous is distinct from old.anonymous
     or new.options       is distinct from old.options
     or new.option_images is distinct from old.option_images
     or new.kind          is distinct from old.kind
     or new.multi         is distinct from old.multi
     or (new.author_id is distinct from old.author_id and new.author_id is not null) then
    raise exception '투표를 올린 뒤에는 항목과 익명 여부를 바꿀 수 없습니다';
  end if;
  return new;
end $$;

-- ============================================================================
--  26. 의견함 조회수  (※ 2026-10-22 부터 화면에서는 쓰지 않습니다)
--
--  의견함을 간단하게 보려고 조회수 표시를 뺐습니다. 아래 표와 칸은 그대로 두어도
--  아무 일도 일어나지 않습니다(쌓인 숫자만 남아 있습니다). 다시 보여 주고 싶으면
--  화면 쪽만 되살리면 됩니다.
--
--  의견을 열어 본 사람 수입니다. 같은 사람이 여러 번 열어도 1로 셉니다.
--  16절 '공감해요' 와 똑같은 방식이라, 누가 봤는지는 남에게 보이지 않습니다.
--  익명 의견함이라 '누가 어떤 의견을 봤는지' 가 보이면 익명이 아니게 되기 때문입니다.
--    · 본 기록은 '내가 본 것' 만 읽을 수 있고
--    · 전체 개수는 opinions.views 칸에 숫자로만 쌓아 그것만 보여 줍니다
-- ============================================================================

alter table public.opinions add column if not exists views int not null default 0;

create table if not exists public.opinion_views (
  opinion_id uuid not null references public.opinions on delete cascade,
  user_id    uuid not null default auth.uid() references auth.users on delete cascade,
  created_at timestamptz not null default now(),
  primary key (opinion_id, user_id)          -- 한 사람은 한 의견에 한 번만 셉니다
);
alter table public.opinion_views enable row level security;

drop policy if exists opview_select on public.opinion_views;
create policy opview_select on public.opinion_views for select
  using ( user_id = auth.uid() );            -- 내가 본 것만 보입니다

drop policy if exists opview_insert on public.opinion_views;
create policy opview_insert on public.opinion_views for insert
  with check ( user_id = auth.uid() );

-- 조회 개수를 opinions.views 에 반영합니다(공감과 같은 방식).
create or replace function public.bump_view()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  update public.opinions set views = views + 1 where id = new.opinion_id;
  return new;
end $$;

drop trigger if exists opinion_views_bump on public.opinion_views;
create trigger opinion_views_bump
  after insert on public.opinion_views
  for each row execute function public.bump_view();

-- 이미 쌓인 기록이 있다면 개수를 다시 세어 맞춥니다(다시 실행해도 안전).
update public.opinions o
   set views = (select count(*) from public.opinion_views v where v.opinion_id = o.id);

-- ============================================================================
--  27. 협업 게시판 (새소리단 단원 전용)
--
--  "한 팀에서 하기엔 큰 아이디어를 여러 팀이 같이 해보자" 는 의견함 제안에서 나온
--  게시판입니다. 글 하나가 '협업 제안' 이고, 다른 단원이 '참여하기' 를 누르면
--  참여자 명단에 이름이 올라갑니다.
--
--  · 읽기·쓰기 모두 단원 이상입니다. 'collab' 은 누구나 읽는 목록(news·activity)에
--    넣지 않았으므로 기존 규칙 그대로 단원 전용이 됩니다.
--  · 참여자 이름은 서버가 계정에서 붙입니다(꾸며 넣을 수 없습니다).
--  · 모집 인원을 정해 두면 인원이 찼을 때 서버가 더 받지 않습니다.
-- ============================================================================

-- ① 게시판 이름 목록에 'collab' 추가 (20절과 같은 방식 — 다시 실행해도 안전)
do $$
declare c text;
begin
  for c in
    select conname from pg_constraint
     where conrelid = 'public.posts'::regclass
       and contype  = 'c'
       and pg_get_constraintdef(oid) ilike '%board%'
  loop
    execute format('alter table public.posts drop constraint %I', c);
  end loop;
end $$;

alter table public.posts add constraint posts_board_check
  check (board in ('news','notice','free','share','activity','collab'));

-- ② 모집 인원과 진행 상태 (협업 글에만 씁니다)
alter table public.posts add column if not exists collab_need   int;
alter table public.posts add column if not exists collab_status text not null default 'open';

do $$
begin
  if not exists (select 1 from pg_constraint where conname = 'posts_collab_status_check') then
    alter table public.posts add constraint posts_collab_status_check
      check (collab_status in ('open','doing','done'));   -- 모집 중 · 진행 중 · 마무리
  end if;
end $$;

-- ③ 참여 신청
create table if not exists public.post_joins (
  post_id    uuid not null references public.posts on delete cascade,
  user_id    uuid not null default auth.uid() references auth.users on delete cascade,
  name       text not null default '',                    -- 서버가 계정 이름으로 채웁니다
  note       text not null default '',                    -- "디자인 쪽 도울 수 있어요" 같은 한 줄 (선택)
  created_at timestamptz not null default now(),
  primary key (post_id, user_id)                          -- 한 사람이 한 협업에 한 번만
);
alter table public.post_joins enable row level security;

drop policy if exists join_select on public.post_joins;
create policy join_select on public.post_joins for select
  using ( public.is_inner() );                            -- 협업 게시판이 단원 전용이라 명단도 단원만

drop policy if exists join_insert on public.post_joins;
create policy join_insert on public.post_joins for insert
  with check ( user_id = auth.uid() and public.is_inner() );

drop policy if exists join_update on public.post_joins;
create policy join_update on public.post_joins for update
  using ( user_id = auth.uid() );                         -- 한 줄 메모 고치기

drop policy if exists join_delete on public.post_joins;
create policy join_delete on public.post_joins for delete
  using ( user_id = auth.uid() or public.is_admin() );     -- 참여 취소는 본인(또는 관리자)

-- 서버에서 한 번 더 확인합니다 (화면을 거치지 않고 보내도 똑같이 막힙니다)
create or replace function public.check_join()
returns trigger language plpgsql security definer set search_path = public as $$
declare b text; st text; nd int; nm text; cnt int;
begin
  select board, collab_status, collab_need into b, st, nd from public.posts where id = new.post_id;
  if not found              then raise exception '없는 글입니다'; end if;
  if b is distinct from 'collab' then raise exception '협업 게시판 글에만 참여할 수 있습니다'; end if;
  if st = 'done'            then raise exception '이미 마무리된 협업입니다'; end if;

  if tg_op = 'INSERT' and nd is not null then
    select count(*) into cnt from public.post_joins j where j.post_id = new.post_id;
    if cnt >= nd then raise exception '모집 인원이 찼습니다'; end if;
  end if;

  select name into nm from public.profiles where id = auth.uid();
  new.user_id := auth.uid();
  new.name    := coalesce(nullif(trim(nm), ''), '이름 없음');   -- 이름은 서버가 붙입니다
  return new;
end $$;

drop trigger if exists post_joins_check on public.post_joins;
create trigger post_joins_check before insert or update on public.post_joins
  for each row execute function public.check_join();

-- ============================================================================
--  28. 결과보고서 — 올린 사람이 고치고 지울 수 있게
--
--  지금까지는 담당관만 보고서를 고칠 수 있었고, 지우는 것은 관리자만 됐습니다.
--  올린 사람이 잘못 낸 파일을 바꾸거나 내릴 수 없어서 다음처럼 엽니다.
--
--    · 올린 사람 : '접수' 또는 '검토중' 일 때만 고치고 지울 수 있습니다.
--                  담당관이 승인·반려한 뒤에는 손댈 수 없습니다(처리 결과 보존).
--    · 담당관    : 지금처럼 상태·코멘트를 바꿉니다.
--    · 관리자    : 어떤 보고서든 지울 수 있습니다.
--
--  ※ 2026-10-22 부터 결과보고서에는 승인 절차가 없습니다.
--     화면에서는 status 를 쓰지 않고 '제출 완료' 하나로만 보여 주며, 새 보고서는
--     기본값 '접수' 에 그대로 머뭅니다. 그래서 올린 사람은 언제든 고치고 지울 수
--     있습니다. 이 절은 그대로 두면 됩니다(다시 실행하지 않아도 됩니다).
--     예전에 승인·반려해 둔 보고서만 잠긴 채로 남습니다.
--
--  올린 사람이 상태나 담당관 코멘트를 몰래 바꾸지 못하도록, 담당관이 아니면
--  그 칸들은 예전 값 그대로 두도록 서버에서 되돌립니다.
-- ============================================================================

drop policy if exists reports_update on public.reports;
create policy reports_update on public.reports for update
  using (
    public.is_officer()
    or (author_id = auth.uid() and status in ('접수','검토중'))
  )
  with check (
    public.is_officer()
    or (author_id = auth.uid() and status in ('접수','검토중'))
  );

drop policy if exists reports_delete on public.reports;
create policy reports_delete on public.reports for delete
  using (
    public.is_admin()
    or (author_id = auth.uid() and status in ('접수','검토중'))
  );

-- 담당관이 아니면 상태·코멘트·작성자는 바꿀 수 없습니다(화면을 거치지 않고 보내도 막힙니다)
create or replace function public.guard_report_update()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  if not public.is_officer() then
    new.status          := old.status;
    new.officer_comment := old.officer_comment;
    new.author_id       := old.author_id;
    new.author_name     := old.author_name;
    new.created_at      := old.created_at;
  end if;
  return new;
end $$;

drop trigger if exists reports_guard on public.reports;
create trigger reports_guard before update on public.reports
  for each row execute function public.guard_report_update();

-- ============================================================================
--  29. 투표 수정 — 실명 투표를 무기명(익명)으로 바꿀 수 있게
--
--  지금까지는 투표를 올린 뒤에는 아무것도 바꿀 수 없었습니다. 다음처럼 엽니다.
--    · 제목·마감 : 언제든 바꿀 수 있습니다(예전부터 가능).
--    · 실명 → 익명 : 언제든 바꿀 수 있습니다. 바꾸는 순간 누가 무엇을 골랐는지는
--                    아무에게도 보이지 않게 됩니다(참여자 명단도 닫힙니다).
--    · 익명 → 실명 : 막습니다. 익명인 줄 알고 참여한 사람이 드러나기 때문입니다.
--    · 항목·복수 선택·종류 : 아직 아무도 투표하지 않았을 때만 바꿀 수 있습니다.
-- ============================================================================

create or replace function public.guard_poll_update()
returns trigger language plpgsql security definer set search_path = public as $$
declare votes int;
begin
  if old.anonymous and not new.anonymous then
    raise exception '익명 투표는 실명 투표로 바꿀 수 없습니다';
  end if;

  select count(*) into votes from public.poll_ballots b where b.poll_id = old.id;
  if votes > 0 and (new.options       is distinct from old.options
                 or new.option_images is distinct from old.option_images
                 or new.multi         is distinct from old.multi
                 or new.kind          is distinct from old.kind) then
    raise exception '이미 참여한 사람이 있어 항목은 바꿀 수 없습니다';
  end if;

  if new.author_id is distinct from old.author_id and new.author_id is not null then
    raise exception '투표를 올린 사람은 바꿀 수 없습니다';
  end if;
  return new;
end $$;

-- ============================================================================
--  30. 새 게시판 셋 — 고드래곤&새초롱이 / AI.zip / 멘탈관리.zip
--
--  · mascot : '고드래곤&새초롱이' — 자체 제작 이미지와 자료를 나누는 곳
--  · ai     : 'AI.zip' — 고용·노동·산안 담당 업무별 AI 꿀팁을 나누는 곳
--             글마다 담당 업무(topic)를 적어 둡니다. 예) '실업급여','노동위원회'
--             업무 이름 목록은 화면(index.html 의 AI_FIELDS)에만 있습니다.
--             topic 은 그냥 글자이므로 이름이 바뀌어도 SQL 은 고치지 않아도 됩니다.
--  · relief : '멘탈관리.zip' — 스트레스 해소법과 마음을 나누는 곳(사진·영상·파일 가능)
--
--  읽기는 누구나(일반 직원 포함), 쓰기는 단원 이상입니다. 소식·활동과 같은 규칙입니다.
-- ============================================================================

-- 글의 담당 업무 (AI.zip 에서 씁니다. 다른 게시판 글은 비워 둡니다)
alter table public.posts add column if not exists topic text;

-- 게시판 이름 목록 다시 걸기 (20·27절과 같은 방식 — 다시 실행해도 안전)
--
--  ★ 이 절보다 나중에 생긴 게시판(예: 37절 출근룩 'ootd')에 이미 글이 있을 수 있어서,
--    목록에 없는 이름이 글에 있으면 그 이름도 함께 넣습니다. 그러지 않으면
--    "check constraint posts_board_check ... is violated by some row" 로 멈춥니다.
--    글을 지우거나 고치지 않습니다. 어떤 이름이 더 들어갔는지는 Notice 줄에 나옵니다.
do $$
declare c text; extra text;
begin
  for c in
    select conname from pg_constraint
     where conrelid = 'public.posts'::regclass
       and contype  = 'c'
       and pg_get_constraintdef(oid) ilike '%board%'
  loop
    execute format('alter table public.posts drop constraint %I', c);
  end loop;

  select string_agg(distinct quote_literal(board), ', ') into extra
    from public.posts
   where board not in ('news','notice','free','share','activity','collab','mascot','ai','relief');

  if extra is not null then
    raise notice '30절 — 목록에 없던 게시판 이름을 함께 넣었습니다: %', extra;
  end if;

  execute 'alter table public.posts add constraint posts_board_check check (board in ('
       || '''news'',''notice'',''free'',''share'',''activity'',''collab'',''mascot'',''ai'',''relief'''
       || coalesce(', ' || extra, '') || '))';
end $$;

-- 읽기 권한 — 소식·활동과 새 게시판 셋은 누구나, 나머지는 단원 이상
drop policy if exists posts_select on public.posts;
create policy posts_select on public.posts for select
  using ( board in ('news','activity','mascot','ai','relief') or public.is_inner() );

-- ============================================================================
--  31. 결과보고서를 단원끼리 서로 볼 수 있게
--
--  지금까지는 '올린 본인과 혁신행정담당관' 만 볼 수 있었습니다.
--  조별 활동 결과를 서로 참고할 수 있도록 단원 이상이면 모두 볼 수 있게 엽니다.
--
--  · 목록·내용 : 단원 이상 모두 열람
--  · 첨부 파일 : 단원 이상 모두 열람 (docs 저장소의 reports/ 폴더만)
--  · 활동비 정산 영수증(docs 의 expenses/ 폴더)은 그대로 본인과 담당관만 봅니다. ★중요
--  · 수정·삭제 권한은 그대로입니다(올린 본인은 접수·검토중일 때만, 관리자는 언제든).
-- ============================================================================

drop policy if exists reports_select on public.reports;
create policy reports_select on public.reports for select
  using ( author_id = auth.uid() or public.is_inner() );

-- 첨부 파일 읽기 — reports/ 폴더는 단원 이상, 그 밖(영수증 등)은 본인과 담당관만
drop policy if exists docs_read on storage.objects;
create policy docs_read on storage.objects for select
  using (
    bucket_id = 'docs'
    and (
      public.storage_owner(name) = auth.uid()
      or public.is_officer()
      or ((storage.foldername(name))[1] = 'reports' and public.is_inner())
    )
  );

-- ============================================================================
--  32. 글에 '좋아요' + 고드래곤&새초롱이 무기명
--
--  (1) 좋아요 — 소식·활동·라운지 등 게시판 글 전부에 붙습니다.
--      · 한 계정이 한 글에 한 번만. 다시 누르면 취소됩니다.
--      · 누가 눌렀는지는 남에게 보이지 않습니다(16절 의견 공감과 같은 방식).
--        '내가 눌렀는지' 만 내가 읽을 수 있고, 전체 개수는 posts.likes 숫자를 씁니다.
--
--  (2) 고드래곤&새초롱이(mascot)은 무기명입니다.
--      화면에서 이름을 비워 보내고, 서버에서도 그 게시판 글이면 이름·소속을 지웁니다.
--      ★ author_id(누가 올렸는지 가리키는 번호)는 남습니다. 본인이 자기 글을
--        고치고 지울 수 있어야 하고, 데이터베이스 권한 규칙도 그 번호로 판단하기
--        때문입니다. 화면에는 어디에도 나오지 않지만, 데이터베이스를 직접 열 수 있는
--        관리자라면 번호를 회원 명단과 맞춰 볼 수는 있습니다. 완전한 익명이 필요하면
--        말씀해 주세요(그 경우 본인 수정·삭제를 포기해야 합니다).
--
--  이미 올라와 있는 mascot 글의 이름도 함께 지웁니다 — 되돌릴 수 없습니다.
-- ============================================================================

alter table public.posts add column if not exists likes int not null default 0;

create table if not exists public.post_likes (
  post_id    uuid not null references public.posts on delete cascade,
  user_id    uuid not null default auth.uid() references auth.users on delete cascade,
  created_at timestamptz not null default now(),
  primary key (post_id, user_id)             -- 한 사람이 한 글에 한 번만
);
alter table public.post_likes enable row level security;

drop policy if exists postlike_select on public.post_likes;
create policy postlike_select on public.post_likes for select
  using ( user_id = auth.uid() );            -- 내가 누른 것만 보입니다

drop policy if exists postlike_insert on public.post_likes;
create policy postlike_insert on public.post_likes for insert
  with check ( user_id = auth.uid() );

drop policy if exists postlike_delete on public.post_likes;
create policy postlike_delete on public.post_likes for delete
  using ( user_id = auth.uid() );            -- 자기가 누른 것만 취소

-- 좋아요 개수를 posts.likes 에 반영합니다(공감 표를 못 읽는 사람도 개수는 정확하게).
create or replace function public.bump_post_like()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  if tg_op = 'INSERT' then
    update public.posts set likes = likes + 1 where id = new.post_id;
    return new;
  else
    update public.posts set likes = greatest(likes - 1, 0) where id = old.post_id;
    return old;
  end if;
end $$;

drop trigger if exists post_likes_bump on public.post_likes;
create trigger post_likes_bump
  after insert or delete on public.post_likes
  for each row execute function public.bump_post_like();

-- 이미 눌린 좋아요가 있다면 개수를 다시 세어 맞춥니다(다시 실행해도 안전).
update public.posts p
   set likes = (select count(*) from public.post_likes l where l.post_id = p.id);

-- 고드래곤&새초롱이 무기명 — 이름이 들어와도 서버에서 지웁니다
create or replace function public.anon_mascot_post()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  if new.board = 'mascot' then
    new.author_name := '';
    new.author_team := '';
    new.author_dept := '';
  end if;
  return new;
end $$;

drop trigger if exists posts_anon_mascot on public.posts;
create trigger posts_anon_mascot
  before insert or update on public.posts
  for each row execute function public.anon_mascot_post();

-- 이미 올라와 있는 글의 이름도 지웁니다
update public.posts
   set author_name = '', author_team = '', author_dept = ''
 where board = 'mascot';

-- ============================================================================
--  33. 글에 댓글 + 공지사항 '제출기한'
--
--  (1) post_comments — 게시판 글에 다는 댓글
--      · 읽기 : 그 글을 볼 수 있는 사람이면 누구나(소식·활동·라운지는 전 직원)
--      · 쓰기 : 단원 이상. 지우기·고치기는 쓴 본인과 관리자만.
--      · 이름 : 서버가 회원 명단에서 가져와 붙입니다(꾸며 넣을 수 없음).
--               고드래곤&새초롱이 은 무기명이라 댓글에도 이름을 붙이지 않습니다.
--
--  (2) files — 댓글에 올린 파일. 공지사항(notice) 제출용입니다.
--      ★ 파일은 비공개 저장소 docs 의 submits/ 폴더에 둡니다.
--        올린 본인과 혁신행정담당관만 열 수 있습니다(31절 docs_read 규칙 그대로).
--        글·사진 첨부가 쓰는 media 저장소와 달리 주소만 알면 열리지 않습니다.
--
--  (3) posts.due_at — 공지사항 글의 제출기한(날짜). 비워 두면 기한 없는 보통 공지입니다.
--      · 기한이 지나도 낼 수는 있고, 대신 '마감 후 제출' 로 표시됩니다.
--        (못 내게 막는 것보다 늦게라도 받는 편이 낫다고 보고 이렇게 했습니다.
--         아예 막아야 하면 말씀해 주세요.)
-- ============================================================================

alter table public.posts add column if not exists due_at date;

create table if not exists public.post_comments (
  id          uuid primary key default gen_random_uuid(),
  post_id     uuid not null references public.posts on delete cascade,
  body        text not null default '',
  files       jsonb not null default '[]'::jsonb,   -- docs 버킷 submits/ 경로
  author_id   uuid not null default auth.uid() references auth.users on delete cascade,
  author_name text not null default '',
  created_at  timestamptz not null default now()
);
create index if not exists post_comments_post_idx on public.post_comments (post_id, created_at);

alter table public.post_comments enable row level security;

-- 댓글 이름은 서버가 붙입니다. 무기명 게시판(mascot)이면 비워 둡니다.
create or replace function public.set_comment_author()
returns trigger language plpgsql security definer set search_path = public as $$
declare bd text;
begin
  select p.board into bd from public.posts p where p.id = new.post_id;
  if bd = 'mascot' then
    new.author_name := '';
  else
    new.author_name := coalesce((select name from public.profiles where id = auth.uid()), '단원');
  end if;
  return new;
end $$;

drop trigger if exists post_comments_set_author on public.post_comments;
create trigger post_comments_set_author before insert on public.post_comments
  for each row execute function public.set_comment_author();

-- 읽기 — 그 글을 볼 수 있으면 댓글도 봅니다(posts 의 읽기 규칙을 그대로 따라갑니다)
drop policy if exists pc_select on public.post_comments;
create policy pc_select on public.post_comments for select
  using ( exists (select 1 from public.posts p where p.id = post_id) );

drop policy if exists pc_insert on public.post_comments;
create policy pc_insert on public.post_comments for insert
  with check ( author_id = auth.uid() and public.is_inner() );

drop policy if exists pc_update on public.post_comments;
create policy pc_update on public.post_comments for update
  using ( author_id = auth.uid() or public.is_admin() );

drop policy if exists pc_delete on public.post_comments;
create policy pc_delete on public.post_comments for delete
  using ( author_id = auth.uid() or public.is_admin() );

-- 제출 파일 저장소는 새로 만들 것이 없습니다.
--   올리기 : 9절 docs_write — 단원 이상이 '자기 폴더' 에만 올릴 수 있습니다.
--            제출 파일 경로가 submits/<내 계정번호>/... 라서 그대로 통과합니다.
--   읽기   : 31절 docs_read — 올린 본인과 혁신행정담당관만. ★제출물 보호
--   지우기 : 9절 docs_delete — 올린 본인과 관리자만.

-- ============================================================================
--  34. 협업 게시판을 칸반 보드로 — 인원 모집 대신 '할 일 · 진행 중 · 완료'
--
--  · 모집 인원(collab_need)은 더 쓰지 않습니다. 칸은 그대로 두되 화면에서는
--    쓰지 않습니다(예전 글에 적힌 값도 그냥 남아 있기만 합니다).
--  · post_joins 는 '모집한 참여자' 가 아니라 '담당자' 가 됩니다. 쓰는 방법은 같습니다.
--  · 마감일은 33절에서 만든 posts.due_at 을 함께 씁니다.
--
--  ★ 바뀌는 권한 : 담당자로 참여한 사람도 카드를 옮길 수 있게 합니다.
--    칸반 보드는 맡은 사람이 직접 '진행 중 → 완료' 로 옮길 수 있어야 쓸모가 있습니다.
--    담당자는 진행 상태(collab_status) 말고는 아무것도 바꾸지 못합니다.
--    제목·내용·첨부·마감일·글쓴이는 서버에서 예전 값으로 되돌립니다.
--    글을 고치고 지우는 것은 지금처럼 글쓴이와 관리자만 할 수 있습니다.
-- ============================================================================

drop policy if exists posts_update on public.posts;
create policy posts_update on public.posts for update
  using (
    author_id = auth.uid()
    or public.is_admin()
    -- 협업 카드는 담당자도 손댈 수 있습니다(아래 트리거가 '상태만' 으로 좁힙니다)
    or (board = 'collab' and exists (
          select 1 from public.post_joins j
           where j.post_id = posts.id and j.user_id = auth.uid()))
  );

-- 좋아요 개수를 올리고 내리는 중이라는 표시를 켜 둡니다.
-- 아래 guard_collab_update 가 이 표시를 보고 그냥 지나갑니다
-- (안 그러면 담당자가 좋아요를 누를 때 개수가 도로 되돌려집니다).
create or replace function public.bump_post_like()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  perform set_config('app.like_bump', '1', true);     -- true = 이 트랜잭션 안에서만
  if tg_op = 'INSERT' then
    update public.posts set likes = likes + 1 where id = new.post_id;
    perform set_config('app.like_bump', '', true);
    return new;
  else
    update public.posts set likes = greatest(likes - 1, 0) where id = old.post_id;
    perform set_config('app.like_bump', '', true);
    return old;
  end if;
end $$;

create or replace function public.guard_collab_update()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  if coalesce(current_setting('app.like_bump', true), '') = '1' then return new; end if;
  -- 글쓴이·관리자는 지금처럼 전부 바꿀 수 있습니다
  if old.author_id = auth.uid() or public.is_admin() then return new; end if;
  -- 그 밖의 사람(담당자)은 진행 상태만 — 나머지는 예전 값으로 되돌립니다
  new.title        := old.title;
  new.body         := old.body;
  new.board        := old.board;
  new.images       := old.images;
  new.pinned       := old.pinned;
  new.author_id    := old.author_id;
  new.author_name  := old.author_name;
  new.author_team  := old.author_team;
  new.author_dept  := old.author_dept;
  new.topic        := old.topic;
  new.team_no      := old.team_no;
  new.due_at       := old.due_at;
  new.collab_need  := old.collab_need;
  new.likes        := old.likes;
  return new;
end $$;

drop trigger if exists posts_guard_collab on public.posts;
create trigger posts_guard_collab
  before update on public.posts
  for each row execute function public.guard_collab_update();

-- ============================================================================
--  35. 활동 게시판을 단원 전용으로
--
--  활동 게시판을 '새소리단 단원 전용 공간' 메뉴 안으로 옮겼습니다.
--  메뉴만 옮기면 주소를 아는 일반 직원은 그대로 볼 수 있으므로,
--  데이터베이스 규칙도 같이 단원 이상으로 좁힙니다.
--
--  · 누구나 읽는 게시판 : 소식 + 라운지 셋(고드래곤&새초롱이 / AI.zip / 멘탈관리.zip)
--  · 단원 이상만 읽는 게시판 : 활동 · 공지사항 · 자유방 · 새소리단 공간 · 협업
--
--  ※ 다시 누구나 볼 수 있게 되돌리려면 아래 목록에 'activity' 를 넣고 다시 실행하면 됩니다.
--      using ( board in ('news','activity','mascot','ai','relief') or public.is_inner() );
-- ============================================================================

drop policy if exists posts_select on public.posts;
create policy posts_select on public.posts for select
  using ( board in ('news','mascot','ai','relief') or public.is_inner() );

-- ============================================================================
--  36. 활동비 정산 — 신청한 사람이 고치고 내릴 수 있게
--
--  지금까지는 담당관만 정산 내용을 고칠 수 있었습니다. 금액을 잘못 적거나
--  영수증을 다시 찍어 올리려면 담당관에게 부탁해야 했습니다. 다음처럼 엽니다.
--
--    · 신청한 사람 : '접수완료' 또는 '확인 중' 일 때만 고치고 내릴 수 있습니다.
--                    담당관이 처리완료·반려한 뒤에는 손댈 수 없습니다(처리 결과 보존).
--    · 담당관      : 지금처럼 상태·코멘트를 바꿉니다.
--    · 관리자      : 어떤 정산이든 지울 수 있습니다.
--
--  신청한 사람이 상태나 담당관 코멘트를 몰래 바꾸지 못하도록, 담당관이 아니면
--  그 칸들은 예전 값 그대로 두도록 서버에서 되돌립니다(28절 보고서와 같은 방식).
--
--  영수증 파일 권한은 그대로입니다 — 올린 본인과 담당관만 봅니다. ★그대로 보호
-- ============================================================================

drop policy if exists expenses_update on public.expenses;
create policy expenses_update on public.expenses for update
  using (
    public.is_officer()
    or (author_id = auth.uid() and coalesce(status, '접수') in ('접수','검토중'))
  )
  with check ( public.is_officer() or author_id = auth.uid() );

drop policy if exists expenses_delete on public.expenses;
create policy expenses_delete on public.expenses for delete
  using (
    public.is_admin()
    or (author_id = auth.uid() and coalesce(status, '접수') in ('접수','검토중'))
  );

-- 담당관이 아니면 상태·코멘트·신청자는 바꿀 수 없습니다
create or replace function public.guard_expense_update()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  if public.is_officer() then return new; end if;
  new.status          := old.status;
  new.officer_comment := old.officer_comment;
  new.author_id       := old.author_id;
  return new;
end $$;

drop trigger if exists expenses_guard on public.expenses;
create trigger expenses_guard
  before update on public.expenses
  for each row execute function public.guard_expense_update();

-- ============================================================================
--  37. 출근룩 사진 콘테스트 게시판 (ootd)
--
--  반바지 착용 지양 같은 경직된 관행을 풀고, 자유로운 출근룩을 나누는 콘테스트입니다.
--    ① 직원이 사진을 올리고   ② 다른 직원이 '좋아요' 로 투표   ③ 좋아요 많은 순으로 시상
--
--  ★ 이 게시판만 '일반 직원도 직접 올릴 수 있게' 엽니다.
--    다른 게시판은 지금처럼 단원 이상만 글을 씁니다. 의견함과 같은 수준의 개방입니다.
--      · 읽기     : 누구나
--      · 올리기   : 홈페이지에 들어온 사람 누구나(익명 접속 포함)
--      · 좋아요   : 누구나 (32절 그대로, 한 사람이 한 장에 한 번)
--      · 응원 댓글 : 누구나
--      · 지우기   : 올린 본인 · 혁신행정담당관 · 관리자
--                   (장난 사진이 올라오면 담당관이 바로 내릴 수 있어야 해서 넓혔습니다)
--    사진은 media 저장소의 ootd/<올린 사람 번호>/ 폴더에만 올릴 수 있습니다.
--    다른 폴더(posts 등)는 예전처럼 단원 이상만 올립니다.
-- ============================================================================

-- 게시판 이름 목록 다시 걸기 (30절과 같은 방식 — 다시 실행해도 안전)
--
--  ★ 예전에 쓰던 게시판 이름이 글에 남아 있을 수 있어서, 목록에 없는 이름이
--    글에 있으면 그 이름도 목록에 함께 넣습니다. 그러지 않으면
--    "check constraint posts_board_check ... is violated by some row" 로 멈춥니다.
--    글을 지우거나 고치지 않습니다. 여기서 하려는 일은 'ootd' 를 더하는 것뿐입니다.
--    어떤 이름이 더 들어갔는지는 실행 결과의 Notice 줄에 적어 줍니다.
do $$
declare c text; extra text;
begin
  for c in
    select conname from pg_constraint
     where conrelid = 'public.posts'::regclass
       and contype  = 'c'
       and pg_get_constraintdef(oid) ilike '%board%'
  loop
    execute format('alter table public.posts drop constraint %I', c);
  end loop;

  select string_agg(distinct quote_literal(board), ', ') into extra
    from public.posts
   where board not in ('news','notice','free','share','activity','collab',
                       'mascot','ai','relief','ootd');

  if extra is not null then
    raise notice '목록에 없던 게시판 이름을 함께 넣었습니다: %', extra;
  end if;

  execute 'alter table public.posts add constraint posts_board_check check (board in ('
       || '''news'',''notice'',''free'',''share'',''activity'',''collab'','
       || '''mascot'',''ai'',''relief'',''ootd'''
       || coalesce(', ' || extra, '') || '))';
end $$;

-- 읽기 — 소식·라운지 셋과 콘테스트는 누구나, 나머지는 단원 이상(35절에 ootd 추가)
drop policy if exists posts_select on public.posts;
create policy posts_select on public.posts for select
  using ( board in ('news','mascot','ai','relief','ootd') or public.is_inner() );

-- 올리기 — 콘테스트만 누구나, 공지사항은 담당관, 나머지는 단원 이상
drop policy if exists posts_insert on public.posts;
create policy posts_insert on public.posts for insert
  with check (
    author_id = auth.uid()
    and case board
          when 'ootd'   then auth.uid() is not null
          when 'notice' then public.is_officer()
          else public.is_inner()
        end
  );

-- 지우기 — 콘테스트는 담당관도 내릴 수 있게(부적절한 사진 정리용)
drop policy if exists posts_delete on public.posts;
create policy posts_delete on public.posts for delete
  using (
    author_id = auth.uid()
    or public.is_admin()
    or (board = 'ootd' and public.is_officer())
  );

-- 응원 댓글 — 콘테스트는 누구나, 나머지는 단원 이상
drop policy if exists pc_insert on public.post_comments;
create policy pc_insert on public.post_comments for insert
  with check (
    author_id = auth.uid()
    and (
      public.is_inner()
      or exists (select 1 from public.posts p where p.id = post_id and p.board = 'ootd')
    )
  );

-- 댓글 이름 — 콘테스트는 단원이 아니어도 달 수 있으므로 이름이 없으면 '직원' 으로 둡니다
create or replace function public.set_comment_author()
returns trigger language plpgsql security definer set search_path = public as $$
declare bd text;
begin
  select p.board into bd from public.posts p where p.id = new.post_id;
  if bd = 'mascot' then
    new.author_name := '';
  else
    new.author_name := coalesce(
      nullif((select name from public.profiles where id = auth.uid()), ''),
      '직원');
  end if;
  return new;
end $$;

-- 사진 올리기 — ootd/ 폴더는 누구나(자기 폴더에만), 그 밖은 예전처럼 단원 이상
drop policy if exists media_write on storage.objects;
create policy media_write on storage.objects for insert
  with check (
    bucket_id = 'media'
    and public.storage_owner(name) = auth.uid()        -- 남의 폴더에 못 올림
    and (
      public.is_inner()
      or (storage.foldername(name))[1] = 'ootd'
    )
  );

-- 콘테스트 사진 내리기 — 올린 본인·관리자에 더해 담당관도
drop policy if exists media_delete on storage.objects;
create policy media_delete on storage.objects for delete
  using (
    bucket_id = 'media'
    and (
      public.storage_owner(name) = auth.uid()
      or public.is_admin()
      or ((storage.foldername(name))[1] = 'ootd' and public.is_officer())
    )
  );

-- ============================================================================
--  38. 밸런스 게임 참여 이벤트 (소속·연락처 응모)
--
--  밸런스 게임에서 한쪽을 고르고 나면 "이벤트에 참여하시겠어요?" 창이 떠서
--  소속과 연락처를 남길 수 있습니다. 추첨·경품 안내에 쓰는 명단입니다.
--
--  ★ 가장 중요한 약속 — '누가 어느 쪽을 골랐는지' 는 끝까지 아무도 모릅니다.
--    · 응모 명단(poll_entries)에는 고른 쪽을 아예 적지 않습니다. 소속·연락처뿐입니다.
--    · 표(poll_ballots)는 익명 투표에서는 본인 말고 아무도 못 읽습니다(23절 그대로).
--      관리자도 못 읽습니다. 사람들에게는 항목별 표 수만 보여 줍니다.
--    · 그래서 명단과 표를 붙여 볼 수 있는 사람이 아무도 없습니다.
--
--  누가 무엇을 할 수 있나
--    · 응모하기 : 그 게임에 투표한 사람(익명 접속 포함). 한 사람 한 번, 고쳐 쓸 수 있음
--    · 명단 보기 : 혁신행정담당관 · 운영 관리자 (추첨용)
--    · 내 응모 : 본인은 언제나 자기가 남긴 것을 보고 고칠 수 있습니다
--    · 응모 인원 수(숫자) : 담당관 화면에만 보여 줍니다
-- ============================================================================

-- (1) 이벤트를 받는 게임인지 — 켜 두면 투표한 뒤에 응모 창이 뜹니다
alter table public.polls add column if not exists event_on boolean not null default false;

-- (2) 응모 명단 — 고른 쪽은 적지 않습니다
create table if not exists public.poll_entries (
  poll_id    uuid not null references public.polls on delete cascade,
  user_id    uuid not null default auth.uid() references auth.users on delete cascade,
  team       text not null default '',        -- 소속 (예: 서울남부고용센터 실업급여팀)
  contact    text not null default '',        -- 연락처
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  primary key (poll_id, user_id)              -- 한 사람 한 번
);
create index if not exists poll_entries_poll_idx on public.poll_entries (poll_id, created_at);

alter table public.poll_entries enable row level security;

-- 읽기 : 내가 남긴 것 + 혁신행정담당관·관리자는 전부(추첨용)
drop policy if exists pe_select on public.poll_entries;
create policy pe_select on public.poll_entries for select
  using ( user_id = auth.uid() or public.is_officer() );

drop policy if exists pe_insert on public.poll_entries;
create policy pe_insert on public.poll_entries for insert
  with check ( user_id = auth.uid() );

drop policy if exists pe_update on public.poll_entries;
create policy pe_update on public.poll_entries for update
  using ( user_id = auth.uid() );

drop policy if exists pe_delete on public.poll_entries;
create policy pe_delete on public.poll_entries for delete
  using ( user_id = auth.uid() or public.is_admin() );

-- 서버에서도 확인합니다 (화면을 거치지 않고 보내도 똑같이 막힙니다)
--   · 이벤트를 받는 게임인가
--   · 그 게임에 투표를 한 사람인가
--   · 소속·연락처를 비워 두지 않았는가
create or replace function public.check_entry()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  if not exists (select 1 from public.polls p where p.id = new.poll_id and p.event_on) then
    raise exception '이 투표는 이벤트 응모를 받지 않습니다';
  end if;
  if not exists (select 1 from public.poll_ballots b
                  where b.poll_id = new.poll_id and b.user_id = auth.uid()) then
    raise exception '먼저 투표한 뒤에 이벤트에 참여할 수 있습니다';
  end if;

  new.user_id := auth.uid();
  new.team    := btrim(coalesce(new.team, ''));
  new.contact := btrim(coalesce(new.contact, ''));
  if new.team    = '' then raise exception '소속을 입력해 주세요'; end if;
  if new.contact = '' then raise exception '연락처를 입력해 주세요'; end if;
  new.updated_at := now();
  return new;
end $$;

drop trigger if exists poll_entries_check on public.poll_entries;
create trigger poll_entries_check before insert or update on public.poll_entries
  for each row execute function public.check_entry();

-- 응모 인원 — 숫자만 돌려줍니다(명단은 담당관만, 숫자는 담당관 화면에서 씁니다)
create or replace function public.poll_entry_counts()
returns table(poll_id uuid, entries int)
language sql stable security definer set search_path = public as $$
  select e.poll_id, count(*)::int from public.poll_entries e group by e.poll_id
$$;
grant execute on function public.poll_entry_counts() to anon, authenticated;

-- (3) 지금 올라와 있는 밸런스 게임 — 표를 0으로 되돌리고 이벤트를 켭니다
--     ★ 딱 한 번만 돕니다. '이벤트를 켠 밸런스 게임' 이 이미 있으면 그냥 지나가므로,
--       이 파일을 여러 번 실행해도 쌓인 표가 다시 지워지지 않습니다.
do $$
begin
  if not exists (select 1 from public.polls where kind = 'balance' and event_on) then
    -- *** 2026-11-19 사고 때문에 막아 두었습니다 ***
    --   event_on 을 잠깐 끄면 이 절이 다시 돌아, 그때까지 쌓은 표가 전부 사라집니다.
    --   42절과 같은 덫이며, 이미 끝난 일이라 주석 처리합니다.
    -- delete from public.poll_ballots
    --  where poll_id in (select id from public.polls where kind = 'balance');
    update public.polls set event_on = true where kind = 'balance';
  end if;
end $$;

-- ============================================================================
--  39. 라운지에 '우리 지청 맛집' 게시판 (food)
--      + 여러 항목 투표도 참여 이벤트를 받을 수 있게
--
--  · 맛집 게시판은 라운지 세 곳(고드래곤&새초롱이 · AI.zip · 멘탈관리.zip)과
--    똑같은 규칙입니다 — 읽기는 누구나, 글쓰기는 새소리단 단원 이상.
--  · 밸런스 게임(A vs B)뿐 아니라 여러 항목 투표에도 🎁 이벤트를 켤 수 있습니다.
--    (조직문화개선 Q5 처럼 항목이 여럿인 투표도 같은 이벤트로 묶기 위해서입니다)
-- ============================================================================

-- 게시판 이름 목록 다시 걸기
--   ★ 목록에 없는 이름이 글에 남아 있으면 그 이름도 함께 넣습니다(37절과 같은 방식).
do $$
declare c text; extra text;
begin
  for c in
    select conname from pg_constraint
     where conrelid = 'public.posts'::regclass
       and contype  = 'c'
       and pg_get_constraintdef(oid) ilike '%board%'
  loop
    execute format('alter table public.posts drop constraint %I', c);
  end loop;

  select string_agg(distinct quote_literal(board), ', ') into extra
    from public.posts
   where board not in ('news','notice','free','share','activity','collab',
                       'mascot','ai','relief','ootd','food');

  if extra is not null then
    raise notice '목록에 없던 게시판 이름을 함께 넣었습니다: %', extra;
  end if;

  execute 'alter table public.posts add constraint posts_board_check check (board in ('
       || '''news'',''notice'',''free'',''share'',''activity'',''collab'','
       || '''mascot'',''ai'',''relief'',''ootd'',''food'''
       || coalesce(', ' || extra, '') || '))';
end $$;

-- 읽기 — 맛집도 누구나 볼 수 있게(라운지 셋과 같은 수준)
drop policy if exists posts_select on public.posts;
create policy posts_select on public.posts for select
  using ( board in ('news','mascot','ai','relief','ootd','food') or public.is_inner() );

-- 글쓰기·지우기·댓글은 37절 규칙 그대로입니다.
--   맛집은 'ootd' 처럼 따로 열지 않았으므로 단원 이상만 글을 씁니다.

-- 진행 중인 투표는 모두 🎁 이벤트를 받도록 켭니다
--   (38절은 밸런스 게임만 켰습니다. 여러 항목 투표인 Q5 도 같이 묶습니다.
--    표는 건드리지 않습니다 — 이미 들어온 표는 그대로입니다.)
update public.polls set event_on = true where not closed and not event_on;

-- ============================================================================
--  40. 새소리단 전용 공간이 아닌 게시판은 '로그인 없이도' 글을 쓸 수 있게
--
--  열어 주는 곳 (OPEN_BOARDS)
--    · ootd   출근룩 사진 콘테스트  (37절에서 이미 열었습니다)
--    · mascot 고드래곤&새초롱이
--    · ai     AI.zip
--    · relief 멘탈관리.zip
--    · food   우리 지청 맛집
--
--  그대로 두는 곳
--    · news   새소리단 소식 — 공지 성격이라 지금처럼 단원 이상만 올립니다.
--    · notice/free/share/activity/collab — 새소리단 전용 공간 그대로입니다.
--    · 투표·밸런스 게임 '만들기' — 지금처럼 가입해서 로그인한 회원만 만듭니다.
--      (참여(투표)는 예전부터 로그인 없이도 됩니다)
--
--  할 수 있는 일 / 지킨 것
--    · 글쓰기·댓글 : 홈페이지에 들어온 사람 누구나(익명 접속 포함)
--    · 고치기·지우기 : 올린 본인만 (익명 접속도 그 브라우저 계정이 본인입니다)
--    · 장난 글·사진 : 혁신행정담당관·관리자가 바로 내릴 수 있습니다 ★정리
--    · 첨부 파일 : media 저장소의 '게시판 이름' 폴더에만, 그것도 자기 폴더에만
--                  올라갑니다 (media/food/<사람>/… ). 다른 폴더는 예전 그대로입니다.
--    · 영수증·공지사항 제출 파일(docs 저장소)은 전혀 건드리지 않습니다. ★보호
-- ============================================================================

-- 올리기 — 열린 게시판 다섯 곳은 누구나, 공지사항은 담당관, 나머지는 단원 이상
drop policy if exists posts_insert on public.posts;
create policy posts_insert on public.posts for insert
  with check (
    author_id = auth.uid()
    and case
          when board in ('ootd','mascot','ai','relief','food') then auth.uid() is not null
          when board = 'notice' then public.is_officer()
          else public.is_inner()
        end
  );

-- 지우기 — 올린 본인·관리자에 더해, 열린 게시판은 담당관도 내릴 수 있게
drop policy if exists posts_delete on public.posts;
create policy posts_delete on public.posts for delete
  using (
    author_id = auth.uid()
    or public.is_admin()
    or (board in ('ootd','mascot','ai','relief','food') and public.is_officer())
  );

-- 댓글 — 열린 게시판은 누구나, 나머지는 단원 이상
drop policy if exists pc_insert on public.post_comments;
create policy pc_insert on public.post_comments for insert
  with check (
    author_id = auth.uid()
    and (
      public.is_inner()
      or exists (select 1 from public.posts p
                  where p.id = post_id
                    and p.board in ('ootd','mascot','ai','relief','food'))
    )
  );

-- 사진·파일 올리기 — 열린 게시판 이름의 폴더는 누구나(자기 폴더에만),
--                    그 밖(posts/ 등)은 예전처럼 단원 이상
drop policy if exists media_write on storage.objects;
create policy media_write on storage.objects for insert
  with check (
    bucket_id = 'media'
    and public.storage_owner(name) = auth.uid()        -- 남의 폴더에 못 올림
    and (
      public.is_inner()
      or (storage.foldername(name))[1] in ('ootd','mascot','ai','relief','food')
    )
  );

-- 사진·파일 내리기 — 올린 본인·관리자에 더해, 열린 게시판 폴더는 담당관도
drop policy if exists media_delete on storage.objects;
create policy media_delete on storage.objects for delete
  using (
    bucket_id = 'media'
    and (
      public.storage_owner(name) = auth.uid()
      or public.is_admin()
      or ((storage.foldername(name))[1] in ('ootd','mascot','ai','relief','food')
          and public.is_officer())
    )
  );

-- 댓글 내리기 — 올린 본인·관리자에 더해, 열린 게시판은 담당관도 ★정리
drop policy if exists pc_delete on public.post_comments;
create policy pc_delete on public.post_comments for delete
  using (
    author_id = auth.uid()
    or public.is_admin()
    or (public.is_officer() and exists (
          select 1 from public.posts p
           where p.id = post_id
             and p.board in ('ootd','mascot','ai','relief','food')))
  );

-- ============================================================================
--  41. 이벤트 응모에 이름 + 개인정보 제공 동의 받기
--
--  · 응모할 때 이름 · 소속 · 연락처를 받고, 개인정보 제공 동의를 체크해야
--    응모가 됩니다(체크하지 않으면 서버에서도 막습니다).
--  · 동의한 시각은 서버 시계로 적습니다(화면에서 꾸며 보낼 수 없습니다).
--
--  ★ 그대로 지킨 것 — 응모 명단에는 '어느 쪽을 골랐는지' 가 여전히 없습니다.
--    익명 투표의 표는 본인 말고 아무도(관리자도) 못 읽습니다(23·38절 그대로).
-- ============================================================================

alter table public.poll_entries add column if not exists name      text not null default '';
alter table public.poll_entries add column if not exists agreed_at timestamptz;

create or replace function public.check_entry()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  if not exists (select 1 from public.polls p where p.id = new.poll_id and p.event_on) then
    raise exception '이 투표는 이벤트 응모를 받지 않습니다';
  end if;
  if not exists (select 1 from public.poll_ballots b
                  where b.poll_id = new.poll_id and b.user_id = auth.uid()) then
    raise exception '먼저 투표한 뒤에 이벤트에 참여할 수 있습니다';
  end if;

  new.user_id := auth.uid();
  new.name    := btrim(coalesce(new.name, ''));
  new.team    := btrim(coalesce(new.team, ''));
  new.contact := btrim(coalesce(new.contact, ''));
  if new.name    = '' then raise exception '이름을 입력해 주세요'; end if;
  if new.team    = '' then raise exception '소속을 입력해 주세요'; end if;
  if new.contact = '' then raise exception '연락처를 입력해 주세요'; end if;

  -- 개인정보 제공에 동의해야 응모됩니다. 동의 시각은 서버 시계로 적습니다.
  if new.agreed_at is null then
    raise exception '개인정보 제공에 동의해야 응모할 수 있습니다';
  end if;
  new.agreed_at  := now();
  new.updated_at := now();
  return new;
end $$;

-- ============================================================================
--  42. 캠페인 시작 전 — 투표 결과를 모두 0 으로 되돌리기
--
--  11. 16. 시작에 맞춰, 그동안 들어온 '시험 삼아 던진 표' 를 모두 비웁니다.
--  질문·선택지·사진·게시글은 그대로이고, 표만 지웁니다.
--
--  ★ 되돌릴 수 없습니다. 시작 전 딱 한 번만 실행하세요.
--    (다시 실행하면 그때까지 쌓인 진짜 표도 지워집니다)
-- ============================================================================

-- ★★ 2026-11-19 — 아래 두 문장은 '주석 처리' 해 두었습니다 ★★
--   이 절을 모르고 다시 실행해 쌓인 표가 지워진 일이 있었습니다.
--   앞으로 표를 비울 일이 생기면 그때만 아래 -- 를 떼고 한 번 실행하세요.
--
-- 진행 중인 투표의 표를 모두 지웁니다 → 모든 항목 0표
-- delete from public.poll_ballots
--  where poll_id in (select id from public.polls where not closed);
--
-- 이벤트 응모도 함께 비웁니다
-- delete from public.poll_entries
--  where poll_id in (select id from public.polls where not closed);

-- ============================================================================
--  43. 출근룩 콘테스트 — 한 사람이 한 장만
--
--  · 같은 계정(같은 브라우저)으로는 두 번째 사진을 올릴 수 없습니다.
--  · 이름과 소속이 똑같은 사진이 이미 있으면 그것도 막습니다.
--    (다른 기기에서 올려 계정이 달라지는 경우를 잡기 위한 것입니다)
--  · 이미 올라와 있는 사진은 그대로 둡니다 — 새로 올릴 때만 확인합니다.
--    (지금 같은 이름으로 두 장이 올라와 있어도 지우지 않습니다. 필요하면
--     혁신행정담당관이 화면에서 직접 내리면 됩니다.)
--  · 수정은 그대로 됩니다. 올린 본인이 사진·소개를 고치고 지울 수 있습니다.
-- ============================================================================

create or replace function public.check_ootd_one()
returns trigger language plpgsql security definer set search_path = public as $$
declare nm text; tm text;
begin
  if new.board <> 'ootd' then return new; end if;

  -- 같은 계정으로 이미 올린 사진이 있는가
  if exists (select 1 from public.posts p
              where p.board = 'ootd' and p.author_id = new.author_id) then
    raise exception '출근룩은 한 사람이 한 장만 올릴 수 있습니다. 이미 올리신 사진을 고쳐 주세요.';
  end if;

  -- 이름과 소속이 똑같은 사진이 이미 있는가(둘 다 적혀 있을 때만 확인)
  nm := lower(btrim(coalesce(new.author_name, '')));
  tm := lower(btrim(coalesce(new.author_team, '')));
  if nm <> '' and tm <> '' and exists (
       select 1 from public.posts p
        where p.board = 'ootd'
          and lower(btrim(coalesce(p.author_name, ''))) = nm
          and lower(btrim(coalesce(p.author_team, ''))) = tm) then
    raise exception '이미 같은 이름·소속으로 올린 출근룩이 있습니다. 한 사람이 한 장만 올릴 수 있습니다.';
  end if;

  return new;
end $$;

drop trigger if exists posts_ootd_one on public.posts;
create trigger posts_ootd_one before insert on public.posts
  for each row execute function public.check_ootd_one();

-- ============================================================================
--  44. 우리 지청 맛집 — 가게 정보 칸 (네이버 플레이스처럼)
--
--  맛집 글에 가게 정보를 따로 담습니다. 글 본문(한 줄 평)과 섞이지 않아
--  목록에서 분류·별점·위치를 바로 보여 줄 수 있습니다.
--
--    place = {
--      "cat"   : "한식",                 -- 분류
--      "star"  : 4,                      -- 별점 1~5
--      "loc"   : "지청 정문 건너편, 도보 5분",
--      "menu"  : "김치찌개 9,000원",
--      "price" : "1만원 미만"            -- 가격대
--    }
--
--  · 맛집 게시판에서만 씁니다. 다른 게시판 글은 비어 있습니다.
--  · 지우는 것은 없습니다. 칸 하나만 더합니다.
-- ============================================================================

alter table public.posts add column if not exists place jsonb;

-- ============================================================================
--  45. 새소리단 소식도 '누구나' 올릴 수 있게
--
--  홈페이지에 들어온 사람이면 로그인 없이도 소식을 올릴 수 있습니다.
--  이제 방문자가 볼 수 있는 게시판은 모두 글을 쓸 수 있습니다.
--    · 열린 곳 : 소식 · 출근룩 콘테스트 · 고드래곤&새초롱이 · AI.zip ·
--                멘탈관리.zip · 우리 지청 맛집   (댓글도 함께)
--    · 그대로 : 공지사항(담당관) · 자유방 · 활동 · 협업 · 새소리단 공간
--               — 새소리단 전용 공간이라 단원만 보고 씁니다
--    · 투표·밸런스 게임 '만들기' 도 그대로 로그인 회원만입니다
--
--  장난 글은 혁신행정담당관이 바로 내릴 수 있습니다(40절과 같은 방식). ★정리
-- ============================================================================

-- 올리기
drop policy if exists posts_insert on public.posts;
create policy posts_insert on public.posts for insert
  with check (
    author_id = auth.uid()
    and case
          when board in ('news','ootd','mascot','ai','relief','food') then auth.uid() is not null
          when board = 'notice' then public.is_officer()
          else public.is_inner()
        end
  );

-- 지우기 — 올린 본인·관리자에 더해, 열린 게시판은 담당관도
drop policy if exists posts_delete on public.posts;
create policy posts_delete on public.posts for delete
  using (
    author_id = auth.uid()
    or public.is_admin()
    or (board in ('news','ootd','mascot','ai','relief','food') and public.is_officer())
  );

-- 댓글
drop policy if exists pc_insert on public.post_comments;
create policy pc_insert on public.post_comments for insert
  with check (
    author_id = auth.uid()
    and (
      public.is_inner()
      or exists (select 1 from public.posts p
                  where p.id = post_id
                    and p.board in ('news','ootd','mascot','ai','relief','food'))
    )
  );

drop policy if exists pc_delete on public.post_comments;
create policy pc_delete on public.post_comments for delete
  using (
    author_id = auth.uid()
    or public.is_admin()
    or (public.is_officer() and exists (
          select 1 from public.posts p
           where p.id = post_id
             and p.board in ('news','ootd','mascot','ai','relief','food')))
  );

-- 사진·파일 올리기 / 내리기
drop policy if exists media_write on storage.objects;
create policy media_write on storage.objects for insert
  with check (
    bucket_id = 'media'
    and public.storage_owner(name) = auth.uid()
    and (
      public.is_inner()
      or (storage.foldername(name))[1] in ('news','ootd','mascot','ai','relief','food')
    )
  );

drop policy if exists media_delete on storage.objects;
create policy media_delete on storage.objects for delete
  using (
    bucket_id = 'media'
    and (
      public.storage_owner(name) = auth.uid()
      or public.is_admin()
      or ((storage.foldername(name))[1] in ('news','ootd','mascot','ai','relief','food')
          and public.is_officer())
    )
  );

-- ============================================================================
--  46. ★ 안전장치 — 한 번에 많은 줄이 지워지지 않게 막습니다
-- ============================================================================
--  2026-11-19, 투표 표와 응모 명단이 delete 한 줄에 통째로 사라진 일이
--  있었습니다. 같은 일이 다시 일어나지 않도록, 중요한 표에서는
--  '한 번에 20줄 넘게 지우기'를 데이터베이스가 직접 거부하게 만듭니다.
--
--  정말 많이 지워야 할 때만, 같은 창에서 먼저 이 한 줄을 실행하세요.
--      set local app.bulk_delete_ok = 'yes';
--  그 창에서만, 그 번만 풀립니다.

-- (가) 보통 표 — 한 번에 20줄 넘게 지우면 막습니다
create or replace function public.guard_mass_delete()
returns trigger language plpgsql as $$
declare n int;
begin
  if coalesce(current_setting('app.bulk_delete_ok', true), '') = 'yes' then
    return null;
  end if;
  select count(*) into n from deleted;
  if n > 20 then
    raise exception '안전장치가 막았습니다 — "%" 에서 한 번에 %건을 지우려 했습니다. 정말 지우시려면 같은 창에서 먼저  set local app.bulk_delete_ok = ''yes'';  를 실행하세요.', tg_table_name, n;
  end if;
  return null;
end $$;

-- (나) 투표에 딸린 표 — 투표 자체를 지워서 함께 지워지는 것은 정상입니다.
--     투표는 그대로 둔 채 표만 무더기로 지우는 경우만 막습니다.
--     (2026-11-19 사고가 바로 이 경우였습니다)
create or replace function public.guard_poll_child_delete()
returns trigger language plpgsql as $$
declare n int; alive int;
begin
  if coalesce(current_setting('app.bulk_delete_ok', true), '') = 'yes' then
    return null;
  end if;
  select count(*) into n from deleted;
  if n <= 20 then
    return null;
  end if;
  select count(*) into alive
    from deleted d where exists (select 1 from public.polls p where p.id = d.poll_id);
  if alive = 0 then
    return null;
  end if;
  raise exception '안전장치가 막았습니다 — 투표는 그대로 둔 채 "%" 에서 %건을 지우려 했습니다. 정말 지우시려면 같은 창에서 먼저  set local app.bulk_delete_ok = ''yes'';  를 실행하세요.', tg_table_name, n;
end $$;

do $$
declare t text;
begin
  foreach t in array array['polls','posts','opinions','profiles','events','reports','expenses']
  loop
    execute format('drop trigger if exists guard_mass_delete on public.%I', t);
    execute format($f$create trigger guard_mass_delete after delete on public.%I
      referencing old table as deleted for each statement
      execute function public.guard_mass_delete()$f$, t);
  end loop;

  foreach t in array array['poll_ballots','poll_entries']
  loop
    execute format('drop trigger if exists guard_mass_delete on public.%I', t);
    execute format($f$create trigger guard_mass_delete after delete on public.%I
      referencing old table as deleted for each statement
      execute function public.guard_poll_child_delete()$f$, t);
  end loop;
end $$;

-- ============================================================================
--  47. 백업 — 관리자 콘솔에서 전체 자료를 한 번에 내려받습니다
-- ============================================================================
--  관리자 콘솔 '💾 백업' 메뉴의 단추가 이 함수를 부릅니다.
--  혁신행정담당관 · 운영 관리자만 부를 수 있습니다.

create or replace function public.backup_dump()
returns jsonb language plpgsql security definer set search_path = public as $$
declare r text; result jsonb;
begin
  select p.role into r from public.profiles p where p.id = auth.uid();
  if r is null or r not in ('officer','admin') then
    raise exception '백업은 혁신행정담당관 또는 운영 관리자만 내려받을 수 있습니다.';
  end if;

  select jsonb_build_object(
    'taken_at',         now(),
    'taken_by',         coalesce((select name from public.profiles where id = auth.uid()), ''),
    'polls',            (select coalesce(jsonb_agg(to_jsonb(t)),'[]'::jsonb) from public.polls t),
    'poll_ballots',     (select coalesce(jsonb_agg(to_jsonb(t)),'[]'::jsonb) from public.poll_ballots t),
    'poll_entries',     (select coalesce(jsonb_agg(to_jsonb(t)),'[]'::jsonb) from public.poll_entries t),
    'vote_journal',     (select coalesce(jsonb_agg(to_jsonb(t)),'[]'::jsonb) from public.vote_journal t),
    'posts',            (select coalesce(jsonb_agg(to_jsonb(t)),'[]'::jsonb) from public.posts t),
    'post_comments',    (select coalesce(jsonb_agg(to_jsonb(t)),'[]'::jsonb) from public.post_comments t),
    'post_likes',       (select coalesce(jsonb_agg(to_jsonb(t)),'[]'::jsonb) from public.post_likes t),
    'post_joins',       (select coalesce(jsonb_agg(to_jsonb(t)),'[]'::jsonb) from public.post_joins t),
    'opinions',         (select coalesce(jsonb_agg(to_jsonb(t)),'[]'::jsonb) from public.opinions t),
    'opinion_comments', (select coalesce(jsonb_agg(to_jsonb(t)),'[]'::jsonb) from public.opinion_comments t),
    'opinion_likes',    (select coalesce(jsonb_agg(to_jsonb(t)),'[]'::jsonb) from public.opinion_likes t),
    'comment_likes',    (select coalesce(jsonb_agg(to_jsonb(t)),'[]'::jsonb) from public.comment_likes t),
    'profiles',         (select coalesce(jsonb_agg(to_jsonb(t)),'[]'::jsonb) from public.profiles t),
    'events',           (select coalesce(jsonb_agg(to_jsonb(t)),'[]'::jsonb) from public.events t),
    'reports',          (select coalesce(jsonb_agg(to_jsonb(t)),'[]'::jsonb) from public.reports t),
    'expenses',         (select coalesce(jsonb_agg(to_jsonb(t)),'[]'::jsonb) from public.expenses t),
    'site',             (select coalesce(jsonb_agg(to_jsonb(t)),'[]'::jsonb) from public.site t),
    'visit_daily',      (select coalesce(jsonb_agg(to_jsonb(t)),'[]'::jsonb) from public.visit_daily t)
  ) into result;

  return result;
end $$;

revoke execute on function public.backup_dump() from anon;
grant  execute on function public.backup_dump() to authenticated;

-- ============================================================================
--  48. ★ 투표 기록장 — 표가 지워져도 되살릴 수 있게
-- ============================================================================
--  46절 안전장치는 '지우는 것'을 막습니다. 그런데 막는 담장은 넘을 수 있습니다.
--  (표를 통째로 비우거나 truncate, 안전장치를 떼어내고 지우거나, 표를 drop 하는 경우)
--
--  그래서 담장 하나에 기대지 않고, '표가 던져진 기록'을 따로 한 벌 더 쌓아 둡니다.
--    · 어느 표와도 연결하지 않습니다  → 무엇이 지워져도 함께 지워지지 않습니다
--    · 넣기만 되고 지우기는 아예 막습니다 → 쌓인 기록은 사라지지 않습니다
--    · 사이트·관리자 콘솔에서는 보이지 않습니다 (연락처가 들어 있으므로 완전 차단)
--    · 되살리기는 혁신행정담당관·관리자만, 함수로만 할 수 있습니다
--
--  즉 46절이 뚫려도 48절이 받칩니다. 2026-11-19 사고가 지금 일어나면
--  restore_votes() 한 번으로 표가 되돌아옵니다.

create table if not exists public.vote_journal (
  id      bigserial   primary key,
  at      timestamptz not null default now(),
  kind    text        not null,   -- 'ballot' 투표 표 | 'entry' 이벤트 응모
  op      text        not null,   -- 'I' 넣음 | 'U' 고침 | 'D' 지워짐
  poll_id uuid        not null,   -- ★ 일부러 references 를 걸지 않습니다
  user_id uuid        not null,   -- ★ 계정이 지워져도 기록은 남습니다
  payload jsonb       not null    -- 그 순간의 줄 전체
);

create index if not exists vote_journal_key_idx
  on public.vote_journal (kind, poll_id, user_id, at desc);

-- 사이트에서는 아예 손댈 수 없게 합니다 (정책을 하나도 만들지 않습니다)
alter table public.vote_journal enable row level security;
revoke all on public.vote_journal from anon, authenticated;

-- (가) 표가 들어오고·고쳐지고·지워질 때마다 기록장에 한 줄 남깁니다
create or replace function public.vote_journal_write()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  if tg_op = 'DELETE' then
    insert into public.vote_journal(kind, op, poll_id, user_id, payload)
    values (tg_argv[0], 'D', old.poll_id, old.user_id, to_jsonb(old));
  else
    insert into public.vote_journal(kind, op, poll_id, user_id, payload)
    values (tg_argv[0],
            case tg_op when 'INSERT' then 'I' else 'U' end,
            new.poll_id, new.user_id, to_jsonb(new));
  end if;
  return null;
end $$;

drop trigger if exists vote_journal_ballot on public.poll_ballots;
create trigger vote_journal_ballot
  after insert or update or delete on public.poll_ballots
  for each row execute function public.vote_journal_write('ballot');

drop trigger if exists vote_journal_entry on public.poll_entries;
create trigger vote_journal_entry
  after insert or update or delete on public.poll_entries
  for each row execute function public.vote_journal_write('entry');

-- (나) 기록장은 '넣기 전용' — 지우려 하면 몇 줄이든 막습니다
create or replace function public.guard_append_only()
returns trigger language plpgsql as $$
begin
  if coalesce(current_setting('app.bulk_delete_ok', true), '') = 'yes' then
    return null;
  end if;
  raise exception '안전장치가 막았습니다 — "%" 는 기록장이라 지울 수 없습니다. 꼭 지워야 하면 같은 창에서 먼저  set local app.bulk_delete_ok = ''yes'';  를 실행하세요.', tg_table_name;
end $$;

drop trigger if exists guard_append_only on public.vote_journal;
create trigger guard_append_only before delete on public.vote_journal
  for each statement execute function public.guard_append_only();

-- (다) 되살리기 — 기록장을 읽어, 지금 없는 표만 다시 채웁니다
--      규칙은 하나입니다 — '지워지기 직전의 마지막 내용'으로 돌려놓습니다.
--      사이트는 표를 고치기만 하고 지우지는 않으므로,
--      기록장의 'D'(지워짐)은 사고 아니면 생기지 않습니다.
--      as_of 를 주면 그 시각까지의 내용만 씁니다.
--      이미 있는 표는 건드리지 않습니다 → 몇 번 눌러도 안전합니다
create or replace function public.restore_votes(as_of timestamptz default null)
returns jsonb language plpgsql security definer set search_path = public as $$
declare r text; t timestamptz; nb int; ne int;
begin
  select p.role into r from public.profiles p where p.id = auth.uid();
  if r is null or r not in ('officer','admin') then
    raise exception '표 되살리기는 혁신행정담당관 또는 운영 관리자만 할 수 있습니다.';
  end if;
  t := coalesce(as_of, now());

  with last as (
    select distinct on (poll_id, user_id) poll_id, user_id, payload
      from public.vote_journal
     where kind = 'ballot' and at <= t and op <> 'D'
     order by poll_id, user_id, at desc, id desc
  )
  insert into public.poll_ballots
  select (jsonb_populate_record(null::public.poll_ballots, l.payload)).*
    from last l
   where exists (select 1 from public.polls p where p.id = l.poll_id)
     and exists (select 1 from auth.users  u where u.id = l.user_id)
  on conflict (poll_id, user_id) do nothing;
  get diagnostics nb = row_count;

  with last as (
    select distinct on (poll_id, user_id) poll_id, user_id, payload
      from public.vote_journal
     where kind = 'entry' and at <= t and op <> 'D'
     order by poll_id, user_id, at desc, id desc
  )
  insert into public.poll_entries
  select (jsonb_populate_record(null::public.poll_entries, l.payload)).*
    from last l
   where exists (select 1 from public.polls p where p.id = l.poll_id)
     and exists (select 1 from auth.users  u where u.id = l.user_id)
  on conflict (poll_id, user_id) do nothing;
  get diagnostics ne = row_count;

  return jsonb_build_object(
    'as_of', t, 'ballots_restored', nb, 'entries_restored', ne,
    'live_ballots', (select count(*) from public.poll_ballots),
    'live_entries', (select count(*) from public.poll_entries));
end $$;

-- (라) 기록장이 잘 쌓이는지 관리자 콘솔에서 눈으로 확인할 수 있게
create or replace function public.vote_journal_status()
returns jsonb language plpgsql security definer set search_path = public as $$
declare r text;
begin
  select p.role into r from public.profiles p where p.id = auth.uid();
  if r is null or r not in ('officer','admin') then
    raise exception '혁신행정담당관 또는 운영 관리자만 볼 수 있습니다.';
  end if;
  return jsonb_build_object(
    'rows',         (select count(*) from public.vote_journal),
    'kept_ballots', (select count(*) from (select distinct poll_id, user_id
                       from public.vote_journal where kind = 'ballot') s),
    'kept_entries', (select count(*) from (select distinct poll_id, user_id
                       from public.vote_journal where kind = 'entry') s),
    'first_at',     (select min(at) from public.vote_journal),
    'last_at',      (select max(at) from public.vote_journal),
    'live_ballots', (select count(*) from public.poll_ballots),
    'live_entries', (select count(*) from public.poll_entries));
end $$;

revoke execute on function public.restore_votes(timestamptz) from anon;
grant  execute on function public.restore_votes(timestamptz) to authenticated;
revoke execute on function public.vote_journal_status() from anon;
grant  execute on function public.vote_journal_status() to authenticated;

-- (마) 처음 한 번 — 지금 들어 있는 표를 기록장에 담아 둡니다
--     기록장은 '앞으로 들어올 표'만 자동으로 받습니다. 이 절이 없으면
--     48절을 켜기 전에 이미 던져진 표는 기록장에 없어 되살릴 수 없습니다.
--     이미 담긴 것은 건너뛰므로, 몇 번 실행해도 중복되지 않습니다.
insert into public.vote_journal(at, kind, op, poll_id, user_id, payload)
select coalesce(b.updated_at, b.created_at, now()), 'ballot', 'I', b.poll_id, b.user_id, to_jsonb(b)
  from public.poll_ballots b
 where not exists (select 1 from public.vote_journal j
                    where j.kind = 'ballot' and j.poll_id = b.poll_id and j.user_id = b.user_id);

insert into public.vote_journal(at, kind, op, poll_id, user_id, payload)
select coalesce(e.updated_at, e.created_at, now()), 'entry', 'I', e.poll_id, e.user_id, to_jsonb(e)
  from public.poll_entries e
 where not exists (select 1 from public.vote_journal j
                    where j.kind = 'entry' and j.poll_id = e.poll_id and j.user_id = e.user_id);

-- ============================================================================
--  49. ★ 통째로 비우기(truncate) 차단 — 46절의 구멍을 막습니다
-- ============================================================================
--  46절은 'delete' 만 봅니다. 그런데 'truncate' 는 delete 가 아니어서
--  46절 안전장치를 그냥 지나갑니다. 한 줄로 표를 완전히 비우는 명령입니다.
--  그래서 truncate 전용 안전장치를 따로 답니다. 여기서는 몇 줄이든 무조건 막습니다.

create or replace function public.guard_truncate()
returns trigger language plpgsql as $$
begin
  if coalesce(current_setting('app.bulk_delete_ok', true), '') = 'yes' then
    return null;
  end if;
  raise exception '안전장치가 막았습니다 — "%" 를 통째로 비우려(truncate) 했습니다. 정말 비우시려면 같은 창에서 먼저  set local app.bulk_delete_ok = ''yes'';  를 실행하세요.', tg_table_name;
end $$;

do $$
declare t text;
begin
  foreach t in array array['polls','poll_ballots','poll_entries','vote_journal',
                           'posts','post_comments','post_likes','post_joins',
                           'opinions','opinion_comments','opinion_likes','comment_likes',
                           'profiles','events','reports','expenses']
  loop
    execute format('drop trigger if exists guard_truncate on public.%I', t);
    execute format('create trigger guard_truncate before truncate on public.%I
      for each statement execute function public.guard_truncate()', t);
  end loop;
end $$;

-- ============================================================================
--  50. 일정에 종료일·색상 더하기 (구글 캘린더식 기간 띠)
--  ---------------------------------------------------------------------------
--  이미 쓰고 있는 데이터베이스를 위한 절입니다. 7절의 create table 에도 같은
--  칸을 적어 두었지만, 'create table if not exists' 는 이미 있는 표를 고치지
--  않으므로 여기서 따로 더합니다.
--
--    end_date — 종료일. 비워 두면 지금까지처럼 하루짜리 일정입니다.
--    color    — 달력에 그려지는 띠 색. 여섯 가지만 받습니다.
--
--  기존 일정은 하나도 바뀌지 않습니다. 빈 칸이 붙을 뿐입니다.
-- ============================================================================
alter table public.events add column if not exists end_date date;
alter table public.events add column if not exists color    text not null default 'blue';

-- 색 이름은 여섯 가지만 (오타로 엉뚱한 값이 들어가지 않게)
do $$
begin
  if not exists (select 1 from pg_constraint
                  where conrelid = 'public.events'::regclass
                    and conname  = 'events_color_check') then
    alter table public.events
      add constraint events_color_check
      check (color in ('blue','green','orange','pink','purple','gray'));
  end if;
end $$;

-- 종료일은 시작일보다 앞설 수 없습니다
do $$
begin
  if not exists (select 1 from pg_constraint
                  where conrelid = 'public.events'::regclass
                    and conname  = 'events_range_check') then
    alter table public.events
      add constraint events_range_check
      check (end_date is null or end_date >= ev_date);
  end if;
end $$;

-- ============================================================================
--  51. 출근룩 콘테스트 마감 (12/1 0시부터 참여 불가)
--  ---------------------------------------------------------------------------
--  11/30(월) 자정이 지나면 데이터베이스가 직접 막습니다.
--    · 사진 새로 올리기·고치기 → 막힘   · 좋아요 → 막힘(순위 고정)
--    · 보기·순위·응원 댓글·사진 내리기 → 그대로
--  화면(index.html OOTD_END)과 같은 시각이며, 화면만으로는 개발자 도구로
--  우회할 수 있어 여기서도 막습니다.
--  마감 시각을 바꾸려면 ootd_deadline() 의 날짜 한 줄만 고치면 됩니다.
-- ============================================================================
-- ── ① 마감 시각을 한곳에 둡니다 ─────────────────────────────────────────────
--    '+09' 는 한국 시간이라는 뜻입니다. 서버가 어느 나라에 있든 같은 순간입니다.
create or replace function public.ootd_deadline()
returns timestamptz language sql immutable as $$
  select timestamptz '2026-12-01 00:00+09'
$$;


-- ── ② 사진 올리기·고치기 막기 ───────────────────────────────────────────────
--    이미 있던 '한 사람 한 장' 확인(43절)에 마감 확인을 더합니다.
create or replace function public.check_ootd_one()
returns trigger language plpgsql security definer set search_path = public as $$
declare nm text; tm text;
begin
  if new.board <> 'ootd' then return new; end if;

  -- 마감 뒤에는 새로 올리지도, 고치지도 못합니다
  if now() >= public.ootd_deadline() then
    raise exception '출근룩 콘테스트는 11월 30일 자정으로 마감되었습니다. 사진과 순위는 그대로 보실 수 있습니다.';
  end if;

  -- 고치는 경우는 여기까지만 확인하면 됩니다 (아래는 새로 올릴 때만)
  if tg_op = 'UPDATE' then return new; end if;

  -- 같은 계정으로 이미 올린 사진이 있는가
  if exists (select 1 from public.posts p
              where p.board = 'ootd' and p.author_id = new.author_id) then
    raise exception '출근룩은 한 사람이 한 장만 올릴 수 있습니다. 이미 올리신 사진을 고쳐 주세요.';
  end if;

  -- 이름과 소속이 똑같은 사진이 이미 있는가(둘 다 적혀 있을 때만 확인)
  nm := lower(btrim(coalesce(new.author_name, '')));
  tm := lower(btrim(coalesce(new.author_team, '')));
  if nm <> '' and tm <> '' and exists (
       select 1 from public.posts p
        where p.board = 'ootd'
          and lower(btrim(coalesce(p.author_name, ''))) = nm
          and lower(btrim(coalesce(p.author_team, ''))) = tm) then
    raise exception '이미 같은 이름·소속으로 올린 출근룩이 있습니다. 한 사람이 한 장만 올릴 수 있습니다.';
  end if;

  return new;
end $$;

--    새로 올릴 때뿐 아니라 고칠 때도 확인하도록 방아쇠를 다시 답니다
drop trigger if exists posts_ootd_one on public.posts;
create trigger posts_ootd_one before insert or update on public.posts
  for each row execute function public.check_ootd_one();


-- ── ③ 좋아요 막기 ───────────────────────────────────────────────────────────
--    마감 뒤에 눌리는 좋아요만 막습니다. 이미 눌린 좋아요는 그대로입니다.
--    (취소도 막습니다 — 마감 시각의 숫자가 그대로 남아야 하니까요)
create or replace function public.guard_ootd_like()
returns trigger language plpgsql security definer set search_path = public as $$
declare bd text; pid uuid;
begin
  if tg_op = 'DELETE' then pid := old.post_id; else pid := new.post_id; end if;

  -- 사진 자체를 내리면 좋아요도 따라 지워집니다. 그때는 글이 이미 없어서
  -- bd 가 비고, 아래 조건에 걸리지 않습니다 — 삭제는 막히지 않습니다.
  select p.board into bd from public.posts p where p.id = pid;

  if bd = 'ootd' and now() >= public.ootd_deadline() then
    raise exception '콘테스트가 마감되어 좋아요를 누를 수 없습니다.';
  end if;

  if tg_op = 'DELETE' then return old; end if;
  return new;
end $$;

drop trigger if exists ootd_like_closed on public.post_likes;
create trigger ootd_like_closed before insert or delete on public.post_likes
  for each row execute function public.guard_ootd_like();
