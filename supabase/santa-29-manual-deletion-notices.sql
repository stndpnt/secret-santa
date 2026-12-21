-- A manual deletion queues a separate, one-time message for each opted-in member.
-- No foreign key to the deleted data. Successful sends are removed immediately.
create table santa_private.deleted_game_notices (
  id uuid primary key default gen_random_uuid(),
  email text not null,
  language text not null,
  game_name text not null,
  gift_date date not null,
  quiet_start time not null,
  quiet_end time not null,
  created_at timestamptz not null default clock_timestamp(),
  next_try timestamptz not null default clock_timestamp(),
  attempts integer not null default 0
);
alter table santa_private.deleted_game_notices enable row level security;
revoke all on santa_private.deleted_game_notices from public,anon,authenticated;

create or replace function public.santa_delete_game(p_admin_token text)
returns boolean language plpgsql security definer set search_path = '' as $fn$
declare g santa_private.games%rowtype;
begin
  select * into g from santa_private.games
  where id=santa_private.admin_game_id(p_admin_token) for update;
  if not found then return false; end if;
  insert into santa_private.deleted_game_notices(email,language,game_name,gift_date,quiet_start,quiet_end)
  select distinct on (lower(btrim(c.email))) btrim(c.email),coalesce(c.language,'uk'),g.name,g.gift_date,
         coalesce(pref.quiet_start,time '22:00'),coalesce(pref.quiet_end,time '09:00')
  from santa_private.participants p
  join santa_private.email_contacts c on c.game_id=p.game_id and c.participant_id=p.id
  left join santa_private.notification_preferences pref on pref.participant_id=p.id
  where p.game_id=g.id and p.joined_at is not null
    and c.verified_at is not null and c.notifications_enabled and c.email is not null
    and btrim(c.email) ~ '^[^[:space:]@,;<>]+@[^[:space:]@,;<>]+[.][^[:space:]@,;<>]+$'
    and not exists (select 1 from santa_private.email_contacts a
       where a.game_id=g.id and a.participant_id is null and a.verified_at is not null
       and lower(btrim(a.email))=lower(btrim(c.email)))
  order by lower(btrim(c.email)), c.verified_at desc;
  delete from santa_private.games where id=g.id;
  if not found then raise exception 'Game deletion failed'; end if;
  return true;
end; $fn$;

create function santa_private.deletion_notice_ready(qstart time, qend time)
returns boolean language sql stable set search_path = '' as $fn$
  select case when qstart=qend then true
    when qstart<qend then t<qstart or t>=qend
    else t>=qend and t<qstart end
  from (select (now() at time zone 'Europe/Kyiv')::time as t) local_clock;
$fn$;
revoke all on function santa_private.deletion_notice_ready(time,time) from public,anon,authenticated;

-- A short lease allows recovery after worker failure. Resend deduplicates by notice ID.
create function public.santa_claim_deleted_game_notice()
returns jsonb language sql security definer set search_path = '' as $fn$
  with picked as (
    select id from santa_private.deleted_game_notices
    where next_try<=clock_timestamp() and attempts<4 and created_at>now()-interval '24 hours'
      and santa_private.deletion_notice_ready(quiet_start,quiet_end)
    order by next_try,created_at,id limit 1 for update skip locked
  )
  update santa_private.deleted_game_notices n
     set next_try=clock_timestamp()+interval '5 minutes' * (1+n.attempts),attempts=n.attempts+1
    from picked where n.id=picked.id
  returning jsonb_build_object('id',n.id,'email',n.email,'language',n.language,'game',n.game_name,'gift_date',n.gift_date);
$fn$;
create function public.santa_finish_deleted_game_notice(p_id uuid)
returns boolean language sql security definer set search_path = '' as $fn$
  with removed as (delete from santa_private.deleted_game_notices where id=p_id and attempts>0 returning id)
  select exists(select 1 from removed);
$fn$;
revoke all on function public.santa_claim_deleted_game_notice() from public,anon,authenticated;
revoke all on function public.santa_finish_deleted_game_notice(uuid) from public,anon,authenticated;
grant execute on function public.santa_claim_deleted_game_notice() to service_role;
grant execute on function public.santa_finish_deleted_game_notice(uuid) to service_role;

