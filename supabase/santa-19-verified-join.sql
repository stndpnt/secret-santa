-- Stage 19: verified joining and game-scoped participant roster.
-- Requires existing stages 07, 08, 11, 13, 15, 17. Test before production.
-- Existing games, assignments, wishes, invitations and credentials are preserved.
begin;
create table if not exists santa_private.join_requests (
 verify_hash bytea primary key check(octet_length(verify_hash)=32),
 game_id uuid not null references santa_private.games(id) on delete cascade,
 participant_id uuid references santa_private.participants(id) on delete cascade,
 invitation_hash bytea not null check(octet_length(invitation_hash)=32),
 mode text not null check(mode in ('shared','personal')),
 new_name text,
 email text not null,
 expires_at timestamptz not null
);
alter table santa_private.join_requests enable row level security;
revoke all on santa_private.join_requests from public,anon,authenticated,service_role;

create unique index if not exists santa_verified_participant_email_unique on santa_private.email_contacts (game_id,lower(email)) where participant_id is not null and verified_at is not null;

-- A participant email can only be used once per game; an organizer may also play.
-- Historical contacts are not silently deleted or rewritten.
create or replace function santa_private.unique_participant_email()
returns trigger language plpgsql set search_path='' as $$
begin
 if new.participant_id is null or new.email is null or new.verified_at is null then return new; end if;
 if tg_op='UPDATE' then
  if old.game_id=new.game_id and old.participant_id=new.participant_id and lower(old.email)=lower(new.email) and old.verified_at is not null then return new; end if;
 end if;
 perform 1 from santa_private.games where id=new.game_id for update;
 if exists(select 1 from santa_private.email_contacts c where c.game_id=new.game_id and c.participant_id is not null
  and c.participant_id<>new.participant_id and c.verified_at is not null and lower(c.email)=lower(new.email)) then
  raise unique_violation using message='participant_email_in_use';
 end if;
 return new;
end; $$;
revoke all on function santa_private.unique_participant_email() from public,anon,authenticated,service_role;
drop trigger if exists santa_unique_participant_email on santa_private.email_contacts;
create trigger santa_unique_participant_email before insert or update of email,verified_at,participant_id,game_id on santa_private.email_contacts
for each row execute function santa_private.unique_participant_email();

-- Names and three statuses only. No email, keys, wishes or assignment identities.
create or replace function santa_private.game_roster(p_game uuid)
returns jsonb language sql stable set search_path='' as $$
 select coalesce(jsonb_agg(jsonb_build_object('name',p.name,'joined',p.joined_at is not null,
  'submitted',p.wishes_submitted_at is not null,'ready',p.gift_ready) order by p.name,p.id),'[]'::jsonb)
 from santa_private.participants p where p.game_id=p_game;
$$;
revoke all on function santa_private.game_roster(uuid) from public,anon,authenticated,service_role;
create or replace function public.santa_shared_info_v2(p_shared_token text)
returns jsonb language sql stable security definer set search_path='' as $$
 select public.santa_shared_info(p_shared_token) || jsonb_build_object('people',coalesce(
  (select jsonb_agg(jsonb_build_object('id',p.id,'name',p.name,'joined',p.joined_at is not null) order by p.name,p.id)
   from santa_private.participants p where p.game_id=g.id),'[]'::jsonb))
 from santa_private.games g where g.shared_token_hash=santa_private.token_hash(p_shared_token)
 and g.drawn_at is null and santa_private.game_is_active(gift_date);
$$;
create or replace function public.santa_participant_state_v2(p_access_token text)
returns jsonb language sql stable security definer set search_path='' as $$
 select s || jsonb_build_object('roster',santa_private.game_roster((s->>'game_id')::uuid))
 from (select public.santa_participant_state(p_access_token) as s) q where s is not null;
$$;
create or replace function public.santa_admin_state_v2(p_admin_token text)
returns jsonb language sql stable security definer set search_path='' as $$
 select s || jsonb_build_object('roster',santa_private.game_roster((s->>'id')::uuid))
 from (select public.santa_admin_state(p_admin_token) as s) q where s is not null;
