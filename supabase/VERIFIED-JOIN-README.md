# Verified joining — deployment checklist

This is a staging branch, not deployed. Based on main 5f0c3c70.
The existing winter artwork, game rules, draw, saved wishes, notifications, chat,
admin controls and recovery are retained. No Telegram, accounts or passwords.

## Rollout
1. Back up database and the currently deployed santa-email function. Confirm the
   actual deployed schema and function match the previously saved stages.
2. On a test Supabase project apply santa-19-verified-join.sql. Deploy
   functions/santa-email/index.ts with the existing secrets and JWT configuration.
   Use the test site origin and Supabase project configuration for testing.
3. Test the matching index.html. Run the transactional SQL test below as database
   owner. Exercise actual email delivery, link confirmation on mobile, recovery,
   personal invitations and existing cabinets; verify production email quotas.
4. During a coordinated production rollout apply stage 19, deploy the Edge Function,
   publish index.html, and immediately apply santa-20-cutover.sql to revoke old
   unverified join RPCs. Reload old browser tabs. Do not publish only the frontend.
   Verify all join routes and existing games. Until cutover, legacy clients can join
   without email, so the change is not fully enforced.
5. If rollback is necessary, restore the prior site and function and regrant the
   legacy endpoint permissions (see stage 20). The new additive SQL can remain.

## Required scenarios
- A pre-added participant chooses their own name; no new row is created.
- A new participant is inserted only after email confirmation; two simultaneous
  confirmations for the same roster slot or email yield exactly one successful join.
- Already joined people cannot be claimed; recovery uses existing verified email.
- Shared links close when drawing starts, including outstanding shared join requests.
  Existing personal invitations remain usable after the draw.
- Admin and players see names, confirmation, wish-submission and gift-readiness
  statuses. No emails, wishes or assignment mapping in the roster.
- One verified participant email per game; admin email is separate so an organizer
  can play. Existing participants are not forced to rejoin. Historical duplicate
  contacts are not automatically removed.
- Possession of a shared link and a verified email does not prove identity: somebody
  could still claim an unclaimed name using their own email. Private invitation
  links remain available; the organizer can remove erroneous entries before drawing.
- Expired join requests cannot be redeemed. They are purged on subsequent requests
  and deleted with the game. Evaluate periodic cleanup and overall mail quotas.
- Legacy clients attempting unverified registration must be denied after cutover.

No deployment or end-to-end tests have been executed from this chat.
