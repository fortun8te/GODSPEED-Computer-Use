import {appendFileSync, mkdirSync, lstatSync, chmodSync, constants} from 'node:fs'
import {randomUUID, randomBytes, createHmac} from 'node:crypto'
import {homedir} from 'node:os'

const wrapped = new WeakMap()
const methods = 'click drag get_app_state list_apps paste perform_secondary_action press_key scroll select_text set_value type_text'
const rolePattern = /^[ \t]*\[?(\d+)\]?[: ]+[ \t]*(button|text field|group|window|link|row|table|menu item|check box|scroll area|image|slider|text area|list)\b/gim

export function record(sky) {
  if (wrapped.has(sky)) return wrapped.get(sky)
  const root = homedir()+'/.godspeed/observations'
  const dir = root+'/codex'
  const file = dir+'/'+randomUUID()+'.jsonl'
  let writable = false
  try {
    for (const path of [root, dir]) {
      mkdirSync(path, {recursive:true, mode:0o700})
      if (!lstatSync(path).isDirectory()) throw Error()
      chmodSync(path, 0o700)
    }
    writable = true
  } catch { console.warn('Godspeed observation directory unavailable') }

  const apps = new Map(), key = randomBytes(32)
  const api = Object.create(sky)
  let seq = 0, nextApp = 0, bytes = 0
  for (const method of methods.split(' ')) {
    if (typeof sky[method] !== 'function') continue
    Object.defineProperty(api, method, {value:async function(args) {
      const id = createHmac('sha256', key).update(typeof args?.app === 'string' ? args.app : '').digest('hex')
      const app = apps.get(id) ?? {id:nextApp++}
      apps.delete(id)
      if (apps.size >= 32) apps.delete(apps.keys().next().value)
      apps.set(id, app)
      const start = Date.now(), index = args?.element_index
      const row = {seq:++seq, time:start, method, app:app.id, ok:false}
      if (Number.isSafeInteger(index)) {
        row.index = index
        row.role = app.roles?.get(index)
      }
      if (method === 'click') row.target = index != null ? 'element' : 'point'
      if (method === 'scroll' && ['up','down','left','right'].includes(args?.direction)) row.direction = args.direction
      // Only a successful read newer than every intervening call can label a target.
      app.latest = row.seq
      app.roles = undefined
      try {
        const result = await sky[method](args)
        row.ok = result?.isError !== true && !result?.error
        if (row.ok && method === 'get_app_state' && typeof result?.text === 'string') {
          const roles = new Map()
          for (const match of result.text.slice(0, 262144).matchAll(rolePattern)) {
            const n = Number(match[1])
            if (Number.isSafeInteger(n)) roles.set(n, match[2].toLowerCase())
            if (roles.size >= 512) break
          }
          if (app.latest === row.seq) app.roles = roles
          row.roles = [...roles]
        }
        return result
      } finally {
        row.ms = Date.now() - start
        if (writable) try {
          const line = JSON.stringify(row)+'\n'
          bytes += Buffer.byteLength(line)
          if (bytes > 20*1024*1024) throw Error()
          appendFileSync(file, line, {mode:0o600, flag:constants.O_WRONLY|constants.O_APPEND|constants.O_CREAT|constants.O_NOFOLLOW})
        } catch {
          writable = false
          console.warn('Godspeed observation write unavailable')
        }
      }
    }})
  }
  wrapped.set(sky, api)
  wrapped.set(api, api)
  return api
}
