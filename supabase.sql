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