-- Reuse the existing five-minute worker and its existing authentication.
CREATE OR REPLACE FUNCTION santa_private.trigger_email_delivery()
 RETURNS bigint
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare t text;
begin
 delete from santa_private.deleted_game_notices where created_at<=clock_timestamp()-interval '24 hours';
 if not exists(select 1 from santa_private.deleted_game_notices n
    where n.next_try<=clock_timestamp() and n.attempts<4
      and santa_private.deletion_notice_ready(n.quiet_start,n.quiet_end)) then
 -- Avoid invoking an Edge Function when there are no eligible notifications.
 if not exists(select 1 from santa_private.email_eligible e where not exists(select 1 from santa_private.email_delivery d where d.notification_id=e.notification_id)
 and (select count(*) from santa_private.email_delivery_quota q where q.reserved_at>clock_timestamp()-interval '24 hours' and q.address_hash=pg_catalog.sha256(pg_catalog.convert_to(lower(e.email),'UTF8')))<3) then return null; end if;
 if (select count(*) from santa_private.email_delivery_quota where reserved_at>clock_timestamp()-interval '24 hours')>=25 then return null; end if;
 end if;
 select decrypted_secret into strict t from vault.decrypted_secrets where name='santa_email_worker_13';
 return net.http_post(url:='https://kgfhtakltjnzafzkqvjq.supabase.co/functions/v1/santa-email',headers:=jsonb_build_object('Content-Type','application/json','x-santa-email-worker',t),body:='{"action":"worker"}'::jsonb,timeout_milliseconds:=90000);
end; $function$
;

-- Isolated self-test before the migration commits. No dispatch, no retained fixtures.
do $test$
declare
  gid uuid:=gen_random_uuid(); pid uuid; i int;
  adm text:=replace(gen_random_uuid()::text||gen_random_uuid()::text,'-','');
  recipient text; job jsonb;
begin
 if has_function_privilege('anon','public.santa_claim_deleted_game_notice()','EXECUTE') or
    has_function_privilege('authenticated','public.santa_finish_deleted_game_notice(uuid)','EXECUTE') or
    not has_function_privilege('service_role','public.santa_claim_deleted_game_notice()','EXECUTE')
 then raise exception 'Unexpected delivery permissions'; end if;
 begin
  insert into santa_private.games(id,name,budget,currency,wish_date,gift_date,admin_token_hash)
  values(gid,'Queue self test',10,'UAH',current_date+2,current_date+5,santa_private.token_hash(adm));
  insert into santa_private.email_contacts(game_id,email,verified_at)
   values (gid,'host@example.invalid',now());
  for i in 1..5 loop
    pid:=gen_random_uuid();
    recipient:=case when i=1 then 'host@example.invalid' when i=5 then null else 'case'||i||'@example.invalid' end;
    insert into santa_private.participants(id,game_id,name,joined_at)
      values(pid,gid,'Case '||i,case when i<>3 then now() end);
    insert into santa_private.email_contacts(game_id,participant_id,email,verified_at,notifications_enabled,language)
      values(gid,pid,recipient,case when i<>5 then now() end,i<>4,'en');
    insert into santa_private.notification_preferences(participant_id,quiet_start,quiet_end)
      values(pid,'00:00','00:00') on conflict(participant_id) do update set quiet_start='00:00',quiet_end='00:00';
  end loop;
  if public.santa_delete_game('invalid') or not exists(select 1 from santa_private.games where id=gid)
    then raise exception 'Invalid access'; end if;
  if not public.santa_delete_game(adm) then raise exception 'Fixture did not delete'; end if;
  if public.santa_delete_game(adm) then raise exception 'Repeated deletion'; end if;
  if (select count(*) from santa_private.deleted_game_notices)<>1 then raise exception 'Recipient filter'; end if;
  job:=public.santa_claim_deleted_game_notice();
  if job->>'email' is distinct from 'case2@example.invalid' or job->>'language' is distinct from 'en'
    then raise exception 'Wrong recipient'; end if;
  if public.santa_claim_deleted_game_notice() is not null then raise exception 'Lease failure'; end if;
  if not public.santa_finish_deleted_game_notice((job->>'id')::uuid) then raise exception 'Finish failed'; end if;
  if exists(select 1 from santa_private.deleted_game_notices) then raise exception 'Notice retained'; end if;
  raise sqlstate 'Z0029' using message='rollback test fixtures';
 exception when sqlstate 'Z0029' then null;
 end;
 if exists(select 1 from santa_private.games where id=gid) then raise exception 'Test rollback failed'; end if;
end;
$test$;
