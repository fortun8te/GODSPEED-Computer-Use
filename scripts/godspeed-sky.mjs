import {appendFileSync, mkdirSync, lstatSync, chmodSync, constants} from 'node:fs'
import {randomUUID} from 'node:crypto'
import {homedir} from 'node:os'
const wrapped = new WeakSet()
export function record(sky) {
 if(wrapped.has(sky)) return sky
 const root = homedir()+'/.godspeed/observations'
 const dir = root+'/codex'
 const file = dir+'/'+randomUUID()+'.jsonl'
 let writable = false
 try {
   mkdirSync(root,{recursive:true,mode:0o700})
   if(!lstatSync(root).isDirectory()) throw Error()
   mkdirSync(dir,{recursive:true,mode:0o700})
   if(!lstatSync(dir).isDirectory()) throw Error()
   chmodSync(dir,0o700)
   writable = true
 } catch { console.warn('Godspeed observation directory unavailable') }
 const apps = new Map(), states = new Map()
 const api = Object.create(sky)
 let seq=0
 for(const method of 'click drag get_app_state list_apps paste perform_secondary_action press_key scroll select_text set_value type_text'.split(' ')){
 Object.defineProperty(api,method,{value:async function(args){
 const app=args?.app
 if(!apps.has(app)) apps.set(app,apps.size)
 const start=Date.now(), index=args?.element_index
 const row={seq:++seq,time:start,method,app:apps.get(app),ok:false}
 if(Number.isSafeInteger(index)){
 row.index=index
 row.role=states.get(app)?.get(index)
 }
 if(method==='click') row.target=index!=null?'element':'point'
 if(method==='scroll' && ['up','down','left','right'].includes(args?.direction)) row.direction=args.direction
 try{
 const result=await sky[method](args)
 row.ok=result?.isError!==true && !result?.error
 if(method==='get_app_state'){
 const roles=new Map()
 for(const m of (result?.text||'').matchAll(/^\s*\[?(\d+)\]?[: ]+\s*(button|text field|group|window|link|row|table|menu item|check box|scroll area|image|slider|text area|list)\b/gim)) roles.set(+m[1],m[2].toLowerCase())
 states.set(app,roles)
 row.roles=[...roles]
 }
 return result
 }finally{
 row.ms=Date.now()-start
 if(writable) try{appendFileSync(file,JSON.stringify(row)+'\n',{mode:0o600,flag:constants.O_WRONLY|constants.O_APPEND|constants.O_CREAT|constants.O_NOFOLLOW})}catch{console.warn('Godspeed observation write failed')}
 }
 }})
 }
 wrapped.add(api)
 return api
}
