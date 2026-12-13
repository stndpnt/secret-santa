-- Stage 24: one verified email per game, email-bound personal invitations.
-- Existing games, participants, credentials, assignments and legacy invitations are preserved.
begin;
create table santa_private.invited_addresses(
 game_id uuid not null,
 participant_id uuid primary key,
 email text not null check(length(email)<=254 and email=lower(btrim(email))),
 foreign key(game_id,participant_id) references santa_private.participants(game_id,id) on delete cascade,
 unique(game_id,email)
);
alter table santa_private.invited_addresses enable row level security;
revoke all on santa_private.invited_addresses from public,anon,authenticated,service_role;

-- Shared verification quota, called while holding the common advisory lock.
create or replace function santa_private.reserve_identity_mail(p_email text,p_owner uuid)
returns boolean language plpgsql set search_path='' as $$
declare h bytea:=pg_catalog.sha256(pg_catalog.convert_to(lower(p_email),'UTF8')); t timestamptz:=clock_timestamp();
begin
 delete from santa_private.email_verification_attempts where requested_at<=t-interval '24 hours';
 if (select count(*) from santa_private.email_verification_attempts)>=60
 or (select count(*) from santa_private.email_verification_attempts a where a.address_hash=h)>=3
 or exists(select 1 from santa_private.email_verification_attempts a where a.address_hash=h and a.requested_at>t-interval '2 minutes') then return false; end if;
 insert into santa_private.email_verification_attempts(owner_id,address_hash,requested_at) values(p_owner,h,t);
 return true;
end; $$;
revoke all on function santa_private.reserve_identity_mail(text,uuid) from public,anon,authenticated,service_role;

-- Prevent verified email edits from claiming another person's reserved address.
create or replace function santa_private.check_invited_address()
returns trigger language plpgsql set search_path='' as $$
begin
 if new.participant_id is null or new.email is null or new.verified_at is null then return new; end if;
 perform 1 from santa_private.games where id=new.game_id for update;
 if exists(select 1 from santa_private.invited_addresses i where i.game_id=new.game_id and i.participant_id<>new.participant_id and i.email=lower(new.email)) then
  raise unique_violation using message='participant_email_in_use';
 end if;
 return new;
end; $$;
revoke all on function santa_private.check_invited_address() from public,anon,authenticated,service_role;
create trigger santa_check_invited_address before insert or update of email,verified_at,participant_id,game_id on santa_private.email_contacts
for each row execute function santa_private.check_invited_address();

-- Service-only: add a name+email, bind a legacy unclaimed row explicitly, or resend.
-- A mail failure never loses the participant record; return its ID for retry/copy.
create or replace function public.santa_invite_identity(p_admin_token text,p_name text,p_email text,p_participant_id uuid,p_invitation_token text,p_verify_token text)
returns jsonb language plpgsql security definer set search_path='' as $$
declare g uuid:=santa_private.admin_game_id(p_admin_token); p uuid; n text:=btrim(p_name); e text:=lower(btrim(p_email));
 h bytea:=santa_private.token_hash(p_invitation_token); v bytea:=santa_private.token_hash(p_verify_token); ih bytea; fresh boolean:=false;
 person santa_private.participants%rowtype; stored text;
