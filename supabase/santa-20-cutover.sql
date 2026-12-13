-- Stage 20: run only after deploying and testing stage 19, the new Edge
-- Function, and the matching frontend. Old cached clients must reload.
begin;
revoke execute on function public.santa_join_shared(text,text,text,text),
 public.santa_redeem_invitation(text,text,text) from public,anon,authenticated;
-- Named readiness plus a recipient-specific notification would reveal the giver
-- by correlating the roster change with the notification. Keep the roster only.
drop trigger if exists santa_notice_gift_ready on santa_private.participants;
commit;
-- Emergency rollback (temporarily restores legacy, unverified joining):
-- grant execute on function public.santa_join_shared(text,text,text,text),
-- public.santa_redeem_invitation(text,text,text) to anon,authenticated;

-- If reverting the frontend, restore the original readiness notification trigger:
-- create trigger santa_notice_gift_ready after update of gift_ready on santa_private.participants
-- for each row when (old.gift_ready is distinct from new.gift_ready)
-- execute function santa_private.notice_on_gift_ready();
