-- The Christmas Cheat Sheet: what the shared store keeps, and who may see what.
-- Safe to run more than once. Nothing here is secret.
--
-- The rule that matters most: nobody is ever sent the marks on a sheet they own.
-- A phone has a silent identity (anonymous sign-in). Saying "this sheet is mine" adds that
-- identity to the sheet's owners and can never be undone, so it only ever hides more.

create table if not exists families (
  id uuid primary key default gen_random_uuid(),
  code text unique not null check (code ~ '^[a-z0-9]{12,24}$'),
  name text not null check (char_length(name) between 1 and 60),
  created_at timestamptz not null default now()
);
create table if not exists members (
  family_id uuid not null references families on delete cascade,
  uid uuid not null,
  name text not null default '' check (char_length(name) <= 40),
  joined_at timestamptz not null default now(),
  primary key (family_id, uid)
);
create table if not exists sheets (
  id text primary key check (id ~ '^[a-z0-9]{4,16}$'),
  family_id uuid not null references families on delete cascade,
  name text not null default '' check (char_length(name) <= 40),
  data jsonb not null check (pg_column_size(data) < 60000),
  updated_at timestamptz not null default now()
);
create table if not exists sheet_owners (
  sheet_id text not null references sheets on delete cascade,
  uid uuid not null,
  primary key (sheet_id, uid)
);
create table if not exists claims (
  sheet_id text not null references sheets on delete cascade,
  item_id text not null check (item_id ~ '^[a-z0-9]{1,8}$'),
  uid uuid not null,
  share boolean not null default false,
  bought boolean not null default false,
  created_at timestamptz not null default now(),
  primary key (sheet_id, item_id, uid)
);
-- How many of an item this person is getting, when the sheet asks for more than one.
alter table claims add column if not exists qty smallint not null default 1 check (qty between 1 and 99);
create table if not exists photos (
  sheet_id text not null references sheets on delete cascade,
  item_id text not null check (item_id ~ '^[a-z0-9]{1,8}$'),
  img text not null check (char_length(img) <= 250000 and img like 'data:image/jpeg;base64,%'),
  primary key (sheet_id, item_id)
);

alter table families enable row level security;
alter table members enable row level security;
alter table sheets enable row level security;
alter table sheet_owners enable row level security;
alter table claims enable row level security;
alter table photos enable row level security;

create or replace function is_member(fid uuid) returns boolean
language sql stable security definer set search_path = public as $$
  select exists (select 1 from members where family_id = fid and uid = auth.uid())
$$;
create or replace function owns(sid text) returns boolean
language sql stable security definer set search_path = public as $$
  select exists (select 1 from sheet_owners where sheet_id = sid and uid = auth.uid())
$$;
create or replace function in_sheet_family(sid text) returns boolean
language sql stable security definer set search_path = public as $$
  select exists (select 1 from sheets s join members m on m.family_id = s.family_id
                 where s.id = sid and m.uid = auth.uid())
$$;

-- Start a family. The page makes up the code; whoever holds the link may join.
create or replace function create_family(fcode text, fname text, myname text) returns uuid
language plpgsql security definer set search_path = public as $$
declare fid uuid;
begin
  if auth.uid() is null then raise exception 'sign in first'; end if;
  insert into families (code, name) values (fcode, btrim(fname)) returning id into fid;
  insert into members (family_id, uid, name) values (fid, auth.uid(), left(btrim(coalesce(myname, '')), 40));
  return fid;
end $$;

create or replace function join_family(fcode text) returns table (id uuid, name text)
language plpgsql security definer set search_path = public as $$
declare f families%rowtype;
begin
  if auth.uid() is null then raise exception 'sign in first'; end if;
  select * into f from families where code = fcode;
  if not found then return; end if;
  insert into members (family_id, uid) values (f.id, auth.uid()) on conflict do nothing;
  return query select f.id, f.name;
end $$;

-- Save a sheet: a new one becomes the caller's; an existing one only its owners may change.
create or replace function put_sheet(sid text, fid uuid, sname text, sdata jsonb) returns void
language plpgsql security definer set search_path = public as $$
begin
  if not is_member(fid) then raise exception 'not in this family'; end if;
  if exists (select 1 from sheets where id = sid) then
    if not owns(sid) then raise exception 'not your sheet'; end if;
    update sheets set name = left(sname, 40), data = sdata, updated_at = now() where id = sid and family_id = fid;
  else
    insert into sheets (id, family_id, name, data) values (sid, fid, left(sname, 40), sdata);
    insert into sheet_owners (sheet_id, uid) values (sid, auth.uid());
  end if;
  update members set name = left(sname, 40) where family_id = fid and uid = auth.uid() and name = '';
