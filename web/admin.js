'use strict';
const $=id=>document.getElementById(id);
let data,limit=100;
// 手机连接的统计只展示操作和结果，不含验证码、目录名或文件内容。
const phoneLabels={'phone.request':'申请连接手机','phone.allow':'手机授权','phone.connect':'连接手机','phone.disconnect':'断开手机','phone.revoke':'撤销连接','phone.status':'查看手机状态','phone.list':'浏览共享目录','phone.download':'准备共享文件'};
const labels={pending_approval:'待审批',uploading:'上传中',rejected:'已拒绝',complete:'已完成',approved:'已批准',register:'注册',message:'发送消息',delivery:'送达回执',conversation:'新建会话',transfer:'传输',upload:'上传',download:'下载','admin.login':'管理员登录',approval:'大文件审批','cmd.first_response':'CMD 首响应',ok:'成功',failed:'失败',error:'异常',private:'私聊',group:'群聊',text:'文字',image:'图片',file:'文件',cleanup:'清理',denied:'拒绝'};
Object.assign(labels,phoneLabels);
const bytes=n=>n>=1e9?(n/1e9).toFixed(2)+' GB':(n/1e6).toFixed(1)+' MB';
const time=t=>new Date(t*1000).toLocaleString('zh-CN',{hour12:false});
function login(){data=null;$('board').hidden=true;$('logout').hidden=true;$('login').hidden=false;$('jobs').replaceChildren();$('events').replaceChildren();$('stats').replaceChildren()}
async function api(route,body){
 const r=await fetch('/manage/api/'+route,{headers:{'Content-Type':'application/json','X-Hub-Admin':'1'},method:body?'POST':'GET',body:body?JSON.stringify(body):undefined});
 if(r.status===401)login();
 const obj=await r.json();if(!r.ok)throw Error(obj.detail||'请求未成功');return obj;
}
async function run(fn){$('status').textContent='';try{await fn()}catch(e){$('status').textContent=e.message||'暂时无法连接服务器'}}
async function load(){
 data=await api('overview');$('board').hidden=false;$('login').hidden=true;$('logout').hidden=false;$('time').textContent='更新于 '+new Date().toLocaleTimeString();render();
}
function el(tag,text){const v=document.createElement(tag);v.textContent=text;return v}
function table(id,cols,rows,empty){
 const root=$(id);root.replaceChildren();
 if(rows.length===0){root.append(el('p',empty));return}
 const t=document.createElement('table'),header=t.createTHead().insertRow(),body=t.createTBody();for(const col of cols)header.append(el('th',col));
 for(const row of rows){const tr=body.insertRow();for(const v of row){const td=tr.insertCell();if(v instanceof Node)td.append(v);else td.textContent=v}}
 root.append(t)
}
function review(job){
 if(job.status!=='pending_approval')return labels[job.status]||job.status;
 const span=el('span','');
 for(const allow of [true,false]){
  const b=el('button',allow?'批准本次':'拒绝');if(allow)b.className='yes';
  b.onclick=()=>run(async()=>{
   if(!confirm((allow?'批准':'拒绝')+' '+job.owner+' 发送的 '+bytes(job.size)+' 文件？\n仅适用于任务 '+job.id))return;
   b.disabled=true;
   try{await api('approvals/'+job.id,{approve:allow});await load()}finally{b.disabled=false}
  });span.append(b);
 }return span;
}
function render(){
 if(!data)return;
 const t=data.traffic;
 const archive=data.packages;
 if(archive && $('storage')){
  $('storage').textContent=archive.count+' / '+archive.max_count+' 个　'+bytes(archive.bytes)+' / '+bytes(archive.max_bytes);
  table('packages',['平台','版本','构建号','大小','发布时间','状态'],archive.entries.map(r=>[
   r.platform==='android'?'Android':'Windows', r.version, r.build, bytes(r.size), time(r.published),r.current?'当前版':'历史版'
  ]),'尚未发布安装包');
 }
 if(t)$('traffic').textContent='近 48 小时内最近 3,000 条消息 · '+(t.expected?'送达 '+t.received+'/'+t.expected+'　等待回执 '+t.pending+'　权限变化 '+t.lost_access+(t.pending?'　最长等待 '+Math.ceil(t.oldest/60)+' 分钟':''):'暂无应收消息');
 const stats=$('stats');stats.replaceChildren();
 for(const [name,value] of [['在线设备',data.online+' / '+data.devices],['待审批',data.transfers.filter(j=>j.status==='pending_approval').length],['可用空间',bytes(data.free)],['已预留',bytes(data.reserved)],['最近业务记录',data.logs.length?time(Math.max(...data.logs.map(l=>l.at))):'暂无记录']]){
  const v=el('div',name);v.append(el('strong',value));stats.append(v);
 }
 const items=data.transfers.filter(j=>!$('scope').value||j.status===$('scope').value);
 table('jobs',['任务 ID','发起设备','目标','文件大小','进度','申请时间','状态与操作'],items.map(j=>[j.id.slice(0,12),j.owner,j.target+' · '+j.room.slice(0,8),bytes(j.size),Math.round(100*j.offset/Math.max(1,j.size))+'%',time(j.created),review(j)]),'没有符合条件的文件任务');
 const q=$('q').value.trim().toLowerCase();
 const events=data.logs.filter(e=>Date.now()/1000-e.at<Number($('period').value)&&[e.event,e.result,e.ref,e.source,labels[e.event],labels[e.result]].join(' ').toLowerCase().includes(q)).sort((a,b)=>b.at-a.at);
 const count=events.reduce((n,e)=>n+e.count,0);
 const bad=events.filter(e=>e.level!=='INFO').reduce((n,e)=>n+e.count,0);
 $('summary').textContent=count?'业务事件 '+count+' 次　告警与异常 '+bad+' 次　相同事件按 5 分钟汇总，记录保留 48 小时。':'所选时间内没有匹配的记录。';
 table('events',['时间','来源','业务','结果','次数','平均耗时','最长耗时','关联 ID'],events.slice(0,limit).map(e=>[time(e.at),e.source,(labels[e.event]||e.event)+(e.detail?' · '+e.detail:''),labels[e.result]||e.result,e.count,e.total_ms?Math.round(e.total_ms/e.count)+' ms':'—',e.max_ms?e.max_ms+' ms':'—',e.ref||'—']),'暂无数据');
 $('more').hidden=events.length<=limit;
}
$('login').onsubmit=e=>{e.preventDefault();const f=e.target;const body=Object.fromEntries(new FormData(f));f.reset();run(async()=>{await api('login',body);await load()})};
$('logout').onclick=()=>run(async()=>{await api('logout',{});login()});
$('scope').onchange=$('period').onchange=$('q').oninput=()=>{limit=100;render()};
$('refresh').onclick=()=>run(load);$('more').onclick=()=>{limit+=100;render()};
setInterval(()=>{if(data&&!document.hidden)run(load)},30000);
run(async()=>{try{await load()}catch(e){login();if(e.message!=='请先登录')throw e}});
