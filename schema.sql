-- ============================================================
--  Say It Here — anonymous vent wall
--  by Raheem (sncrly.devs)
-- ============================================================

create extension if not exists pgcrypto;

-- ---------- PUBLIC TABLES (what everyone can read) ----------
-- No author column here on purpose: nothing a visitor can read
-- links a post or reply to a person.

create table if not exists public.vents (
  id          uuid primary key default gen_random_uuid(),
  body        text not null check (char_length(body) between 1 and 1200),
  mood        text not null default 'just'
              check (mood in ('heavy','angry','tired','anxious','lonely','just')),
  alias       text not null,
  hug_count   int  not null default 0,
  reply_count int  not null default 0,
  hidden      boolean not null default false,
  created_at  timestamptz not null default now()
);
create index if not exists vents_feed_idx on public.vents (created_at desc) where not hidden;

create table if not exists public.replies (
  id         uuid primary key default gen_random_uuid(),
  vent_id    uuid not null references public.vents(id) on delete cascade,
  body       text not null check (char_length(body) between 1 and 600),
  alias      text not null,
  is_op      boolean not null default false,
  hidden     boolean not null default false,
  created_at timestamptz not null default now()
);
create index if not exists replies_thread_idx on public.replies (vent_id, created_at);

-- ---------- PRIVATE SCHEMA (never exposed by the API) ----------
create schema if not exists private;

-- who wrote what: only the database functions can read this
create table if not exists private.authors (
  kind       text not null check (kind in ('vent','reply')),
  item_id    uuid not null,
  user_id    uuid not null,
  created_at timestamptz not null default now(),
  primary key (kind, item_id)
);
create index if not exists authors_user_idx on private.authors (user_id, kind, created_at);

create table if not exists private.hugs (
  vent_id uuid not null references public.vents(id) on delete cascade,
  user_id uuid not null,
  primary key (vent_id, user_id)
);

create table if not exists private.reports (
  kind       text not null check (kind in ('vent','reply')),
  item_id    uuid not null,
  user_id    uuid not null,
  reason     text,
  created_at timestamptz not null default now(),
  primary key (kind, item_id, user_id)
);

-- words/phrases that send a reply to the review queue instead of the wall
create table if not exists private.blocked_terms (term text primary key);

create table if not exists private.banned_users (
  user_id    uuid primary key,
  reason     text,
  created_at timestamptz not null default now()
);

-- everything hidden automatically lands here for you to review
create table if not exists private.mod_queue (
  id         bigserial primary key,
  kind       text not null,
  item_id    uuid not null,
  reason     text not null,          -- 'filter' or 'reports'
  resolved   boolean not null default false,
  created_at timestamptz not null default now()
);

-- tune these numbers to taste
create table if not exists private.settings (
  key   text primary key,
  value int  not null
);
insert into private.settings values
  ('vents_per_10min',   3),
  ('replies_per_10min', 12),
  ('reports_to_hide',   3)
on conflict (key) do nothing;

-- a starter list aimed at harassment, not at venting (swearing is fine).
-- Add your own: insert into private.blocked_terms values ('...');
insert into private.blocked_terms values
  ('kill yourself'), ('kys'), ('go die'), ('nobody cares about you'),
  ('you should die'), ('end yourself'), ('attention seeker'), ('drink bleach')
on conflict do nothing;

-- ---------- LOCK IT DOWN ----------
revoke all on schema private from public, anon, authenticated;
revoke all on all tables in schema private from public, anon, authenticated;

alter table public.vents   enable row level security;
alter table public.replies enable row level security;

revoke insert, update, delete, truncate on public.vents, public.replies from anon, authenticated;
grant select on public.vents, public.replies to anon, authenticated;

drop policy if exists "read visible vents" on public.vents;
create policy "read visible vents" on public.vents
  for select to anon, authenticated using (not hidden);

