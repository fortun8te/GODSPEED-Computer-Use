# A Skydive of our own: design note

A note for later. Nothing here is built. The goal: you say something, and the first change on screen comes in well under a second.

Two ideas come from [TerpPilot](https://github.com/OnlyTerp/TerpPilot) (Apache-2.0). Its half second is a self-reported number that we have not measured.

## 1. Look while the person is still talking

- Start reading when speech starts, not when it ends. One compact `get_app_state` of the front window, plus the list of open apps. A picture only when the window exposes no controls.
- Keep the reading in memory for this one request. Read again just before the first step, because the window may have changed while the person spoke. The existing pinned-window check already refuses a stale plan.
- Nothing is sent before the last word. Looking early is free of side effects, acting early is not.

## 2. Fixed commands without a model

- A short closed list, matched on the final transcript: open an app, switch to a window, press a named button, scroll, go back, undo. The label must match exactly one control. Two matches or none means the model gets it.
- Sending, deleting, buying and signing in are never on this list. The code decides that, not the model.
- They run through the same `batch` tool with a `done_when`, so the reply rules stay the same: refused means nothing was sent, done means read back.

## 3. Run each step while the next is still being written

- The model writes one step per line. A step runs as soon as its line is complete and valid.
- Steps stay in order in one queue per window. A step that stops, or a person who takes over, drops everything not yet sent, and the model hears what did happen.
- A step that needs a yes waits for it and holds the queue. Later lines never overtake it.
- Risk: the model can change its mind halfway. So a running plan may only contain steps that can be undone or that only look. The first step that cannot be undone waits until the whole plan is written.

## How we would know

| Measure | From | To |
| --- | --- | --- |
| First change | last word | first verified change in the window |
| Ten-step job | last word | all ten read back |
| Wrong actions | | 0 on the [task set](../task-set.md) and on planted "approve this" text |

Compare with the normal route on the same machine. Build 2 first: it is small, needs no model and shows whether the first change really feels immediate. Then 1, then 3.
