-- Use the same draw flag as the participant dashboard. Existing permissions remain unchanged.
CREATE OR REPLACE FUNCTION public.santa_account_list(p_session_token text)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare s santa_private.account_sessions%rowtype; games jsonb; e text;
begin
 select * into s from santa_private.account_sessions where token_hash=santa_private.token_hash(p_session_token) and expires_at>now();
 if not found then return null; end if;
 select coalesce(jsonb_agg(jsonb_build_object('id',c.id,'account_id',coalesce(c.participant_id,g.id),'game_id',g.id,'game',g.name,'name',p.name,'role',case when c.participant_id is null then 'admin' else 'participant' end,'gift_date',g.gift_date,'drawn',g.drawn_at is not null,'own_participant_id',case when c.participant_id is null then santa_private.organizer_membership(g.id)->>'participant_id' else null end) order by g.created_at desc,g.id,case when c.participant_id is null then 0 else 1 end,c.id),'[]'::jsonb),min(c.email)
 into games,e from santa_private.email_contacts c join santa_private.games g on g.id=c.game_id left join santa_private.participants p on p.id=c.participant_id left join santa_private.participant_credentials pc on pc.participant_id=p.id
 where c.verified_at is not null and s.address_hash=santa_private.account_address_hash(c.email) and santa_private.game_is_active(g.gift_date)
 and (c.participant_id is null or (p.joined_at is not null and pc.participant_id is not null));
 if e is null then select min(a.email) into e from santa_private.join_approvals a join santa_private.games g on g.id=a.game_id where a.status='pending' and s.address_hash=santa_private.account_address_hash(a.email) and santa_private.game_is_active(g.gift_date); end if;
 return jsonb_build_object('email',e,'games',games,'approvals',coalesce((select jsonb_agg(jsonb_build_object('id',a.id,'game_id',g.id,'game',g.name,'status',case when g.drawn_at is not null then 'closed' else a.status end) order by a.created_at) from santa_private.join_approvals a join santa_private.games g on g.id=a.game_id where a.status='pending' and s.address_hash=santa_private.account_address_hash(a.email) and santa_private.game_is_active(g.gift_date)),'[]'::jsonb));
end;$function$;

-- These fixtures are rolled back even on a successful test.
do $test$
declare
  game uuid; player uuid;
  session_key text:=replace(gen_random_uuid()::text||gen_random_uuid()::text,'-','');
  addr text:=gen_random_uuid()::text||'@example.invalid';
  access_key text;
  after_draw boolean;
  item jsonb; data jsonb; result boolean;
begin
 begin
  insert into santa_private.account_sessions(token_hash,address_hash,source_hash,source_kind,source_status)
    values(santa_private.token_hash(session_key),santa_private.account_address_hash(addr),sha256(uuid_send(gen_random_uuid())),'login','ok');
  foreach after_draw in array array[false,true] loop
    game:=gen_random_uuid(); player:=gen_random_uuid();
    access_key:=replace(gen_random_uuid()::text||gen_random_uuid()::text,'-','');
    insert into santa_private.games(id,name,budget,currency,wish_date,gift_date,admin_token_hash,drawn_at)
      values(game,'Withdrawal self test',5,'UAH',current_date+1,current_date+3,sha256(uuid_send(gen_random_uuid())),case when after_draw then now() end);
    insert into santa_private.participants(id,game_id,name,joined_at) values(player,game,'Test player',now());
    insert into santa_private.participant_credentials(participant_id,access_token_hash,recovery_token_hash)
      values(player,sha256(uuid_send(gen_random_uuid())),sha256(uuid_send(gen_random_uuid())));
    insert into santa_private.email_contacts(game_id,participant_id,email,verified_at)
      values(game,null,addr,now()),(game,player,addr,now());
    data:=public.santa_account_list(session_key);
    select x into item from jsonb_array_elements(data->'games') x where x->>'account_id'=player::text;
    if (item->>'drawn')::boolean is distinct from after_draw then raise exception 'Incorrect draw flag'; end if;
    if public.santa_account_open(session_key,(item->>'id')::uuid,access_key) is not true then raise exception 'Open failed'; end if;
    result:=public.santa_participant_leave(access_key);
    if result is distinct from (not after_draw) then raise exception 'Invalid withdrawal result'; end if;
    data:=public.santa_account_list(session_key);
    if not exists(select 1 from jsonb_array_elements(data->'games') x where x->>'account_id'=game::text and x->>'role'='admin') then raise exception 'Organizer missing'; end if;
    if exists(select 1 from jsonb_array_elements(data->'games') x where x->>'account_id'=player::text) is distinct from after_draw then raise exception 'Wrong participant after withdrawal'; end if;
  end loop;
  raise sqlstate 'Z0030' using message='rollback fixtures';
 exception when sqlstate 'Z0030' then null;
 end;
 if exists(select 1 from santa_private.games where id=game) then raise exception 'Test rollback failed'; end if;
end;
$test$;