drop policy if exists "read visible replies" on public.replies;
create policy "read visible replies" on public.replies
  for select to anon, authenticated using (
    not hidden and exists (select 1 from public.vents v where v.id = vent_id and not v.hidden)
  );

-- ---------- HELPERS ----------
create or replace function private.setting(k text) returns int
language sql stable security definer set search_path = '' as $$
  select value from private.settings where key = k
$$;

create or replace function private.random_alias() returns text
language sql volatile set search_path = '' as $$
  select (array['Quiet','Gentle','Sleepy','Restless','Silver','Soft','Wandering','Hidden',
                'Brave','Tender','Midnight','Faraway','Velvet','Drifting','Patient','Rainy',
                'Hazy','Warm','Little','Lunar'])[1 + floor(random()*20)::int]
      || ' ' ||
         (array['Heron','Otter','Moth','Fox','Lantern','Willow','Owl','Comet','Sparrow','Firefly',
                'Whale','Fern','Raven','Pebble','Hare','Lynx','Cloud','Ember','Koi','Finch'])[1 + floor(random()*20)::int]
$$;

create or replace function private.current_user_checked() returns uuid
language plpgsql stable security definer set search_path = '' as $$
declare uid uuid := auth.uid();
begin
  if uid is null then raise exception 'not_signed_in'; end if;
  if exists (select 1 from private.banned_users b where b.user_id = uid) then
    raise exception 'banned';
  end if;
  return uid;
end $$;

-- whole-word / whole-phrase match, case-insensitive
create or replace function private.is_blocked(t text) returns boolean
language sql stable security definer set search_path = '' as $$
  select exists (
    select 1 from private.blocked_terms b
    where lower(t) ~ ('\m' || regexp_replace(lower(b.term), '([.^$*+?()\[\]{}|\\])', '\\\1', 'g') || '\M')
  )
$$;

create or replace function private.too_fast(uid uuid, k text, lim int) returns boolean
language sql stable security definer set search_path = '' as $$
  select count(*) >= lim from private.authors a
  where a.user_id = uid and a.kind = k and a.created_at > now() - interval '10 minutes'
$$;

-- ---------- API: what the page is allowed to call ----------

drop function if exists public.post_vent(text, text);
create function public.post_vent(p_body text, p_mood text)
returns json language plpgsql security definer set search_path = '' as $$
declare
  uid uuid := private.current_user_checked();
  b   text := btrim(p_body);
  vid uuid;
  nm  text := private.random_alias();
begin
  if b is null or char_length(b) = 0 or char_length(b) > 1200 then raise exception 'bad_length'; end if;
  if private.too_fast(uid, 'vent', private.setting('vents_per_10min')) then raise exception 'slow_down'; end if;

  insert into public.vents (body, mood, alias)
  values (b, coalesce(nullif(p_mood, ''), 'just'), nm)
  returning id into vid;

  insert into private.authors (kind, item_id, user_id) values ('vent', vid, uid);
  return json_build_object('id', vid, 'alias', nm);
end $$;

drop function if exists public.post_reply(uuid, text);
create function public.post_reply(p_vent uuid, p_body text)
returns json language plpgsql security definer set search_path = '' as $$
declare
  uid   uuid := private.current_user_checked();
  b     text := btrim(p_body);
  vname text;
  nm    text;
  op    boolean;
  held  boolean;
  rid   uuid;
  tries int := 0;
