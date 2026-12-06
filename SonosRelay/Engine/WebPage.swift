/// Page de contrôle servie par `WebControlServer`. Les textes venant des émetteurs (titres, journal) sont
/// toujours insérés avec `textContent`, jamais en HTML.
nonisolated enum WebPage {
    static let html = #"""
<!doctype html><html lang="fr"><head><meta charset="utf-8">
<meta name="viewport" content="width=device-width,initial-scale=1">
<title>SonosRelay</title>
<style>
:root{color-scheme:light dark;--bg:#f2f2f7;--card:#fff;--fg:#1c1c1e;--mute:#8e8e93;--acc:#0a84ff;--ok:#30d158;--ko:#ff453a}
@media(prefers-color-scheme:dark){:root{--bg:#000;--card:#1c1c1e;--fg:#f2f2f7}}
*{box-sizing:border-box}body{margin:0;background:var(--bg);color:var(--fg);font:15px -apple-system,system-ui,sans-serif}
main{max-width:720px;margin:0 auto;padding:16px;display:grid;gap:12px}
.card{background:var(--card);border-radius:14px;padding:14px 16px}
h1{font-size:20px;margin:0}h2{font-size:12px;text-transform:uppercase;letter-spacing:.05em;color:var(--mute);margin:0 0 8px}
h3{font-size:16px;margin:0}
.row{display:flex;gap:10px;align-items:center;flex-wrap:wrap;justify-content:space-between;padding:4px 0}
.dot{display:inline-block;width:9px;height:9px;border-radius:50%;background:var(--mute);margin-right:6px}
.dot.on{background:var(--ok)}.dot.stream{background:var(--acc)}.dot.err{background:var(--ko)}
button,select{font:inherit;padding:7px 14px;border-radius:9px;border:0;background:var(--acc);color:#fff}
button.sec,select{background:var(--bg);color:var(--fg)}button.red{background:var(--ko)}
.np{display:flex;gap:12px;align-items:center;margin-top:8px}.np img{width:72px;height:72px;border-radius:8px;object-fit:cover;background:var(--bg)}
.mute{color:var(--mute)}.big{font-weight:600}
.group{border-top:1px solid var(--bg);padding-top:10px;margin-top:10px}.group:first-child{border:0;margin:0;padding:0}
dl{display:grid;grid-template-columns:auto 1fr;gap:4px 14px;margin:0}dt{color:var(--mute)}dd{margin:0;text-align:right}
pre{margin:0;max-height:260px;overflow:auto;font:12px ui-monospace,monospace;white-space:pre-wrap;color:var(--mute)}
</style></head><body><main>
<div class="card"><div class="row"><h1>SonosRelay</h1><span><span id="dot" class="dot"></span><span id="status">…</span></span></div>
<div class="row"><span class="mute" id="count"></span><span>
<button id="toggle"></button> <button class="sec" id="scan">Rechercher</button></span></div></div>
<div class="card"><h2>Groupes Sonos</h2><div id="groups"></div></div>
<div class="card"><h2>Infos</h2><dl id="info"></dl></div>
<div class="card"><h2>Journal</h2><pre id="log"></pre></div>
</main><script>
const $=i=>document.getElementById(i);let S=null,busy=false;
const mmss=t=>Math.floor(t/60)+':'+String(Math.floor(t%60)).padStart(2,'0');
const el=(tag,cls,txt)=>{const e=document.createElement(tag);if(cls)e.className=cls;if(txt!=null)e.textContent=txt;return e};
async function cmd(c){await fetch('/api/command',{method:'POST',headers:{'Content-Type':'application/json'},body:JSON.stringify(c)});refresh()}
$('toggle').onclick=()=>cmd({action:S&&S.active?'stop':'start'});
$('scan').onclick=()=>cmd({action:'scan'});
function groupView(g){
const box=el('div','group');
const head=el('div','row');const left=el('span');
const d=el('span','dot '+(g.streaming?'stream':g.state=='running'?'on':g.state=='failed'?'err':''));
left.append(d,el('h3',null,g.name));left.firstChild.nextSibling.style.display='inline';
const sel=el('select');sel.id='p'+g.id;sel.add(new Option('AirPlay 1','1'));sel.add(new Option('AirPlay 2','2'));
sel.value=g.airplay2?'2':'1';sel.onchange=()=>cmd({action:'protocol',id:g.id,value:+sel.value});
head.append(left,sel);box.append(head);
box.append(el('div','mute',g.receiverName+' · port '+g.port+' · '+g.status+(g.sonosStatus?' · '+g.sonosStatus:'')));
if(g.volume!=null){const vr=el('div','row');const r=el('input');r.type='range';r.min=0;r.max=100;r.value=g.volume;r.style.flex='1';
const vl=el('span','mute',String(g.volume));r.oninput=()=>vl.textContent=r.value;
r.onchange=()=>cmd({action:'volume',id:g.id,value:+r.value});vr.style.gap='6px';
if(g.streaming&&g.canControl)[['⏮','previous'],[g.playing?'⏸':'▶','playpause'],['⏭','next']].forEach(([l,v])=>{const b=el('button',null,l);b.onclick=()=>cmd({action:'control',id:g.id,value:v});vr.append(b)});
vr.append(el('span','mute','Volume'),r,vl);box.append(vr)}
if(g.streaming){const np=el('div','np');
if(g.artwork){const i=el('img');i.src='/api/artwork?id='+encodeURIComponent(g.id)+'&v='+g.artwork;np.append(i)}
const t=el('div');t.append(el('div','big',g.title||'Lecture en cours'));
if(g.artist)t.append(el('div','mute',g.artist));if(g.album)t.append(el('div','mute',g.album));
if(g.elapsed!=null)t.append(el('div','mute',mmss(g.elapsed)+(g.duration?' / '+mmss(g.duration):'')));
np.append(t);box.append(np)}
return box}
function render(s){S=s;
const gs=s.groups;
$('dot').className='dot '+(gs.some(g=>g.streaming)?'stream':gs.some(g=>g.state=='failed')?'err':s.active?'on':'');
$('status').textContent=s.status;$('count').textContent=gs.length+' groupe(s)'+(s.scanning?' · recherche…':'');
$('toggle').textContent=s.active?'Arrêter':'Démarrer';$('toggle').className=s.active?'red':'';
// Ne pas reconstruire la liste pendant qu'un menu déroulant est ouvert.
// (ni pendant le glissement d'un curseur de volume).
if(!(document.activeElement&&(document.activeElement.tagName=='SELECT'||document.activeElement.type=='range')))
$('groups').replaceChildren(...(gs.length?gs.map(groupView):[el('div','mute','Aucun groupe Sonos')]));
const rows=[['Lectures depuis le lancement',gs.reduce((a,g)=>a+g.sessions,0)],['Actif depuis',mmss(s.uptime)],['Version',s.build]];
gs.filter(g=>g.streaming).forEach(g=>{rows.push([g.name+' — client',g.client]);
rows.push([g.name+' — durée',mmss(g.sessionSeconds||0)]);rows.push([g.name+' — audio remis à Sonos',mmss(g.delivered||0)])});
$('info').replaceChildren(...rows.flatMap(([k,v])=>[el('dt',null,k),el('dd',null,String(v))]));
$('log').textContent=s.log.map(l=>l.time+' '+l.text).join('\n')}
async function refresh(){if(busy)return;busy=true;try{render(await (await fetch('/api/status')).json())}catch(e){$('status').textContent='Hors ligne'}busy=false}
refresh();setInterval(refresh,1000);
</script></body></html>
"""#
}
