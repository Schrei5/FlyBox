import { createHash, randomUUID } from 'node:crypto'
import { lstatSync, readFileSync, writeFileSync, renameSync, unlinkSync, mkdirSync, realpathSync, readdirSync, statSync } from 'node:fs'
import { join, isAbsolute, basename } from 'node:path'
import { homedir } from 'node:os'

export const name = 'flybox-dsh-desktop'
export const inject = ['workspaceRegistry', 'sessionController', 'sessionPersistence', 'llm']
const uuidPattern = /^[a-f0-9]{8}-(?:[a-f0-9]{4}-){3}[a-f0-9]{12}$/i
const sessionPattern = /^[A-Za-z0-9_.-]{1,160}$/
const uid = process.getuid?.()
const sha = input => createHash('sha256').update(input).digest('hex')
const seconds = () => Date.now() / 1000
const own = stat => (uid === undefined || stat.uid === uid) && (stat.mode & 0o077) === 0
const fail = status => ({ status })
const stopped = (job,stopState) => ({status:"stopped",sessionId:job.sessionId,stopState})
export function matchesStop(command, job, now=seconds()) {
  return job.operation==="turn" && command?.version===1 && command.id?.toLowerCase()===job.id?.toLowerCase() &&
    command.key===job.key && command.sessionId===job.sessionId && Number.isFinite(command.expiresAt) &&
    command.expiresAt>now && command.expiresAt<=now+15
}
function read(path, limit = 100_000) {
  try {
    const meta = lstatSync(path)
    if (!meta.isFile() || !own(meta) || meta.size > limit) return undefined
    return JSON.parse(readFileSync(path, 'utf8'))
  } catch { return undefined }
}
function directory(path) {
  mkdirSync(path, { mode: 0o700, recursive: true })
  const st = lstatSync(path)
  if (!st.isDirectory() || !own(st)) throw Error('unsafe directory')
}
function write(path, value) {
  const tmp = path + '.' + randomUUID() + '.tmp'
  try {
    writeFileSync(tmp, JSON.stringify(value), { flag: 'wx', mode: 0o600 })
    renameSync(tmp,path)
  } finally { remove(tmp) }
}
function remove(path) { try { unlinkSync(path) } catch {} }
function canonical(path) {
  if (typeof path !== 'string' || !isAbsolute(path)) throw Error('nonabsolute project')
  const real = realpathSync(path)
  if (!statSync(real).isDirectory()) throw Error('project is not a directory')
  return real
}
function assistantText(data) {
  if (Array.isArray(data)) return data.map(assistantText).join('')
  if (!data || typeof data !== 'object') return ''
  if (data.type === 'text' && typeof data.text === 'string') return data.text
  return assistantText(data.content) || assistantText(data.message) || assistantText(data.blocks)
}
function clip(text, maximum = 44_000) {
  const b = Buffer.from(text)
  return b.length > maximum ? b.subarray(0, maximum-4).toString('utf8') : text
}

export async function readModels(sessions) {
  const available = new Map()
  const catalog = await sessions.modelCatalog()
  for (const provider of catalog?.groups ?? []) {
    for (const model of provider.models ?? []) {
      if (typeof provider.id !== 'string' || typeof model.id !== 'string' || !model.id) continue
      const id = provider.id + '/' + model.id
      if (Buffer.byteLength(id) > 220 || available.has(id) || available.size >= 96) continue
      const label = ((model.name || model.id) + ' · ' + (provider.name || provider.id)).slice(0,100)
      available.set(id,{id,label,selection:{provider:provider.id,model:model.id}})
    }
  }
  return available
}

