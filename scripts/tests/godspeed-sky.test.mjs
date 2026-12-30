import {test} from 'node:test'
import assert from 'node:assert/strict'
import {createHash} from 'node:crypto'
import {mkdirSync, symlinkSync, unlinkSync, writeFileSync, mkdtempSync, readdirSync, readFileSync, rmSync, statSync} from 'node:fs'
import {tmpdir} from 'node:os'
import {record} from '../godspeed-sky.mjs'

test('fresh private Sky store, bounded roles, no stale targets or content', async t => {
  const prior = process.env.HOME
  const root = process.env.HOME = mkdtempSync(tmpdir()+'/sky-')
  t.after(() => {
    process.env.HOME = prior
    rmSync(root, {recursive:true})
  })
  const raw = {click:async () => ({}), get_app_state:async () => ({text:
    Array.from({length:600}, (_,i) => i+' button secret').join('\n')})}
  const api = record(raw)
  assert.equal(record(raw), api)
  assert.equal(record(api), api)
  const target = {app:'secret', element_index:1}
  await api.get_app_state(target)
  await api.click(target)
  await api.get_app_state(target)
  raw.get_app_state = async () => { throw Error('secret') }
  await assert.rejects(api.get_app_state(target))
  await api.click(target)
  let resolve
  raw.get_app_state = () => new Promise(r => { resolve = r })
  const late = api.get_app_state(target)
  await api.click(target)
  resolve({text:'1 button secret'})
  await late
  await api.click(target)
  for (let i=0;i<32;i++) await api.click({app:String(i)})
  await api.click(target)
  const dir = root+'/.godspeed/observations/codex/'
  const files = readdirSync(dir)
  assert.equal(files.length, 1)
  assert.equal(statSync(dir+files[0]).mode & 0o777, 0o600)
  const data = readFileSync(dir+files[0], 'utf8')
  assert.ok(!data.includes('secret'))
  const rows = data.trim().split('\n').map(line => JSON.parse(line))
  assert.equal(rows[0].roles.length, 512)
  assert.equal(rows[1].role, 'button')
  assert.equal(rows[3].ok, false)
  assert.equal(rows[4].role, undefined)
  assert.equal(rows[7].role, undefined)
  assert.notEqual(rows.at(-1).app, rows[0].app)
})

function sandbox(t) {
  const prior = process.env.HOME
  const root = process.env.HOME = mkdtempSync(tmpdir()+'/sky-')
  const ids = ['T3CODE_THREAD_ID','CODEX_THREAD_ID','CODEX_SESSION_ID']
  const values = ids.map(key => process.env[key])
  ids.forEach(key => { delete process.env[key] })
  t.after(() => {
    process.env.HOME = prior
    ids.forEach((key, i) => {
      if (values[i] === undefined) delete process.env[key]
      else process.env[key] = values[i]
    })
    rmSync(root, {recursive:true})
  })
  const coverage = root+'/.godspeed/coverage/sky/'
  const observations = root+'/.godspeed/observations/codex/'
  const stats = () => readdirSync(coverage).map(name => {
    const row = JSON.parse(readFileSync(coverage+name, 'utf8'))
    assert.equal(row.invoked, row.saved + row.uncovered + row.dropped + row.pending)
    return row
  })
  return {root, coverage, observations, stats}
}

