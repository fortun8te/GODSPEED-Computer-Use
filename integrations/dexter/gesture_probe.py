"""A four-case synthetic input surface. No OS, browser or desktop adapter."""
from dataclasses import dataclass
from io import BytesIO
import json
import math
from pathlib import Path
import time

WIDTH, HEIGHT = 1280, 800


@dataclass
class Surface:
    drag: bool
    reverse: bool
    held: bool = False
    offset: tuple = (0, 0)
    ticks: int = 0

    def __post_init__(self):
        self.center = (960 if self.reverse else 320, 400)
        self.destination = (WIDTH - self.center[0], 400)

    @property
    def instruction(self):
        if self.drag:
            return "Drag the blue square into the green box"
        return "Scroll " + ("up" if self.reverse else "down") + " in the file list"

    def update(self, action):
        if len(action) != 5 or not all(math.isfinite(v) for v in action):
            return "invalid"
        x, y, left, right, scroll = action
        if not (0 <= x < 1 and 0 <= y < 1) or right >= .5:
            return "unsafe"
        x, y = round(x * WIDTH), round(y * HEIGHT)
        if not self.drag:
            if left >= .5:
                return "unexpected_click"
            if abs(scroll) < .5:
                return None
            if not (260 <= x < 1020 and 150 <= y < 720):
                return "outside_list"
            self.ticks = 1 if scroll > 0 else -1
            return "passed" if (self.ticks > 0) == self.reverse else "wrong_direction"
        if abs(scroll) >= .5:
            return "unexpected_scroll"
        if not self.held:
            if left < .5:
                return None
            self.offset = (self.center[0] - x, self.center[1] - y)
            if max(map(abs, self.offset)) > 60:
                return "missed_grab"
            self.held = True
        self.center = (x + self.offset[0], y + self.offset[1])
        if left < .5:
            self.held = False
            # The entire 120 px square must fit inside the 240 px drop target.
            error = max(abs(a-b) for a,b in zip(self.center, self.destination))
            return "passed" if error <= 60 else "missed_drop"
        return None

    def jpeg(self):
        from PIL import Image, ImageDraw, ImageFont
        image = Image.new("RGB", (WIDTH, HEIGHT), "#f5f6f9")
        draw = ImageDraw.Draw(image)
        font = ImageFont.truetype(str(Path("/System/Library/Fonts/Supplemental/Arial.ttf")), 25)
        if self.drag:
            x,y = self.destination
            draw.rectangle((x-120,y-120,x+120,y+120), fill="#e1faeb", outline="#119355", width=6)
            draw.text((x,y), "Drop here", font=font, anchor="mm", fill="#135739")
            x,y = self.center
            draw.rectangle((x-60,y-60,x+60,y+60), fill="#1669eb")
        else:
            draw.text((260,96), "Files", font=font, fill="#223344")
            draw.rectangle((260,150,1019,719), fill="white", outline="#cad1db")
            for i in range(10):
                draw.text((284,165+i*56), f"Document {i+31}.pdf", font=font, fill="#233451")
                draw.line((260,204+i*56,1018,204+i*56),fill="#ddddee")
            draw.rounded_rectangle((1002,342,1014,496),5,fill="#848999")
        buf = BytesIO()
        image.save(buf, format="JPEG", quality=90)
        return buf.getvalue()


def probe(runner, surface, history, limit=14):
    # A virtual clock isolates motor predictions from transport and input dispatch.
    start_task = time.perf_counter()
    history.push(surface.jpeg(), [.5, .5, 0., 0., 0.])
    verdict = None
    durations = []
    transitions = []
    for step in range(limit):
        fire = history.next_fire()
        start = time.perf_counter()
        result = runner.run(fire)
        durations.append(round((time.perf_counter()-start)*1000,3))
        for action in result.actions.tolist():
            was_held = surface.held
            verdict = surface.update(action)
            if was_held != surface.held or verdict:
                transitions.append([step+1, round(action[0]*WIDTH), round(action[1]*HEIGHT), surface.held])
            if verdict:
                break
            history.push(surface.jpeg() if surface.drag and surface.held else None, action)
        if verdict:
            break
        if max(result.task_status[1:]) >= .9:
            verdict = "premature_stop"
            break
    return dict(task=surface.instruction, mirrored=surface.reverse, status=verdict or "budget",
                calls=len(durations), model_ms=round(sum(durations),3),
                elapsed_ms=round((time.perf_counter()-start_task)*1000,3),
                forward_ms=durations, transitions=transitions)


class History:
    """Use the pinned server's frame selection, state padding and click placement."""
    def __init__(self, checkpoint, task):
        from dexter_server.session import ConnectionState
        from dexter_model.episode import format_task_prompt
        self.state = ConnectionState(checkpoint, format_task_prompt(task, "pc", WIDTH, HEIGHT))
        self.state.begin("fixture")
        self.frame_id = 0
        self.hz = checkpoint.control_hz

    def push(self, jpeg, action):
        from dexter_server.session import JpegFrame, Observation
        if jpeg is not None:
            self.frame = JpegFrame.read(jpeg)
        self.state.observe(Observation("fixture", self.frame, action, self.frame_id,
                                       self.frame_id/self.hz, True))
        self.frame_id += 1

    def next_fire(self):
        return self.state.take_call().fire


def run_probes(runner):
    for drag, reverse in ((True, False), (False, False), (False, True), (True, True)):
        surface = Surface(drag,reverse)
        history = History(runner.checkpoint, surface.instruction)
        print(json.dumps(probe(runner, surface, history)),flush=True)
