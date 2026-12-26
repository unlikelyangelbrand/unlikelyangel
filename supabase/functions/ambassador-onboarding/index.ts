import { createClient } from 'npm:@supabase/supabase-js@2';
const origin = 'https://unlikelyangelbrand.com';
const cors = { 'Access-Control-Allow-Origin': origin, 'Access-Control-Allow-Headers': 'authorization, x-client-info, apikey, content-type, traceparent, tracestate, baggage', 'Access-Control-Allow-Methods': 'POST, OPTIONS', 'Vary': 'Origin' };
const response = (data:Record<string,unknown>,status=200) => Response.json(data,{status,headers:cors});
const launchAt = Date.parse('2027-01-01T00:00:00-08:00');
Deno.serve(async (req:Request) => {
  if(req.method==='OPTIONS')return new Response(null,{status:204,headers:cors});
  if(req.method!=='POST')return response({error:'Method not allowed'},405);
  if(req.headers.get('origin') && req.headers.get('origin')!==origin)return response({error:'Unauthorized origin'},403);
  const bearer=req.headers.get('authorization')||'';
  if(!bearer.startsWith('Bearer '))return response({error:'Sign in required'},401);
  const url=Deno.env.get('SUPABASE_URL'),serviceKey=Deno.env.get('SUPABASE_SERVICE_ROLE_KEY');
  if(!url||!serviceKey)return response({error:'Invitation service unavailable'},503);
  const db=createClient(url,serviceKey,{auth:{persistSession:false,autoRefreshToken:false,detectSessionInUrl:false}});
  try {
    const {data:auth,error:authError}=await db.auth.getUser(bearer.slice(7));
    if(authError||!auth.user||!auth.user.email_confirmed_at)return response({error:'Sign in required'},401);
    const body=await req.json();
    const action=String(body.action||'');
    if(action==='activate'){
      if(body.agreed!==true||body.agreement_version!=='2027-v1')return response({error:'Read and accept the current agreement first.'},400);
      const completed=await db.rpc('complete_ambassador_activation',{target_user:auth.user.id,accepted_version:'2027-v1'});
      if(completed.error||completed.data!==true)return response({error:'Unable to activate the account. Ensure your email and password are set.'},409);
      return response({ok:true,message:'Agreement accepted. Your account is active.'});
    }
    const {data:profile,error:profileError}=await db.from('profiles').select('role,status').eq('id',auth.user.id).maybeSingle();
    if(profileError||profile?.role!=='administrator'||profile?.status!=='approved')return response({error:'Administrator access required'},403);
    const id=String(body.request_id||'');
    if(!/^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i.test(id)||!['approve','decline'].includes(action))return response({error:'Invalid request'},400);
    if(Date.now()<launchAt)return response({error:'Applicant reviews open January 1, 2027.'},403);
    const requestResult=await db.from('ambassador_requests').select('id,email,full_name,status,invite_sent_at,invite_claimed_at').eq('id',id).maybeSingle();
    if(requestResult.error||!requestResult.data)return response({error:'Application not found'},404);
    const request=requestResult.data;
    if(action==='decline'){
      const result=await db.from('ambassador_requests').update({status:'declined',reviewed_at:new Date().toISOString()}).eq('id',id).eq('status','pending').select('id').maybeSingle();
      if(result.error||!result.data)return response({error:'Only pending applications can be declined.'},409);
      return response({ok:true,message:'Application declined. No account or email was created.'});
    }
    if(request.status==='declined')return response({error:'Declined applications cannot be invited.'},409);
    if(request.invite_sent_at)return response({ok:true,message:'An invitation has already been sent.'});
    const now=new Date();const stale=new Date(now.getTime()-120000).toISOString();
    const claimed=await db.from('ambassador_requests').update({status:'approved',reviewed_at:now.toISOString(),invite_claimed_at:now.toISOString()}).eq('id',id).in('status',['pending','approved']).is('invite_sent_at',null).or('invite_claimed_at.is.null,invite_claimed_at.lt.'+stale).select('id,email,full_name').maybeSingle();
    if(claimed.error||!claimed.data)return response({error:'This invitation is already being processed. Refresh in a moment.'},409);
    // The approved request is persisted first; a failed delivery remains retryable.
    const {data:invite,error:inviteError}=await db.auth.admin.inviteUserByEmail(claimed.data.email,{redirectTo:origin+'/ambassador-apply.html',data:{full_name:claimed.data.full_name}});
    if(inviteError||!invite.user){
      await db.from('ambassador_requests').update({invite_claimed_at:null}).eq('id',id).eq('invite_claimed_at',now.toISOString());
      return response({error:'Application approved, but the account invitation could not be sent. Check whether the account already exists or retry.'},502);
    }
    const recorded=await db.from('ambassador_requests').update({invite_sent_at:new Date().toISOString(),invite_claimed_at:null}).eq('id',id).eq('invite_claimed_at',now.toISOString()).select('id').maybeSingle();
    if(recorded.error||!recorded.data)return response({error:'Invitation was requested but tracking could not be saved. Check the account before retrying.'},500);
    return response({ok:true,message:'Application approved and account setup invitation sent.'});
  } catch { return response({error:'Unable to process the application right now.'},500); }
});