end $$;

-- "This sheet is mine" (a second phone, or a phone that forgot). Adds an owner, never removes one,
-- and drops any marks the caller had made on it.
create or replace function take_sheet(sid text) returns void
language plpgsql security definer set search_path = public as $$
begin
  if not in_sheet_family(sid) then raise exception 'not in this family'; end if;
  -- a phone that already has its own sheet in this family stays that person
  if exists (select 1 from sheet_owners o join sheets mine on mine.id = o.sheet_id join sheets want on want.family_id = mine.family_id
             where o.uid = auth.uid() and want.id = sid and o.sheet_id <> sid) then
    raise exception 'this phone already has its own sheet'; end if;
  insert into sheet_owners (sheet_id, uid) values (sid, auth.uid()) on conflict do nothing;
  delete from claims where sheet_id = sid and uid = auth.uid();
end $$;

drop policy if exists families_read on families;
create policy families_read on families for select to authenticated using (is_member(id));

drop policy if exists members_read on members;
create policy members_read on members for select to authenticated using (is_member(family_id));
drop policy if exists members_rename on members;
create policy members_rename on members for update to authenticated using (uid = auth.uid()) with check (uid = auth.uid());

drop policy if exists sheets_read on sheets;
create policy sheets_read on sheets for select to authenticated using (is_member(family_id));
drop policy if exists sheets_remove on sheets;
create policy sheets_remove on sheets for delete to authenticated using (owns(id));

drop policy if exists owners_read on sheet_owners;
create policy owners_read on sheet_owners for select to authenticated using (in_sheet_family(sheet_id));

-- The surprise: marks on a sheet are never sent to that sheet's owners.
drop policy if exists claims_read on claims;
create policy claims_read on claims for select to authenticated using (in_sheet_family(sheet_id) and not owns(sheet_id));
drop policy if exists claims_add on claims;
create policy claims_add on claims for insert to authenticated with check (uid = auth.uid() and in_sheet_family(sheet_id) and not owns(sheet_id));
drop policy if exists claims_change on claims;
create policy claims_change on claims for update to authenticated using (uid = auth.uid() and not owns(sheet_id)) with check (uid = auth.uid());
drop policy if exists claims_remove on claims;
create policy claims_remove on claims for delete to authenticated using (uid = auth.uid());

drop policy if exists photos_read on photos;
create policy photos_read on photos for select to authenticated using (in_sheet_family(sheet_id));
drop policy if exists photos_add on photos;
create policy photos_add on photos for insert to authenticated with check (owns(sheet_id));
drop policy if exists photos_change on photos;
create policy photos_change on photos for update to authenticated using (owns(sheet_id)) with check (owns(sheet_id));
drop policy if exists photos_remove on photos;
create policy photos_remove on photos for delete to authenticated using (owns(sheet_id));

revoke all on families, members, sheets, sheet_owners, claims, photos from anon, public;
grant select on families, sheets, sheet_owners to authenticated;
grant select, update (name) on members to authenticated;
grant delete on sheets to authenticated;
grant select, insert, delete, update (share, bought, qty) on claims to authenticated;
grant select, insert, update, delete on photos to authenticated;
revoke all on function is_member(uuid), owns(text), in_sheet_family(text), create_family(text, text, text), join_family(text), put_sheet(text, uuid, text, jsonb), take_sheet(text) from anon, public;
grant execute on function is_member(uuid), owns(text), in_sheet_family(text), create_family(text, text, text), join_family(text), put_sheet(text, uuid, text, jsonb), take_sheet(text) to authenticated;

-- A small question anyone may ask, so a daily check (.github/workflows/keep-awake.yml)
-- can keep the free project from being paused. It reads one table and tells nothing.
create or replace function public.ping() returns int
language sql security definer set search_path = public as
$$ select 1 + 0 * (select count(*)::int from families) $$;
grant execute on function public.ping() to anon, authenticated;