begin
 if g is null or v is null then return jsonb_build_object('status','invalid_access'); end if;
 perform pg_advisory_xact_lock(711027,11);
 perform 1 from santa_private.games where id=g and santa_private.game_is_active(gift_date) for update;
 if not found or santa_private.admin_game_id(p_admin_token) is distinct from g then return jsonb_build_object('status','invalid_access'); end if;
 if p_participant_id is not null then
  select * into person from santa_private.participants where id=p_participant_id and game_id=g and joined_at is null;
  if not found then return jsonb_build_object('status','unavailable'); end if;
  p:=person.id;
  select email into stored from santa_private.invited_addresses where participant_id=p;
  if stored is not null then
   e:=stored; -- resend only to the original reserved address
  elsif exists(select 1 from santa_private.games where id=g and drawn_at is not null) then
   return jsonb_build_object('status','closed');
  end if;
 else
  if exists(select 1 from santa_private.games where id=g and drawn_at is not null) then return jsonb_build_object('status','closed'); end if;
  if n is null or length(n) not between 1 and 150 then return jsonb_build_object('status','invalid'); end if;
 end if;
 if e is null or length(e)>254 or e !~ '^[^[:space:]@]+@[^[:space:]@]+\.[^[:space:]@]+$' then return jsonb_build_object('status','invalid_email'); end if;
 if exists(select 1 from santa_private.email_contacts c where c.game_id=g and c.participant_id is not null and c.verified_at is not null and lower(c.email)=e) then
  if p is not null then return jsonb_build_object('status','email_in_use'); end if;
  return jsonb_build_object('status','already_joined');
 end if;
 if p is null then
  select participant_id into p from santa_private.invited_addresses where game_id=g and email=e;
  if p is null then
   if h is null or h=v or h=santa_private.token_hash(p_admin_token) then return jsonb_build_object('status','invalid'); end if;
   if (select count(*) from santa_private.participants where game_id=g)>=100 then return jsonb_build_object('status','full'); end if;
   if exists(select 1 from santa_private.participants where game_id=g and lower(btrim(name))=lower(n)) then return jsonb_build_object('status','duplicate_name'); end if;
   insert into santa_private.participants(game_id,name) values(g,n) returning id into p;
   insert into santa_private.invitations(participant_id,token_hash) values(p,h);
   insert into santa_private.invited_addresses(game_id,participant_id,email) values(g,p,e);
   fresh:=true;
  end if;
 elsif stored is null then
  if exists(select 1 from santa_private.invited_addresses where game_id=g and email=e and participant_id<>p) then return jsonb_build_object('status','email_in_use'); end if;
  insert into santa_private.invited_addresses(game_id,participant_id,email) values(g,p,e);
 end if;
 select token_hash into ih from santa_private.invitations where participant_id=p and redeemed_at is null;
 if ih is null or ih=v then return jsonb_build_object('status','unavailable'); end if;
 if not santa_private.reserve_identity_mail(e,p) then return jsonb_build_object('status','saved','mail_status','rate_limited','id',p,'new',fresh); end if;
 insert into santa_private.join_requests(verify_hash,game_id,participant_id,invitation_hash,mode,new_name,email,expires_at)
 values(v,g,p,ih,'personal',null,e,clock_timestamp()+interval '7 days');
 return jsonb_build_object('status','send','email',e,'id',p,'new',fresh);
exception when unique_violation then return jsonb_build_object('status','unavailable');
end; $$;
revoke all on function public.santa_invite_identity(text,text,text,uuid,text,text) from public,anon,authenticated;
grant execute on function public.santa_invite_identity(text,text,text,uuid,text,text) to service_role;

-- Public invitation metadata contains no email address.
create or replace function public.santa_personal_info(p_invitation_token text)
returns jsonb language sql stable security definer set search_path='' as $$
 select jsonb_build_object('name',p.name,'game',g.name,'bound',a.participant_id is not null)
 from santa_private.invitations i join santa_private.participants p on p.id=i.participant_id
 join santa_private.games g on g.id=p.game_id left join santa_private.invited_addresses a on a.participant_id=p.id
 where i.token_hash=santa_private.token_hash(p_invitation_token) and i.redeemed_at is null and p.joined_at is null and santa_private.game_is_active(g.gift_date);
$$;
revoke all on function public.santa_personal_info(text) from public,anon,authenticated;
grant execute on function public.santa_personal_info(text) to anon,authenticated;

-- General links never select an existing roster row by name or participant ID.
-- Personal links use the organizer's reserved mailbox, never a substituted one.
create or replace function public.santa_identity_join_prepare(p_mode text,p_invitation_token text,p_name text,p_email text,p_verify_token text)
returns jsonb language plpgsql security definer set search_path='' as $$
declare h bytea:=santa_private.token_hash(p_invitation_token); v bytea:=santa_private.token_hash(p_verify_token);
 g uuid; p uuid; n text:=btrim(p_name); e text:=lower(btrim(p_email)); reserved text; owner uuid;