$$;
revoke all on function public.santa_shared_info_v2(text),public.santa_participant_state_v2(text),public.santa_admin_state_v2(text) from public,anon,authenticated;
grant execute on function public.santa_shared_info_v2(text),public.santa_participant_state_v2(text),public.santa_admin_state_v2(text) to anon,authenticated;

-- Service-only: a request never claims a person or adds an unverified person.
create or replace function public.santa_join_prepare(p_mode text,p_invitation_token text,p_participant_id uuid,p_name text,p_email text,p_verify_token text)
returns text language plpgsql security definer set search_path='' as $$
declare
 h bytea:=santa_private.token_hash(p_invitation_token);
 v bytea:=santa_private.token_hash(p_verify_token);
 g uuid; p uuid; n text:=btrim(p_name); e text:=lower(btrim(p_email));
 v_address bytea; t timestamptz:=clock_timestamp(); v_owner uuid;
begin
 if h is null or v is null or h=v or p_mode is null or p_mode not in ('shared','personal') or e is null or length(e)>254
 or e !~ '^[^[:space:]@]+@[^[:space:]@]+\.[^[:space:]@]+$' then return 'invalid'; end if;
 perform pg_advisory_xact_lock(711027,11);
 if p_mode='shared' then
  select id into g from santa_private.games where shared_token_hash=h and drawn_at is null and santa_private.game_is_active(gift_date) for update;
  if not found then return 'closed'; end if;
  if p_participant_id is not null then
   select id into p from santa_private.participants where id=p_participant_id and game_id=g and joined_at is null;
   if not found then return 'unavailable'; end if;
   n:=null;
  else
   if n is null or length(n) not between 1 and 150 then return 'invalid'; end if;
   if exists(select 1 from santa_private.participants where game_id=g and lower(btrim(name))=lower(n)) then return 'duplicate_name'; end if;
   if (select count(*) from santa_private.participants where game_id=g)>=100 then return 'full'; end if;
  end if;
 else
  select x.id,y.id into p,g from santa_private.invitations i join santa_private.participants x on x.id=i.participant_id
   join santa_private.games y on y.id=x.game_id where i.token_hash=h and i.redeemed_at is null
   and x.joined_at is null and santa_private.game_is_active(y.gift_date) for update of y;
  if not found then return 'unavailable'; end if;
  n:=null;
 end if;
 v_address:=pg_catalog.sha256(pg_catalog.convert_to(e,'UTF8'));
 v_owner:=coalesce(p,gen_random_uuid());
 delete from santa_private.join_requests where expires_at<=t;
 delete from santa_private.email_verification_attempts where requested_at<=t-interval '24 hours';
 if (select count(*) from santa_private.email_verification_attempts)>=60
 or (select count(*) from santa_private.email_verification_attempts a where a.address_hash=v_address)>=3
 or exists(select 1 from santa_private.email_verification_attempts a where a.address_hash=v_address and a.requested_at>t-interval '2 minutes')
 then return 'rate_limited'; end if;
 insert into santa_private.join_requests(verify_hash,game_id,participant_id,invitation_hash,mode,new_name,email,expires_at)
 values(v,g,p,h,p_mode,n,e,t+interval '30 minutes');
 insert into santa_private.email_verification_attempts(owner_id,address_hash,requested_at) values(v_owner,v_address,t);
 return 'send';
end; $$;

-- Recheck every constraint under a game lock after the emailed link is opened.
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
  insert into santa_private.participants(game_id,name) values(g.id,q.new_name) returning id into p;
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
revoke all on function public.santa_join_prepare(text,text,uuid,text,text,text),public.santa_join_confirm(text,text,text) from public,anon,authenticated;
grant execute on function public.santa_join_prepare(text,text,uuid,text,text,text),public.santa_join_confirm(text,text,text) to service_role;
commit;
-- Legacy joining grants remain unchanged until coordinated cutover.
