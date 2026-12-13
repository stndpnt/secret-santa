-- Stage 20: run only after deploying and testing stage 19, the new Edge
-- Function, and the matching frontend. Old cached clients must reload.
begin;
revoke execute on function public.santa_join_shared(text,text,text,text),
 public.santa_redeem_invitation(text,text,text) from public,anon,authenticated;
commit;
-- Emergency rollback (temporarily restores legacy, unverified joining):
-- grant execute on function public.santa_join_shared(text,text,text,text),
-- public.santa_redeem_invitation(text,text,text) to anon,authenticated;
