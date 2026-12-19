"""Build the README's wide hero (hero.webp) from the Kobo recording (hero.gif).

    python3 .github/readme/hero.py

Needs Pillow. The recording is split into three steps shown side by side. The
step being played is at full strength and the others are faded, then all three
hold together before the loop restarts.

WebP rather than GIF because it keeps partial transparency: faded panels and
anti-aliased captions then sit cleanly on both GitHub's light and dark themes.
"""

from pathlib import Path

from PIL import Image, ImageDraw, ImageFont, ImageSequence

HERE = Path(__file__).parent
SOURCE = HERE / "hero.gif"
OUTPUT = HERE / "hero.webp"

# Recording frame indexes for each step, in play order.
STEPS = [
    ("1  Explain a character", [0, 1, 2, 3]),
    ("2  No spoilers past your page", [4, 5]),
    ("3  Chat about a passage", [6, 7, 8, 9]),
]

PANEL_WIDTH = 400
GAP = 44
CAPTION_HEIGHT = 56
# GitHub's muted text colour reads on both its light and dark backgrounds.
CAPTION_COLOUR = (132, 141, 151)
PENDING = 0.28
DONE = 0.6
FINAL_HOLD_MS = 2600
FONT = ("/System/Library/Fonts/Avenir Next.ttc", 0)
FONT_FALLBACKS = ["DejaVuSans.ttf", "Arial.ttf"]


def load_font(size):
    try:
        return ImageFont.truetype(FONT[0], size, index=FONT[1])
    except OSError:
        for name in FONT_FALLBACKS:
            try:
                return ImageFont.truetype(name, size)
            except OSError:
                continue
    return ImageFont.load_default(size)


def faded(image, strength):
    if strength >= 1:
        return image
    alpha = image.getchannel("A").point(lambda a: int(a * strength))
    out = image.copy()
    out.putalpha(alpha)
    return out


def main():
    gif = Image.open(SOURCE)
    frames, durations = [], []
    for frame in ImageSequence.Iterator(gif):
        durations.append(frame.info.get("duration", 100))
        frames.append(frame.convert("RGBA"))

    scale = PANEL_WIDTH / frames[0].width
    panel_height = round(frames[0].height * scale)
    panels = [f.resize((PANEL_WIDTH, panel_height), Image.LANCZOS) for f in frames]

    width = PANEL_WIDTH * len(STEPS) + GAP * (len(STEPS) - 1)
    height = CAPTION_HEIGHT + panel_height
    font = load_font(26)

    captions = []
    for label, _ in STEPS:
        caption = Image.new("RGBA", (PANEL_WIDTH, CAPTION_HEIGHT), (0, 0, 0, 0))
        ImageDraw.Draw(caption).text(
            (PANEL_WIDTH / 2, CAPTION_HEIGHT / 2 - 4),
            label,
            font=font,
            fill=CAPTION_COLOUR + (255,),
            anchor="mm",
        )
        captions.append(caption)

    def compose(shown, strengths):
        canvas = Image.new("RGBA", (width, height), (0, 0, 0, 0))
        for i, (frame, strength) in enumerate(zip(shown, strengths)):
            x = i * (PANEL_WIDTH + GAP)
            canvas.alpha_composite(faded(captions[i], strength), (x, 0))
            canvas.alpha_composite(faded(panels[frame], strength), (x, CAPTION_HEIGHT))
        return canvas

    out_frames, out_durations = [], []
    for active, (_, indexes) in enumerate(STEPS):
        for index in indexes:
            shown, strengths = [], []
            for i, (_, other) in enumerate(STEPS):
                if i < active:
                    shown.append(other[-1])
                    strengths.append(DONE)
                elif i == active:
                    shown.append(index)
                    strengths.append(1)
                else:
                    shown.append(other[0])
                    strengths.append(PENDING)
            out_frames.append(compose(shown, strengths))
            out_durations.append(durations[index])

    out_frames.append(compose([s[-1][-1] for s in STEPS], [1] * len(STEPS)))
    out_durations.append(FINAL_HOLD_MS)

    out_frames[0].save(
        OUTPUT,
        save_all=True,
        append_images=out_frames[1:],
        duration=out_durations,
        loop=0,
        quality=88,
        method=6,
    )
    print(f"{OUTPUT} {width}x{height}, {OUTPUT.stat().st_size // 1024} KiB")


if __name__ == "__main__":
    main()