-- Sharing one sheet beyond the family (Kyle, 2026-12-09): "Share my sheet" on a family list gives a live link to that
-- one sheet. Whoever opens it is a guest of that sheet only: they see it and its marks, and may mark it. The family sees
-- their marks. The sheet's owners never see any of it (claims_read keeps "not owns"). A guest never sees other sheets.
alter table sheets add column if not exists guest_code text unique check (guest_code ~ '^[a-z0-9]{12,24}$');
create table if not exists sheet_guests (
  sheet_id text not null references sheets on delete cascade,
  uid uuid not null,
  name text not null default '' check (char_length(name) <= 40),
  joined_at timestamptz not null default now(),
  primary key (sheet_id, uid)
);
alter table sheet_guests enable row level security;

create or replace function is_guest(sid text) returns boolean
language sql stable security definer set search_path = public as $$
  select exists (select 1 from sheet_guests where sheet_id = sid and uid = auth.uid())
$$;

-- The owner's sharing code for their sheet, made the first time it is asked for.
create or replace function guest_code(sid text) returns text
language plpgsql security definer set search_path = public as $$
declare c text;
begin
  if not owns(sid) then raise exception 'not your sheet'; end if;
  select s.guest_code into c from sheets s where s.id = sid;
  if c is null then
    c := left(replace(gen_random_uuid()::text, '-', ''), 18);
    update sheets set guest_code = c where id = sid;
  end if;
  return c;
end $$;

-- Open a shared sheet. Its owners and its family are not made guests; anyone else is, under the name they give.
create or replace function join_sheet(gcode text, gname text) returns text
language plpgsql security definer set search_path = public as $$
declare sid text;
begin
  if auth.uid() is null then raise exception 'sign in first'; end if;
  select s.id into sid from sheets s where s.guest_code = gcode;
  if sid is null then return null; end if;
  if not owns(sid) and not in_sheet_family(sid) then
    insert into sheet_guests (sheet_id, uid, name) values (sid, auth.uid(), left(btrim(coalesce(gname, '')), 40))
    on conflict (sheet_id, uid) do update
      set name = case when excluded.name <> '' then excluded.name else sheet_guests.name end;
  end if;
  return sid;
end $$;