begin
  if b is null or char_length(b) = 0 or char_length(b) > 600 then raise exception 'bad_length'; end if;
  select v.alias into vname from public.vents v where v.id = p_vent and not v.hidden;
  if not found then raise exception 'not_found'; end if;
  if private.too_fast(uid, 'reply', private.setting('replies_per_10min')) then raise exception 'slow_down'; end if;

  op := exists (select 1 from private.authors a where a.kind = 'vent' and a.item_id = p_vent and a.user_id = uid);

  if op then
    nm := vname;
  else
    -- same person keeps one name inside a thread, a different one everywhere else
    select r.alias into nm
      from public.replies r join private.authors a on a.kind = 'reply' and a.item_id = r.id
     where r.vent_id = p_vent and a.user_id = uid and not r.is_op
     limit 1;
    if nm is null then
      loop
        nm := private.random_alias();
        tries := tries + 1;
        exit when (nm <> vname and not exists
                    (select 1 from public.replies r where r.vent_id = p_vent and r.alias = nm))
               or tries > 12;
      end loop;
      if nm = vname then nm := nm || ' Two'; end if;
    end if;
  end if;

  held := private.is_blocked(b);

  insert into public.replies (vent_id, body, alias, is_op, hidden)
  values (p_vent, b, nm, op, held)
  returning id into rid;

  insert into private.authors (kind, item_id, user_id) values ('reply', rid, uid);

  if held then
    insert into private.mod_queue (kind, item_id, reason) values ('reply', rid, 'filter');
  else
    update public.vents set reply_count = reply_count + 1 where id = p_vent;
  end if;

  return json_build_object('id', rid, 'alias', nm, 'is_op', op, 'held', held);
end $$;

drop function if exists public.toggle_hug(uuid);
create function public.toggle_hug(p_vent uuid)
returns json language plpgsql security definer set search_path = '' as $$
declare
  uid uuid := private.current_user_checked();
  had boolean;
  n   int;
begin
  if not exists (select 1 from public.vents v where v.id = p_vent and not v.hidden) then
    raise exception 'not_found';
  end if;
  delete from private.hugs where vent_id = p_vent and user_id = uid;
  had := found;
  if not had then insert into private.hugs (vent_id, user_id) values (p_vent, uid); end if;
  update public.vents set hug_count = (select count(*) from private.hugs h where h.vent_id = p_vent)
   where id = p_vent returning hug_count into n;
  return json_build_object('hugged', not had, 'count', n);
end $$;

drop function if exists public.report_item(text, uuid, text);
create function public.report_item(p_kind text, p_id uuid, p_reason text)
returns json language plpgsql security definer set search_path = '' as $$
declare
  uid uuid := private.current_user_checked();
  n   int;
  was_hidden boolean;
  parent uuid;
begin
  if p_kind not in ('vent','reply') then raise exception 'bad_kind'; end if;
  if p_kind = 'vent' then
    select hidden into was_hidden from public.vents where id = p_id;
  else
    select hidden, vent_id into was_hidden, parent from public.replies where id = p_id;
  end if;
  if not found then raise exception 'not_found'; end if;

  insert into private.reports (kind, item_id, user_id, reason)
  values (p_kind, p_id, uid, left(p_reason, 200))
  on conflict do nothing;

  select count(*) into n from private.reports r where r.kind = p_kind and r.item_id = p_id;

  if not was_hidden and n >= private.setting('reports_to_hide') then
    if p_kind = 'vent' then
      update public.vents set hidden = true where id = p_id;
    else
      update public.replies set hidden = true where id = p_id;
      update public.vents set reply_count = greatest(reply_count - 1, 0) where id = parent;
    end if;
    insert into private.mod_queue (kind, item_id, reason) values (p_kind, p_id, 'reports');
  end if;
  return json_build_object('ok', true);
end $$;

-- lets the page mark "yours" and "you hugged this" for the current visitor only
drop function if exists public.my_state(uuid[]);
create function public.my_state(p_vents uuid[])
returns json language sql stable security definer set search_path = '' as $$
  select json_build_object(
    'mine',   coalesce((select json_agg(a.item_id) from private.authors a
                         where a.kind = 'vent' and a.user_id = auth.uid() and a.item_id = any(p_vents)), '[]'::json),
    'hugged', coalesce((select json_agg(h.vent_id) from private.hugs h
                         where h.user_id = auth.uid() and h.vent_id = any(p_vents)), '[]'::json)
  )
$$;