export function nativeHandler(ctx, { sessionReceipt, writeSessionReceipt, claimTurn, getSelection = () => undefined }) {
  const { workspaceRegistry: projects, sessionController: sessions, sessionPersistence: persistence } = ctx
  async function workspace(path) {
    if (!path) return undefined
    const real = canonical(path)
    if (real !== path) throw Error('path not already canonical')
    const project = projects.list().find(entry => entry.path === real) ?? await projects.create(real, basename(real))
    if (!project?.id || project.path !== real || project.id === real) throw Error('native project not verified')
    return project
  }
  return {
    async recover(sessionId, path) {
      if (!sessionPattern.test(sessionId)) throw Error('invalid recovery id')
      const previous = await persistence.stat(sessionId)
      if (!previous?.header?.cwd || canonical(previous.header.cwd) !== canonical(path)) throw Error('recovery path mismatch')
      const project = await workspace(path)
      if (!project.sessionIds.includes(sessionId)) await project.attachSession(sessionId)
      if (!projects.get(project.id)?.sessionIds.includes(sessionId)) throw Error('recovery membership not visible')
    },
    async handle(job, signal, stopRequested = () => false) {
      signal.throwIfAborted()
      if (job.operation === 'ensure_session') {
        const selection = job.model == null ? null : getSelection(job.model)
        if (job.model != null && !selection) return fail('unsupported')
        if (selection) await ctx.llm.resolveCallConfig(selection)
        const project = await workspace(job.projectPath)
        signal.throwIfAborted()
        const sessionId = 'session-flybox-' + sha(job.key).slice(0, 36)
        const oldReceipt = sessionReceipt(sessionId)
        if (oldReceipt && ((oldReceipt.projectId ?? null) !== (project?.id ?? null) ||
                           (oldReceipt.model ?? null) !== (job.model ?? null))) return fail('failed')
        const old = await persistence.stat(sessionId)
        if (old && !oldReceipt && (!project || !projects.get(project.id)?.sessionIds.includes(sessionId))) return fail('needs_user')
        if (!oldReceipt) {
          const result = await sessions.create({ sessionId, ...(project ? { workspaceId: project.id } : {}), ...(job.preset ? { agentPreset: job.preset } : {}) })
          if (result?.sessionId !== sessionId) return fail('failed')
        }
        if (project && !projects.get(project.id)?.sessionIds.includes(sessionId)) return fail('failed')
        if (selection) {
          signal.throwIfAborted()
          const result = await sessions.resolveAgent(sessionId)
          const agent = result?.agent
          if (!agent?.model) return fail('unsupported')
          // Session-local selection. SessionController.selectModel would also change
          // the user's global Desktop model default, so don't call that command.
          agent.model.select(selection)
          const actual = agent.model.current()
          if (actual?.provider !== selection.provider || actual?.model !== selection.model) return fail('failed')
        }
        const receipt = { status: 'ok', sessionId, ...(project ? { projectId: project.id, projectPath: project.path } : {}),
                          ...(selection ? { model: job.model } : {}) }
        writeSessionReceipt(sessionId, receipt)
        return receipt
      }
      if (job.operation !== 'turn') return fail('unsupported')
      if (!sessionPattern.test(job.sessionId ?? '') || typeof job.text !== 'string' || !job.text.trim()) return fail('failed')
      const receipt = sessionReceipt(job.sessionId)
      if (!receipt) return fail('failed')
      if (receipt.projectId && !projects.get(receipt.projectId)?.sessionIds.includes(job.sessionId)) return fail('failed')
      if (stopRequested()) return stopped(job,"not_sent")
      const state = await sessions.state({ sessionId: job.sessionId }, signal)
      if (!Number.isInteger(state?.cursor) || state.running) return fail('needs_user')
      if (stopRequested()) return stopped(job,"not_sent")
      // Write a durable marker before admission. An uncertain receipt is never retried.
      if (!claimTurn(job.key, job.sessionId)) return fail('needs_user')
      signal.throwIfAborted()
      if (stopRequested()) return stopped(job,"not_sent")
      const accepted = await sessions.prompt({
        requestId: job.key, sessionId: job.sessionId, mode: 'queue', content: [{ type: 'text', text: job.text }]
      }, signal)
      if (!accepted?.accepted) return fail('needs_user')
      let cursor = state.cursor
      let last = ''
      while (!signal.aborted) {
        // Short waits make the separate control lane responsive even while a native turn runs.
        const reply = await sessions.wait({ sessionId: job.sessionId, timeoutMs: 650, afterSeq: cursor, maxMessages: 24 }, signal)
        if (stopRequested()) {
          // Never cancel arbitrary stored/idle sessions. This is the exact
          // originally admitted job, and queued or competing inputs fail closed.
          if (reply?.reason === 'idle') return stopped(job,"already_finished")
          if (reply?.reason === 'input-required') return stopped(job,"unconfirmed")
          if (typeof sessions.cancel !== 'function') return stopped(job,"unconfirmed")
          try {
            const current=await sessions.state({sessionId:job.sessionId},signal)
            if (!current?.running) return stopped(job,"already_finished")
            if (!Array.isArray(current.queue) || current.queue.length) return stopped(job,"unconfirmed")
            const receipt=await sessions.cancel({sessionId:job.sessionId})
            if (receipt?.accepted !== true) return stopped(job,"unconfirmed")
            const verify=await sessions.wait({sessionId:job.sessionId, timeoutMs:2500,afterSeq:cursor,maxMessages:1},signal)
            return stopped(job,verify?.reason==="idle" && verify?.state?.running===false ? "confirmed" : "requested")
          } catch {return stopped(job,"unconfirmed")}
        }
        if (reply?.reason === 'input-required') return fail('needs_user')
        for (const record of [...(reply?.output?.records ?? [])].sort((a,b)=>(a.seq??a.event?.seq??0)-(b.seq??b.event?.seq??0))) {
          const e = record.event ?? record
          const seq = record.seq ?? e.seq
          if (Number.isInteger(seq)) cursor = Math.max(cursor, seq)
          if (e.type === 'assistant/message') {
            const next = assistantText(e.data?.message ?? e.data)
            if (next.trim()) last = next
          }
        }
        if (reply?.reason === 'idle') return last ? { status:'ok', output:clip(last) } : fail('failed')
        await new Promise(resolve => setTimeout(resolve,150))
      }
      return fail('needs_user')
    }
  }
}