begin
 if h is null or v is null or h=v or p_mode is null or p_mode not in ('shared','personal') then return jsonb_build_object('status','invalid'); end if;
 perform pg_advisory_xact_lock(711027,11);
 if p_mode='shared' then
  select id into g from santa_private.games where shared_token_hash=h and drawn_at is null and santa_private.game_is_active(gift_date) for update;
  if not found then return jsonb_build_object('status','closed'); end if;
  if n is null or length(n) not between 1 and 150 then return jsonb_build_object('status','invalid'); end if;
 else
  select x.id,y.id into p,g from santa_private.invitations i join santa_private.participants x on x.id=i.participant_id
   join santa_private.games y on y.id=x.game_id where i.token_hash=h and i.redeemed_at is null and x.joined_at is null and santa_private.game_is_active(y.gift_date) for update of y;
  if not found then return jsonb_build_object('status','unavailable'); end if;
  select email into reserved from santa_private.invited_addresses where participant_id=p;
  if reserved is not null then e:=reserved; end if;
  n:=null;
 end if;
 if e is null or length(e)>254 or e !~ '^[^[:space:]@]+@[^[:space:]@]+\.[^[:space:]@]+$' then return jsonb_build_object('status','invalid_email'); end if;
 -- Do not disclose whether a shared-link address exists before mailbox proof.
 owner:=coalesce(p,gen_random_uuid());
 if not santa_private.reserve_identity_mail(e,owner) then return jsonb_build_object('status','rate_limited'); end if;
 delete from santa_private.join_requests where expires_at<=clock_timestamp();
 insert into santa_private.join_requests(verify_hash,game_id,participant_id,invitation_hash,mode,new_name,email,expires_at)
 values(v,g,p,h,p_mode,n,e,clock_timestamp()+interval '30 minutes');
 return jsonb_build_object('status','send','email',e);
end; $$;
revoke all on function public.santa_identity_join_prepare(text,text,text,text,text) from public,anon,authenticated;
grant execute on function public.santa_identity_join_prepare(text,text,text,text,text) to service_role;

-- Existing mail links remain compatible; only verified mailbox possession can join.
create or replace function public.santa_join_confirm(p_verify_token text,p_access_token text,p_recovery_token text)
returns text language plpgsql security definer set search_path='' as $$
declare v bytea:=santa_private.token_hash(p_verify_token); a bytea:=santa_private.token_hash(p_access_token); r bytea:=santa_private.recovery_hash(p_recovery_token);
 q santa_private.join_requests%rowtype; g santa_private.games%rowtype; p uuid; found_email uuid; bound uuid; reserved text; old_join timestamptz; contact_id uuid;
