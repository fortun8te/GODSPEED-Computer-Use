import {appendFileSync, mkdirSync, readFileSync, lstatSync, chmodSync, constants, renameSync, writeFileSync, unlinkSync, openSync, closeSync} from 'node:fs'
import {randomUUID, randomBytes, createHmac, createHash} from 'node:crypto'
import {homedir} from 'node:os'
import {types} from 'node:util'

const wrapped = new WeakMap()
// Only adjacent, non-overlapping calls in the same wrapper may share evidence.
// The serial is process-local and never persisted. No extra Sky calls or retries.
let serial = 0, active = 0
const freshness = 10000
function fresh(prior, call, now) {
  return prior && prior.call === call - 1 && now >= prior.at && now - prior.at <= freshness
}
// Do not call getters on provider results, including timeout and error objects.
function field(value, key) {
  if (value == null || types.isProxy(value)) return
  const descriptor = Object.getOwnPropertyDescriptor(value, key)
  if (descriptor && !Object.hasOwn(descriptor, 'value')) throw Error()
  return descriptor?.value
}
// Reading a getter can change the target Sky receives. Skip uncertain metadata.
function argument(value, key) {
  for (let depth = 0; value != null; depth++, value = Object.getPrototypeOf(value)) {
    if (depth >= 8 || types.isProxy(value)) throw Error()
    if (Object.hasOwn(value, key)) return field(value, key)
  }
}
function timedOut(value) {
  try {
    const code = field(value, 'code')
    return field(value, 'name') === 'TimeoutError' || code === 'ETIMEDOUT' ||
      code === 'ERR_TIMEOUT' || field(value, 'timedOut') === true || /timeoutReached/.test(messageOf(value))
  } catch { return false }
}
function messageOf(value) {
  const text = field(value, 'message')
  return typeof text === 'string' ? text.slice(0, 2000) : ''
}
// Store which kind of failure it was, never its text: a message can hold app names and contents.
const errorKinds = [
  ['timeout', /timeoutReached|timed? ?out/i],
  ['ambiguous_app', /ambiguous app/i],
  ['app_not_found', /app(lication)? not found|no (running )?app/i],
  ['key_not_found', /keyNotFound/],
  ['capture_failed', /ScreenCaptureKit|SCStreamError/i],
  ['user_changed', /user (has )?changed/i],
  ['approval', /approv|confirm|permission/i],
  ['stale_element', /element.*(not found|invalid|stale)|invalid element/i],
]
function errorKind(value) {
  try {
    if (timedOut(value)) return 'timeout'
    const text = typeof value === 'string' ? value.slice(0, 2000) : messageOf(value)
    return errorKinds.find(([, pattern]) => pattern.test(text))?.[0] ?? 'other'
  } catch { return 'other' }
}
const methods = new Set('click drag get_app_state list_apps paste perform_secondary_action press_key scroll select_text set_value type_text'.split(' '))
const rolePattern = /^[ \t]*\[?(\d+)\]?[: ]+[ \t]*(button|text field|group|window|link|row|table|menu item|check box|scroll area|image|slider|text area|list)\b/gim
// Names of controls are saved only after a person turned that on, and never for apps that show private or web content.
const privateApps = /snap|whats ?app|telegram|messages|mobilesms|signal|discord|slack|messenger|instagram|mail|outlook|spark|photos|facetime|contacts|notes|password|keychain|bitwarden|bank|bunq|revolut|wallet|health|iphone|mirroring|chrome|safari|firefox|ardia|arc\b|brave|edge|browser/i
const controlPattern = /^[ \t]*\[?(\d+)\]?[: ]+[ \t]*((?:toggle |menu |radio |pop ?up )?button|check ?box|menu item|tab|slider)\b(?: \([a-z, ]*\))*[ \t]*([^\n]*)/gim
const namedKeys = new Set('return enter kp_enter tab escape esc space backspace delete up down left right home end prior next page_up page_down pageup pagedown'.split(' '))
function recordsControls(base) {
  try { return JSON.parse(readFileSync(base+'/recording.json', 'utf8')).controls === true } catch { return false }
}
function controlName(rest) {
  // "Send, ID: x" or "Description: Send, Help: x". A long or odd name is more likely content than a control's name.
  const text = (/^Description: /.test(rest) ? rest.slice(13) : /^[A-Z][A-Za-z ]*: /.test(rest) ? '' : rest)
    .split(/, (?:[A-Z][A-Za-z ]*: )/)[0].trim()
  return text && text.length <= 40 && text.split(/\s+/).length <= 5 && /^[\p{L}\p{N} &+'’…\/().-]+$/u.test(text) &&
    !/\d{3}/.test(text) && !/[\p{L}\p{N}_-]{24}/u.test(text) ? text : undefined
}
// A plain character is something being typed. Only shortcuts and named keys say how a control was reached.
function keyName(value) {
  if (typeof value !== 'string' || value.length > 32) return
  const key = value.toLowerCase().replace(/\b(?:cmd|command|meta)\b/g, 'super').replace(/\boption\b/g, 'alt').replace(/\bcontrol\b/g, 'ctrl')
  const parts = key.split('+')
  const last = parts.pop() || '+'
  const modifiers = parts.filter(Boolean)
  if (!modifiers.every(part => ['super','ctrl','alt','shift'].includes(part))) return 'other'
  if (namedKeys.has(last) || /^f\d{1,2}$/.test(last)) return key
  return modifiers.some(part => part !== 'shift') && /^(?:[a-z0-9]|[^\s\w]|[a-z]{4,12})$/.test(last) ? key : 'character'
}
const flags = constants.O_WRONLY | constants.O_APPEND | constants.O_CREAT | constants.O_NOFOLLOW
const limit = 20 * 1024 * 1024

function privateDirectory(base, parent, leaf) {
  for (const path of [base, base+'/'+parent, base+'/'+parent+'/'+leaf]) {
    try { mkdirSync(path, {mode:0o700}) } catch (e) { if (e.code !== 'EEXIST') throw e }
    const stat = lstatSync(path)
    if (!stat.isDirectory() || stat.uid !== lstatSync(homedir()).uid) throw Error()
    if (path !== base && (stat.mode & 0o777) !== 0o700) chmodSync(path, 0o700)
  }
}

function sessionHash(name) {
  try {
    const meta = globalThis.nodeRepl?.requestMeta
    const value = globalThis.process?.env?.[name] ?? (name === 'CODEX_THREAD_ID'
      ? meta?.threadId : name === 'CODEX_SESSION_ID' ? meta?.sessionId : undefined)
    if (value) return createHash('sha256').update(value).digest('hex')
  } catch {}
}

export function record(sky) {
  if (wrapped.has(sky)) return wrapped.get(sky)
  const base = homedir()+'/.godspeed'
  const stem = randomUUID()
  const file = base+'/observations/codex/'+stem+'.jsonl'
  const coverage = base+'/coverage/sky/'+stem+'.json'
  const stats = {schema:1, invoked:0, saved:0, dropped:0, uncovered:0, pending:0,
    actions:0, incomplete:0, paired:0, timeouts:0, failed:0, unknown:0, verified:0,
    errors:0, writeErrors:0, metadataErrors:0, coverageErrors:0, startedAt:Date.now(),
    t3ThreadHash:sessionHash('T3CODE_THREAD_ID'), codexThreadHash:sessionHash('CODEX_THREAD_ID'),
    codexSessionHash:sessionHash('CODEX_SESSION_ID')}
  const named = recordsControls(base)
  // What is still running. If the host kills the kernel mid-call, this is the only trace of that call.
  const open = new Map()
  let observationsReady = false, coverageReady = false, timer
  function snapshot() {
    try { clearTimeout(timer) } catch {}
    timer = undefined
    const tmp = coverage+'.tmp'
    let created = false
    try {
      if (!coverageReady) privateDirectory(base, 'coverage', 'sky')
      coverageReady = true
      const fd = openSync(tmp, 'wx', 0o600)
      created = true
      try { writeFileSync(fd, JSON.stringify({...stats, open:[...open.values()].slice(0, 16), updatedAt:Date.now()})+'\n') }
      finally { closeSync(fd) }
      renameSync(tmp, coverage)
    } catch {
      if (created) try { unlinkSync(tmp) } catch {}
      coverageReady = false
      if (++stats.coverageErrors === 1) try { console.warn('Godspeed Sky coverage unavailable') } catch {}
    }
  }
  snapshot()

  const apps = new Map(), key = randomBytes(32)
  let seq = 0, nextApp = 0, bytes = 0
  function sameSession() {
    return stats.t3ThreadHash === sessionHash('T3CODE_THREAD_ID') &&
      stats.codexThreadHash === sessionHash('CODEX_THREAD_ID') &&
      stats.codexSessionHash === sessionHash('CODEX_SESSION_ID')
  }
  function begin(method, args, call) {
    const name = argument(args, 'app')
    const id = createHmac('sha256', key).update(typeof name === 'string' ? name : '').digest('hex')
    const app = apps.get(id) ?? {id:nextApp++}
    apps.delete(id)
    if (apps.size >= 32) apps.delete(apps.keys().next().value)
    apps.set(id, app)
    const index = argument(args, 'element_index')
    const row = {seq:++seq, time:Date.now(), method, app:app.id, ok:false}
    const read = method === 'get_app_state'
    const action = !read && method !== 'list_apps'
    const open = named && typeof name === 'string' && name.length <= 80 && !privateApps.test(name)
    if (open) {
      row.appName = name
      if (method === 'press_key') row.key = keyName(argument(args, 'key'))
      if (method === 'paste' || method === 'type_text') {
        const text = argument(args, 'text')
        if (typeof text === 'string') row.chars = text.length
      }
    }
    const scoped = typeof name === 'string' && name.trim().length > 0 && sameSession()
    const prior = scoped && active === 1 && fresh(app.last, call, row.time) ? app.last : undefined
    app.last = undefined
    if (action && prior?.roles) row.beforeSeq = prior.seq
    if (action && Number.isSafeInteger(index) && index >= 0) {
      row.index = index
      row.role = prior?.roles?.get(index)
      if (open) row.control = prior?.controls?.get(index)
    }
    if (method === 'click') row.target = index != null ? 'element' : 'point'
    if (method === 'scroll') {
      const direction = argument(args, 'direction')
      if (['up','down','left','right'].includes(direction)) row.direction = direction
    }
    return {row, app, read, action, prior, scoped, open}
  }

  function save(row) {
    row.ms = Date.now() - row.time
    const line = JSON.stringify(row)+'\n'
    const size = Buffer.byteLength(line)
    if (bytes + size > limit) { stats.dropped++; return }
    try {
      if (!observationsReady) privateDirectory(base, 'observations', 'codex')
      observationsReady = true
      appendFileSync(file, line, {mode:0o600, flag:flags})
      bytes += size
      stats.saved++
      return true
    } catch {
      stats.dropped++
      observationsReady = false
      if (++stats.writeErrors === 1) try { console.warn('Godspeed observation write unavailable') } catch {}
    }
  }

  function invoke(method, fn, args) {
    const call = ++serial
    active++
    const isolated = active === 1
    stats.invoked++
    stats.pending++
    // Coalesce overlapping calls. A hung call should still be visible as pending.
    if (timer == null) try { timer = setTimeout(snapshot, 250); timer?.unref?.() } catch {}
    const known = methods.has(method)
    open.set(call, {method:known ? method : 'other', time:Date.now()})
    let observation
    if (known) {
      try { observation = begin(method, args[0], call) }
      catch { stats.metadataErrors++; apps.clear() }
    } else {
      // Future methods can change the view. Never serialize their names, arguments or output.
      apps.clear()
    }

    function finish(failed, result) {
      stats.pending--
      open.delete(call)
      let ok = !failed
      try {
        if (known && !failed) ok = field(result,'isError') !== true && !field(result,'error') &&
          field(result,'ok') !== false && field(result,'success') !== false
        if (!known) stats.uncovered++
        else if (!observation) stats.dropped++
        else {
          const {row, app, read, action, prior, scoped, open} = observation
          const timeout = timedOut(result) || (!failed && !ok && timedOut(field(result,'error')))
          if (timeout) ok = false
          row.ok = ok
          if (!ok) row.error = timeout ? 'timeout' : errorKind(failed ? result : field(result, 'error') || result)
          const now = Date.now()
          const valid = () => !types.isProxy(result) && scoped && isolated && active === 1 && call === serial && sameSession() &&
            now >= row.time && now - row.time <= freshness
          let next
          if (action) {
            // Even an explicit successful return or changed tree cannot verify the user's goal.
            row.outcome = timeout ? 'timeout' : !ok ? 'failed' : 'unknown'
            row.verification = 'unverified'
            if (ok && valid() && prior?.roles && fresh(prior, call, now)) {
              next = {seq:row.seq, call, at:now, before:prior}
            }
          }
          if (ok && read) {
            const text = field(result,'text')
            if (typeof text === 'string') {
              const roles = new Map()
              let partial = text.length > 262144
              for (const match of text.slice(0, 262144).matchAll(rolePattern)) {
                const n = Number(match[1])
                if (!Number.isSafeInteger(n) || roles.has(n)) { partial = true; continue }
                if (roles.size >= 512) { partial = true; break }
                roles.set(n, match[2].toLowerCase())
              }
              row.roles = [...roles]
              row.partial = partial || !roles.size
              let controls
              if (open) {
                row.chars = text.length
                controls = new Map()
                for (const match of text.slice(0, 262144).matchAll(controlPattern)) {
                  const n = Number(match[1])
                  if (controls.size >= 512) break
                  if (Number.isSafeInteger(n) && !controls.has(n)) controls.set(n, {role:match[2].toLowerCase(), name:controlName(match[3])})
                }
              }
              if (valid() && roles.size) {
                next = {seq:row.seq, call, at:now, roles, partial, controls}
                if (prior?.before && fresh(prior, call, now) && now >= prior.before.at &&
                    now - prior.before.at <= freshness && !partial && !prior.before.partial) {
                  const before = prior.before.roles
                  // Append the relationship on the read itself. Without this record the action is incomplete.
                  row.readback = {actionSeq:prior.seq, beforeSeq:prior.before.seq,
                    structure:roles.size !== before.size || row.roles.some(([i,r]) => before.get(i) !== r)
                      ? 'changed' : 'unchanged', verification:'unverified'}
                }
              }
            }
          }
          if (save(row)) {
            if (action) {
              stats.actions++
              stats.incomplete++
              if (timeout) stats.timeouts++
              else if (!ok) stats.failed++
              else stats.unknown++
            }
            if (row.readback) { stats.paired++; stats.incomplete-- }
            if (next && valid()) app.last = next
          }
        }
      } catch { stats.metadataErrors++; stats.dropped++ }
      finally { active-- }
      if (!ok) stats.errors++
      if (!stats.pending || !timer) snapshot()
    }

    let result
    try { result = Reflect.apply(fn, sky, args) }
    catch (error) { finish(true, error); throw error }
    // Return the original value or promise. Never await arbitrary user-defined thenables.
    if (types.isPromise(result)) {
      try { Promise.prototype.then.call(result, value => finish(false, value), error => finish(true, error)) }
      catch { active--; stats.pending--; open.delete(call); stats.dropped++; stats.metadataErrors++; snapshot() }
    } else finish(false, result)
    return result
  }

  const cache = new Map()
  const api = new Proxy(Object.create(sky), {
    get(target, prop) {
      const value = Reflect.get(target, prop, sky)
      if (typeof prop !== 'string' || typeof value !== 'function' || prop === 'then' ||
          prop === 'constructor' || Object.hasOwn(Object.prototype, prop)) return value
      const prior = cache.get(prop)
      if (prior?.fn === value) return prior.call
      const call = (...args) => invoke(prop, value, args)
      cache.set(prop, {fn:value, call})
      return call
    }
  })
  wrapped.set(sky, api)
  wrapped.set(api, api)
  return api
}
