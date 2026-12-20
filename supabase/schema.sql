-- けーじばん：Supabase用の表と仕組み
-- Supabaseの「SQL Editor」にこのファイルの中身を全部貼り付けて「Run」を押すと準備できます。
-- 管理者パスワードは、このあと set_admin_password.sql で決めます。

create extension if not exists pgcrypto;

-- ===== スレッド =====
create table if not exists public.threads (
  id      text primary key default ('t' || replace(gen_random_uuid()::text, '-', '')),
  title   text not null check (char_length(title) between 1 and 80),
  head    text not null default '',
  n       int  not null default 0,                 -- レス数（書き込むたびに増える）
  at      timestamptz not null default now(),      -- スレが立った時刻
  bump    timestamptz not null default now(),      -- 最後に「上がった」時刻（sageでは変わらない）
  last    timestamptz not null default now(),      -- 最後に書き込まれた時刻
  closed  boolean not null default false,          -- 1000に達したら true
  pinned  boolean not null default false           -- お知らせに固定
);

-- ===== 書き込み =====
create table if not exists public.posts (
  id        bigint generated always as identity primary key,
  thread_id text not null references public.threads(id) on delete cascade,
  no        int  not null,                         -- 投稿番号（掲示板側で順番に配る）
  at        timestamptz not null default now(),    -- 書き込み時刻（掲示板側の時計）
  name      text not null default '' check (char_length(name) <= 40),
  mail      text not null default '' check (char_length(mail) <= 40),
  body      text not null check (char_length(body) <= 1000),
  imgs      text[] not null default '{}' check (cardinality(imgs) <= 4),
  hid       text not null default '' check (char_length(hid) <= 12),   -- 日替わりID
  ab        boolean not null default false,        -- あぼーん済み
  unique (thread_id, no)
);
create index if not exists posts_thread_no on public.posts (thread_id, no);

-- だれでも読めるが、直接は書き換えられない（書き込みは下の関数だけ）
alter table public.threads enable row level security;
alter table public.posts   enable row level security;
drop policy if exists "read threads" on public.threads;
drop policy if exists "read posts"   on public.posts;
create policy "read threads" on public.threads for select using (true);
create policy "read posts"   on public.posts   for select using (true);
grant usage on schema public to anon, authenticated;
grant select on public.threads, public.posts to anon, authenticated;
revoke insert, update, delete on public.threads, public.posts from anon, authenticated;

-- ===== 管理者パスワード（外からは見えない場所に保存） =====
create schema if not exists private;
revoke all on schema private from public;
create table if not exists private.admin (
  id int primary key default 1 check (id = 1),
  pass_hash text not null
);

create or replace function private.is_admin(p_pw text) returns boolean
language sql stable security definer set search_path = private, public, extensions as $$
  select exists (select 1 from private.admin where pass_hash = crypt(coalesce(p_pw, ''), pass_hash));
$$;

-- ===== 書き込む =====
create or replace function public.new_post(
  p_thread text, p_name text, p_mail text, p_body text, p_imgs text[], p_hid text
) returns int
language plpgsql security definer set search_path = public as $$
declare
  t public.threads;
  v_no int;
  v_img text;
begin
  if p_body is null or btrim(p_body) = '' then raise exception '本文を入れてください'; end if;
  if char_length(p_body) > 1000 then raise exception '本文は1000文字までです'; end if;
  if cardinality(coalesce(p_imgs, '{}')) > 4 then raise exception '画像は4枚までです'; end if;
  foreach v_img in array coalesce(p_imgs, '{}') loop
    if v_img !~ '^[0-9]{4}/[A-Za-z0-9_-]{6,40}[.]jpg$' then raise exception '画像の指定が正しくありません'; end if;
  end loop;

  -- このスレを一時的に「順番待ち」にして、番号がかぶらないようにする
  select * into t from public.threads where id = p_thread for update;
  if not found then raise exception 'スレッドが見つかりません'; end if;
  if t.closed or t.n >= 1000 then raise exception 'このスレッドは1000に達したので書き込めません'; end if;
  if t.last < now() - interval '30 days' then raise exception '過去ログには書き込めません'; end if;

  v_no := t.n + 1;
  insert into public.posts (thread_id, no, name, mail, body, imgs, hid)
  values (p_thread, v_no, left(coalesce(p_name, ''), 40), left(coalesce(p_mail, ''), 40),
          p_body, coalesce(p_imgs, '{}'), left(coalesce(p_hid, ''), 12));

  update public.threads set
    n      = v_no,
    last   = now(),
    bump   = case when position('sage' in coalesce(p_mail, '')) > 0 then bump else now() end,
    closed = (v_no >= 1000)
  where id = p_thread;
  return v_no;
