// Santa 16 — email verification, notifications and recovery. Requires SQL stages 11, 13 and 15.
// Deploy as santa-email. Custom game credentials are checked by the SQL RPCs.
import "jsr:@supabase/functions-js/edge-runtime.d.ts";

const SITE = 'https://santa.wownewton.com';
const origins = new Set([SITE, 'https://supabase.com']);
const tokenPattern = /^[0-9a-f]{64}$/;
const validToken = (v: unknown): v is string => typeof v === 'string' && tokenPattern.test(v);
const randomToken = () => Array.from(crypto.getRandomValues(new Uint8Array(32)), b => b.toString(16).padStart(2, '0')).join('');

Deno.serve(async (req: Request) => {
  const origin = req.headers.get('origin');
  const headers: Record<string, string> = {
    'Content-Type': 'application/json; charset=utf-8',
    'Cache-Control': 'no-store',
    'Vary': 'Origin',
    'Access-Control-Allow-Methods': 'POST, OPTIONS',
    'Access-Control-Allow-Headers': 'content-type, authorization, apikey, x-client-info',
  };
  if (origin && origins.has(origin)) headers['Access-Control-Allow-Origin'] = origin;
  const reply = (data: object, status = 200) => new Response(JSON.stringify(data), { status, headers });
  if (origin && !origins.has(origin)) return reply({error:'origin_not_allowed'}, 403);
  if (req.method === 'OPTIONS') return new Response(null, {status: 204, headers});
  if (req.method !== 'POST') return reply({error:'method_not_allowed'}, 405);
  const url = Deno.env.get('SUPABASE_URL');
  const service = Deno.env.get('SUPABASE_SERVICE_ROLE_KEY');
  const resend = Deno.env.get('RESEND_API_KEY');
  if (!url || !service || !resend) return reply({error:'server_configuration'}, 500);
  const rpc = async (name: string, args: object) => {
    const r = await fetch(`${url}/rest/v1/rpc/${name}`, {
      method: 'POST',
      headers: {apikey: service, Authorization: `Bearer ${service}`, 'Content-Type':'application/json'},
      body: JSON.stringify(args), signal: AbortSignal.timeout(12000),
    });
    if (!r.ok) throw new Error('database_rpc_failed');
    return await r.json();
  };
  try {
    // Read at most 32768 bytes before JSON parsing.
    const reader = req.body?.getReader();
    if (!reader) return reply({error:'invalid_request'}, 400);
    const decoder = new TextDecoder();
    let body = '', size = 0;
    while (true) {
      const {done,value} = await reader.read();
      if (done) break;
      size += value.byteLength;
      if (size > 32768) { await reader.cancel(); return reply({error:'request_too_large'},413); }
      body += decoder.decode(value,{stream:true});
    }
    body += decoder.decode();
    let data;
    try { data = JSON.parse(body); } catch { return reply({error:'invalid_json'},400); }
    if (!data || typeof data !== 'object' || Array.isArray(data)) return reply({error:'invalid_request'},400);
    if(data.action==='create_request'){
      const email=typeof data.email==='string'?data.email.trim():'';
      if(!email||email.length>254||!/^[^\s@]+@[^\s@]+\.[^\s@]+$/.test(email))return reply({error:'invalid_email'},400);
      const d=data.game;
      if(!d||typeof d.name!=='string'||d.name.trim().length<1||d.name.length>200||typeof d.budget!=='number'||!Number.isFinite(d.budget)||d.budget<0.01||d.budget>9999999999.99||!['UAH','EUR','USD','PLN'].includes(d.currency)||typeof d.wish_date!=='string'||!/^\d{4}-\d{2}-\d{2}$/.test(d.wish_date)||typeof d.gift_date!=='string'||!/^\d{4}-\d{2}-\d{2}$/.test(d.gift_date)||typeof d.rules!=='string'||d.rules.length>5000||typeof d.exclude_reciprocal!=='boolean')return reply({error:'invalid_game'},400);
      const v=randomToken();
      const playerName=d.organizer_name??null;
      if(playerName!==null&&(typeof playerName!=='string'||!playerName.trim()||playerName.trim().length>150))return reply({error:'invalid'},400);
      const result=await rpc('santa_create_prepare_v2',{p_email:email,p_verify_token:v,p_name:d.name,p_budget:d.budget,p_currency:d.currency,p_wish_date:d.wish_date,p_gift_date:d.gift_date,p_rules:d.rules,p_exclude_reciprocal:d.exclude_reciprocal,p_organizer_name:playerName});
      if(result!=='send')return reply({error:result},result==='rate_limited'?429:400);
      const link=SITE+'/#create-email='+v;
      const mail=await fetch('https://api.resend.com/emails',{method:'POST',headers:{Authorization:'Bearer '+resend,'Content-Type':'application/json','Idempotency-Key':'santa-create/'+v},body:JSON.stringify({from:'WowNewton <hello@wownewton.com>',to:[email],subject:'Таємний Санта — підтверди створення гри',text:'Підтвердь пошту та створи гру: '+link+'\nПосилання дійсне 30 хвилин.\n\nЯкщо ти не надсилав цей запит або отримав лист помилково, просто проігноруй його. Жодних додаткових дій не потрібно.',html:'<div style="font-family:Arial,sans-serif;color:#293648;max-width:480px;margin:auto"><h2>Таємний Санта 🎅</h2><p>Підтвердь свою пошту, щоб створити гру.</p><p><a href="'+link+'" style="display:inline-block;background:#384F73;color:white;padding:12px 20px;border-radius:8px">Підтвердити та створити гру</a></p><p>Посилання дійсне 30 хвилин.</p><p style="font-size:13px;color:#66748A;line-height:1.5">Якщо ти не надсилав цей запит або отримав лист помилково, просто проігноруй його. Жодних додаткових дій не потрібно.</p></div>'}),signal:AbortSignal.timeout(15000)});
      return mail.ok?reply({success:true,status:'sent'}):reply({error:'mail_send_failed'},502);
    }
    if(data.action==='create_confirm'){
      if(!validToken(data.verify_token)||!validToken(data.admin_token)||!validToken(data.shared_token))return reply({error:'invalid_request'},400);
      const playerAccess=data.player_access_token??randomToken();
      const alphabet='ABCDEFGHJKLMNPQRSTUVWXYZ23456789';
      const recovery=data.player_recovery_code??Array.from(crypto.getRandomValues(new Uint8Array(8)),x=>alphabet[x&31]).join('');
      if(!validToken(playerAccess)||typeof recovery!=='string'||!/^[A-HJ-NP-Z2-9]{8}$/.test(recovery))return reply({error:'invalid_request'},400);
      const result=await rpc('santa_create_confirm_v2',{p_verify_token:data.verify_token,p_admin_token:data.admin_token,p_shared_token:data.shared_token,p_access_token:playerAccess,p_recovery_token:recovery});
      return result==='created'?reply({success:true,status:'created'}):reply({error:result},400);
    }
    // The verification link is sent only to the server-selected mailbox.
    const sendJoinMail=async(address:string,verify:string,invited:boolean)=>{
      const link=SITE+'/#join-email='+verify;
      const validity=invited?'7 днів':'30 хвилин';
      try {
        const mail=await fetch('https://api.resend.com/emails',{
          method:'POST',headers:{Authorization:'Bearer '+resend,'Content-Type':'application/json','Idempotency-Key':'santa-join/'+verify},
          body:JSON.stringify({from:'WowNewton <hello@wownewton.com>',to:[address],subject:'Таємний Санта — '+(invited?'тебе запросили до гри!':'підтверди участь'),
            text:'Підтвердь участь у грі: '+link+'\nПосилання дійсне '+validity+'.\n\nЯкщо ти не плануєш брати участь у грі або отримав це запрошення помилково, просто проігноруй цей лист. Жодних додаткових дій не потрібно.',
            html:'<div style="font-family:Arial,sans-serif;color:#293648;max-width:480px;margin:auto"><h2>Таємний Санта 🎅</h2><p>'+(invited?'Тебе запросили до гри!':'Підтвердь свою пошту та участь.')+'</p><p><a href="'+link+'" style="display:inline-block;background:#384F73;color:white;padding:12px 20px;border-radius:8px">Підтвердити участь</a></p><p>Посилання дійсне '+validity+'.</p><p style="font-size:13px;color:#66748A;line-height:1.5">Якщо ти не плануєш брати участь у грі або отримав це запрошення помилково, просто проігноруй цей лист. Жодних додаткових дій не потрібно.</p></div>'}),signal:AbortSignal.timeout(15000)
        });
        return mail.ok;
      } catch {return false;}
    };
    if(data.action==='invite_identity'){
      const name=typeof data.name==='string'?data.name.trim():null;
      const email=typeof data.email==='string'?data.email.trim():null;
      const person=data.participant_id??null;
      const invitation=data.invitation_token??null;
      if(!validToken(data.admin_token)||(person!==null&&(typeof person!=='string'||!/^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i.test(person)))||(invitation!==null&&!validToken(invitation)))return reply({error:'invalid_request'},400);
      const verify=randomToken();
      const result=await rpc('santa_invite_identity',{p_admin_token:data.admin_token,p_name:name,p_email:email,p_participant_id:person,p_invitation_token:invitation,p_verify_token:verify});
      if(result?.status==='already_joined')return reply({success:true,status:'already_joined'});
      if(result?.status==='saved')return reply({success:true,status:'saved',id:result.id,new:result.new,mail_status:result.mail_status});
      if(result?.status!=='send'||typeof result.email!=='string')return reply({error:result?.status||'invalid'},400);
      const ok=await sendJoinMail(result.email,verify,true);
      return reply({success:true,status:'saved',id:result.id,new:result.new,mail_status:ok?'sent':'mail_send_failed'});
    }
    if (data.action === 'join_request') {
      const mode=data.mode;
      const invitation=data.invitation_token;
      const email=typeof data.email==='string'?data.email.trim():null;
      const name=typeof data.name==='string'?data.name.trim():null;
      if(!['shared','personal'].includes(mode)||!validToken(invitation))return reply({error:'invalid_request'},400);
      const verify=randomToken();
      const result=await rpc('santa_identity_join_prepare',{p_mode:mode,p_invitation_token:invitation,p_name:name,p_email:email,p_verify_token:verify});
      if(result?.status!=='send'||typeof result.email!=='string')return reply({error:result?.status||'invalid'},result?.status==='rate_limited'?429:400);
      return await sendJoinMail(result.email,verify,false)?reply({success:true,status:'sent'}):reply({error:'mail_send_failed'},502);
    }
    if(data.action==='join_confirm'){
      if(!validToken(data.verify_token)||!validToken(data.access_token)||typeof data.recovery_code!=='string'||!/^[A-HJ-NP-Z2-9]{8}$/.test(data.recovery_code))return reply({error:'invalid_request'},400);
      const result=await rpc('santa_join_confirm',{p_verify_token:data.verify_token,p_access_token:data.access_token,p_recovery_token:data.recovery_code});
      return ['joined','pending'].includes(result)?reply({success:true,status:result}):reply({error:result},400);
    }

    if (data.action === 'worker') {
      const worker = req.headers.get('x-santa-email-worker');
      if (!validToken(worker) || await rpc('santa_email_authorize_worker',{p_token:worker}) !== true) return reply({error:'invalid_credentials'},401);
      let sent=0, failed=0, skipped=0;
      const subjects: Record<string,string> = {
        all_ready:'Учасники готові',drawn:'Жеребкування завершено',wishes_changed:'Нові побажання',question:'Нове анонімне запитання',answer:'Нова відповідь',unanswered_24h:'Нагадування про запитання',wish_reminder:'Нагадування про побажання',gift_7_days:'До обміну подарунками 7 днів',gift_3_days:'До обміну подарунками 3 дні',gift_day:'День обміну подарунками',gift_ready:'Твій Таємний Санта позначив подарунок готовим!',deletion_soon:'Гра скоро буде видалена',
      };
      // Up to three sends per invocation, with independent quota reservations.
      for(let i=0;i<3;i++) {
        const unsub=randomToken();
        const claim=await rpc('santa_email_claim',{p_unsubscribe_token:unsub});
        if(!claim?.id)break;
        let outcome='failed';
        try {
          const delivery=await rpc('santa_email_check_delivery',{p_notification_id:claim.id});
          if(!delivery?.email || !subjects[delivery.kind]) outcome='skipped';
          else {
            const subject=subjects[delivery.kind];
            const link=`${SITE}/#unsubscribe-email=${unsub}`;
            const mail=await fetch('https://api.resend.com/emails',{
              method:'POST',headers:{Authorization:`Bearer ${resend}`,'Content-Type':'application/json','Idempotency-Key':`santa-notice/${claim.id}`},
              body:JSON.stringify({from:'WowNewton <hello@wownewton.com>',to:[delivery.email],subject:`Таємний Санта — ${subject}`,
                text:`${subject}. У твоїй грі є нове сповіщення. Відкрий особистий кабінет через збережене посилання або «Мої ігри»: ${SITE}/\nВідмовитися від поштових сповіщень: ${link}`,
                html:`<div style="font-family:Arial,sans-serif;color:#293648;max-width:480px;margin:auto"><h2 style="color:#384F73">Таємний Санта 🎅</h2><h3>${subject}</h3><p>У твоїй грі є нове сповіщення. Відкрий особистий кабінет через збережене посилання або «Мої ігри».</p><p><a href="${SITE}/">Відкрити Таємного Санту</a></p><p style="font-size:13px"><a href="${link}">Відмовитися від поштових сповіщень цієї гри</a></p><p>WowNewton</p></div>`}),signal:AbortSignal.timeout(12000),
            });
            outcome=mail.ok?'sent':'failed';
          }
        } catch { outcome='failed'; }
        await rpc('santa_email_finish',{p_notification_id:claim.id,p_outcome:outcome});
        if(outcome==='sent')sent++;else if(outcome==='skipped')skipped++;else failed++;
        if(outcome==='failed')break;
        await new Promise(resolve=>setTimeout(resolve,600));
      }
      return reply({success:true,sent,failed,skipped});
    }
    if (data.action === 'recover_request') {
      const email=typeof data.email==='string'?data.email.trim():'';
      if(!email || email.length>254 || !/^[^\s@]+@[^\s@]+\.[^\s@]+$/.test(email))return reply({error:'invalid_email'},400);
      const t=randomToken();
      // The same public result for unknown, rate-limited, and known addresses.
      // A background-free request; wait for Resend to accept the message.
      if(await rpc('santa_email_recovery_prepare',{p_email:email,p_recovery_link:t})===true){
        const link=`${SITE}/#recover-email=${t}`;
        try { await fetch('https://api.resend.com/emails',{
          method:'POST',headers:{Authorization:`Bearer ${resend}`,'Content-Type':'application/json','Idempotency-Key':`santa-recover/${t}`},
          body:JSON.stringify({from:'WowNewton <hello@wownewton.com>',to:[email],subject:'Таємний Санта — відновлення доступу',
          text:`Відновити доступ до гри: ${link}\nПосилання дійсне 30 хвилин. Вибери гру, доступ до якої хочеш відновити.\n\nЯкщо ти не надсилав цей запит або отримав лист помилково, просто проігноруй його. Жодних додаткових дій не потрібно.`,
          html:`<div style="font-family:Arial,sans-serif;color:#293648;max-width:480px;margin:auto"><h2 style="color:#384F73">Таємний Санта 🎅</h2><p>Віднови доступ до своєї гри.</p><p><a href="${link}" style="display:inline-block;background:#384F73;color:white;padding:12px 20px;border-radius:8px;text-decoration:none">Відновити доступ</a></p><p>Посилання дійсне 30 хвилин.</p><p style="font-size:13px;color:#66748A;line-height:1.5">Якщо ти не надсилав цей запит або отримав лист помилково, просто проігноруй його. Жодних додаткових дій не потрібно.</p><p>WowNewton</p></div>`}),signal:AbortSignal.timeout(15000),
        }); } catch { /* Never reveal existence of an account via response. */ }
      }
      return reply({success:true,status:'requested'});
    }
    if (data.action === 'recover_list') {
      if(!validToken(data.recovery_link))return reply({error:'invalid_or_expired'},400);
      const games=await rpc('santa_email_recovery_list',{p_recovery_link:data.recovery_link});
      return Array.isArray(games)&&games.length?reply({success:true,games}):reply({error:'invalid_or_expired'},400);
    }
    if (data.action === 'recover_redeem') {
      if(!validToken(data.recovery_link)||!validToken(data.new_access_token)||typeof data.contact_id!=='string'||!/^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i.test(data.contact_id)||typeof data.new_recovery_code!=='string'||!/^[A-HJ-NP-Z2-9]{8}$/.test(data.new_recovery_code))return reply({error:'invalid_request'},400);
      const role=await rpc('santa_email_recovery_redeem',{p_recovery_link:data.recovery_link,p_contact_id:data.contact_id,p_new_access_token:data.new_access_token,p_new_recovery_code:data.new_recovery_code});
      return role==='admin'||role==='participant'?reply({success:true,role}):reply({error:'invalid_or_expired'},400);
    }
    if (data.action === 'unsubscribe') {
      if(!validToken(data.unsubscribe_token))return reply({error:'invalid_or_expired'},400);
      const ok=await rpc('santa_email_unsubscribe',{p_unsubscribe_token:data.unsubscribe_token});
      return ok===true?reply({success:true,status:'unsubscribed'}):reply({error:'invalid_or_expired'},400);
    }
    if (data.action === 'confirm') {
      if (!validToken(data.verify_token)) return reply({error:'invalid_or_expired'},400);
      const confirmed = await rpc('santa_email_confirm', {p_verify_token:data.verify_token});
      return confirmed === true ? reply({success:true,status:'verified'}) : reply({error:'invalid_or_expired'},400);
    }
    if (!['request','status','preferences'].includes(data.action)) return reply({error:'invalid_action'},400);
    if (!validToken(data.access_token) || !['admin','participant'].includes(data.role)) return reply({error:'invalid_credentials'},401);
    const auth = {p_access_token:data.access_token,p_role:data.role};
    if (data.action === 'preferences') {
      if(typeof data.enabled!=='boolean')return reply({error:'invalid_request'},400);
      const ok=await rpc('santa_email_preferences',{...auth,p_enabled:data.enabled});
      return ok===true?reply({success:true,status:'saved'}):reply({error:'invalid_credentials'},401);
    }
    if (data.action === 'status') {
      const result = await rpc('santa_email_status',auth);
      if (!result || typeof result !== 'object' || Array.isArray(result)) return reply({error:'invalid_credentials'},401);
      return reply({success:true,contact:{email:result.email,verified:result.verified,pending:result.pending,notifications_enabled:result.notifications_enabled}});
    }
    const email = typeof data.email === 'string' ? data.email.trim() : '';
    if (!email || email.length > 254 || !/^[^\s@]+@[^\s@]+\.[^\s@]+$/.test(email)) return reply({error:'invalid_email'},400);
    const verify = randomToken();
    const result = await rpc('santa_email_prepare',{...auth,p_email:email,p_verify_token:verify});
    if (result === 'already_verified') return reply({success:true,status:'already_verified'});
    if (result === 'rate_limited') return reply({error:'rate_limited'},429);
    if (result === 'invalid') return reply({error:'invalid_credentials'},401);
    if (result !== 'send') return reply({error:'server_error'},500);
    // Token stays in a URL fragment rather than server access logs. A future
    // frontend screen must ask for an explicit click before calling confirm.
    const link = `${SITE}/#verify-email=${verify}`;
    const mail = await fetch('https://api.resend.com/emails',{
      method:'POST',
      headers:{Authorization:`Bearer ${resend}`,'Content-Type':'application/json','Idempotency-Key':`santa-verify/${verify}`},
      body:JSON.stringify({
        from:'WowNewton <hello@wownewton.com>',to:[email],
        subject:'Таємний Санта — підтверди електронну пошту',
        text:`Вітаємо! Підтвердь електронну адресу для гри «Таємний Санта»: ${link}\nПосилання дійсне 30 хвилин і не надає доступу до гри.\n\nЯкщо ти не надсилав цей запит або отримав лист помилково, просто проігноруй його. Жодних додаткових дій не потрібно.`,
        html:`<div style="font-family:Arial,sans-serif;color:#293648;max-width:480px;margin:auto"><h2 style="color:#384F73">Таємний Санта 🎅</h2><p>Підтвердь свою електронну адресу для гри.</p><p><a href="${link}" style="display:inline-block;background:#384F73;color:white;padding:12px 20px;border-radius:8px;text-decoration:none">Підтвердити пошту</a></p><p>Посилання дійсне 30 хвилин і не надає доступу до гри.</p><p style="font-size:13px;color:#66748A;line-height:1.5">Якщо ти не надсилав цей запит або отримав лист помилково, просто проігноруй його. Жодних додаткових дій не потрібно.</p><p>WowNewton</p></div>`,
      }),signal:AbortSignal.timeout(15000),
    });
    if (!mail.ok) return reply({error:'mail_send_failed'},502);
    return reply({success:true,status:'sent'});
  } catch {
    // Do not log addresses, credentials, confirmation links or API responses.
    return reply({error:'server_error'},500);
  }
});
