// Weekly Operations Review (Owner and General Managers). The database decides who may see it: see review.sql.
{
const STORES=['Baton Rouge','Prairieville'], CLS={'Baton Rouge':'br',Prairieville:'pv'}, COL={'Baton Rouge':'#cc4428',Prairieville:'#b08a00'}, TOP={'Baton Rouge':'#cc4428',Prairieville:'#f2ce14'};
const SECS=[['financial','Financial performance'],['customer','Customer experience'],['employee','Employee performance'],['store','Store operations'],['marketing','Marketing']];
const SECN=Object.fromEntries(SECS), SUMS=[['financial','Financial performance'],['concerns','Operational concerns'],['accomplishments','Accomplishments'],['priorities','Priorities for next week']];
const $=s=>document.querySelector(s);
const esc=v=>String(v??'').replace(/[&<>"']/g,c=>({'&':'&amp;','<':'&lt;','>':'&gt;','"':'&quot;',"'":'&#39;'}[c]));
const uuid=()=>crypto.randomUUID?crypto.randomUUID():'10000000-1000-4000-8000-100000000000'.replace(/[018]/g,c=>(c^crypto.getRandomValues(new Uint8Array(1))[0]&15>>c/4).toString(16));
const addDays=(iso,n)=>{const [y,m,d]=iso.split('-').map(Number);return new Date(Date.UTC(y,m-1,d+n)).toISOString().slice(0,10)};
const weekOf=iso=>addDays(iso,-((new Date(iso+'T00:00:00Z').getUTCDay()+4)%7));
const day=(iso,o={month:'short',day:'numeric'})=>new Date(iso+'T00:00:00Z').toLocaleDateString('en-US',{timeZone:'UTC',...o});
const span=w=>`${day(w)} – ${day(addDays(w,6))}`;
const tag=s=>`<span class="tag ${CLS[s]||''}">${esc(s)}</span>`;
const pl=(n,w)=>n+' '+w+(n===1?'':'s');

// ---------- numbers ----------
function fmt(v,u){if(v===null||v===undefined)return '–';v=+v;
  if(u==='money')return (v<0?'-$':'$')+Math.abs(v).toLocaleString('en-US',{minimumFractionDigits:Number.isInteger(v)?0:2,maximumFractionDigits:2});
  if(u==='pct')return +v.toFixed(1)+'%'; if(u==='hours')return +v.toFixed(2)+' hr'; if(u==='rating')return (+v.toFixed(2))+' ★';
  if(u==='secs'){const s=Math.round(v);return Math.floor(s/60)+':'+String(s%60).padStart(2,'0')} return (+v.toFixed(2)).toLocaleString('en-US')}
const raw=(v,u)=>v===null||v===undefined?'':u==='secs'?fmt(v,'secs'):String(+v);
// Reads "$1,234.50", "(45.00)", "31%", "4:05". Returns null when blank and NaN when it isn't a number.
function parse(t,u){let s=String(t??'').trim();if(s===''||s==='-'||s==='–')return null;
  const neg=/^\(.*\)$/.test(s)||/^-/.test(s);s=s.replace(/[()$,%★\s]|hrs?$|min$|sec$/gi,'').replace(/^-/,'');
  if(/^\d+(:\d{1,2}){1,2}$/.test(s)){const p=s.split(':').map(Number);
    if(u==='secs')return p.length===3?p[0]*3600+p[1]*60+p[2]:p[0]*60+p[1];
    if(u==='hours')return p[0]+p[1]/60; return NaN}
  if(!/^(\d+\.?\d*|\.\d+)$/.test(s))return NaN; return neg?-s:+s}
function good(v,m){if(v===null)return null;if(Number.isNaN(v))return m.unit==='secs'?'Type the time like 4:05.':'Type a plain number.';if(v<0)return 'Use a number of 0 or more.';
  if(m.unit==='pct'&&v>100&&m.key!=='growth')return 'A percent can’t be over 100.';if(m.unit==='rating'&&v>5)return 'A rating goes up to 5.';if(v>99999999)return 'That number is too big.';return null}

function gate(t,p='',o={}){$('#gate').hidden=false;$('#app').hidden=$('#hdr').hidden=true;$('#gT').textContent=t;$('#gP').textContent=p;$('#gF').hidden=!o.form;$('#gA').hidden=!o.link}
let toastT;function toast(t,err){const e=$('#toast');e.textContent=t;e.className=err?'err':'';e.hidden=false;clearTimeout(toastT);toastT=setTimeout(()=>e.hidden=true,err?6000:2200)}
const cfg=window.AB_CONFIG||{};
if(!cfg.supabaseUrl||!window.supabase)gate('Can’t connect','Check your connection and reload.');
else run(window.supabase.createClient(cfg.supabaseUrl,cfg.supabaseAnonKey,{auth:{persistSession:true,autoRefreshToken:true,detectSessionInUrl:true}}));

function run(sb){
let me=null, prof=null, boss=false, tab='compare', store=STORES[0], week=null, seq=0, pending=false, busy=false;
let B={reviews:[],today:'',last_week:''}, M=[], T=[], C=[], A=[], MAPS=[], P={}, X={}, mine=[];   // X[review id] = {values,checked,notes,files}
let open=new Set(['financial']), form=null, imp=null, sums={}, trend='sales', doing=null, addC={}, un={};   // un = typed but not saved yet, so a refresh never loses it
const MK=()=>Object.fromEntries(M.map(m=>[m.key,m]));

const call=(p,ms=25000)=>{let t;return Promise.race([Promise.resolve(p),new Promise(r=>t=setTimeout(()=>r({error:{message:'timeout'}}),ms))]).catch(e=>({error:e||{}})).finally(()=>clearTimeout(t))};
const why=e=>e?.code==='P0001'?e.message==='not allowed'?'You don’t have access to do that.':e.message:e?.code==='42501'?'This review is finished or you don’t have access.':'Didn’t save. Check your connection and try again.';

sb.auth.onAuthStateChange((ev,s)=>{const id=s?.user?.id||null;if(ev==='TOKEN_REFRESHED'||(id&&me&&id===me.id))return;me=s?.user||null;prof=null;B={reviews:[]};A=[];X={};mine=[];form=imp=null;sums={};un={};$('#app').innerHTML='';setTimeout(enter,0)});
async function enter(){
  if(!me)return gate('Weekly Operations Review','Sign in with your team site login.',{form:true});
  const who=me.id,{data,error}=await call(sb.from('profiles').select('*').eq('id',who).maybeSingle());
  if(!me||me.id!==who)return;
  if(error)return gate('Can’t load your account','Check your connection and reload.');
  if(!data||data.status!=='active')return gate('No access','Your account isn’t active on the team site.',{link:true});
  if(data.role==='gm'){const f=await call(sb.rpc('acct_flags'));if(f.data?.one_store){const keep=STORES.filter(x=>(f.data.stores||[]).includes(x));STORES.splice(0,STORES.length,...keep);store=STORES[0]}}   // GMs limited to their own stores
  const ok=['owner','gm'].includes(data.role)?await call(sb.rpc('ops_ok')):{data:false};
  if(!me||me.id!==who)return;
  if(ok.error)return gate(/42883|PGRST202/.test(ok.error.code||'')?'One setup step left':'Can’t load the review',/42883|PGRST202/.test(ok.error.code||'')?'Run review.sql in the Supabase SQL Editor, then reload this page.':'Check your connection and reload.',{link:true});
  prof=data;boss=!!ok.data;
  if(!boss){const r=await call(sb.rpc('ops_my_actions'));
    if(r.error)return gate('Can’t load your actions','Check your connection and reload.',{link:true});
    mine=r.data||[];$('#hT').textContent='Corrective actions';show();return paint()}
  gate('Loading your reviews…');await load(true);
}
const show=()=>{$('#gate').hidden=true;$('#app').hidden=$('#hdr').hidden=false};
async function load(first){
  const n=++seq,[b,m,t,c,a,mp,...pp]=await Promise.all([call(sb.rpc('ops_board')),call(sb.from('ops_metrics').select('*').order('sort')),call(sb.from('ops_targets').select('*')),
    call(sb.from('ops_checks').select('*').eq('active',true).order('sort').order('created_at')),call(sb.from('ops_actions').select('*').neq('status','canceled').order('due_date').limit(1000)),call(sb.from('ops_import_maps').select('*')),
    ...STORES.map(s=>call(sb.rpc('ops_people',{p_store:s})))]);
  if(n!==seq||!prof)return;
  const bad=[b,m,t,c,a,mp,...pp].find(r=>r.error);
  if(bad){if(first)gate('Can’t load the review','Check your connection and reload.',{link:true});else toast('Couldn’t refresh. Check your connection.',true);return}
  B=b.data;M=m.data;T=t.data;C=c.data;A=a.data;MAPS=mp.data;STORES.forEach((s,i)=>P[s]=pp[i].data||[]);
  if(!week)week=B.reviews[0]?.week||null;
  if(week)await detail();
  if(!prof)return; if(first)show(); paint();
}
async function detail(){
  const ids=B.reviews.filter(r=>r.week===week).map(r=>r.id);if(!ids.length)return;
  const r=await Promise.all([['ops_values'],['ops_checked'],['ops_notes'],['ops_files']].map(([t])=>call(sb.from(t).select('*').in('review_id',ids))));
  if(r.some(x=>x.error)){toast('Couldn’t load part of this week. Refresh to try again.',true);return}
  ids.forEach(id=>X[id]=Object.fromEntries(['values','checked','notes','files'].map((k,i)=>[k,r[i].data.filter(x=>x.review_id===id&&!x.removed)])));
}
async function board(){const n=++seq,b=await call(sb.rpc('ops_board'));if(n===seq&&!b.error&&prof){B=b.data;paint()}}

// ---------- lookups ----------
const rev=(s,w=week)=>B.reviews.find(r=>r.store===s&&r.week===w);
const val=(r,k)=>{const x=r?.results?.[k];return x&&x.v!==undefined&&x.v!==null?+x.v:null};
const tgt=(k,s)=>T.find(t=>t.metric===k&&t.store===s&&t.target!==null);
function status(m,s,v){const t=tgt(m.key,s);if(!t||v===null||m.better==='none')return '';const g=+t.target,w=Math.abs(g)*t.warn_pct/100;
  return m.better==='down'?(v<=g?'ok':v<=g+w?'warn':'bad'):(v>=g?'ok':v>=g-w?'warn':'bad')}
const MARK={ok:['✓','on target'],warn:['!','close to target'],bad:['✕','off target']};
const chip=(m,s,v)=>{const c=status(m,s,v),t=fmt(v,m.unit);return c?`<span class="st ${c}"><i aria-hidden="true" style="font-style:normal">${MARK[c][0]}</i>${t}<span style="position:absolute;clip-path:inset(50%)"> ${MARK[c][1]}</span></span>`:`<b>${t}</b>`};
const weeks=()=>[...new Set(B.reviews.map(r=>r.week))].sort();
const over=a=>a.status==='open'&&a.due_date<B.today;

// ---------- paint ----------
// While someone is typing, only the parts marked data-live change, so the keyboard and their words stay put.
function paint(force){
  if(!prof)return;
  $('#sub').textContent=boss?'Weeks run Wednesday to Tuesday':prof.full_name||'';
  const late=A.filter(over).length, ws=weeks(), i=ws.indexOf(week);
  $('#wk').innerHTML=boss&&week&&tab!=='targets'&&tab!=='actions'&&tab!=='history'?`<button type="button" class="btn" data-wk="${ws[i-1]||''}" aria-label="Earlier week" ${i>0?'':'disabled'}>‹</button><b>${span(week)}</b><button type="button" class="btn" data-wk="${ws[i+1]||''}" aria-label="Later week" ${i<ws.length-1?'':'disabled'}>›</button>`:'';
  $('#tabs').innerHTML=boss?[['compare','Compare'],['review','Review'],['actions','Actions'],['history','History'],['targets','Targets']].map(([k,l])=>`<button type="button" data-tab="${k}"${tab===k?' aria-current="page"':''}>${l}${k==='actions'&&late?`<span class="badge">${late}</span>`:''}</button>`).join(''):'';
  const h=!boss?vMine():!B.reviews.length&&tab!=='targets'?vNone():({compare:vCompare,review:vReview,actions:vActions,history:vHistory,targets:vTargets})[tab]();
  const f=document.activeElement, typing=!force&&f&&f.closest('#app')&&/INPUT|TEXTAREA|SELECT/.test(f.tagName)&&f.type!=='checkbox';
  if(typing){pending=true;const d=document.createElement('div');d.innerHTML=h;d.querySelectorAll('[data-live]').forEach(n=>{const o=[...$('#app').querySelectorAll('[data-live]')].find(x=>x.dataset.live===n.dataset.live);if(o){o.innerHTML=n.innerHTML;o.className=n.className}})}
  else{pending=false;const id=f?.id;$('#app').innerHTML=h;if(id&&!document.body.contains(f))document.getElementById(id)?.focus({preventScroll:true})}
}
$('#app').addEventListener('focusout',()=>setTimeout(()=>{if(pending&&!busy)paint()},150));

const vNone=()=>`<section class="panel"><div class="ph"><h2>Your first review</h2></div><p class="empty">A review for both stores is created every Wednesday for the week that just ended. You can start last week’s now.</p><div class="pad"><button type="button" class="btn go" data-start="${B.last_week}">Start ${span(B.last_week)}</button></div></section>`;

function spark(k,s){const p=weeks().filter(w=>w<=week).slice(-8).map(w=>val(rev(s,w),k));const n=p.filter(x=>x!==null);if(n.length<2)return '';
  const lo=Math.min(...n),hi=Math.max(...n),x=i=>4+i*(56/(p.length-1)),y=v=>hi===lo?9:15-(v-lo)/(hi-lo)*12;let d='',on=false;
  p.forEach((v,i)=>{if(v===null){on=false;return}d+=(on?'L':'M')+x(i).toFixed(1)+' '+y(v).toFixed(1);on=true});const li=p.length-1;
  return `<svg class="spark" width="66" height="18" viewBox="0 0 66 18" aria-hidden="true"><path d="${d}" fill="none" stroke="${COL[s]}" stroke-width="1.8"/>${p[li]!==null?`<circle cx="${x(li)}" cy="${y(p[li]).toFixed(1)}" r="2.6" fill="${COL[s]}"/>`:''}</svg>`}
function vCompare(){
  const R=STORES.map(s=>rev(s)), mk=MK();
  const cards=`<div class="two">${STORES.map((s,i)=>{const r=R[i];return `<section class="panel store" style="--c:${TOP[s]}"><h2>${s}</h2>${r?`<p class="big">${fmt(val(r,'sales'),'money')}</p><span class="mute">net sales${val(r,'growth')!==null?` · <span class="${val(r,'growth')<0?'bad':'ok'}">${val(r,'growth')>0?'+':''}${fmt(val(r,'growth'),'pct')}</span>`:''}</span><div class="bar"><i style="width:${r.progress.all||0}%"></i></div>
    <p>${r.status==='complete'?`<b class="ok">Finished</b> <span class="mute">by ${esc(r.completed_name)}</span>`:`${r.progress.all||0}% complete`}</p><button type="button" class="btn noprint" style="margin-top:8px" data-openrev="${s}">${r.status==='complete'?'View':'Continue'}</button>`:'<p class="mute">No review this week.</p>'}</section>`}).join('')}</div>`;
  const rows=SECS.map(([k,l])=>`<tr class="sec"><td colspan="3">${l}</td></tr>`+M.filter(m=>m.section===k).map(m=>`<tr><td>${esc(m.label)}${STORES.some(s=>tgt(m.key,s))?`<small>Target ${[...new Set(STORES.map(s=>tgt(m.key,s)?fmt(tgt(m.key,s).target,m.unit):'none'))].join(' / ')}</small>`:''}</td>${STORES.map((s,i)=>`<td>${R[i]?.results?.[m.key]?.na?'<span class="mute">N/A</span>':chip(m,s,val(R[i],m.key))}${spark(m.key,s)}</td>`).join('')}</tr>`).join('')).join('');
  const fin=R.filter(r=>r?.status==='complete'&&r.summary);
  return cards+(T.some(t=>t.target!==null)?'':`<div class="note noprint">Set your targets to turn on the green, yellow and red alerts. <button type="button" class="link" data-tab="targets">Set targets</button></div>`)
    +(fin.length?`<section class="panel"><div class="ph"><h2>Executive summary</h2><span class="n">${span(week)}</span><span class="r noprint"><button type="button" class="btn" data-print>Print or save PDF</button></span></div>${R.length&&R.every(r=>val(r,'sales')!==null)?`<p class="pad">Combined net sales: <b>${fmt(R.reduce((a,r)=>a+val(r,'sales'),0),'money')}</b></p>`:''}<div class="pad" style="display:grid;gap:20px">${fin.map(r=>`<div class="sum">${tag(r.store)}${SUMS.map(([k,l])=>`<h3>${l}</h3><p>${esc(r.summary[k]||'None')}</p>`).join('')}</div>`).join('')}${fin.length<2?'<p class="mute">The other store’s summary shows here once its review is finished.</p>':''}</div></section>`:'')
    +`<section class="panel"><div class="ph"><h2>Side by side</h2><span class="n">small lines show the last 8 weeks</span></div><div class="tw"><table><thead><tr><th></th>${STORES.map(s=>`<th>${tag(s)}</th>`).join('')}</tr></thead><tbody>${rows}</tbody></table></div></section>`
    +`<section class="panel"><div class="ph"><h2>Weekly trend</h2><span class="r"><select id="trend" aria-label="Number to chart">${M.map(m=>`<option value="${m.key}"${m.key===trend?' selected':''}>${esc(m.label)}</option>`).join('')}</select></span></div><div class="pad">${chart(mk[trend])}</div></section>`;
}
function chart(m){
  const ws=weeks().filter(w=>w<=week).slice(-13), S=STORES.map(s=>ws.map(w=>val(rev(s,w),m.key))), all=S.flat().filter(v=>v!==null);
  if(ws.length<2||all.length<2)return '<p class="mute">The trend shows up once two weeks have this number.</p>';
  const tg=[...new Set(STORES.map(s=>tgt(m.key,s)?.target).filter(v=>v!==undefined&&v!==null).map(Number))], W=640,H=230,L=64,Rr=16,Tt=14,Bb=30;
  let lo=Math.min(...all,...tg),hi=Math.max(...all,...tg);const pad=(hi-lo||Math.abs(hi)||1)*.12;hi+=pad;lo=lo>=0?Math.max(0,lo-pad):lo-pad;
  const x=i=>L+i*(W-L-Rr)/(ws.length-1),y=v=>Tt+(hi-v)/(hi-lo)*(H-Tt-Bb), step=Math.ceil(ws.length/6);
  const grid=[0,1,2,3].map(i=>{const v=lo+(hi-lo)*i/3;return `<line x1="${L}" x2="${W-Rr}" y1="${y(v)}" y2="${y(v)}" stroke="#eef0f3"/><text x="${L-8}" y="${y(v)+4}" text-anchor="end">${fmt(m.unit==='count'||m.unit==='money'?Math.round(v):v,m.unit)}</text>`}).join('');
  const lines=S.map((p,k)=>{let d='',on=false;p.forEach((v,i)=>{if(v===null){on=false;return}d+=(on?'L':'M')+x(i)+' '+y(v);on=true});return `<path d="${d}" fill="none" stroke="${COL[STORES[k]]}" stroke-width="2.4"/>`+p.map((v,i)=>v===null?'':`<circle cx="${x(i)}" cy="${y(v)}" r="4" fill="${COL[STORES[k]]}"><title>${STORES[k]}, ${span(ws[i])}: ${fmt(v,m.unit)}</title></circle>`).join('')}).join('');
  return `<p style="display:flex;gap:14px;flex-wrap:wrap;margin-bottom:6px">${STORES.map(s=>`<span><i style="display:inline-block;width:14px;height:3px;background:${COL[s]};vertical-align:middle;margin-right:5px"></i>${s}</span>`).join('')}${tg.length?'<span class="mute">- - target</span>':''}</p><svg viewBox="0 0 ${W} ${H}" width="100%" role="img" aria-label="${esc(m.label)} by week" font-size="12" fill="#5f6670">${grid}${tg.map(v=>`<line x1="${L}" x2="${W-Rr}" y1="${y(v)}" y2="${y(v)}" stroke="#5f6670" stroke-dasharray="5 4"/>`).join('')}${lines}${ws.map((w,i)=>(ws.length-1-i)%step?'':`<text x="${x(i)}" y="${H-8}" text-anchor="${i===ws.length-1?'end':i?'middle':'start'}">${day(w)}</text>`).join('')}</svg>`;
}

function vReview(){
  const r=rev(store), pills=`<div class="pills" role="group" aria-label="Store" style="margin:0">${STORES.map(s=>`<button type="button" data-store="${s}" aria-pressed="${s===store}">${s}</button>`).join('')}</div>`;
  if(!r)return `<div class="btns">${pills}</div><p>No review for ${store} this week.</p>`;
  const lock=r.status==='complete', x=X[r.id]||{values:[],checked:[],notes:[],files:[]};
  return `<div class="btns" style="align-items:center">${pills}${lock?'':`<button type="button" class="btn" data-imp>Import a CSV</button>`}</div>
    <section class="panel" style="padding:12px 16px" data-live="top"><b>${lock?`Finished by ${esc(r.completed_name)}`:`${r.progress.all||0}% complete`}</b>${lock?'':` <span class="mute">· ${pl(r.progress.left||0,'item')} left</span>`}<div class="bar" style="margin-bottom:2px"><i style="width:${r.progress.all||0}%"></i></div></section>
    ${lock?`<div class="note">This review is locked. <button type="button" class="link" data-reopen="${r.id}">Reopen it</button> to make changes.</div>`:''}
    ${imp?vImport(r):''}
    ${SECS.map(([k,l])=>section(r,x,k,l,lock)).join('')}${finish(r,lock)}`;
}
function section(r,x,k,l,lock){
  const p=r.progress[k]||0, ms=M.filter(m=>m.section===k), cs=C.filter(c=>c.section===k), as=A.filter(a=>a.review_id===r.id&&a.section===k), note=un[r.id+'n'+k]??(x.notes.find(n=>n.section===k)?.body||'');
  return `<details class="panel sect" data-sec="${k}"${open.has(k)?' open':''}><summary>${l}<span class="${p===100?'ok':'mute'}" data-live="p-${k}">${p===100?'✓ ':''}${p}%</span></summary><div class="sb">
    <div><h3>Numbers</h3><div class="mt">${ms.map(m=>metric(r,x,m,lock)).join('')}</div></div>
    ${cs.length?`<div><h3>Checklist</h3><div class="mt">${cs.map(c=>`<label class="chk"><input type="checkbox" id="c-${c.id}" data-check="${c.id}" ${x.checked.find(d=>d.check_id===c.id)?.done?'checked':''} ${lock?'disabled':''}><span>${esc(c.label)}</span></label>`).join('')}</div></div>`:''}
    <div><h3><label for="n-${k}">Notes</label></h3>${lock?`<p style="white-space:pre-line">${esc(note||'None')}</p>`:`<textarea id="n-${k}" data-note="${k}" maxlength="4000" placeholder="What happened, and why">${esc(note)}</textarea>`}</div>
    <div><h3>Attachments</h3><div class="files">${x.files.filter(f=>f.section===k).map(f=>`<span class="file"><button type="button" data-file="${esc(f.path)}">${esc(f.name)}</button>${lock?'':`<button type="button" data-unfile="${f.id}" aria-label="Remove ${esc(f.name)}">✕</button>`}</span>`).join('')}${lock?'':`<label class="btn up">Add a file<input type="file" data-up="${k}" accept="image/*,.pdf,.csv,.xls,.xlsx,.docx,.txt" aria-label="Add a file to ${l}"></label>`}</div></div>
    <div><h3>Corrective actions</h3>${as.map(a=>action(a)).join('')}${form?.sec===k?actForm(r):`<button type="button" class="btn" data-newact="${k}">Assign an action</button>`}</div></div></details>`;
}
function metric(r,x,m,lock){
  const c=r.results[m.key], v=val(r,m.key), t=tgt(m.key,store), info=[un[r.id+m.key]!==undefined?'Not saved':'',c&&!c.na?c.s:m.kind==='auto'?'Not in the app yet':m.kind==='calc'?'Worked out for you':'',t?'target '+fmt(t.target,m.unit):''].filter(Boolean).join(' · ');
  const lab=`<div>${m.kind==='entry'&&!lock?`<label for="m-${m.key}">${esc(m.label)}</label>`:esc(m.label)}<small data-live="s-${m.key}">${esc(info)}${status(m,store,v)?` · <b class="${status(m,store,v)}">${MARK[status(m,store,v)][1]}</b>`:''}</small></div>`;
  if(m.kind!=='entry'||lock)return `<div class="m">${lab}<div class="v" data-live="v-${m.key}">${c?.na?'N/A':fmt(v,m.unit)}</div></div>`;
  const mineV=x.values.find(z=>z.metric===m.key);
  return `<div class="m">${lab}<input type="text" inputmode="${m.unit==='secs'?'text':'decimal'}" autocomplete="off" id="m-${m.key}" data-m="${m.key}" placeholder="${m.unit==='money'?'$':m.unit==='pct'?'%':m.unit==='secs'?'m:ss':m.unit==='rating'?'0–5':m.unit==='hours'?'hours':'0'}" value="${esc(un[r.id+m.key]??raw(v,m.unit))}"${un[r.id+m.key]!==undefined?' aria-invalid="true"':''}><button type="button" class="na" data-na="${m.key}" aria-pressed="${!!mineV?.na}" aria-label="${esc(m.label)} doesn’t apply">N/A</button></div>`;
}
function actForm(r){const f=form;return `<form class="fm f2" data-actform style="display:grid"><label class="full">What needs to happen<input type="text" id="aT" data-f="title" maxlength="160" value="${esc(f.title)}" required></label>
  <label>Assign to<select id="aW" data-f="who" required><option value="">Pick a manager</option>${(P[r.store]||[]).map(p=>`<option value="${p.id}"${p.id===f.who?' selected':''}>${esc(p.name)}</option>`).join('')}</select></label>
  <label>Deadline<input type="date" id="aD" data-f="due" min="${B.today}" value="${f.due}" required></label><label class="full">Details (optional)<textarea id="aX" data-f="details" maxlength="1000">${esc(f.details)}</textarea></label>
  <p class="full mute">The manager sees this action and its details, but not the review or its numbers.</p><div class="btns full"><button class="btn go">Assign</button><button type="button" class="btn" data-cancelact>Cancel</button></div></form>`}
function action(a,full){const o=over(a);return `<div class="act"><div>${full?tag(a.store)+' ':''}<b>${esc(a.title)}</b>${a.details?`<div>${esc(a.details)}</div>`:''}<small>${a.assignee_name?esc(a.assignee_name)+' · ':''}${a.status==='done'?`<span class="ok">Done${a.done_name?' by '+esc(a.done_name):''}</span>`:`<span class="${o?'bad':''}">${o?'Overdue, was due ':'Due '}${day(a.due_date,{weekday:'short',month:'short',day:'numeric'})}</span>`}</small>${a.done_note?`<small>“${esc(a.done_note)}”</small>`:''}
  ${doing===a.id?`<form class="fm" data-doneform="${a.id}" style="margin-top:8px"><label>What was done (optional)<textarea id="dN" maxlength="1000"></textarea></label><div class="btns"><button class="btn go">Mark done</button><button type="button" class="btn" data-canceldone>Cancel</button></div></form>`:''}</div>
  ${doing===a.id?'':`<div class="btns">${a.status==='open'?`<button type="button" class="btn" data-done="${a.id}">Done</button>${boss?`<button type="button" class="btn" data-cancel="${a.id}">Remove</button>`:''}`:boss?`<button type="button" class="btn" data-react="${a.id}">Reopen</button>`:''}</div>`}</div>`}

// ---------- executive summary ----------
function draft(r){
  const s=r.store, mk=MK(), pr=rev(s,addDays(r.week,-7)), g=k=>val(r,k), f=k=>fmt(g(k),mk[k].unit), L=[], x=X[r.id]||{notes:[]};
  const t=k=>tgt(k,s)?` (target ${fmt(tgt(k,s).target,mk[k].unit)})`:'';
  if(g('sales')!==null)L.push(`Net sales were ${f('sales')}${g('growth')!==null?`, ${g('growth')===0?'the same as':g('growth')>0?`up ${f('growth')} from`:`down ${fmt(-g('growth'),'pct')} from`} last week`:''}${t('sales')}.`);
  if(g('labor')!==null)L.push(`Labor was ${f('labor')}${g('labor_pct')!==null?`, or ${f('labor_pct')} of sales${t('labor_pct')}`:''}${g('overtime')!==null?`, with ${+g('overtime').toFixed(2)} overtime hours`:''}.`);
  if(g('food_pct')!==null)L.push(`Food cost was ${f('food_pct')}${t('food_pct')}.`);
  const lost=['inv_loss','cash_short','refunds','voids','discounts'].filter(k=>g(k)).map(k=>`${mk[k].label.toLowerCase()} ${f(k)}`);if(lost.length)L.push(`Losses and adjustments: ${lost.join(', ')}.`);
  if(g('deposits')!==null)L.push(`Deposits were ${f('deposits')}.`);
  const rated=M.map(m=>({m,v:g(m.key),c:status(m,s,g(m.key))})).filter(z=>z.v!==null), as=A.filter(a=>a.store===s&&a.status==='open'), line=z=>`${z.m.label}: ${fmt(z.v,z.m.unit)} (target ${fmt(tgt(z.m.key,s).target,z.m.unit)})`;
  const con=[...rated.filter(z=>z.c==='bad').map(z=>'• '+line(z)),...rated.filter(z=>z.c==='warn').map(z=>'• Watch '+line(z)),...as.filter(over).map(a=>`• Overdue: ${a.title} (${a.assignee_name})`),...x.notes.filter(n=>n.body.trim()).map(n=>`• ${SECN[n.section]} note: ${n.body.trim().replace(/\s+/g,' ')}`)];
  const better=rated.filter(z=>z.m.better!=='none'&&z.m.key!=='growth'&&z.c!=='bad').map(z=>({...z,p:val(pr,z.m.key)})).filter(z=>z.p!==null&&(z.m.better==='up'?z.v>z.p:z.v<z.p)&&Math.abs(z.v-z.p)>=Math.abs(z.p)*.03);
  const acc=[...rated.filter(z=>z.c==='ok').map(z=>'• '+line(z)),...better.filter(z=>z.c!=='ok').map(z=>`• ${z.m.label} improved from ${fmt(z.p,z.m.unit)} to ${fmt(z.v,z.m.unit)}`)].slice(0,8);
  const pri=[...rated.filter(z=>z.c==='bad').map(z=>`• Bring ${z.m.label.toLowerCase().replace('hme','HME').replace('cpk','CPK').replace('google','Google')} from ${fmt(z.v,z.m.unit)} to ${fmt(tgt(z.m.key,s).target,z.m.unit)}`),...as.map(a=>`• ${a.title} (${a.assignee_name}, due ${day(a.due_date)})`)].slice(0,8);
  return {financial:L.join(' ')||'No financial numbers were entered.',concerns:con.join('\n')||'None flagged.',accomplishments:acc.join('\n'),priorities:pri.join('\n')};
}
function finish(r,lock){
  if(lock)return `<section class="panel"><div class="ph"><h2>Executive summary</h2></div><div class="pad sum">${SUMS.map(([k,l])=>`<h3>${l}</h3><p>${esc(r.summary?.[k]||'None')}</p>`).join('')}</div></section>`;
  const s=sums[r.id], left=r.progress.left||0;
  return `<section class="panel"><div class="ph"><h2>Finish the review</h2></div><div class="pad" style="display:grid;gap:12px">${s?`<p class="mute">Edit anything below before you finish.</p>${SUMS.map(([k,l])=>`<label style="display:grid;gap:4px;font-weight:600">${l}<textarea id="u-${k}" data-sum="${k}" rows="4" style="font-weight:400">${esc(s[k])}</textarea></label>`).join('')}<div class="btns"><button type="button" class="btn go" data-finish="${r.id}">Finish and lock</button><button type="button" class="btn" data-draft="${r.id}">Write it again</button></div>`
    :`<p data-live="fin">${left?`${pl(left,'item')} left. Fill in every number, or tap N/A, and tick each checklist item.`:'Everything is filled in. Next, the app writes the executive summary for you to check.'}</p><div class="btns" data-live="finb"><button type="button" class="btn go" data-draft="${r.id}" ${left?'disabled':''}>Write the summary</button></div>`}</div></section>`;
}

function vActions(){const o=A.filter(a=>a.status==='open'),d=A.filter(a=>a.status==='done').sort((a,b)=>a.done_at<b.done_at?1:-1).slice(0,30);
  return `<section class="panel"><div class="ph"><h2>Open</h2><span class="n">${o.length||''}</span></div><div class="pad">${o.map(a=>action(a,true)).join('')||'<p class="mute">No open corrective actions. Assign one from any section of a review.</p>'}</div></section>${d.length?`<section class="panel"><div class="ph"><h2>Done</h2></div><div class="pad">${d.map(a=>action(a,true)).join('')}</div></section>`:''}`}
const vMine=()=>{const o=mine.filter(a=>a.status==='open'),d=mine.filter(a=>a.status==='done'),f=a=>action({...a,assignee_name:'',done_name:''},true);B.today=B.today||new Date().toLocaleDateString('en-CA',{timeZone:'America/Chicago'});
  return `<section class="panel"><div class="ph"><h2>Assigned to you</h2></div><div class="pad">${o.map(f).join('')||'<p class="mute">Nothing assigned to you right now.</p>'}</div></section>${d.length?`<section class="panel"><div class="ph"><h2>Done in the last 30 days</h2></div><div class="pad">${d.map(f).join('')}</div></section>`:''}`};
function vHistory(){return `<section class="panel"><div class="ph"><h2>Past reviews</h2></div><div class="tw"><table><thead><tr><th>Week</th>${STORES.map(s=>`<th>${tag(s)}</th>`).join('')}<th></th></tr></thead><tbody>${weeks().reverse().map(w=>`<tr><td><b>${span(w)}</b><small>${w.slice(0,4)}</small></td>${STORES.map(s=>{const r=rev(s,w);return `<td>${r?`${fmt(val(r,'sales'),'money')}<small>${r.status==='complete'?'<span class="ok">Finished</span>':(r.progress.all||0)+'% complete'}</small>`:'–'}</td>`}).join('')}<td><button type="button" class="btn" data-goto="${w}">Open</button></td></tr>`).join('')}</tbody></table></div></section>
  <section class="panel"><div class="ph"><h2>Add an earlier week</h2></div><form class="pad btns" data-startform><input type="date" id="sD" aria-label="Any day in that week" max="${addDays(B.last_week,6)}" required style="width:auto"><button class="btn">Add week</button></form><p class="empty">Pick any day in that week to fill in history for the trends.</p></section>`}
function vTargets(){return `<section class="panel"><div class="ph"><h2>Performance targets</h2></div><p class="empty">Leave a target blank to turn off its alert. “Yellow zone” is how far past the target still shows yellow before it turns red.</p><div class="tw"><table class="tg"><thead><tr><th></th>${STORES.map(s=>`<th>${tag(s)}</th>`).join('')}<th>Yellow zone</th></tr></thead><tbody>
  ${SECS.map(([k,l])=>`<tr class="sec"><td colspan="4">${l}</td></tr>`+M.filter(m=>m.section===k&&m.better!=='none').map(m=>`<tr><td>${esc(m.label)}<small>${m.better==='down'?'at or under':'at or over'}</small></td>${STORES.map(s=>`<td><input type="text" inputmode="decimal" id="t-${m.key}-${CLS[s]}" data-t="${m.key}|${s}" aria-label="${esc(m.label)} target, ${s}" value="${esc(raw(tgt(m.key,s)?.target,m.unit))}"></td>`).join('')}<td><input type="text" inputmode="decimal" id="w-${m.key}" data-w="${m.key}" aria-label="${esc(m.label)} yellow zone percent" value="${+(T.find(t=>t.metric===m.key)?.warn_pct??10)}%" style="max-width:76px"></td></tr>`).join('')).join('')}</tbody></table></div></section>
  <section class="panel"><div class="ph"><h2>Checklists</h2></div><div class="pad">${SECS.map(([k,l])=>`<h3 style="margin:14px 0 4px;font-size:13.5px">${l}</h3>${C.filter(c=>c.section===k).map(c=>`<div class="act" style="align-items:center;padding:6px 0"><div>${esc(c.label)}</div><button type="button" class="btn" data-delc="${c.id}">Remove</button></div>`).join('')}<form class="btns" data-addc="${k}" style="flex-wrap:nowrap"><input type="text" id="ac-${k}" maxlength="160" data-ac="${k}" value="${esc(addC[k]||'')}" placeholder="Add an item" aria-label="Add to ${l}"><button class="btn">Add</button></form>`).join('')}</div></section>`}

// ---------- CSV import ----------
const HINT={sales:/^(total )?net sales/i,labor:/^(total )?(labor cost|labor \$|total labor|wages|total pay|gross pay)/i,overtime:/^(total )?(ot|overtime)( hours| hrs)?$/i,deposits:/deposit/i,refunds:/^(total )?refunds?( amount| amt)?$/i,voids:/^(total )?(voids?( amount| amt)?|voided.*(amount|amt)|void \$)$/i,discounts:/^(total )?discounts?( amount| amt)?$/i,cash_short:/(over.?\/?.?short|shortage|cash variance)/i,hme:/(lane total|total time|avg.*(time|total)|average.*(time|total)|service time)/i,accuracy:/accuracy/i,complaints:/complaint/i,waste:/waste/i};
function csv(t){const out=[];let r=[],c='',q=false;t=t.replace(/^\uFEFF/,'');const d=(t.split('\n')[0].match(/\t/g)||[]).length>(t.split('\n')[0].match(/,/g)||[]).length?'\t':',';
  for(let i=0;i<t.length;i++){const ch=t[i];if(q){if(ch==='"'){if(t[i+1]==='"'){c+='"';i++}else q=false}else c+=ch}else if(ch==='"')q=true;else if(ch===d){r.push(c);c=''}else if(ch==='\n'||ch==='\r'){if(ch==='\r'&&t[i+1]==='\n')i++;r.push(c);out.push(r);r=[];c=''}else c+=ch}
  if(c||r.length){r.push(c);out.push(r)}return out.map(x=>x.map(y=>y.trim())).filter(x=>x.some(y=>y))}
function date(s){let m=/^(\d{4})-(\d{1,2})-(\d{1,2})/.exec(s);if(m)return `${m[1]}-${m[2].padStart(2,'0')}-${m[3].padStart(2,'0')}`;m=/^(\d{1,2})\/(\d{1,2})\/(\d{2,4})/.exec(s);if(m)return `${m[3].length===2?'20'+m[3]:m[3]}-${m[1].padStart(2,'0')}-${m[2].padStart(2,'0')}`;
  m=/^(\d{4})(\d\d)(\d\d)$/.exec(s);if(m)return `${m[1]}-${m[2]}-${m[3]}`;const d=/[a-z]{3}/i.test(s)&&/\d{4}/.test(s)?new Date(s+' UTC'):NaN;return isNaN(d)?null:d.toISOString().slice(0,10)}
const numeric=v=>{const s=v.trim();return s!==''&&!Number.isNaN(parse(s,'secs')??NaN)};
// Turns a file into a list of {name, cells, weights}: one per number column, or one per row for "Net sales, $1,234" style files.
function readFile(rows,src){
  const wide=Math.max(...rows.map(r=>r.filter(Boolean).length)), notes=[];let cols=[];
  const pairs=rows.filter(r=>r.filter(Boolean).length===2&&!numeric(r[0])&&numeric(r.filter(Boolean)[1])&&!date(r[0])&&!STORES.some(s=>r[0].toLowerCase().includes(s.toLowerCase())));
  if(wide<=3&&pairs.length>=Math.max(1,rows.length*.5))cols=pairs.map(r=>({name:r[0].slice(0,200),cells:[r.filter(Boolean)[1]]}));
  else{
    const hi=rows.findIndex(r=>r.filter(Boolean).length>=wide*.8), head=rows[hi];let body=rows.slice(hi+1).filter(r=>!r.slice(0,2).some(c=>/^(grand |sub)?totals?\b|^averages?\b|^summary\b/i.test(c)));
    if(body.length<rows.length-hi-1)notes.push('Total rows were left out so nothing counts twice.');
    const other=STORES.find(s=>s!==store), sc=head.findIndex((_,i)=>body.some(r=>STORES.some(s=>(r[i]||'').toLowerCase().includes(s.toLowerCase()))));
    if(sc>=0){body=body.filter(r=>(r[sc]||'').toLowerCase().includes(store.toLowerCase()));if(!body.length)return {error:`This file only has ${other} in it. Switch stores, or pick another file.`};notes.push(`Only ${store} rows were used.`)}
    else notes.push(`This file doesn’t name a store, so check that it’s ${store}.`);
    const dc=head.findIndex((h,i)=>/date|^day$/i.test(h)&&body.some(r=>date(r[i]||'')));
    if(dc>=0){const all=body.length;body=body.filter(r=>{const d=date(r[dc]||'');return d&&d>=week&&d<=addDays(week,6)});if(!body.length)return {error:`Nothing in this file is dated ${span(week)}. Export that week and try again.`};if(body.length<all)notes.push(`${pl(all-body.length,'row')} from outside this week ${all-body.length===1?'was':'were'} left out.`)}
    else notes.push(`It doesn’t have dates, so check that it covers ${span(week)}.`);
    const wc=head.findIndex(h=>/^(total )?(cars|car count|vehicles|orders|transactions)$/i.test(h));
    cols=head.map((h,i)=>({name:(h||`Column ${i+1}`).slice(0,200),i})).filter(c=>c.i!==sc&&c.i!==dc).map(c=>({name:c.name,cells:body.map(r=>r[c.i]||''),w:wc>=0&&wc!==c.i?body.map(r=>parse(r[wc]||'','count')):null})).filter(c=>c.cells.some(numeric)&&c.cells.filter(Boolean).filter(numeric).length>=c.cells.filter(Boolean).length*.8);
  }
  if(!cols.length)return {error:'No numbers were found in this file. Make sure it’s a CSV export.'};
  const used=new Set();cols.forEach(c=>{const m=MAPS.find(x=>x.source===src&&x.header===c.name);const k=m?.metric||Object.keys(HINT).find(k=>!used.has(k)&&HINT[k].test(c.name));c.metric=k&&!used.has(k)?k:'';if(c.metric)used.add(c.metric);c.how=m?.how||(c.metric&&['secs','pct','rating'].includes(MK()[c.metric].unit)?'avg':'sum')});
  return {cols:cols.sort((a,b)=>!!b.metric-!!a.metric),notes};
}
function total(c){const m=MK()[c.metric];if(!m)return null;let v=c.cells.map(x=>parse(x,m.unit));if(v.some(x=>Number.isNaN(x)))return NaN;const ok=v.map((x,i)=>[x,c.w?.[i]]).filter(([x])=>x!==null);if(!ok.length)return null;
  if(m.key==='cash_short'&&ok.some(([x])=>x<0))return Math.round(ok.reduce((a,[x])=>a+(x<0?-x:0),0)*100)/100;
  let r;if(c.how==='avg'){const w=ok.every(([,n])=>n>=0&&n!==null&&n!==undefined)&&ok.some(([,n])=>n>0);r=w?ok.reduce((a,[x,n])=>a+x*n,0)/ok.reduce((a,[,n])=>a+n,0):ok.reduce((a,[x])=>a+x,0)/ok.length}else r=ok.reduce((a,[x])=>a+x,0);
  if(m.unit==='money'&&m.better==='down')r=Math.abs(r);return Math.round(r*100)/100}
function vImport(r){const i=imp, n=i.cols?i.cols.filter(c=>c.metric).length:0;
  return `<section class="panel"><div class="ph"><h2>Import a CSV for ${store}</h2><span class="r"><button type="button" class="btn" data-impx>Close</button></span></div><div class="pad" style="display:grid;gap:12px"><div class="btns"><select id="iS" aria-label="Where the file is from" style="width:auto">${['Toast','HME','Homebase','Other'].map(s=>`<option${s===i.src?' selected':''}>${s}</option>`).join('')}</select><label class="btn up">Choose a file<input type="file" id="iF" accept=".csv,.txt,text/csv" aria-label="Choose a CSV file"></label></div>
  ${i.error?`<p class="bad" role="alert">${esc(i.error)}</p>`:''}${i.cols?`<p><b>${esc(i.name)}</b></p>${i.notes.map(t=>`<p class="mute">${esc(t)}</p>`).join('')}<div class="tw"><table><thead><tr><th>In the file</th><th>Save as</th><th></th><th>Result</th></tr></thead><tbody>${i.cols.map((c,k)=>{const v=total(c);return `<tr><td>${esc(c.name)}<small>${esc(c.cells.filter(Boolean).slice(0,2).join(', '))}</small></td><td><select id="ic-${k}" data-ic="${k}" aria-label="Save ${esc(c.name)} as" style="min-width:140px"><option value="">Don’t import</option>${M.filter(m=>m.kind==='entry').map(m=>`<option value="${m.key}"${m.key===c.metric?' selected':''}>${esc(m.label)}</option>`).join('')}</select></td><td>${c.metric&&c.cells.length>1?`<select id="ih-${k}" data-ih="${k}" aria-label="How to add up ${esc(c.name)}" style="width:96px"><option value="sum"${c.how==='sum'?' selected':''}>Total</option><option value="avg"${c.how==='avg'?' selected':''}>Average</option></select>`:''}</td><td><b>${c.metric?Number.isNaN(v)?'<span class="bad">Can’t read</span>':fmt(v,MK()[c.metric].unit):''}</b></td></tr>`}).join('')}</tbody></table></div><div class="btns"><button type="button" class="btn go" data-impgo ${n?'':'disabled'}>Import ${pl(n,'number')}</button></div>`:'<p class="mute">You’ll see what’s in the file and choose what to save before anything changes.</p>'}</div></section>`}
async function doImport(r){
  const cs=imp.cols.filter(c=>c.metric), seen=new Set();for(const c of cs){const m=MK()[c.metric],v=total(c),b=v===null?'has no numbers':good(v,m);if(b){toast(`${m.label}: ${b}`,true);return}if(seen.has(c.metric)){toast(`${m.label} is picked twice. Choose one.`,true);return}seen.add(c.metric)}
  if(!await save(sb.from('ops_values').upsert(cs.map(c=>({review_id:r.id,metric:c.metric,value:total(c),na:false,source:imp.src==='Other'?'CSV import':imp.src+' CSV'})),{onConflict:'review_id,metric'})))return;
  await call(sb.from('ops_import_maps').upsert(cs.map(c=>({source:imp.src,header:c.name,metric:c.metric,how:c.how})),{onConflict:'source,header'}));
  const n=cs.length;cs.forEach(c=>delete un[r.id+c.metric]);imp=null;await load();paint(true);toast(`Imported ${pl(n,'number')}`);
}

// ---------- saving ----------
async function save(q){busy=true;const r=await call(q);busy=false;if(r.error){toast(why(r.error),true);return false}return true}
const cur=()=>rev(store);
const put=(k,row,key)=>{const l=X[cur().id][k],i=l.findIndex(z=>z[key]===row[key]);i<0?l.push(row):l[i]={...l[i],...row}};
document.addEventListener('change',async e=>{
  const el=e.target,d=el.dataset;if(!boss)return;
  if(d.m){const m=MK()[d.m],r=cur(),k=r.id+d.m,v=parse(el.value,m.unit),b=good(v,m);un[k]=el.value;if(b){toast(`${m.label}: ${b}`,true);el.setAttribute('aria-invalid','true');return}el.removeAttribute('aria-invalid');
    if(v===val(r,d.m)){delete un[k];return}const row={review_id:r.id,metric:d.m,value:v,na:false,source:'Typed in'};if(await save(sb.from('ops_values').upsert(row,{onConflict:'review_id,metric'}))){put('values',row,'metric');delete un[k];delete sums[r.id];board()}}
  else if(d.check){const r=cur(),row={review_id:r.id,check_id:d.check,done:el.checked};if(await save(sb.from('ops_checked').upsert(row,{onConflict:'review_id,check_id'}))){put('checked',row,'check_id');board()}else el.checked=!el.checked}
  else if(d.note){const r=cur(),row={review_id:r.id,section:d.note,body:el.value},k=r.id+'n'+d.note;un[k]=el.value;if(await save(sb.from('ops_notes').upsert(row,{onConflict:'review_id,section'}))){put('notes',row,'section');delete un[k];toast('Note saved')}}
  else if(d.up){const f=el.files[0],r=cur();if(!f)return;if(f.size>10485760){toast('That file is over 10 MB.',true);el.value='';return}toast('Uploading…');const id=uuid(),ext=(f.name.match(/\.([a-z0-9]{1,5})$/i)||[,'bin'])[1].toLowerCase(),path=`${r.id}/${id}.${ext}`,ty={csv:'text/csv',txt:'text/plain',pdf:'application/pdf',xls:'application/vnd.ms-excel',xlsx:'application/vnd.openxmlformats-officedocument.spreadsheetml.sheet',docx:'application/vnd.openxmlformats-officedocument.wordprocessingml.document'}[ext]||f.type;
    const u=await call(sb.storage.from('ops-review-files').upload(path,f,{contentType:ty,upsert:false}),60000);if(u.error){toast(/mime|type/i.test(u.error.message||'')?'That file type isn’t supported.':'Didn’t upload. Try again.',true);el.value='';return}
    const row={id,review_id:r.id,section:d.up,path,name:f.name.slice(0,200)};if(await save(sb.from('ops_files').insert(row))){put('files',row,'id');el.blur();toast('File added');paint(true)}}
  else if(d.t){const [k,s]=d.t.split('|'),m=MK()[k],v=parse(el.value,m.unit),b=k==='growth'&&v<0?null:good(v,m);if(b){toast(b,true);return}const o=T.find(t=>t.metric===k),row={metric:k,store:s,target:v,warn_pct:o?.warn_pct??10};if(await save(sb.from('ops_targets').upsert(row,{onConflict:'metric,store'}))){T=[...T.filter(t=>!(t.metric===k&&t.store===s)),row];toast('Target saved')}}
  else if(d.w){const v=parse(el.value,'pct');if(v===null||Number.isNaN(v)||v<0||v>100){toast('Type a percent from 0 to 100.',true);return}const rows=STORES.map(s=>({metric:d.w,store:s,target:T.find(t=>t.metric===d.w&&t.store===s)?.target??null,warn_pct:v}));if(await save(sb.from('ops_targets').upsert(rows,{onConflict:'metric,store'}))){T=[...T.filter(t=>t.metric!==d.w),...rows];toast('Saved')}}
  else if(el.id==='trend'){trend=el.value;paint(true)}
  else if(el.id==='iS'){imp.src=el.value;if(imp.rows)Object.assign(imp,{cols:null,error:null},readFile(imp.rows,imp.src));paint(true)}
  else if(el.id==='iF'){const f=el.files[0];if(!f)return;const src=imp.src;if(/\.xlsx?$/i.test(f.name))imp={src,error:'That’s an Excel file. Export it as a CSV and try again.'};else{const rows=csv(await f.text());imp={src,name:f.name,rows,...(rows.length?readFile(rows,src):{error:'That file is empty.'})}}paint(true)}
  else if(d.ic){const c=imp.cols[d.ic];c.metric=el.value;if(c.metric)c.how=['secs','pct','rating'].includes(MK()[c.metric].unit)?'avg':'sum';paint(true)}
  else if(d.ih){imp.cols[d.ih].how=el.value;paint(true)}
});
document.addEventListener('input',e=>{const d=e.target.dataset;if(d.f&&form)form[d.f]=e.target.value;if(d.sum&&cur())sums[cur().id][d.sum]=e.target.value;if(d.ac)addC[d.ac]=e.target.value});
document.addEventListener('toggle',e=>{const k=e.target.dataset?.sec;if(k)e.target.open?open.add(k):open.delete(k)},true);
async function setAct(id,st,note=''){if(!await save(sb.rpc('ops_action_set',{p_id:id,p_status:st,p_note:note})))return;doing=null;
  if(boss)await load();else{const r=await call(sb.rpc('ops_my_actions'));if(!r.error)mine=r.data}paint(true);toast(st==='done'?'Marked done':st==='open'?'Reopened':'Removed')}
document.addEventListener('submit',async e=>{
  if(e.target.id==='gF'){e.preventDefault();const b=e.target.querySelector('button');b.disabled=true;$('#gErr').textContent='';const {error}=await call(sb.auth.signInWithPassword({email:$('#gE').value.trim(),password:$('#gW').value}));b.disabled=false;if(error)$('#gErr').textContent=/invalid/i.test(error.message||'')?'Wrong email or password.':'Couldn’t sign in. Check your connection and try again.';return}
  const d=e.target.dataset;e.preventDefault();const b=e.target.querySelector('button');if(b.disabled)return;b.disabled=true;
  if('actform' in d){const f=form,r=cur();if(f.title.trim()&&f.who&&await save(sb.rpc('ops_action_add',{p_id:f.id,p_review:r.id,p_section:f.sec,p_title:f.title,p_details:f.details,p_assignee:f.who,p_due:f.due}))){form=null;await load();paint(true);toast('Assigned')}}
  else if(d.doneform)await setAct(d.doneform,'done',$('#dN').value);
  else if('startform' in d){const w=weekOf($('#sD').value);await start(w)}
  else if(d.addc){const k=d.addc,l=(addC[k]||'').trim();if(l&&await save(sb.from('ops_checks').insert({id:uuid(),section:k,label:l,sort:Math.max(0,...C.filter(c=>c.section===k).map(c=>c.sort))+1}))){addC[k]='';await load();paint(true)}}
  if(b.isConnected)b.disabled=false;
});
async function start(w){if(await save(sb.rpc('ops_start',{p_week:w}))){week=w;tab='review';await load();paint(true)}}
const go=async(w,t)=>{week=w;if(t)tab=t;form=imp=null;doing=null;scrollTo(0,0);if(!B.reviews.filter(r=>r.week===w).every(r=>X[r.id]))await detail();paint(true)};
document.addEventListener('click',async e=>{
  const b=e.target.closest('button');if(!b||b.disabled)return;const d=b.dataset;
  if(d.done){doing=d.done;return paint(true)} if('canceldone' in d){doing=null;return paint(true)}
  if(!boss)return;
  if(d.tab){tab=d.tab;form=imp=null;doing=null;scrollTo(0,0);paint(true)}
  else if(d.wk)go(d.wk); else if(d.goto)go(d.goto,'compare');
  else if(d.store){store=d.store;form=imp=null;paint(true)}
  else if(d.openrev){store=d.openrev;go(week,'review')}
  else if(d.start){b.disabled=true;await start(d.start);if(b.isConnected)b.disabled=false}
  else if(d.na){const r=cur(),on=b.getAttribute('aria-pressed')!=='true',row={review_id:r.id,metric:d.na,value:null,na:on,source:'Typed in'};b.disabled=true;if(await save(sb.from('ops_values').upsert(row,{onConflict:'review_id,metric'}))){put('values',row,'metric');delete un[r.id+d.na];delete sums[r.id];await board()}if(b.isConnected)b.disabled=false}
  else if(d.newact){form={id:uuid(),sec:d.newact,title:'',who:'',due:addDays(B.today,7),details:''};paint(true);$('#aT')?.focus()} else if('cancelact' in d){form=null;paint(true)}
  else if(d.cancel){if(!d.sure){d.sure=1;b.textContent='Sure?';return}setAct(d.cancel,'canceled')} else if(d.react)setAct(d.react,'open');
  else if('imp' in d){imp={src:'Toast'};paint(true)} else if('impx' in d){imp=null;paint(true)} else if('impgo' in d){b.disabled=true;await doImport(cur());if(b.isConnected)b.disabled=false}
  else if(d.file){const w=window.open('','_blank'),r=await call(sb.storage.from('ops-review-files').createSignedUrl(d.file,300));if(r.error||!r.data){w?.close();toast('Couldn’t open that file.',true)}else if(w)w.location=r.data.signedUrl;else location.href=r.data.signedUrl}
  else if(d.unfile){if(!d.sure){d.sure=1;b.textContent='Sure?';return}if(await save(sb.from('ops_files').update({removed:true}).eq('id',d.unfile))){const x=X[cur().id];x.files=x.files.filter(f=>f.id!==d.unfile);paint(true)}}
  else if(d.draft){const r=B.reviews.find(z=>z.id===d.draft);if(Object.keys(un).some(k=>k.startsWith(r.id)))return toast('Something you typed hasn’t saved yet. Look for the red box or your notes and save it again.',true);sums[r.id]=draft(r);paint(true)}
  else if(d.finish){if(Object.keys(un).some(k=>k.startsWith(d.finish)))return toast('Something you typed hasn’t saved yet.',true);b.disabled=true;if(await save(sb.rpc('ops_finish',{p_review:d.finish,p_summary:sums[d.finish]}))){delete sums[d.finish];await load();tab='compare';scrollTo(0,0);paint(true);toast('Review finished')}if(b.isConnected)b.disabled=false}
  else if(d.reopen){if(await save(sb.rpc('ops_reopen',{p_review:d.reopen}))){await load();paint(true)}}
  else if(d.delc){if(!d.sure){d.sure=1;b.textContent='Sure?';return}if(await save(sb.from('ops_checks').update({active:false}).eq('id',d.delc))){await load();paint(true)}}
  else if('print' in d)window.print();
});
window.addEventListener('beforeunload',e=>{if(Object.keys(un).length)e.preventDefault()});
document.addEventListener('visibilitychange',()=>{if(boss&&prof&&!busy&&document.visibilityState==='visible'&&!form&&!imp)load()});
}
}
