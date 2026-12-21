-- A requested empty-state notice must never consume a sign-in slot or grant access.
create table santa_private.empty_games_notice_quota (
  address_hash bytea not null,
  reserved_at timestamptz not null
);
alter table santa_private.empty_games_notice_quota enable row level security;
revoke all on santa_private.empty_games_notice_quota from public, anon, authenticated;

-- Only the mail service may see which template was selected.
create function public.santa_email_recovery_prepare_v2(p_email text, p_recovery_link text)
returns text language plpgsql security definer set search_path = '' as $fn$
declare h bytea:=santa_private.token_hash(p_recovery_link); e text:=btrim(p_email); ah bytea; q uuid; ts timestamptz;
begin
 if h is null or e is null or e ~ '[,;<>]' or char_length(e)>254 or e !~ '^[^[:space:]@]+@[^[:space:]@]+\.[^[:space:]@]+$' then return 'skip'; end if;
 ah:=pg_catalog.sha256(pg_catalog.convert_to(lower(e),'UTF8'));
 perform pg_advisory_xact_lock(711027,15);
 ts:=clock_timestamp();
 delete from santa_private.email_recovery_requests where requested_at<=ts-interval '24 hours';
 -- Preserve existing sign-in limits and serialize with older clients.
 if (select count(*) from santa_private.email_recovery_requests)>=10 or
 (select count(*) from santa_private.email_recovery_requests where address_hash=ah)>=3 or
 exists(select 1 from santa_private.email_recovery_requests where address_hash=ah and requested_at>ts-interval '2 minutes') then return 'skip'; end if;
 insert into santa_private.email_recovery_requests(token_hash,address_hash,requested_at,expires_at)
 values(h,ah,ts,ts+interval '30 minutes') returning id into q;
 insert into santa_private.email_recovery_targets(request_id,contact_id,verified_at,owner_hash)
 select q,c.id,c.verified_at,case when c.participant_id is null then g.admin_token_hash else pc.access_token_hash end
 from santa_private.email_contacts c join santa_private.games g on g.id=c.game_id
 left join santa_private.participants p on p.id=c.participant_id
 left join santa_private.participant_credentials pc on pc.participant_id=c.participant_id
 where lower(btrim(c.email))=lower(e) and c.verified_at is not null and santa_private.game_is_active(g.gift_date)
 and (c.participant_id is null or (p.joined_at is not null and pc.access_token_hash is not null));
 if not found and not exists(select 1 from santa_private.join_approvals a join santa_private.games g on g.id=a.game_id where a.status='pending' and santa_private.account_address_hash(a.email)=ah and santa_private.game_is_active(g.gift_date)) then
    -- No sign-in token should survive for this address.
    delete from santa_private.email_recovery_requests where id=q;
    delete from santa_private.empty_games_notice_quota where reserved_at<=ts-interval '24 hours';
    if (select count(*) from santa_private.empty_games_notice_quota)>=10 or
       (select count(*) from santa_private.empty_games_notice_quota where address_hash=ah)>=3 or
       exists(select 1 from santa_private.empty_games_notice_quota where address_hash=ah and reserved_at>ts-interval '2 minutes')
    then return 'skip'; end if;
    insert into santa_private.empty_games_notice_quota(address_hash,reserved_at) values(ah,ts);
    return 'empty';
 end if;
 return 'login';
exception when unique_violation then return 'skip';
end;
$fn$;
revoke all on function public.santa_email_recovery_prepare_v2(text,text) from public, anon, authenticated;
grant execute on function public.santa_email_recovery_prepare_v2(text,text) to service_role;
