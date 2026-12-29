'use strict';
(() => {
  const endpoint='https://lcdocispezonxqvwltlq.supabase.co/rest/v1/rpc/';
  const key='sb_publishable_xm5UdNiMxhJNMX_Gb8LxWQ_AW-5PaB7';
  async function rpc(name,body){
    const response=await fetch(endpoint+name,{method:'POST',headers:{apikey:key,'Content-Type':'application/json'},body:JSON.stringify(body),credentials:'omit',redirect:'error'});
    if(!response.ok)throw Error('Request failed');
    return await response.json()===true;
  }
  const form=document.getElementById('ua-newsletter-form');
  if(form){
    const status=form.querySelector('.newsletter-status'), submit=form.querySelector('button[type=submit]');
    const say=(text)=>{status.hidden=false;status.textContent=text;};
    form.addEventListener('submit',async event=>{
      event.preventDefault();
      if(submit.disabled)return;
      const d=new FormData(form),drops=d.has('drops'),events=d.has('events');
      if(!drops&&!events){say('Choose at least one type of update.');return;}
      submit.disabled=true; say('Sending your signup request…');
      try{
        if(!await rpc('ua_newsletter_request',{email_input:String(d.get('email')||'').trim(),drops_input:drops,events_input:events,consent_input:true,website:String(d.get('website')||'')}))throw Error();
        form.reset();say('If this is a new signup, check your inbox for the confirmation email. It may take a few minutes.');
      }catch{say('We couldn’t submit your signup right now. Please try again later.');}
      finally{submit.disabled=false;}
    });
  }
  const confirmButton=document.getElementById('ua-newsletter-confirm'),status=document.getElementById('ua-newsletter-confirm-status');
  if(confirmButton&&status){
    let token=location.hash.slice(1);
    if(!/^[a-f0-9]{64}$/.test(token)){confirmButton.disabled=true;status.textContent='This confirmation link is missing or invalid. Return to the signup form to request a new link.';return;}
    history.replaceState(null,'',location.pathname);
    confirmButton.addEventListener('click',async()=>{
      if(confirmButton.disabled)return;
      confirmButton.disabled=true;status.textContent='Confirming your email…';
      try{
        if(!await rpc('ua_newsletter_confirm',{token_input:token})){status.textContent='This link expired or was already used. If needed, return to the signup form.';return;}
        token='';status.textContent='You’re confirmed! Welcome to the Unlikely Angel email list. You’ll receive the updates you selected.';confirmButton.hidden=true;
      }catch{status.textContent='We couldn’t confirm right now. Please try again.';confirmButton.disabled=false;}
    });
  }
})();