-- Names of the people who may mark these sheets (the family and the sheet's guests), for "Ann has this".
create or replace function people(sids text[]) returns table (uid uuid, name text)
language sql stable security definer set search_path = public as $$
  select m.uid, m.name from members m join sheets s on s.family_id = m.family_id
   where s.id = any(sids) and (is_member(s.family_id) or is_guest(s.id))
  union
  select g.uid, g.name from sheet_guests g
   where g.sheet_id = any(sids) and (in_sheet_family(g.sheet_id) or is_guest(g.sheet_id))
$$;

drop policy if exists sheets_read on sheets;
create policy sheets_read on sheets for select to authenticated using (is_member(family_id) or is_guest(id));
drop policy if exists claims_read on claims;
create policy claims_read on claims for select to authenticated using ((in_sheet_family(sheet_id) or is_guest(sheet_id)) and not owns(sheet_id));
drop policy if exists claims_add on claims;
create policy claims_add on claims for insert to authenticated with check (uid = auth.uid() and (in_sheet_family(sheet_id) or is_guest(sheet_id)) and not owns(sheet_id));
drop policy if exists photos_read on photos;
create policy photos_read on photos for select to authenticated using (in_sheet_family(sheet_id) or is_guest(sheet_id));

revoke all on sheet_guests from anon, public, authenticated;
revoke all on function is_guest(text), guest_code(text), join_sheet(text, text), people(text[]) from anon, public;
grant execute on function is_guest(text), guest_code(text), join_sheet(text, text), people(text[]) to authenticated;

-- Notifications (Kyle, 2026-12-09): about ten minutes after someone stops adding to their sheet, everyone else who
-- may see it (the family and the sheet's guests) and who has turned notifications on is told "Kyle added 3 new
-- things". Never the sheet's owners, and never anything about who is getting what.
create table if not exists push_subs (
  endpoint text primary key check (endpoint ~ '^https://' and char_length(endpoint) <= 1000),
  uid uuid not null,
  p256dh text not null check (char_length(p256dh) <= 200),
  auth text not null check (char_length(auth) <= 100),
  created_at timestamptz not null default now()
);
alter table push_subs enable row level security;
revoke all on push_subs from anon, public, authenticated;

-- the things that can be given (need, love, treats, gift cards): what "new things" counts
create or replace function gift_items(d jsonb) returns table (id text, title text)
language sql immutable set search_path = public as $$
  select e->>0, e->>1 from jsonb_array_elements(case when jsonb_typeof(d->5) = 'array' then d->5 else '[]'::jsonb end) with ordinality sec(v, n),
       jsonb_array_elements(case when jsonb_typeof(sec.v) = 'array' then sec.v else '[]'::jsonb end) e
   where sec.n in (1, 2, 4, 6) and jsonb_typeof(e) = 'array'
$$;
alter table sheets add column if not exists notified_items text[] not null default '{}';
alter table sheets add column if not exists notified_at timestamptz;
-- what is already on everyone's sheet today is not news
update sheets set notified_items = coalesce((select array_agg(g.id) from gift_items(data) g), '{}'), notified_at = now()
 where notified_at is null;

create or replace function save_push(ep text, p text, a text) returns void
language sql security definer set search_path = public as $$
  insert into push_subs (endpoint, uid, p256dh, auth) values (ep, auth.uid(), p, a)
  on conflict (endpoint) do update set uid = excluded.uid, p256dh = excluded.p256dh, auth = excluded.auth
$$;
create or replace function forget_push(ep text) returns void
language sql security definer set search_path = public as $$
  delete from push_subs where endpoint = ep and uid = auth.uid()
$$;
revoke all on function save_push(text, text, text), forget_push(text), gift_items(jsonb) from anon, public;
grant execute on function save_push(text, text, text), forget_push(text) to authenticated;

-- For the sender only (service role): sheets quiet for ten minutes with changes not yet looked at, and who to tell.
create or replace function sheets_to_announce() returns table (id text, name text, items jsonb, notified text[])
language sql stable security definer set search_path = public as $$
  select s.id, s.name, coalesce((select jsonb_agg(jsonb_build_array(g.id, g.title)) from gift_items(s.data) g), '[]'::jsonb), s.notified_items
    from sheets s where s.updated_at < now() - interval '10 minutes' and (s.notified_at is null or s.updated_at > s.notified_at)
$$;
create or replace function push_targets(sid text) returns setof push_subs
language sql stable security definer set search_path = public as $$
  select p.* from push_subs p
   where (p.uid in (select m.uid from members m join sheets s on s.family_id = m.family_id where s.id = sid)
          or p.uid in (select g.uid from sheet_guests g where g.sheet_id = sid))
     and p.uid not in (select o.uid from sheet_owners o where o.sheet_id = sid)
$$;
create or replace function announced(sid text, ids text[]) returns void
language sql security definer set search_path = public as $$
  update sheets set notified_items = ids, notified_at = now() where id = sid
$$;
revoke all on function sheets_to_announce(), push_targets(text), announced(text, text[]) from anon, public, authenticated;
grant execute on function sheets_to_announce(), push_targets(text), announced(text, text[]) to service_role;
grant select, delete on push_subs to service_role;

-- Kept by the notification sender itself (supabase/functions/notify): its own key, made the first time it runs.
create table if not exists app_keys (name text primary key, value jsonb not null);
alter table app_keys enable row level security;
revoke all on app_keys from anon, public, authenticated;
grant select, insert, update on app_keys to service_role;
-- Every five minutes, ask the sender to announce whatever is due.
create extension if not exists pg_cron;
create extension if not exists pg_net with schema extensions;
select cron.unschedule('family-xmas-notify') where exists (select 1 from cron.job where jobname = 'family-xmas-notify');
select cron.schedule('family-xmas-notify', '*/5 * * * *',
  $$ select net.http_post(url := 'https://vwnqozjnwiidamhubdjw.supabase.co/functions/v1/notify', body := '{}'::jsonb, headers := '{"Content-Type":"application/json"}'::jsonb) $$);

-- Questions (Kyle, 2026-12-10): anyone who may mark a sheet can ask about a thing on it ("what size are the chairs?").
-- The question is anonymous: who asked is kept here only so they can take it back, and is never sent to anyone.
-- The sheet's owners see the question (it gives nothing away about who is getting what), are notified, and can answer;
-- everyone who can see the sheet sees the question and the answer. The table is reached only through these functions.
create table if not exists questions (
  id uuid primary key default gen_random_uuid(),
  sheet_id text not null references sheets on delete cascade,
  item_id text not null check (item_id ~ '^[a-z0-9]{1,8}$'),
  uid uuid not null,
  body text not null check (char_length(body) between 1 and 300),
  answer text not null default '' check (char_length(answer) <= 300),
  created_at timestamptz not null default now(),
  told_owner_at timestamptz,
  told_asker_at timestamptz
);
create index if not exists questions_sheet on questions (sheet_id);
alter table questions enable row level security;
revoke all on questions from anon, public, authenticated;

create or replace function ask_question(sid text, iid text, q text) returns uuid
language plpgsql security definer set search_path = public as $$
declare qid uuid; b text := left(btrim(coalesce(q, '')), 300);
begin
  if auth.uid() is null then raise exception 'sign in first'; end if;
  if owns(sid) or not (in_sheet_family(sid) or is_guest(sid)) then raise exception 'not allowed'; end if;
  if b = '' then raise exception 'nothing asked'; end if;
  if not exists (select 1 from sheets s, gift_items(s.data) g where s.id = sid and g.id = iid) then raise exception 'no such thing'; end if;
  if (select count(*) from questions where uid = auth.uid() and created_at > now() - interval '1 day') >= 30 then
    raise exception 'too many questions today'; end if;
  if (select count(*) from questions where sheet_id = sid and item_id = iid) >= 10 then
    raise exception 'enough questions on this one'; end if;
  insert into questions (sheet_id, item_id, uid, body) values (sid, iid, auth.uid(), b) returning id into qid;
  return qid;
end $$;

-- The questions on these sheets, for anyone who may see them. "mine" is true only on the asker's own phone.
create or replace function questions_on(sids text[]) returns table (id uuid, sheet_id text, item_id text, body text, answer text, mine boolean)
language sql stable security definer set search_path = public as $$
  select q.id, q.sheet_id, q.item_id, q.body, q.answer, q.uid = auth.uid()
    from questions q
   where q.sheet_id = any(sids) and (owns(q.sheet_id) or in_sheet_family(q.sheet_id) or is_guest(q.sheet_id))
   order by q.created_at
$$;

-- Only the sheet's owner answers. A changed answer is told to the asker again; an emptied one is not.
create or replace function answer_question(qid uuid, a text) returns void
language plpgsql security definer set search_path = public as $$
begin
  update questions set answer = left(btrim(coalesce(a, '')), 300), told_asker_at = null, told_owner_at = coalesce(told_owner_at, now())
   where id = qid and owns(sheet_id);
  if not found then raise exception 'not your sheet'; end if;
end $$;

-- The sheet's owner may clear a question away; the asker may take theirs back.
create or replace function drop_question(qid uuid) returns void
language sql security definer set search_path = public as $$
  delete from questions where id = qid and (owns(sheet_id) or uid = auth.uid())
$$;

revoke all on function ask_question(text, text, text), questions_on(text[]), answer_question(uuid, text), drop_question(uuid) from anon, public;
grant execute on function ask_question(text, text, text), questions_on(text[]), answer_question(uuid, text), drop_question(uuid) to authenticated;

-- For the sender only (service role): questions the owner has not been told about, and answers the asker has not.
create or replace function questions_to_tell() returns table (id uuid, kind text, sheet_id text, sheet_name text, title text, body text, answer text, asker uuid)
language sql stable security definer set search_path = public as $$
  select q.id, case when q.told_owner_at is null then 'asked' else 'answered' end, q.sheet_id, s.name,
         coalesce((select g.title from gift_items(s.data) g where g.id = q.item_id limit 1), ''), q.body, q.answer, q.uid
    from questions q join sheets s on s.id = q.sheet_id
   where q.told_owner_at is null or (q.answer <> '' and q.told_asker_at is null)
$$;
create or replace function question_told(qid uuid, k text) returns void
language sql security definer set search_path = public as $$
  update questions set told_owner_at = case when k = 'asked' then now() else told_owner_at end,
                       told_asker_at = case when k = 'answered' then now() else told_asker_at end
   where id = qid
$$;
create or replace function owner_push(sid text) returns setof push_subs
language sql stable security definer set search_path = public as $$
  select p.* from push_subs p where p.uid in (select o.uid from sheet_owners o where o.sheet_id = sid)
$$;
create or replace function uid_push(u uuid) returns setof push_subs
language sql stable security definer set search_path = public as $$
  select p.* from push_subs p where p.uid = u
$$;
revoke all on function questions_to_tell(), question_told(uuid, text), owner_push(text), uid_push(uuid) from anon, public, authenticated;
grant execute on function questions_to_tell(), question_told(uuid, text), owner_push(text), uid_push(uuid) to service_role;
