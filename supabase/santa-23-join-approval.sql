-- Stage 23: approval only for verified applicants not already on roster.
begin;
create table santa_private.join_approvals(
 id uuid primary key default gen_random_uuid(),
 game_id uuid not null references santa_private.games(id) on delete cascade,
 name text not null,
 email text,
 access_hash bytea not null unique check(octet_length(access_hash)=32),
 recovery_hash bytea not null check(octet_length(recovery_hash)=32),
 status text not null default 'pending' check(status in ('pending','approved','rejected')),
 created_at timestamptz not null default clock_timestamp(),
 check ((status='pending' and email is not null) or (status<>'pending' and email is null))
);
alter table santa_private.join_approvals enable row level security;
revoke all on santa_private.join_approvals from public,anon,authenticated,service_role;
create unique index santa_pending_email_unique on santa_private.join_approvals(game_id,lower(email)) where status='pending';
create unique index santa_pending_name_unique on santa_private.join_approvals(game_id,lower(name)) where status='pending';

create or replace function public.santa_join_confirm(p_verify_token text,p_access_token text,p_recovery_token text)
returns text language plpgsql security definer set search_path='' as $$
declare
 v bytea:=santa_private.token_hash(p_verify_token);
 a bytea:=santa_private.token_hash(p_access_token);
 r bytea:=santa_private.recovery_hash(p_recovery_token);
 q santa_private.join_requests%rowtype;
 g santa_private.games%rowtype;
 p uuid;
begin
 if v is null or a is null or r is null or a=r or a=v or r=v then return 'invalid_or_expired'; end if;
 select * into q from santa_private.join_requests where verify_hash=v and expires_at>clock_timestamp();
 if not found then return 'invalid_or_expired'; end if;
 select * into g from santa_private.games where id=q.game_id and santa_private.game_is_active(gift_date) for update;
 if not found then return 'closed'; end if;
 select * into q from santa_private.join_requests where verify_hash=v and expires_at>clock_timestamp() for update;
 if not found then return 'invalid_or_expired'; end if;
 if a=q.invitation_hash or r=q.invitation_hash then return 'invalid_or_expired'; end if;
 if exists(select 1 from santa_private.email_contacts c where c.game_id=g.id and c.participant_id is not null
  and c.verified_at is not null and lower(c.email)=q.email) then return 'email_in_use'; end if;
 if q.mode='shared' then
  if g.drawn_at is not null or g.shared_token_hash is distinct from q.invitation_hash then return 'closed'; end if;
 else
  if not exists(select 1 from santa_private.invitations i where i.participant_id=q.participant_id and i.token_hash=q.invitation_hash and i.redeemed_at is null)
  then return 'unavailable'; end if;
 end if;
 if q.participant_id is not null then
  select id into p from santa_private.participants where id=q.participant_id and game_id=g.id and joined_at is null for update;
  if not found then return 'unavailable'; end if;
  update santa_private.invitations set redeemed_at=clock_timestamp() where participant_id=p and redeemed_at is null;
 else
  if q.mode<>'shared' then return 'invalid_or_expired'; end if;
  if (select count(*) from santa_private.participants where game_id=g.id)>=100 then return 'full'; end if;
  if exists(select 1 from santa_private.participants where game_id=g.id and lower(btrim(name))=lower(q.new_name)) then return 'duplicate_name'; end if;
  if (select count(*) from santa_private.join_approvals where game_id=g.id and status='pending')>=100 then return 'full'; end if;
  if exists(select 1 from santa_private.join_approvals where game_id=g.id and status='pending' and email=q.email) then return 'request_exists'; end if;
  if exists(select 1 from santa_private.join_approvals where game_id=g.id and status='pending' and lower(name)=lower(q.new_name)) then return 'duplicate_name'; end if;
  insert into santa_private.join_approvals(game_id,name,email,access_hash,recovery_hash) values(g.id,q.new_name,q.email,a,r);
  delete from santa_private.join_requests where verify_hash=v;
  return 'pending';
 end if;
 insert into santa_private.participant_credentials(participant_id,access_token_hash,recovery_token_hash) values(p,a,r);
 insert into santa_private.email_contacts(game_id,participant_id,email,verified_at,notifications_since,notifications_enabled)
 values(g.id,p,q.email,clock_timestamp(),clock_timestamp(),true);
 update santa_private.participants set joined_at=clock_timestamp() where id=p;
 delete from santa_private.join_requests where verify_hash=v;
 if g.auto_draw and g.drawn_at is null and g.shared_token_hash is null and not exists(select 1 from santa_private.participants where game_id=g.id and joined_at is null) then
  perform santa_private.perform_draw(g.id);
 end if;
 return 'joined';