-- the visitor's own posts + threads they replied to, newest activity first.
-- "others" = times of visible replies written by someone else (for the "new replies" badge).
-- Includes the visitor's own hidden posts so they can see they're under review.
drop function if exists public.my_threads();
create function public.my_threads()
returns json language sql stable security definer set search_path = '' as $$
  with involved as (
    select a.item_id as vent_id, 'posted' as role
      from private.authors a where a.kind = 'vent' and a.user_id = auth.uid()
    union all
    select r.vent_id, 'replied'
      from private.authors a join public.replies r on r.id = a.item_id
     where a.kind = 'reply' and a.user_id = auth.uid()
  ), m as (
    select vent_id, min(role) as role from involved group by vent_id   -- 'posted' wins
  ), t as (
    select v.id, v.body, v.mood, v.alias, v.hug_count, v.reply_count, v.created_at, v.hidden, m.role,
           coalesce((select json_agg(r.created_at order by r.created_at)
                       from public.replies r
                       left join private.authors a on a.kind = 'reply' and a.item_id = r.id
                      where r.vent_id = v.id and not r.hidden
                        and a.user_id is distinct from auth.uid()), '[]'::json) as others,
           greatest(v.created_at, coalesce((select max(r.created_at) from public.replies r
                                             where r.vent_id = v.id and not r.hidden), v.created_at)) as last_activity
      from m join public.vents v on v.id = m.vent_id
     order by last_activity desc
     limit 60
  )
  select coalesce(json_agg(t order by t.last_activity desc), '[]'::json) from t
$$;

-- ---------- MODERATION (run these yourself in the SQL Editor) ----------

-- put a hidden post/reply back, using its id from private.mod_queue
create or replace function private.restore(p_queue_id bigint) returns text
language plpgsql security definer set search_path = '' as $$
declare k text; iid uuid; parent uuid;
begin
  update private.mod_queue set resolved = true where id = p_queue_id returning kind, item_id into k, iid;
  if not found then return 'no such queue item'; end if;
  if k = 'vent' then
    update public.vents set hidden = false where id = iid;
  else
    update public.replies set hidden = false where id = iid returning vent_id into parent;
    update public.vents v set reply_count =
      (select count(*) from public.replies r where r.vent_id = v.id and not r.hidden) where v.id = parent;
  end if;
  delete from private.reports where item_id = iid;
  return 'restored';
end $$;

-- delete a post/reply for good (by its id); also marks it resolved in the queue
create or replace function private.remove(p_item uuid) returns text
language plpgsql security definer set search_path = '' as $$
declare parent uuid;
begin
  delete from public.replies where id = p_item returning vent_id into parent;
  if parent is not null then
    update public.vents v set reply_count =
      (select count(*) from public.replies r where r.vent_id = v.id and not r.hidden) where v.id = parent;
  else
    delete from public.vents where id = p_item;
  end if;
  update private.mod_queue set resolved = true where item_id = p_item;
  return 'removed';
end $$;

-- ban the anonymous session that wrote a post/reply (never reveals who it is)
create or replace function private.ban_author(p_item uuid, p_reason text default null) returns text
language sql security definer set search_path = '' as $$
  insert into private.banned_users (user_id, reason)
  select user_id, p_reason from private.authors where item_id = p_item
  on conflict do nothing;
  select 'banned';
$$;

revoke execute on all functions in schema private from public, anon, authenticated;
revoke execute on function public.post_vent(text,text), public.post_reply(uuid,text),
  public.toggle_hug(uuid), public.report_item(text,uuid,text), public.my_state(uuid[]),
  public.my_threads()
  from public, anon;
grant execute on function public.post_vent(text,text), public.post_reply(uuid,text),
  public.toggle_hug(uuid), public.report_item(text,uuid,text), public.my_state(uuid[]),
  public.my_threads()
  to authenticated;

-- live updates for the wall
do $$ begin
  alter publication supabase_realtime add table public.vents, public.replies;
exception when others then null; end $$;