test('two sessions, hashed association, future methods, failures and exact call identity', async t => {
  const {coverage, observations, stats} = sandbox(t)
  process.env.T3CODE_THREAD_ID = 'private-thread'
  process.env.CODEX_THREAD_ID = 'private-codex'
  process.env.CODEX_SESSION_ID = 'private-session'
  const hash = value => createHash('sha256').update(value).digest('hex')
  const response = {text:'private-output'}
  const pending = Promise.resolve(response)
  const failure = new Error('private-error')
  class Fake {
    #value = response
    get_app_state() { return pending }
    click(...args) { assert.deepEqual(args,[1,2,3]); return this.#value }
    type_text() { throw failure }
    press_key() { return Promise.reject(failure) }
    paste() { return {isError:true} }
  }
  const raw = new Fake()
  const api = record(raw)
  assert.equal(record(raw), api)
  assert.equal(record(api), api)
  assert.equal(api.click, api.click)
  assert.equal(api.constructor, Fake)
  const result = api.get_app_state({app:'private-app'})
  assert.equal(result, pending)
  assert.equal(await result, response)
  assert.equal(api.click(1,2,3), response)
  assert.throws(() => api.type_text(), e => e === failure)
  await assert.rejects(api.press_key(), e => e === failure)
  assert.deepEqual(api.paste(), {isError:true})
  raw['private-future'] = function(a,b) { assert.equal(this,raw); return a+b }
  assert.equal(api['private-future'](3,4), 7)
  const second = record(Object.freeze({click: () => response}))
  assert.equal(second.click(), response)
  raw.click(1,2,3) // negative control, deliberately outside the wrapper
  const rows = stats().sort((a,b) => b.invoked-a.invoked)
  assert.equal(rows.length, 2)
  assert.equal(rows[0].invoked, 6)
  assert.equal(rows[0].saved, 5)
  assert.equal(rows[0].errors, 3)
  assert.equal(rows[0].uncovered, 1)
  assert.equal(rows[1].invoked, 1)
  assert.equal(rows[1].saved, 1)
  for (const row of rows) {
    assert.equal(row.t3ThreadHash, hash('private-thread'))
    assert.equal(row.codexThreadHash, hash('private-codex'))
    assert.equal(row.codexSessionHash, hash('private-session'))
  }
  assert.equal(statSync(coverage).mode & 0o777, 0o700)
  for (const name of readdirSync(coverage)) {
    assert.match(name, /^[a-f0-9-]+\.json$/)
    assert.equal(statSync(coverage+name).mode & 0o777, 0o600)
    for (const path of [coverage+name, observations+name+'l']) {
      assert.ok(!readFileSync(path,'utf8').includes('private-'))
    }
  }
})

test('no IDs, unreadable metadata and interrupted writes do not alter results or block retries', t => {
  const {stats, observations, coverage, root} = sandbox(t)
  const broken = {get text() { throw new Error('private') }}
  const api = record({get_app_state:() => broken, click:() => 23})
  assert.equal(api.get_app_state(), broken)
  assert.equal(api.click({get app() { throw Error('private') }}), 23)
  assert.equal(stats()[0].metadataErrors, 2)
  assert.equal(stats()[0].t3ThreadHash, undefined)
  assert.equal(stats()[0].codexSessionHash, undefined)
  const expected = readdirSync(coverage)[0]+'l'
  mkdirSync(observations, {recursive:true, mode:0o700})
  const victim = root+'/untouched'
  writeFileSync(victim, 'untouched')
  symlinkSync(victim, observations+expected)
  assert.equal(api.click(), 23)
  assert.equal(readFileSync(victim,'utf8'), 'untouched')
  unlinkSync(observations+expected)
  assert.equal(api.click(), 23)
  const [row] = stats()
  assert.equal(row.invoked, 4)
  assert.equal(row.saved, 1)
  assert.equal(row.writeErrors, 1)
  assert.equal(row.dropped, 3)
})

test('coverage path failure is isolated, retries recover previous counters', t => {
  const {root, stats, observations} = sandbox(t)
  mkdirSync(root+'/.godspeed')
  symlinkSync(root, root+'/.godspeed/coverage')
  const api = record({click:() => 17})
  assert.equal(api.click(), 17)
  assert.equal(readdirSync(observations).length, 1)
  assert.deepEqual(readdirSync(root), ['.godspeed'])
  unlinkSync(root+'/.godspeed/coverage')
  assert.equal(api.click(), 17)
  const [row] = stats()
  assert.equal(row.saved, 2)
  assert.equal(row.coverageErrors, 2)
})

test('pending call recorded without waiting for completion and accounted once on settlement', async t => {
  const {stats} = sandbox(t)
  let resolve
  const api = record({click:() => new Promise(r => { resolve = r })})
  const result = api.click()
  await new Promise(r => setTimeout(r, 310))
  assert.equal(stats()[0].pending, 1)
  resolve('ok')
  assert.equal(await result, 'ok')
  assert.equal(stats()[0].pending, 0)
  assert.equal(stats()[0].saved, 1)
})

function evidence(t) {
  const {observations, stats, coverage} = sandbox(t)
  const rows = () => readdirSync(observations).flatMap(file => {
    const raw = readFileSync(observations+file,'utf8')
    assert.ok(!raw.includes('PRIVATE'))
    return raw.trim().split('\n').map(line => JSON.parse(line))
  })
  return {rows, stats, coverage, observations}
}

const target = {app:'PRIVATE.app', element_index:7, text:'PRIVATE.input', key:'PRIVATE.key'}
const state = () => ({text:'[7] button PRIVATE.name\n8 text field PRIVATE.field', image:'PRIVATE.screenshot'})

test('adjacent states link an action once and never verify the task', async t => {
  const {rows,stats} = evidence(t)
  const raw = {get_app_state:state, click:() => ({verified:true,text:'PRIVATE'}), type_text:async () => ({})}
  const api = record(raw)
  api.get_app_state(target)
  api.click(target)
  assert.equal(stats()[0].incomplete,1)
  raw.get_app_state = () => ({text:'7 link PRIVATE.link\n8 text field PRIVATE.name'})
  api.get_app_state(target)
  await api.type_text(target)
  raw.get_app_state = () => ({text:'8 text field PRIVATE.changed\n7 link PRIVATE.label'})
  api.get_app_state(target)
  api.get_app_state(target)
  const r = rows()
  assert.equal(r[1].beforeSeq,1)
  assert.equal(r[1].role,'button')
  assert.equal(r[1].outcome,'unknown')
  assert.equal(r[1].verification,'unverified')
  assert.deepEqual(r[2].readback,{beforeSeq:1,actionSeq:2,structure:'changed',verification:'unverified'})
  assert.deepEqual(r[4].readback,{beforeSeq:3,actionSeq:4,structure:'unchanged',verification:'unverified'})
  assert.equal(r[5].readback,undefined)
  const {actions,paired,incomplete,unknown,verified} = stats()[0]
  assert.deepEqual([actions,paired,incomplete,unknown,verified],[2,2,0,2,0])
})

test('timeouts and explicit failures preserve object identity and cannot become successes', async t => {
  const {rows,stats} = evidence(t)
  const timeout = Object.assign(Error('PRIVATE.timeout'),{code:'ETIMEDOUT'})
  const raw = {get_app_state:state,click:() => {throw timeout}}
  const api = record(raw)
  api.get_app_state(target)
  assert.throws(() => api.click(target), e => e === timeout)
  api.get_app_state(target)
  raw.click = () => Promise.reject(Object.assign(Error('PRIVATE'),{name:'TimeoutError'}))
  await assert.rejects(api.click(target))
  api.get_app_state(target)
  for (const response of [{error:{code:'ERR_TIMEOUT'}},{isError:true},{ok:false},{success:false}]) {
    raw.click = () => response
    assert.equal(api.click(target),response)
    api.get_app_state(target)
  }
  assert.deepEqual(rows().filter(x=>x.method==='click').map(x=>x.outcome),
    ['timeout','timeout','timeout','failed','failed','failed'])
  assert.equal(rows().some(x=>x.readback),false)
  const {timeouts,failed,incomplete,errors} = stats()[0]
  assert.deepEqual([timeouts,failed,incomplete,errors],[3,3,6,6])
})

test('other apps, missing app, future methods, other wrappers and session changes break adjacency', t => {
  const {rows} = evidence(t)
  const raw = {get_app_state:state,click:()=>({}), future:()=>({})}
  const api = record(raw), other = record({...raw})
  for (const between of [()=>api.get_app_state({app:'PRIVATE.other'}),()=>api.future(),
    ()=>other.get_app_state(target),()=>api.click(target),()=>api.get_app_state(),
    ()=>{process.env.CODEX_THREAD_ID='PRIVATE.changed'}]) {
    api.get_app_state(target)
    api.click(target)
    between()
    api.get_app_state(target)
  }
  delete process.env.CODEX_THREAD_ID
  api.get_app_state({})
  api.click({})
  api.get_app_state({})
  assert.ok(rows().every(x=>!x.readback))
})

test('overlapping actions or reads, including another wrapper, cannot supply paired evidence', async t => {
  const {rows} = evidence(t)
  let finish
  const pending = () => new Promise(r=>{finish=r})
  const raw = {get_app_state:state,click:pending}
  const api = record(raw), other = record({click:pending})
  api.get_app_state(target)
  const first = api.click(target)
  api.get_app_state(target)
  finish({})
  await first
  api.get_app_state(target)
  raw.click = () => ({})
  api.click(target)
  raw.get_app_state = pending
  const second = api.get_app_state(target)
  api.click(target)
  finish(state())
  await second
  raw.get_app_state = state
  api.get_app_state(target)
  api.click(target)
  const third = other.click(target)
  api.get_app_state(target)
  finish({})
  await third
  api.get_app_state(target)
  assert.ok(rows().every(x=>!x.readback))
})

test('stale, partial, ambiguous or failed post-reads do not pair with a later read', t => {
  const {rows} = evidence(t)
  const raw = {get_app_state:state,click:()=>({})}
  const api = record(raw)
  let now = 50000
  t.mock.method(Date,'now',()=>now)
  for (const result of [{text:''},{isError:true},{text:'7 button\n7 link'},
    {text:'7 button\n'+'a'.repeat(262145)},{}]) {
    api.get_app_state(target)
    api.click(target)
    raw.get_app_state = () => result
    api.get_app_state(target)
    raw.get_app_state = state
    api.get_app_state(target)
  }
  api.click(target)
  now += 10001
  api.get_app_state(target)
  now -= 100
  api.click(target)
  api.get_app_state(target)
  assert.ok(rows().every(x=>!x.readback))
})

test('failed writes cannot create dangling references', t => {
  const {stats,rows,observations,coverage} = evidence(t)
  const api = record({get_app_state:state,click:()=>({})})
  const file = observations+readdirSync(coverage)[0]+'l'
  mkdirSync(observations,{recursive:true,mode:0o700})
  symlinkSync(coverage,file)
  api.get_app_state(target)
  unlinkSync(file)
  api.click(target)
  api.get_app_state(target)
  assert.ok(rows().every(x=>!x.readback && !x.beforeSeq))
  assert.equal(stats()[0].dropped,1)
})

test('sandbox with no process global uses request metadata and preserves arbitrary thenables', t => {
  const {stats,rows} = evidence(t)
  const original = globalThis.process
  const prev = globalThis.nodeRepl
  const answer = {get then(){throw Error('PRIVATE')}}
  try {
    globalThis.process = undefined
    globalThis.nodeRepl = {requestMeta:{threadId:'PRIVATE.thread',sessionId:'PRIVATE.session'}}
    const api = record({get_app_state:state,click:()=>answer})
    api.get_app_state(target)
    assert.equal(api.click(target),answer)
    api.get_app_state(target)
  } finally {
    globalThis.process = original
    globalThis.nodeRepl = prev
  }
  assert.equal(stats()[0].codexThreadHash,createHash('sha256').update('PRIVATE.thread').digest('hex'))
  assert.equal(rows().length,3)
})

test('response getters and proxy traps remain untouched and cannot supply state', t => {
  const {rows,stats} = evidence(t)
  let touched = 0
  const getter = {get text() { touched++; return '7 button PRIVATE' }}
  const proxy = new Proxy({}, {get(){ touched++ }, getOwnPropertyDescriptor(){ touched++ }})
  const raw = {get_app_state:()=>getter, click:()=>proxy}
  const api = record(raw)
  assert.equal(api.get_app_state(target),getter)
  assert.equal(api.click(target),proxy)
  raw.get_app_state = state
  api.get_app_state(target)
  assert.equal(touched,0)
  assert.equal(stats()[0].metadataErrors,1)
  assert.ok(rows().every(x=>!x.readback))
})

test('recording never consumes a dynamic click target before the provider', t => {
  const {rows,stats} = evidence(t)
  let reads = 0
  const args = {app:target.app, get element_index() { return ++reads === 1 ? 7 : 8 }}
  const api = record({get_app_state:state, click:input => input.element_index})
  api.get_app_state(target)
  assert.equal(api.click(args),7)
  api.get_app_state(target)
  assert.equal(reads,1)
  assert.equal(stats()[0].dropped,1)
  assert.ok(rows().every(row => !row.readback))
})

test('argument getters and proxy traps are left to the provider', t => {
  const {stats} = sandbox(t)
  let touched = 0
  const api = record({scroll:input => input, click:input => input})
  const app = {get app() { touched++; return 'PRIVATE' }}
  const direction = {app:target.app, get direction() { touched++; return 'up' }}
  const proxy = new Proxy(target, {
    get() { touched++ }, getOwnPropertyDescriptor() { touched++ }, getPrototypeOf() { touched++ }
  })
  const inherited = Object.create({get element_index() { touched++; return 7 }})
  for (const input of [app,proxy,inherited]) assert.equal(api.click(input),input)
  assert.equal(api.scroll(direction),direction)
  assert.equal(touched,0)
  assert.equal(stats()[0].dropped,4)
  assert.equal(stats()[0].metadataErrors,4)
})

test('a call the host kills leaves its method and start time in the snapshot', async t => {
  const {root} = sandbox(t)
  let resolve
  const api = record({list_apps:() => new Promise(r => { resolve = r }), click:async () => ({})})
  const waiting = api.list_apps()
  await new Promise(r => setTimeout(r, 400))
  const dir = root+'/.godspeed/coverage/sky/'
  const read = () => JSON.parse(readFileSync(dir+readdirSync(dir).find(f => f.endsWith('.json')), 'utf8'))
  assert.equal(read().pending, 1)
  assert.equal(read().open.length, 1)
  assert.equal(read().open[0].method, 'list_apps')
  assert.ok(read().open[0].time <= Date.now())
  resolve([])
  await waiting
  assert.deepEqual(read().open, [])
})

test('failures keep a closed label and never their text', async t => {
  const {root} = sandbox(t)
  const messages = [
    ['server error -10005: timeoutReached', 'timeout'], ['Ambiguous app identifier: Secret', 'ambiguous_app'],
    ['keyNotFound(",") Secret', 'key_not_found'], ['The user changed Secret', 'user_changed'], ['Secret went wrong', 'other']]
  let next
  const api = record({click:async () => { throw Error(next) }})
  for (const [message] of messages) { next = message; await assert.rejects(api.click({app:'Secret'})) }
  const dir = root+'/.godspeed/observations/codex/'
  const data = readFileSync(dir+readdirSync(dir)[0], 'utf8')
  assert.ok(!data.includes('Secret'))
  const rows = data.trim().split('\n').map(line => JSON.parse(line))
  assert.deepEqual(rows.map(row => row.error), messages.map(([, label]) => label))
  assert.equal(rows[0].outcome, 'timeout')
})

test('names of controls are saved only when a person turned it on, and never for private apps or typed text', async t => {
  const {root} = sandbox(t)
  const text = ['1 button Plan', '2 button (disabled) Description: Arrange, Help: secret help', '3 button Meet Someone at secret place 12:30',
    '4 text field secret value', '5 toggle button Description: Lock, Value: Off', '6 button 0612345678', '7 row secret row'].join('\n')
  const raw = {get_app_state:async () => ({text}), click:async () => ({}), press_key:async () => ({}), type_text:async () => ({}), paste:async () => ({})}
  const run = async app => {
    const api = record(Object.assign(Object.create(null), raw))
    for (let index = 1; index <= 7; index++) {
      await api.get_app_state({app})
      await api.click({app, element_index:index})
    }
    for (const key of ['super+K', 'Return', 'a', 'shift+A', 'cmd+shift+p', 'secret'])
      await api.press_key({app, key})
    await api.type_text({app, text:'secret text'})
    await api.paste({app, text:'secret paste'})
  }
  const read = () => {
    const dir = root+'/.godspeed/observations/codex/'
    return readdirSync(dir).map(name => readFileSync(dir+name, 'utf8')).join('')
  }
  await run('PURE')
  assert.ok(!read().includes('PURE') && !read().includes('Plan') && !read().includes('super'))
  writeFileSync(root+'/.godspeed/recording.json', '{"controls":true}')
  await run('Snapchat')
  assert.ok(!/snapchat/i.test(read()) && !read().includes('Plan'))
  await run('PURE')
  const data = read()
  assert.ok(!data.includes('secret') && !data.includes('0612345678'))
  const rows = data.trim().split('\n').map(line => JSON.parse(line)).filter(row => row.appName === 'PURE')
  assert.deepEqual(rows.filter(row => row.method === 'click').map(row => row.control?.name),
    ['Plan', 'Arrange', undefined, undefined, 'Lock', undefined, undefined])
  assert.deepEqual(rows.filter(row => row.method === 'press_key').map(row => row.key),
    ['super+k', 'return', 'character', 'character', 'super+shift+p', 'character'])
  assert.deepEqual(rows.filter(row => ['type_text','paste'].includes(row.method)).map(row => row.chars), [11, 12])
})
