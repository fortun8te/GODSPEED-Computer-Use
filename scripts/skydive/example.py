"""Example offline adapter. Accept synthetic export on stdin and emit one prediction per line."""
import json
import re
import sys
import time

# A separate toy implementation for exercising the wire contract. No AX APIs.
forms = [(re.compile(pattern, re.IGNORECASE), op) for pattern, op in (
    (r"switch on (.+)", "turnOn"), (r"switch off (.+)", "turnOff"),
    (r"set (.+) to on", "turnOn"), (r"set (.+) to off", "turnOff"),
    (r"schakel (.+) in", "turnOn"), (r"schakel (.+) uit", "turnOff"))]

for line in sys.stdin:
    row = json.loads(line)
    start = time.monotonic_ns()
    goal = row.pop('goal')
    row.update(revision='sample-v1', operation=None, label=None, confidence=0, runnerUp=0)
    for pattern, operation in forms:
        match = pattern.fullmatch(goal)
        if match and not re.search(r'\b(and|then|not|niet|en|except|unless)\b',match[1],re.I):
            row.update(operation=operation,label=match[1],confidence=1)
            break
    row['ms'] = (time.monotonic_ns()-start)/1e6
    print(json.dumps(row,ensure_ascii=False))
