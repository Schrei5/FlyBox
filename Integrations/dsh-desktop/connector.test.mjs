import { test } from 'node:test'
import assert from 'node:assert/strict'
import { mkdtempSync, realpathSync, rmSync } from 'node:fs'
import { tmpdir } from 'node:os'
import { join } from 'node:path'
import { nativeHandler } from './connector.mjs'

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