exception when unique_violation then return 'unavailable';
end; $$;

-- Only an applicant with the access credential can see the request status.
create or replace function public.santa_join_approval_status(p_access_token text)
returns jsonb language sql stable security definer set search_path='' as $$
 select jsonb_build_object('status',case when q.status='pending' and g.drawn_at is not null then 'closed' else q.status end,'game',g.name)
 from santa_private.join_approvals q join santa_private.games g on g.id=q.game_id
 where q.access_hash=santa_private.token_hash(p_access_token) and santa_private.game_is_active(g.gift_date);
$$;
revoke all on function public.santa_join_approval_status(text) from public,anon,authenticated;
grant execute on function public.santa_join_approval_status(text) to anon,authenticated;

-- Add pending names only to the authenticated admin response, never participant roster.
create or replace function public.santa_admin_state_v2(p_admin_token text)
returns jsonb language sql stable security definer set search_path='' as $$
 select s || jsonb_build_object('roster',santa_private.game_roster((s->>'id')::uuid),
  'join_approvals',coalesce((select jsonb_agg(jsonb_build_object('id',q.id,'name',q.name) order by q.created_at,q.id)
  from santa_private.join_approvals q join santa_private.games g on g.id=q.game_id
  where q.game_id=(s->>'id')::uuid and q.status='pending' and g.drawn_at is null),'[]'::jsonb))
 from (select public.santa_admin_state(p_admin_token) as s) q where s is not null;
$$;

-- Atomic admin decision. No addresses returned to public clients.
create or replace function public.santa_join_decide(p_admin_token text,p_request_id uuid,p_approve boolean)
returns text language plpgsql security definer set search_path='' as $$
declare g uuid:=santa_private.admin_game_id(p_admin_token); q santa_private.join_approvals%rowtype; p uuid;
begin
 if g is null or p_approve is null then return 'invalid_access'; end if;
 perform 1 from santa_private.games where id=g and drawn_at is null and santa_private.game_is_active(gift_date) for update;
 if not found or santa_private.admin_game_id(p_admin_token) is distinct from g then return 'closed'; end if;
 select * into q from santa_private.join_approvals where id=p_request_id and game_id=g and status='pending' for update;
 if not found then return 'unavailable'; end if;
 if not p_approve then
  update santa_private.join_approvals set status='rejected',email=null where id=q.id;
  return 'rejected';
 end if;
 if (select count(*) from santa_private.participants where game_id=g)>=100 then return 'full'; end if;
 if exists(select 1 from santa_private.participants where game_id=g and lower(btrim(name))=lower(btrim(q.name))) then return 'duplicate_name'; end if;
 if exists(select 1 from santa_private.email_contacts c where c.game_id=g and c.participant_id is not null and c.verified_at is not null and lower(c.email)=lower(q.email)) then return 'email_in_use'; end if;
 insert into santa_private.participants(game_id,name) values(g,q.name) returning id into p;
 insert into santa_private.participant_credentials(participant_id,access_token_hash,recovery_token_hash) values(p,q.access_hash,q.recovery_hash);
 insert into santa_private.email_contacts(game_id,participant_id,email,verified_at,notifications_since,notifications_enabled)
 values(g,p,q.email,clock_timestamp(),clock_timestamp(),true);
 update santa_private.participants set joined_at=clock_timestamp() where id=p;
 update santa_private.join_approvals set status='approved',email=null where id=q.id;
 return 'approved';
exception when unique_violation then return 'unavailable';
end; $$;
revoke all on function public.santa_join_decide(text,uuid,boolean) from public,anon,authenticated;
grant execute on function public.santa_join_decide(text,uuid,boolean) to anon,authenticated;
-- Drawing closes pending requests, removing their email addresses.
create or replace function santa_private.close_pending_on_draw()
returns trigger language plpgsql set search_path='' as $$
begin
 if old.drawn_at is null and new.drawn_at is not null then
  update santa_private.join_approvals set status='rejected',email=null where game_id=new.id and status='pending';
 end if;
 return new;
end; $$;
revoke all on function santa_private.close_pending_on_draw() from public,anon,authenticated,service_role;
create trigger santa_close_pending_on_draw after update of drawn_at on santa_private.games for each row execute function santa_private.close_pending_on_draw();
commit;
