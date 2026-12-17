begin;
alter table santa_private.email_contacts
 add column if not exists language text not null default 'uk' check (language in ('uk','en'));

-- Only the backend service can invoke this function. A live, verified account
-- session is required; no email or contact id is accepted from the client.
create or replace function public.santa_set_account_language(p_session_token text,p_language text)
returns boolean language plpgsql security definer set search_path to '' as $function$
declare h bytea;
begin
 if p_language is null or p_language not in ('uk','en') then return false; end if;
 select address_hash into h from santa_private.account_sessions
  where token_hash=santa_private.token_hash(p_session_token) and expires_at>clock_timestamp();
 if h is null then return false; end if;
 update santa_private.email_contacts c set language=p_language
  where c.verified_at is not null and c.language is distinct from p_language
   and santa_private.account_address_hash(c.email)=h;
 return true;
end;$function$;
revoke all on function public.santa_set_account_language(text,text) from public,anon,authenticated;
grant execute on function public.santa_set_account_language(text,text) to service_role;

-- Retain the original eligibility, expiration and claimed-delivery checks.
create or replace function public.santa_email_check_delivery(p_notification_id uuid)
returns jsonb language sql security definer set search_path to '' as $function$
 select jsonb_build_object('email',e.email,'kind',e.kind,'language',c.language)
 from santa_private.email_delivery d join santa_private.email_eligible e on e.notification_id=d.notification_id and e.contact_id=d.contact_id and e.verified_at=d.verified_at
 join santa_private.email_contacts c on c.id=e.contact_id
 where d.notification_id=p_notification_id and d.outcome='claimed' and d.claimed_at>clock_timestamp()-interval '5 minutes';
$function$;
commit;
