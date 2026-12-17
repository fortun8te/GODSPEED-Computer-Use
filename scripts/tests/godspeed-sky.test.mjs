import {test} from 'node:test'
import assert from 'node:assert/strict'
import {mkdtempSync, readdirSync, readFileSync, rmSync, statSync} from 'node:fs'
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
