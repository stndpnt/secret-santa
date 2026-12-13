-- Verified organizer creation. Additive, preserves existing games.
begin;
create table if not exists santa_private.create_requests(
 verify_hash bytea primary key check(octet_length(verify_hash)=32),
 email text not null,
 game_name text not null,
 budget numeric not null,
 currency text not null,
 wish_date date not null,
 gift_date date not null,
 rules text not null,
 exclude_reciprocal boolean not null,
 expires_at timestamptz not null
);
alter table santa_private.create_requests enable row level security;
revoke all on santa_private.create_requests from public,anon,authenticated,service_role;
create or replace function public.santa_create_prepare(p_email text,p_verify_token text,p_name text,p_budget numeric,p_currency text,p_wish_date date,p_gift_date date,p_rules text,p_exclude_reciprocal boolean)
returns text language plpgsql security definer set search_path='' as $$
declare v bytea:=santa_private.token_hash(p_verify_token); e text:=lower(btrim(p_email));
 h bytea; t timestamptz:=clock_timestamp(); d date:=(t at time zone 'Europe/Kyiv')::date;
begin
 if v is null or e is null or length(e)>254 or e !~ '^[^[:space:]@]+@[^[:space:]@]+\.[^[:space:]@]+$' then return 'invalid_email'; end if;
 if p_name is null or length(btrim(p_name)) not between 1 and 200 or p_budget is null or not(p_budget>=0.01 and p_budget<=9999999999.99)
 or p_currency is null or p_currency not in ('UAH','EUR','USD','PLN') or p_wish_date is null or p_gift_date is null
 or p_wish_date<d or p_gift_date<p_wish_date or p_gift_date>d+365 or length(coalesce(p_rules,''))>5000 or p_exclude_reciprocal is null then return 'invalid_game'; end if;
 perform pg_advisory_xact_lock(711027,11);
 h:=pg_catalog.sha256(pg_catalog.convert_to(e,'UTF8'));
 delete from santa_private.create_requests where expires_at<=t;
 delete from santa_private.email_verification_attempts where requested_at<=t-interval '24 hours';
 if (select count(*) from santa_private.email_verification_attempts)>=60
 or (select count(*) from santa_private.email_verification_attempts a where a.address_hash=h)>=3
 or exists(select 1 from santa_private.email_verification_attempts a where a.address_hash=h and a.requested_at>t-interval '2 minutes') then return 'rate_limited'; end if;
 insert into santa_private.create_requests values(v,e,btrim(p_name),p_budget,p_currency,p_wish_date,p_gift_date,coalesce(p_rules,''),p_exclude_reciprocal,t+interval '30 minutes');
 insert into santa_private.email_verification_attempts(owner_id,address_hash,requested_at) values(gen_random_uuid(),h,t);
 return 'send';
end; $$;
create or replace function public.santa_create_confirm(p_verify_token text,p_admin_token text,p_shared_token text)
returns text language plpgsql security definer set search_path='' as $$
declare v bytea:=santa_private.token_hash(p_verify_token); a bytea:=santa_private.token_hash(p_admin_token);
 s bytea:=santa_private.token_hash(p_shared_token); q santa_private.create_requests%rowtype; g uuid;
begin
 if v is null or a is null or s is null or v=a or v=s or a=s then return 'invalid_or_expired'; end if;
 select * into q from santa_private.create_requests where verify_hash=v and expires_at>clock_timestamp() for update;
 if not found then return 'invalid_or_expired'; end if;
 if q.wish_date<(now() at time zone 'Europe/Kyiv')::date then return 'invalid_game'; end if;
 g:=public.santa_create_game_v2(q.game_name,q.budget,q.currency,q.wish_date,q.gift_date,q.rules,false,q.exclude_reciprocal,p_admin_token,'[]'::jsonb,'[]'::jsonb,p_shared_token);
 insert into santa_private.email_contacts(game_id,participant_id,email,verified_at,notifications_since,notifications_enabled)
 values(g,null,q.email,clock_timestamp(),clock_timestamp(),true);
 delete from santa_private.create_requests where verify_hash=v;
 return 'created';
exception when unique_violation then return 'invalid_or_expired';
end; $$;
revoke all on function public.santa_create_prepare(text,text,text,numeric,text,date,date,text,boolean),public.santa_create_confirm(text,text,text) from public,anon,authenticated;
grant execute on function public.santa_create_prepare(text,text,text,numeric,text,date,date,text,boolean),public.santa_create_confirm(text,text,text) to service_role;
commit;
