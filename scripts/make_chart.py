#!/usr/bin/env python3
"""Draws the speed chart in the README from the medians in docs/benchmarks.md: assets/speed-light.svg and speed-dark.svg.

    python scripts/make_chart.py
"""
import pathlib
import re

ROOT = pathlib.Path(__file__).resolve().parents[1]
THEMES = {"light": ("#257de0", "#f47230", "#1f2328", "#59636e", "#d1d9e0"),
          "dark": ("#338ced", "#e76624", "#f0f6fc", "#9198a1", "#3d444d")}
WIDTH, LEFT, BAR, STEP, TOP = 920, 84, 14, 46, 104


def table(text, heading):
    """The first table below a heading: {first word of the row: {column name: seconds}}"""
    lines = text.split(heading, 1)[1].split("\n|", 1)[1].split("\n\n", 1)[0].splitlines()
    cells = [[c.strip().replace("*", "").replace("`", "") for c in line.strip("| ").split("|")] for line in lines]
    number = lambda c: float(m[0]) if (m := re.match(r"[\d.]+(?= s$)", c)) else None
    return {r[0].split()[0]: dict(zip(cells[0][1:], map(number, r[1:]))) for r in cells[2:]}


def bar(x, y, w, color):  # round at the end, square where it starts
    return f'<path d="M{x} {y}h{w - 4:.1f}a4 4 0 0 1 4 4v{BAR - 8}a4 4 0 0 1 -4 4H{x}z" fill="{color}"/>'


def main():
    text = (ROOT / "docs" / "benchmarks.md").read_text(encoding="utf-8")
    build, run = table(text, "## From source files to an .exe"), table(text, "## How fast the resulting programs run")
    names = list(run)
    left = [(n, build[n]["gpu2exe"], build[n]["Microsoft cl /Od"]) for n in names]
    right = [(n, run[n]["gpu2exe"] / run[n]["cl /O2"], run[n]["cl /Od"] / run[n]["cl /O2"]) for n in names]
    height = TOP + STEP * len(names) + 34
    for theme, (blue, orange, ink, soft, line) in THEMES.items():
        o = [f'<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 {WIDTH} {height}" width="{WIDTH}" height="{height}" role="img" '
             f'font-family="Segoe UI, Helvetica, Arial, sans-serif" font-size="13" fill="{ink}">',
             "<title>gpu2exe next to Microsoft's compiler. The numbers are in the tables of the README.</title>"]
        for i, (color, name) in enumerate(((blue, "gpu2exe"), (orange, "Microsoft, not optimized (cl /Od)"))):
            o.append(f'<rect x="{i * 92}" y="4" width="12" height="12" rx="3" fill="{color}"/><text x="{i * 92 + 18}" y="15">{name}</text>')
        for x0, title, sub, rows, show in (
                (0, "Compiling", "Seconds from C files to a finished .exe. Shorter is better.", left, "{:.2f} s"),
                (WIDTH // 2 + 20, "Running the compiled program", "Time compared with Microsoft's optimized build. Shorter is better.", right, "{:.1f}×")):
            x, room = x0 + LEFT, WIDTH // 2 - 20 - LEFT - 52
            scale = room / max(max(r[1:]) for r in rows)
            o.append(f'<text x="{x0}" y="50" font-size="16" font-weight="600">{title}</text><text x="{x0}" y="70" fill="{soft}">{sub}</text>')
            end = TOP + STEP * len(rows) - 8
            for k, (name, *values) in enumerate(rows):
                y = TOP + STEP * k
                o.append(f'<text x="{x - 10}" y="{y + BAR + 5}" text-anchor="end">{name}</text>')
                for j, (v, color) in enumerate(zip(values, (blue, orange))):
                    yy = y + j * (BAR + 2)
                    o.append(bar(x, yy, v * scale, color) + f'<text x="{x + v * scale + 6:.1f}" y="{yy + 11.5}" font-size="12">{show.format(v)}</text>')
            o.append(f'<path d="M{x} {TOP - 6}V{end}" stroke="{line}"/>')
            if x0:
                o.append(f'<path d="M{x + scale:.1f} {TOP - 6}V{end}" stroke="{soft}" stroke-width="1.5" stroke-dasharray="6 4"/>'
                         f'<text x="{x + scale:.1f}" y="{end + 18}" text-anchor="middle" fill="{soft}">Microsoft, optimized (cl /O2): 1.0×</text>')
        (ROOT / "assets" / f"speed-{theme}.svg").write_text("\n".join(o) + "\n</svg>\n", encoding="utf-8", newline="\n")


if __name__ == "__main__":
    main()