begin
 if v is null or a is null or r is null or a=r or a=v or r=v then return 'invalid_or_expired'; end if;
 select * into q from santa_private.join_requests where verify_hash=v and expires_at>clock_timestamp();
 if not found then return 'invalid_or_expired'; end if;
 select * into g from santa_private.games where id=q.game_id and santa_private.game_is_active(gift_date) for update;
 if not found then return 'closed'; end if;
 select * into q from santa_private.join_requests where verify_hash=v and expires_at>clock_timestamp() for update;
 if not found or a=q.invitation_hash or r=q.invitation_hash then return 'invalid_or_expired'; end if;
 select c.participant_id into found_email from santa_private.email_contacts c where c.game_id=g.id and c.participant_id is not null and c.verified_at is not null and lower(c.email)=lower(q.email);
 select participant_id into bound from santa_private.invited_addresses where game_id=g.id and email=lower(q.email);
 if q.mode='shared' then
  if g.drawn_at is not null or g.shared_token_hash is distinct from q.invitation_hash then return 'closed'; end if;
  p:=coalesce(found_email,bound);
 else
  p:=q.participant_id;
  if p is null then return 'unavailable'; end if;
  select email into reserved from santa_private.invited_addresses where participant_id=p;
  -- A mailed verification for a still-reserved mailbox remains valid if an
  -- organizer later regenerates the separate chat invitation link.
  if reserved is not null then
   if reserved<>lower(q.email) then return 'invalid_or_expired'; end if;
   if not exists(select 1 from santa_private.invitations i where i.participant_id=p and i.redeemed_at is null) then return 'unavailable'; end if;
  elsif not exists(select 1 from santa_private.invitations i where i.participant_id=p and i.token_hash=q.invitation_hash and i.redeemed_at is null) then return 'unavailable';
  end if;
  if (found_email is not null and found_email<>p) or (bound is not null and bound<>p) then return 'email_in_use'; end if;
 end if;
 if p is null then
  if q.mode<>'shared' or q.new_name is null or length(btrim(q.new_name)) not between 1 and 150 then return 'invalid'; end if;
  if (select count(*) from santa_private.participants where game_id=g.id)>=100 then return 'full'; end if;
  if exists(select 1 from santa_private.participants where game_id=g.id and lower(btrim(name))=lower(btrim(q.new_name))) then return 'duplicate_name'; end if;
  insert into santa_private.participants(game_id,name) values(g.id,btrim(q.new_name)) returning id into p;
 end if;
 select joined_at into old_join from santa_private.participants where id=p and game_id=g.id for update;
 if not found then return 'unavailable'; end if;
 if old_join is not null then
  if found_email is distinct from p then return 'unavailable'; end if;
  -- Verified email re-entry: rotate the same participant's credentials, not their data.
  update santa_private.participant_credentials set access_token_hash=a,recovery_token_hash=r,rotated_at=clock_timestamp() where participant_id=p;
  if not found then return 'unavailable'; end if;
 else
  update santa_private.invitations set redeemed_at=clock_timestamp() where participant_id=p and redeemed_at is null;
  insert into santa_private.participant_credentials(participant_id,access_token_hash,recovery_token_hash) values(p,a,r);
  delete from santa_private.invited_addresses where participant_id=p;
  insert into santa_private.email_contacts(game_id,participant_id,email,verified_at,notifications_since,notifications_enabled)
  values(g.id,p,lower(q.email),clock_timestamp(),clock_timestamp(),true);
  update santa_private.participants set joined_at=clock_timestamp() where id=p;
 end if;
 delete from santa_private.join_requests where verify_hash=v;
 -- Avoid stale pending applications from the old interface for the same address.
 update santa_private.join_approvals set status='rejected',email=null where game_id=g.id and status='pending' and lower(email)=lower(q.email);
 if g.auto_draw and g.drawn_at is null and g.shared_token_hash is null and not exists(select 1 from santa_private.participants where game_id=g.id and joined_at is null) then perform santa_private.perform_draw(g.id); end if;
 return 'joined';
exception when unique_violation then return 'unavailable';
end; $$;
revoke all on function public.santa_join_confirm(text,text,text) from public,anon,authenticated;
grant execute on function public.santa_join_confirm(text,text,text) to service_role;

-- Add an email-bound indicator only to organizer roster. Existing approval screen
-- remains for historical requests, which are not automatically accepted.
create or replace function public.santa_admin_state_v2(p_admin_token text)
returns jsonb language sql stable security definer set search_path='' as $$
 select s || jsonb_build_object('roster',santa_private.game_roster((s->>'id')::uuid),
  'people',coalesce((select jsonb_agg(x || jsonb_build_object('email_invited',exists(select 1 from santa_private.invited_addresses i where i.participant_id=(x->>'id')::uuid))) from jsonb_array_elements(s->'people') x),'[]'::jsonb),
  'join_approvals',coalesce((select jsonb_agg(jsonb_build_object('id',q.id,'name',q.name) order by q.created_at,q.id)
  from santa_private.join_approvals q join santa_private.games g on g.id=q.game_id
  where q.game_id=(s->>'id')::uuid and q.status='pending' and g.drawn_at is null),'[]'::jsonb))
 from (select public.santa_admin_state(p_admin_token) as s) q where s is not null;
$$;
create or replace function public.santa_shared_info_v2(p_shared_token text)
returns jsonb language sql stable security definer set search_path='' as $$
 select public.santa_shared_info(p_shared_token);
$$;
commit;
