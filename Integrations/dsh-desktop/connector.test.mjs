import { test } from 'node:test'
import assert from 'node:assert/strict'
import { mkdtempSync, realpathSync, rmSync } from 'node:fs'
import { tmpdir } from 'node:os'
import { join } from 'node:path'
import { nativeHandler, matchesStop } from './connector.mjs'

test('native workspace binding, recovery without sending, turn receipt and dedup',async () => {
  const dir=realpathSync(mkdtempSync(join(tmpdir(),'flybox-native-')))
  const history=new Map([['saved-session',{header:{cwd:dir}}]])
  const byId=new Map()
  let prompts=0
  const selections=new Map()
  const ctx={
    llm:{resolveCallConfig:async()=>({})},
    workspaceRegistry: {
      list:()=>[...byId.values()],
      get:id=>byId.get(id),
      create:async path=>{
        const p={id:'workspace-real-uuid',path,sessionIds:[],attachSession:async id=>{p.sessionIds.unshift(id)}}
        byId.set(p.id,p);return p
      }
    },
    sessionPersistence:{stat:async id=>history.get(id)},
    sessionController:{
      create:async ({sessionId,workspaceId})=>{
        const p=byId.get(workspaceId)
        history.set(sessionId,{header:{cwd:p.path}})
        await p.attachSession(sessionId)
        return {sessionId}
      },
      resolveAgent:async id=>({agent:{model:{select:value=>selections.set(id,value),current:()=>selections.get(id)}}}),
      state:async()=>({cursor:1,running:false}),
      prompt:async()=>{++prompts;return {accepted:true}},
      wait:async()=>({reason:'idle',output:{records:[
        {seq:2,event:{type:'assistant/message',data:{message:{content:[{type:'text',text:'initial'}]}}}},
        {seq:3,event:{type:'assistant/message',data:{message:{content:[{type:'text',text:'last'}]}}}}
      ]}})
    }
  }
  const receipts=new Map(), seen=new Set()
  const api=nativeHandler(ctx,{
    getSelection:id=>id === "test/creative" ? {provider:"test",model:"creative"} : undefined,
    sessionReceipt:sid=>receipts.get(sid),
    writeSessionReceipt:(sid,entry)=>receipts.set(sid,entry),
    claimTurn:key=>{if(seen.has(key))return false;seen.add(key);return true}
  })
  const signal=new AbortController().signal
  try {
    await api.recover('saved-session',dir)
    assert.equal(prompts,0)
    const created=await api.handle({operation:'ensure_session',key:'unit-project',projectPath:dir,model:"test/creative"},signal)
    assert.equal(created.model,"test/creative")
    assert.deepEqual(selections.get(created.sessionId),{provider:"test",model:"creative"})
    assert.deepEqual(await api.handle({operation:'ensure_session',key:'bad',model:"unknown"},signal),{status:'unsupported'})
    assert.equal(created.projectId,'workspace-real-uuid')
    assert.deepEqual((await api.handle({operation:'ensure_session',key:'unit-project',projectPath:dir,model:"test/creative"},signal)),created)
    assert.deepEqual(byId.get(created.projectId).sessionIds,[created.sessionId,'saved-session'])
    const turn={operation:'turn',key:'one-turn',sessionId:created.sessionId,text:'fixture'}
    assert.deepEqual(await api.handle(turn,signal),{status:'ok',output:'last'})
    assert.deepEqual(await api.handle(turn,signal),{status:'needs_user'})
    assert.deepEqual(await api.handle({...turn,key:'unowned',sessionId:'saved-session'},signal),{status:'failed'})
    assert.equal(prompts,1)
  } finally {rmSync(dir,{recursive:true,force:true})}
})

test("stop is correlated to live admitted request and native idle receipt",async()=>{
  const job={id:"12345678-1234-1234-1234-123456789abc",operation:"turn",sessionId:"session-test",key:"stop-test",text:"fixture"}
  const cmd={version:1,id:job.id,key:job.key,sessionId:job.sessionId,expiresAt:20}
  assert.equal(matchesStop(cmd,job,10),true)
  assert.equal(matchesStop({...cmd,key:"other"},job,10),false)
  assert.equal(matchesStop({...cmd,sessionId:"other"},job,10),false)
  assert.equal(matchesStop(cmd,job,21),false)
  let submitted=false,cancelled=0,running=false,request=false
  const ctx={workspaceRegistry:{},sessionPersistence:{},sessionController:{
    state:async()=>({cursor:1,running,queue:[]}),
    prompt:async()=>{submitted=true;running=true;request=true;return {accepted:true}},
    wait:async()=>({reason:running?"timeout":"idle",state:{running},output:{records:[]}}),
    cancel:async({sessionId})=>{assert.equal(sessionId,job.sessionId);cancelled++;running=false;return {accepted:true}}
  }}
  const api=nativeHandler(ctx,{sessionReceipt:sid=>sid===job.sessionId?{}:undefined,claimTurn:()=>true})
  const signal=new AbortController().signal
  assert.equal((await api.handle(job,signal,()=>true)).stopState,"not_sent")
  assert.equal(submitted,false)
  const receipt=await api.handle(job,signal,()=>request)
  assert.equal(receipt.stopState,"confirmed")
  assert.equal(cancelled,1)
  assert.equal(receipt.sessionId,job.sessionId)
  submitted=false;running=false;request=false
  ctx.sessionController.state=async()=>({cursor:1,running,queue:running?[{rpcId:"foreign"}]:[]})
  assert.equal((await api.handle(job,signal,()=>request)).stopState,"unconfirmed")
  assert.equal(cancelled,1,"never cancel a competing queue")
})
