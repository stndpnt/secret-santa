-- Run after verified organizer frontend is published.
begin;
revoke execute on function public.santa_create_game(text,numeric,text,date,date,text,boolean,boolean,text,jsonb,jsonb),
 public.santa_create_game_v2(text,numeric,text,date,date,text,boolean,boolean,text,jsonb,jsonb,text)
 from public,anon,authenticated;
commit;
