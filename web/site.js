const statusBox=document.querySelector('#availability');
fetch('/api/releases').then(r=>r.json()).then(data=>{
 const parts=[];
 for(const [key,platform] of [['windows','Windows'],['android','Android']]){
  const a=document.getElementById(key);
  if(data[key]){
   a.href='/downloads/'+key;a.removeAttribute('aria-disabled');
   parts.push(platform+' · '+(data[key]/1e6).toFixed(1)+' MB');
  }else parts.push(platform+' 暂未发布');
 }
 document.querySelector('#qr').hidden=!(data.android&&location.hostname==='message.example.com');
 statusBox.textContent=parts.join('　');
}).catch(()=>statusBox.textContent='暂时无法获取下载信息，请稍后刷新。');
