-- Apply only after the name+email frontend is published.
begin;
revoke execute on function public.santa_add_person(text,text,text) from public,anon,authenticated;
revoke execute on function public.santa_join_prepare(text,text,uuid,text,text,text) from service_role;
commit;
