-- Run on test database after stages 19 and 20. All fixtures roll back.
begin;
do $$
declare
 t text[]:=array(select replace(gen_random_uuid()::text||gen_random_uuid()::text,'-','') from generate_series(1,12));
 d date:=(now() at time zone 'Europe/Kyiv')::date; g uuid; p uuid; q uuid; s jsonb;
 c1 text:='QA'||upper(substr(replace(gen_random_uuid()::text,'-',''),1,6));
 c2 text:='QB'||upper(substr(replace(gen_random_uuid()::text,'-',''),1,6));
 e1 text:=gen_random_uuid()::text||'@example.invalid';
 e2 text:=gen_random_uuid()::text||'@example.invalid';
begin
 -- Recovery alphabet excludes 0 and 1; normalize fixture codes accordingly.
 c1:=translate(c1,'01','YZ'); c2:=translate(c2,'01','YZ');
 g:=public.santa_create_game_v2('Temporary verified join test',100,'UAH',d,d+1,'',false,true,t[1],'[]','[]',t[2]);
 p:=public.santa_add_person(t[1],'A',t[3]); q:=public.santa_add_person(t[1],'B',t[4]);
 if p is null or q is null then raise exception 'fixture failed'; end if;
 if public.santa_shared_info_v2(t[2])->'people' is null or public.santa_shared_info_v2(t[1]) is not null then raise exception 'shared roster auth'; end if;
 if public.santa_join_prepare('shared',t[2],p,null,e1,t[5]) is distinct from 'send' then raise exception 'prepare existing'; end if;
 if (select joined_at from santa_private.participants where id=p) is not null then raise exception 'joined without verification'; end if;
 if public.santa_join_confirm(t[6],t[7],c1) is distinct from 'invalid_or_expired' then raise exception 'invalid token accepted'; end if;
 if public.santa_join_confirm(t[5],t[7],c1) is distinct from 'joined' then raise exception 'confirm existing'; end if;
 if (select count(*) from santa_private.participants where game_id=g)<>2 then raise exception 'duplicate person'; end if;
 if public.santa_join_confirm(t[5],t[8],c2) is distinct from 'invalid_or_expired' then raise exception 'replay'; end if;
 if public.santa_join_prepare('shared',t[2],p,null,e2,t[9]) is distinct from 'unavailable' then raise exception 'claimed name available'; end if;
 if public.santa_join_prepare('shared',t[2],null,'C',e2,t[10]) is distinct from 'send' then raise exception 'prepare new'; end if;
 if (select count(*) from santa_private.participants where game_id=g)<>2 then raise exception 'unverified row added'; end if;
 if public.santa_join_confirm(t[10],t[8],c2) is distinct from 'joined' then raise exception 'confirm new'; end if;
 s:=public.santa_participant_state_v2(t[7]);
 if jsonb_array_length(s->'roster')<>3 or exists(select 1 from jsonb_array_elements(s->'roster') x where x ? 'email' or x ? 'id' or x ? 'recipient' or x ? 'wish') then raise exception 'roster privacy'; end if;
 -- Make a second request with a previously verified address (test-only quota adjustment).
 delete from santa_private.email_verification_attempts where address_hash=pg_catalog.sha256(pg_catalog.convert_to(lower(e1),'UTF8'));
 if public.santa_join_prepare('shared',t[2],q,null,e1,t[11]) is distinct from 'send' then raise exception 'duplicate email prepare'; end if;
 if public.santa_join_confirm(t[11],t[12],'QKLMNPQR') is distinct from 'email_in_use' then raise exception 'duplicate email accepted'; end if;
 if (select joined_at from santa_private.participants where id=q) is not null then raise exception 'duplicate email claimed person'; end if;
 if public.santa_draw(t[1]) is distinct from 'drawn' then raise exception 'draw with unjoined person'; end if;
 if public.santa_join_confirm(t[11],t[12],'QKLMNPQR') not in ('email_in_use','closed') then raise exception 'closed shared token accepted'; end if;
 if public.santa_join_prepare('personal',t[4],null,null,gen_random_uuid()::text||'@example.invalid',t[6]) is distinct from 'send' then raise exception 'late personal invitation'; end if;
 if public.santa_join_confirm(t[6],t[12],'QKLMNPQR') is distinct from 'joined' then raise exception 'late personal join'; end if;
 if exists(select 1 from pg_trigger where tgrelid='santa_private.participants'::regclass and tgname='santa_notice_gift_ready') then raise exception 'giver correlation trigger active'; end if;
 if public.santa_participant_state_v2(t[1]) is not null then raise exception 'admin credential accepted as participant'; end if;
 if has_function_privilege('anon','public.santa_join_shared(text,text,text,text)','EXECUTE') or has_function_privilege('anon','public.santa_redeem_invitation(text,text,text)','EXECUTE') then raise exception 'legacy joining still enabled'; end if;
end; $$;
rollback;