export function apply(ctx, _config, testOptions = undefined) {
  const home = testOptions?.home ?? homedir()
  const local = join(home, '.flybox-bridge', 'desktop')
  if (!read(join(local, 'config.json'), 10_000)) return
  const cfg = read(join(local,'config.json'), 10_000)
  const id = typeof cfg?.workerId === 'string' && uuidPattern.test(cfg.workerId) ? cfg.workerId.toLowerCase() : null
  if (!id) return
  const root = testOptions?.root ?? join(home,'Library','Application Support','FlyBox','Bridge','v1')
  const lane = join(root,'agents',id)
  const statusPath = join(local, 'status.json')
  const pulse = join(lane,'heartbeat.json')
  const receipts = join(local, 'receipts')
  const turns = join(local, 'turns')
  let disposed = false
  let running = false
  let ownsPulse = false
  let handledRecovery = false
  let lastStatus = ''
  let active
  let models = new Map()
  let nextModelRefresh = 0
  function report(status) {
    if (status !== lastStatus && !disposed) { write(statusPath,{status}); lastStatus=status }
  }
  function grant() {
    const g = read(join(root,'grants',id+'.json'), 4_000)
    return g?.version === 1 && g.id?.toLowerCase() === id && g.agentId === 'com.deepseek.dsh' && g.supportsProjects === true
  }
  function clearPulse() {
    if (ownsPulse) { remove(pulse); ownsPulse = false }
  }
  const handler = nativeHandler(ctx, {
    getSelection: model => models.get(model)?.selection,
    sessionReceipt: sid => read(join(receipts,sid+'.json'), 4_000),
    writeSessionReceipt: (sid, record) => write(join(receipts,sid+'.json'),record),
    claimTurn: (key, sid) => {
      try { writeFileSync(join(turns,sha(key)+'.json'),JSON.stringify({sessionId:sid}),{flag:'wx',mode:0o600}); return true }
      catch { return false }
    }
  })
  async function service() {
    if (disposed) return
    if (!grant()) { clearPulse(); active?.abort(); report('missing-grant'); return }
    directory(lane)
    if (Date.now() >= nextModelRefresh) {
      nextModelRefresh = Date.now()+90_000
      void readModels(ctx.sessionController).then(next=>{ models=next }).catch(()=>{ models=new Map() })
    }
    write(pulse,{id,version:1,backend:"dsh-desktop",runtime:"desktop",stopCommands:typeof ctx.sessionController.cancel==="function",modelChoices:[...models.values()].map(({id,label})=>({id,label}))}); ownsPulse=true
    if (running) return
    running=true
    try {
      directory(receipts); directory(turns)
      const inbox=join(lane,'in'), outbox=join(lane,'out'), cancel=join(lane,'cancel')
      directory(inbox);directory(outbox);directory(cancel)
      if (cfg.recover && !handledRecovery) {
        handledRecovery=true
        try { await handler.recover(cfg.recover.sessionId,cfg.recover.projectPath); report('ready-recovered') }
        catch { report('ready-recovery-unverified') }
      } else if (!lastStatus.startsWith('ready')) { report('ready') }
      for (const file of readdirSync(inbox).filter(x=>x.endsWith('.json')).slice(0,32)) {
        if (disposed || !grant() || !uuidPattern.test(file.slice(0,-5))) continue
        const path=join(inbox,file)
        const job=read(path, 100_000)
        const output=join(outbox,file)
        if (job?.version !== 1 || job.id?.toLowerCase() !== file.slice(0,-5) ||
            !/^[a-zA-Z0-9_-]{1,120}$/.test(job.key ?? '') ||
            !Number.isFinite(job.expiresAt) || job.expiresAt <= seconds() || job.expiresAt > seconds()+600) continue
        if (read(output,100_000)) { remove(path); continue }
        active=new AbortController()
        const clock=setTimeout(()=>active?.abort(),Math.max(1,(job.expiresAt-seconds())*1000-800))
        let result
        remove(path)
        // Only the matching current inbox job can consume this control.
        const stopRequested=()=>grant() && matchesStop(read(join(cancel,file),4000),job)
        try { result=await handler.handle(job,active.signal,stopRequested) }
        catch { result=fail(job.operation==='turn' ? 'needs_user' : 'failed') }
        finally { clearTimeout(clock);active=undefined }
        if (!disposed && grant() && job.expiresAt>seconds()) write(output,{id:job.id,version:1,key:job.key,...result})
      }
    } finally {running=false}
  }
  function tick() { void service().catch(()=>{ if(!disposed) {try { report('bridge-storage-error') } catch {} } }) }
  const timer=setInterval(tick,700)
  ctx.on('dispose',()=>{ disposed=true;clearInterval(timer);active?.abort();clearPulse() })
  tick()
}
