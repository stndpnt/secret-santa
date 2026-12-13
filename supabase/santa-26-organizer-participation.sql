-- Stage 26. Organizer may use their already verified address to participate.
begin;
alter table santa_private.create_requests add column if not exists organizer_player_name text;

-- Only returns the organizer's own participant, based on the verified email
-- of this game. An administrator has no access to other players' credentials.
create or replace function santa_private.organizer_membership(p_game uuid)
returns jsonb language sql stable set search_path='' as $$
 select jsonb_build_object('email_verified',a.id is not null,'participant_id',p.id,'name',p.name,'joined',p.joined_at is not null)
 from santa_private.games g
 left join santa_private.email_contacts a on a.game_id=g.id and a.participant_id is null and a.verified_at is not null
 left join lateral (
  select z.id,z.name,z.joined_at from santa_private.participants z
  where z.game_id=g.id and a.email is not null and
   (exists(select 1 from santa_private.email_contacts c where c.participant_id=z.id and c.verified_at is not null and lower(c.email)=lower(a.email))
    or exists(select 1 from santa_private.invited_addresses i where i.participant_id=z.id and i.email=lower(a.email)))
  order by (z.joined_at is not null) desc,z.id limit 1
 ) p on true
 where g.id=p_game;
$$;
revoke all on function santa_private.organizer_membership(uuid) from public,anon,authenticated,service_role;

create or replace function public.santa_organizer_play(p_admin_token text,p_name text,p_access_token text,p_recovery_token text)
returns jsonb language plpgsql security definer set search_path='' as $$
declare g uuid:=santa_private.admin_game_id(p_admin_token); a bytea:=santa_private.token_hash(p_access_token); r bytea:=santa_private.recovery_hash(p_recovery_token);
 ah bytea:=santa_private.token_hash(p_admin_token); e text; p uuid; n text:=btrim(p_name); drawn timestamptz; joined timestamptz; info jsonb;
begin
 if g is null or a is null or r is null or a=r or a=ah or r=ah then return jsonb_build_object('status','invalid_access'); end if;
 select drawn_at into drawn from santa_private.games where id=g and santa_private.game_is_active(gift_date) for update;
 if not found or santa_private.admin_game_id(p_admin_token) is distinct from g then return jsonb_build_object('status','invalid_access'); end if;
 select lower(email) into e from santa_private.email_contacts where game_id=g and participant_id is null and verified_at is not null;
 if e is null then return jsonb_build_object('status','email_required'); end if;
 info:=santa_private.organizer_membership(g); p:=(info->>'participant_id')::uuid;
 if p is not null then
  select joined_at into joined from santa_private.participants where id=p and game_id=g for update;
  if not found then return jsonb_build_object('status','unavailable'); end if;
  if joined is not null then
   update santa_private.participant_credentials set access_token_hash=a,recovery_token_hash=r,rotated_at=clock_timestamp() where participant_id=p;
   if not found then return jsonb_build_object('status','unavailable'); end if;
   return jsonb_build_object('status','joined','id',p);
  end if;
 end if;
 if drawn is not null then return jsonb_build_object('status','closed'); end if;
 if p is null then
  if n is null or length(n) not between 1 and 150 then return jsonb_build_object('status','invalid'); end if;
  if (select count(*) from santa_private.participants where game_id=g)>=100 then return jsonb_build_object('status','full'); end if;
  if exists(select 1 from santa_private.participants where game_id=g and lower(btrim(name))=lower(n)) then return jsonb_build_object('status','duplicate_name'); end if;
  insert into santa_private.participants(game_id,name) values(g,n) returning id into p;
 end if;
 update santa_private.invitations set redeemed_at=clock_timestamp() where participant_id=p and redeemed_at is null;
 insert into santa_private.participant_credentials(participant_id,access_token_hash,recovery_token_hash) values(p,a,r);
 delete from santa_private.invited_addresses where participant_id=p;
 insert into santa_private.email_contacts(game_id,participant_id,email,verified_at,notifications_since,notifications_enabled)
 values(g,p,e,clock_timestamp(),clock_timestamp(),true);
 update santa_private.participants set joined_at=clock_timestamp() where id=p;
 return jsonb_build_object('status','joined','id',p);
