/* Actual public ACP catalog backend, using only synthetic Node stdio peer
 * under temporary directory. No real model, service, workspace or credentials. */
import assert from 'node:assert/strict';
import { mkdtemp, mkdir, readFile, rm, writeFile } from 'node:fs/promises';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { test } from 'node:test';
const peer=`
const {createInterface}=require('node:readline');
const {appendFileSync}=require('node:fs');
const [log,project]=process.argv.slice(2);
createInterface({input:process.stdin}).on('line',line=>{
 const {id,method,params}=JSON.parse(line);
 if(id==null)return;
 appendFileSync(log,JSON.stringify({pid:process.pid,method,params})+'\\n');
 const reply={jsonrpc:'2.0',id};
 if(method==='initialize')reply.result={protocolVersion:1,agentCapabilities:{sessionCapabilities:{list:{}}}};
 else if(method==='session/new')reply.result={sessionId:'fixture-live'};
 else if(method==='session/list'){
  const row=(sessionId,title,updatedAt)=>({sessionId,title,cwd:project,...(updatedAt?{updatedAt}:{})});
  if(params.cursor==null)reply.result={sessions:[
   row('fixture-a','First A','2025-01-01T00:00:00Z'),
   row('fixture-only-first','Only first','2025-02-01T00:00:00Z'),
   row('fixture-undated','No date')
  ],nextCursor:'fixture-next'};
  else if(params.cursor==='fixture-next')reply.result={sessions:[
   row('fixture-a','Updated A','2026-01-01T00:00:00Z'),
   row('fixture-latest','Newest','2026-12-01T00:00:00Z')
  ]};
  else reply.error={code:-32000,message:'unexpected synthetic cursor'};
 }else reply.error={code:-32601,message:'unsupported synthetic method'};
 process.stdout.write(JSON.stringify(reply)+'\\n');
});
`;
for(const [name,base] of [['host','../agent-host/'],['bridge','../bridge/dsh-go-bridge/']]){
 async function fixture(t){
  const {createAcpBackend}=await import(new URL(base+'lib/vendor/agent-backends/agent-backends.mjs',import.meta.url));
  const root=await mkdtemp(join(tmpdir(),'dsh-catalog-contract-')), file=join(root,'peer.cjs'),log=join(root,'requests.jsonl'),project=join(root,'fixture-project');
  const owned=[];t.after(async()=>{try{for(const session of owned)await session.dispose();}finally{await rm(root,{recursive:true,force:true});}});
  await mkdir(project);await writeFile(file,peer);
  const backend=createAcpBackend({key:'catalog-contract',label:'Offline fixture',command:process.execPath,args:[file,log,project]});
  const host={cwd:root,appVersion:'fixture',debug(){},stderr(){},warn(){},locale:()=> 'en',mcpServers:[],dataDir:join(root,'data')};
  const detected=await backend.detect(host);
  assert.equal(detected.installed,true);assert.ok(backend.catalog);
  const records=async()=>{try{return (await readFile(log,'utf8')).trim().split('\n').filter(Boolean).map(JSON.parse);}catch(e){if(e.code==='ENOENT')return [];throw e;}};
  return {backend,host,catalog:backend.catalog,root,project,records,owned};
 }
 const ids=rows=>rows.map(row=>row.id);
 const want=['fixture-latest','fixture-a','fixture-only-first','fixture-undated'];
 test(`${name}: explicit local catalog retains all valid pages and current row metadata`,async t=>{
  const f=await fixture(t),partials=[];let rows;
  await assert.doesNotReject(async()=>{rows=await f.catalog.list({cwd:f.project},part=>partials.push(part));},'valid explicit directory and cursor must return successfully');
  assert.deepEqual(ids(rows),want,'recent-first, deduplicated across all pages');
  assert.equal(rows.find(r=>r.id==='fixture-a').title.text,'Updated A');
  assert.equal(rows.find(r=>r.id==='fixture-undated').updatedAt,0,'omitted optional timestamp remains a valid row');
  assert.ok(rows.every(row=>row.cwd===f.project),'ordinary session directories are retained in summaries');
  assert.deepEqual(partials.map(ids),[['fixture-only-first','fixture-a','fixture-undated'],want],'both ordered cumulative positive page notifications');
  const requests=(await f.records()).filter(x=>x.method==='session/list').map(x=>x.params);
  assert.deepEqual(requests,[{cwd:f.project},{cwd:f.project,cursor:'fixture-next'}]);
 });
 test(`${name}: explicitly selected all-project listing does not silently narrow to one directory`,async t=>{
  const f=await fixture(t);let rows;
  await assert.doesNotReject(async()=>{rows=await f.catalog.list({allProjects:true,cwd:f.project});});
  assert.deepEqual(ids(rows),want);
  const requests=(await f.records()).filter(x=>x.method==='session/list').map(x=>x.params);
  assert.deepEqual(requests,[{},{cursor:'fixture-next'}]);
 });
 test(`${name}: a successful cached capability keeps the next ordinary cold listing available`,async t=>{
  const f=await fixture(t);let first,second;
  await assert.doesNotReject(async()=>{first=await f.catalog.list();second=await f.catalog.list();});
  assert.deepEqual(ids(first),want);assert.deepEqual(ids(second),want);
  const requests=await f.records();
  assert.equal(requests.filter(x=>x.method==='initialize').length,2);
  assert.equal(requests.filter(x=>x.method==='session/list').length,4);
 });
 test(`${name}: verified already-live synthetic ACP connection supplies the ordinary catalog without a second process`,async t=>{
  const f=await fixture(t);
  let session;
  await assert.doesNotReject(async()=>{session=await f.backend.open({kind:'create',cwd:f.root},f.host);f.owned.push(session);});
  assert.equal(session.status,'idle');
  let rows;
  await assert.doesNotReject(async()=>{rows=await f.backend.catalog.list({cwd:f.project});},'valid existing local session may supply a catalog');
  assert.deepEqual(ids(rows),want);
  assert.equal(session.status,'idle','ordinary catalog must leave the already-live fixture open');
  const requests=await f.records();
  assert.equal(new Set(requests.map(x=>x.pid)).size,1,'no second synthetic process was started');
  assert.equal(requests.filter(x=>x.method==='initialize').length,1);
  assert.equal(requests.filter(x=>x.method==='session/new').length,1);
  assert.equal(requests.filter(x=>x.method==='session/list').length,2);
 });
}
