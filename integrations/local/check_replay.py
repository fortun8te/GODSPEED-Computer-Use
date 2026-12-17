"""Local, synthetic HTTP regression test for the staged or installed helper."""
from pathlib import Path
import sys,collections
sys.path.insert(0,str(Path(__file__).resolve().parent))
from check_live import check,request,decide,cases


def validate(port):
    check(port)
    body={"goal":'Click "Settings"', "screen":"42 button Settings\n91 button System", "options":[{"id":"42","text":"Settings"},{"id":"91","text":"System"}]}
    assert set(request(port,'/choose',body)['probs'])=={'42','91','none'}
    def run(rows):
        totals=collections.Counter()
        for i,(b,z) in enumerate(rows):
            result=request(port,'/choose',b)
            pred=decide(result['probs'])
            totals[result['model']]+=1
            if pred!=z:print(i,pred,z,b['goal'])
            totals['correct' if pred==z else 'abstain' if pred=='none' else 'wrong']+=1
        print(totals,flush=True)
        return totals
    group=run([(b,z) for split,b,z in cases()])
    assert group["wrong"] == 0 and group["correct"] >= 58
    checks=[
      ('Navigate to the network settings','Network',True),
      ('Show my notifications preferences','Notifications',True),
      ('Open the battery status pane','Battery',True),
      ('Show the printer overview','Printer',True),
      ('Go to the language preferences','Language',True),
      ('Toon de muis instellingen','Muis',True),
      ('Ga naar het toetsenbord','Toetsenbord',True),
      ('Toon mijn scherm instellingen','Scherm',True),
      ('Open speaker preferences','Speaker invoices',False),
      ('Show my mouse speed','Mouse shop',False),
      ('Show my sound preferences','Sound FAQ',False),
      ('Open the keyboard section','Keyboard returns',False),
      ('Never show the battery panel','Battery',False),
      ('Ga niet naar de meldingen','Meldingen',False),
      ('Show the language settings','Language manual',False),
      ('Open storage settings','Storage receipts',False)]
    rows=[]
    for i,(goal,label,ok) in enumerate(checks):
        names=[label,'Open','Next']
        k=(i+1)%3
        names[0],names[k]=names[k],names[0]
        b=dict(goal=goal,screen='Window: Options\n'+'\n'.join(f'{j} button {s}' for j,s in enumerate(names))+'\n9 scroll area Options',
               done_when='Options visible',history='',options=[dict(id=chr(97+j),text=f'click "{s}"') for j,s in enumerate(names)]+[dict(id='d',text='scroll down')])
        rows.append((b,chr(97+k) if ok else 'none'))
    assert run(rows)["correct"] == len(rows)
if __name__=="__main__":validate(int(sys.argv[1]))