exception when unique_violation then return jsonb_build_object('status','unavailable');
end; $$;
revoke all on function public.santa_organizer_play(text,text,text,text) from public,anon,authenticated;
grant execute on function public.santa_organizer_play(text,text,text,text) to anon,authenticated;

create or replace function public.santa_organizer_leave(p_admin_token text)
returns boolean language plpgsql security definer set search_path='' as $$
declare g uuid:=santa_private.admin_game_id(p_admin_token); p uuid;
begin
 if g is null then return false; end if;
 perform 1 from santa_private.games where id=g and drawn_at is null and santa_private.game_is_active(gift_date) for update;
 if not found or santa_private.admin_game_id(p_admin_token) is distinct from g then return false; end if;
 p:=(santa_private.organizer_membership(g)->>'participant_id')::uuid;
 if p is null then return false; end if;
 return public.santa_remove_person(p_admin_token,p);
end; $$;
revoke all on function public.santa_organizer_leave(text) from public,anon,authenticated;
grant execute on function public.santa_organizer_leave(text) to anon,authenticated;

-- Keep the existing RPC for older clients; extend the new verified creation flow.
create or replace function public.santa_create_prepare_v2(p_email text,p_verify_token text,p_name text,p_budget numeric,p_currency text,p_wish_date date,p_gift_date date,p_rules text,p_exclude_reciprocal boolean,p_organizer_name text)
returns text language plpgsql security definer set search_path='' as $$
declare result text;
begin
 if p_organizer_name is not null and length(btrim(p_organizer_name)) not between 1 and 150 then return 'invalid'; end if;
 result:=public.santa_create_prepare(p_email,p_verify_token,p_name,p_budget,p_currency,p_wish_date,p_gift_date,p_rules,p_exclude_reciprocal);
 if result='send' then update santa_private.create_requests set organizer_player_name=btrim(p_organizer_name) where verify_hash=santa_private.token_hash(p_verify_token); end if;
 return result;
end; $$;
revoke all on function public.santa_create_prepare_v2(text,text,text,numeric,text,date,date,text,boolean,text) from public,anon,authenticated;
grant execute on function public.santa_create_prepare_v2(text,text,text,numeric,text,date,date,text,boolean,text) to service_role;

create or replace function public.santa_create_confirm_v2(p_verify_token text,p_admin_token text,p_shared_token text,p_access_token text,p_recovery_token text)
returns text language plpgsql security definer set search_path='' as $$
declare n text; result text; play jsonb;
begin
 select organizer_player_name into n from santa_private.create_requests where verify_hash=santa_private.token_hash(p_verify_token) and expires_at>clock_timestamp() for update;
 if not found then return 'invalid_or_expired'; end if;
 result:=public.santa_create_confirm(p_verify_token,p_admin_token,p_shared_token);
 if result<>'created' then return result; end if;
 if n is not null then
  play:=public.santa_organizer_play(p_admin_token,n,p_access_token,p_recovery_token);
  if play->>'status' is distinct from 'joined' then raise exception 'organizer participation failed' using errcode='P0001'; end if;
 end if;
 return 'created';
exception when raise_exception then return 'invalid_game';
end; $$;
revoke all on function public.santa_create_confirm_v2(text,text,text,text,text) from public,anon,authenticated;
grant execute on function public.santa_create_confirm_v2(text,text,text,text,text) to service_role;

create or replace function public.santa_admin_state_v2(p_admin_token text)
returns jsonb language sql stable security definer set search_path='' as $$
 select s || jsonb_build_object('roster',santa_private.game_roster((s->>'id')::uuid),
  'organizer_membership',santa_private.organizer_membership((s->>'id')::uuid),
  'people',coalesce((select jsonb_agg(x || jsonb_build_object('email_invited',exists(select 1 from santa_private.invited_addresses i where i.participant_id=(x->>'id')::uuid))) from jsonb_array_elements(s->'people') x),'[]'::jsonb),
  'join_approvals',coalesce((select jsonb_agg(jsonb_build_object('id',q.id,'name',q.name) order by q.created_at,q.id)
  from santa_private.join_approvals q join santa_private.games g on g.id=q.game_id
  where q.game_id=(s->>'id')::uuid and q.status='pending' and g.drawn_at is null),'[]'::jsonb))
 from (select public.santa_admin_state(p_admin_token) as s) q where s is not null;
$$;
commit;
