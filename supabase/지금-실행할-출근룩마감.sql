-- ============================================================================
--  새소리단 — 출근룩 콘테스트 마감 (12/1 0시부터 참여 불가)
--
--  ▷ 무엇을 합니다
--     11월 30일(월) 자정이 지나면 데이터베이스가 직접 막습니다.
--
--       · 출근룩 사진 새로 올리기  → 막힘
--       · 출근룩 사진 고치기       → 막힘
--       · 출근룩 사진에 좋아요     → 막힘 (순위가 더 바뀌지 않게)
--
--     그대로 두는 것 : 사진 보기, 순위 보기, 응원 댓글, 사진 내리기(삭제)
--
--  ▷ 왜 화면만으로는 부족한가
--     화면에서 단추를 숨겨도, 브라우저 개발자 도구를 쓸 줄 아는 사람은
--     그냥 보낼 수 있습니다. 데이터베이스에서 막아야 확실합니다.
--
--  ★ 이 파일에는 지우는 문장이 하나도 없습니다.
--     delete · truncate · drop table 이 한 줄도 들어 있지 않습니다.
--     이미 올라온 사진과 좋아요는 하나도 건드리지 않습니다.
--     밸런스게임 투표 표도 전혀 건드리지 않습니다.
--
--  ★ 여러 번 실행해도 안전합니다. (create or replace · drop trigger if exists)
--
--  ▷ 하는 방법
--     ① Supabase → 왼쪽 메뉴 'SQL Editor' → 'New query'
--     ② 이 파일 전체를 복사해서 붙여넣기 (Ctrl+A → Ctrl+C → 붙여넣기)
--     ③ 오른쪽 아래 'Run' 단추 (또는 Ctrl+Enter)
--     ④ 맨 아래에 마감 시각이 표로 나오면 다 된 것입니다
--
--  ▷ 마감 시각을 바꾸려면
--     아래 ootd_deadline() 함수의 날짜 한 줄만 고쳐서 다시 실행하세요.
--     (예: 하루 더 늘리려면 '2026-12-02 00:00+09' 로)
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


-- ── 확인용 — 마감 시각과 지금 상태를 눈으로 봅니다 ──────────────────────────
select to_char(public.ootd_deadline() at time zone 'Asia/Seoul',
                'YYYY년 MM월 DD일 HH24시 MI분')              as "마감 시각(한국)",
       to_char(now() at time zone 'Asia/Seoul',
                'YYYY년 MM월 DD일 HH24시 MI분')              as "지금(한국)",
       case when now() >= public.ootd_deadline()
            then '마감됨 — 더 못 올리고 좋아요도 안 눌립니다'
            else '진행 중 — 마감까지 약 ' ||
                 round(extract(epoch from (public.ootd_deadline() - now())) / 3600) ||
                 '시간 남음'
       end                                                   as "상태",
       (select count(*) from public.posts where board = 'ootd')      as "올라온 사진",
       (select coalesce(sum(p.likes), 0) from public.posts p
         where p.board = 'ootd')                                     as "좋아요 합계";