end $$;

-- ===== スレッドを立てる =====
create or replace function public.new_thread(
  p_title text, p_name text, p_mail text, p_body text, p_imgs text[], p_hid text
) returns text
language plpgsql security definer set search_path = public as $$
declare v_id text;
begin
  if p_title is null or btrim(p_title) = '' then raise exception 'タイトルを入れてください'; end if;
  insert into public.threads (title, head)
  values (left(btrim(p_title), 80), left(regexp_replace(coalesce(p_body, ''), '\s+', ' ', 'g'), 60))
  returning id into v_id;
  perform public.new_post(v_id, p_name, p_mail, p_body, p_imgs, p_hid);
  return v_id;
end $$;

-- ===== 管理者だけの操作 =====
create or replace function public.admin_check(p_pw text) returns boolean
language sql security definer set search_path = public as $$
  select private.is_admin(p_pw);
$$;

create or replace function public.admin_aborn(p_pw text, p_post bigint) returns void
language plpgsql security definer set search_path = public as $$
begin
  if not private.is_admin(p_pw) then raise exception '管理者パスワードが違います'; end if;
  update public.posts set ab = true, body = '', imgs = '{}', name = '', mail = '' where id = p_post;
end $$;

create or replace function public.admin_rename(p_pw text, p_thread text, p_title text) returns void
language plpgsql security definer set search_path = public as $$
begin
  if not private.is_admin(p_pw) then raise exception '管理者パスワードが違います'; end if;
  if p_title is null or btrim(p_title) = '' then raise exception 'タイトルを入れてください'; end if;
  update public.threads set title = left(btrim(p_title), 80) where id = p_thread;
end $$;

create or replace function public.admin_pin(p_pw text, p_thread text, p_pinned boolean) returns void
language plpgsql security definer set search_path = public as $$
begin
  if not private.is_admin(p_pw) then raise exception '管理者パスワードが違います'; end if;
  update public.threads set pinned = p_pinned where id = p_thread;
end $$;

create or replace function public.admin_delete_thread(p_pw text, p_thread text) returns void
language plpgsql security definer set search_path = public as $$
begin
  if not private.is_admin(p_pw) then raise exception '管理者パスワードが違います'; end if;
  delete from public.threads where id = p_thread;   -- 書き込みも一緒に消える
end $$;

revoke execute on function public.new_post, public.new_thread, public.admin_check,
  public.admin_aborn, public.admin_rename, public.admin_pin, public.admin_delete_thread from public;
grant execute on function public.new_post, public.new_thread, public.admin_check,
  public.admin_aborn, public.admin_rename, public.admin_pin, public.admin_delete_thread to anon, authenticated;
revoke execute on function private.is_admin from public;

-- ===== 新着をすぐ届ける（Realtime） =====
do $$ begin
  if exists (select 1 from pg_publication where pubname = 'supabase_realtime') then
    begin alter publication supabase_realtime add table public.threads; exception when duplicate_object then null; end;
    begin alter publication supabase_realtime add table public.posts;   exception when duplicate_object then null; end;
  end if;
end $$;

-- ===== 画像の置き場所（Storage） =====
do $$ begin
  if exists (select 1 from information_schema.schemata where schema_name = 'storage') then
    insert into storage.buckets (id, name, public, file_size_limit, allowed_mime_types)
    values ('images', 'images', true, 5242880, array['image/jpeg','image/png','image/webp','image/gif'])
    on conflict (id) do nothing;
    drop policy if exists "keijiban upload" on storage.objects;
    create policy "keijiban upload" on storage.objects for insert to anon, authenticated
      with check (bucket_id = 'images');
  end if;
end $$;

-- 管理者パスワードは、このあと set_admin_password.sql で自分で決めてください。
-- 決めるまでは、だれも管理者になれません（安全な状態です）。
