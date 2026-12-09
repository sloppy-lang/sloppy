// The slime that hangs off the bar. Its edge sags, unevenly, and a drip forms only where it sags most: a drip's shape is the goo C
// boards' in Paper, and where the edge sags, how fat a drip is and how far it has run is made up here, from a seed, so that each page
// has its own and has the same each time it's built. Long drips for the landing page, short ones where there's work under them.

// As wide as the bar gets, which is a little wider than a page. It's drawn at one unit to a pixel from the bar's left end and cut off
// at its right, as scaling it to fit is what left a hairline between it and the bar.
export const PAGE = 1300;

// The bar's ends are round, and nothing hangs from the round of them: the slime starts thin, past the corner, and is all there by here.
const CORNER = 22;
const WHOLE = 76;

// How the slime hangs: with drips that run, for the landing page, with short ones, for a page of reading, or as an edge that only
// sags, for a page that's a tool, where anything hanging would be over something in use.
export type Hang = "long" | "short" | "edge";

function seeded(seed: string) {
  let state = 2166136261;
  for (const char of seed) state = Math.imul(state ^ char.charCodeAt(0), 16777619);
  return () => {
    state = (state + 0x6d2b79f5) | 0;
    let mixed = Math.imul(state ^ (state >>> 15), 1 | state);
    mixed = (mixed + Math.imul(mixed ^ (mixed >>> 7), 61 | mixed)) ^ mixed;
    return ((mixed ^ (mixed >>> 14)) >>> 0) / 4294967296;
  };
}

// What's drawn: the edge, the drips that hang from it, where the light catches a drop, and the drops that have let go. The edge and
// the drips are two shapes, as one drawn over another in a single shape is a hole where they overlap.
// `reach` is how far down the lowest of it comes, in pixels from the nav's last two: a page keeps everything of its own below that.
// A strand that has run is lit down one side and in shade down the other, each a line as wide as `w`, and the drop at its end is a
// `bead`, shaded as a ball is. `width` is how much of the bar it was drawn for.
export type Line = { d: string; w: number };
export type Slime = {
  edge: string;
  drips: string;
  fallen: string;
  glints: { x: number; y: number; r: number }[];
  lit: Line[];
  shade: Line[];
  beads: { x: number; y: number; r: number }[];
  reach: number;
  width: number;
};

// The first arrangement, of a few tried, that has something to look at across a laptop's width: three to six drips, and for the long
// kind one that has really run. Chance alone can leave a screen with one small drip, or none.
export function slime(seed: string, reach: Hang): Slime {
  let made = arrange(seed, reach, 0);
  for (let attempt = 1; attempt < 40 && !made.fine; attempt++) made = arrange(seed, reach, attempt);
  return made;
}

function arrange(seed: string, reach: Hang, attempt: number): Slime & { fine: boolean } {
  const random = seeded(seed + reach + attempt);
  let near = 0;
  let ran = reach !== "long";
  let lowest = 0;
  const sag = reach === "long" ? 9 : reach === "short" ? 6 : 5;
  const longest = reach === "long" ? 58 : 15;
  const n = (value: number) => value.toFixed(1);
  const width = PAGE;
  // A few slow waves of different lengths, which never line up the same way twice.
  const waves = [0, 1, 2].map(at => ({ length: [260, 117, 61][at] * (0.8 + random() * 0.4), shift: random() * 7, weight: [1, 0.45, 0.2][at] }));
  const depth = (x: number) => {
    let sum = 0;
    for (const wave of waves) sum += wave.weight * (0.5 + 0.5 * Math.sin((x / wave.length) * 2 * Math.PI + wave.shift));
    const start = Math.min(1, Math.max(0, (x - CORNER) / (WHOLE - CORNER)));
    // Mostly a thin skin under the bar, that sags only where the waves pile up.
    return (1.5 + sag * (sum / 1.65) ** 1.8) * start * start * (3 - 2 * start);
  };
  let edge = `M${CORNER} 0H${width}V${n(depth(width))}`;
  for (let x = width - 8; x >= CORNER; x -= 8) {
    edge += `L${x} ${n(depth(x))}`;
    lowest = Math.max(lowest, depth(x));
  }
  edge += "Z";
  let drips = "";
  const glints: Slime["glints"] = [];
  const lit: Line[] = [];
  const shade: Line[] = [];
  const beads: Slime["beads"] = [];
  let fallen = "";
  let last = -1000;
  for (let x = WHOLE + 24; x < width - 16; x += 8) {
    // Where the edge is lower here than on either side, and low, it's a place a drip could form.
    const low = depth(x) >= depth(x - 8) && depth(x) > depth(x + 8) && depth(x) > 1.5 + sag * 0.3;
    if (reach === "edge" || !low || x - last < 46 || random() > 0.22) continue;
    last = x;
    const fat = random() < 0.35;
    const r = fat ? 6 + random() * (reach === "long" ? 4 : 1) : 3.2 + random() * 2;
    const far = fat ? 0.3 + random() * 0.7 : 0.05 + random() * 0.25;
    if (x < 1240) near++;
    if (x > 200 && x < 1300 && fat && far > 0.6) ran = true;
    const top = depth(x);
    // One that has hardly started is a bulge. One that has run is a strand, thinnest part of the way down, that swells into a drop
    // heavier than the strand it hangs by. It's drawn from the top of the picture down, so that where the edge is higher at the
    // flare's ends than in its middle, nothing shows through between them.
    const drop = top + Math.max(r * 0.7, longest * far) + r;
    const run = drop - top;
    lowest = Math.max(lowest, drop + r);
    const waist = r * Math.min(0.9, Math.max(0.3, 1.05 - run / (4.5 * r)));
    const thin = top + run * 0.5;
    const flare = r * 1.6 + waist * 1.4;
    drips +=
      `M${n(x - flare)} 0V${n(depth(x - flare) - 0.5)}` +
      `C${n(x - flare * 0.4)} ${n(top + 0.5)} ${n(x - waist)} ${n(top + (thin - top) * 0.3)} ${n(x - waist)} ${n(thin)}` +
      `C${n(x - waist)} ${n(thin + (drop - thin) * 0.6)} ${n(x - r)} ${n(drop - r * 1.1)} ${n(x - r)} ${n(drop)}` +
      `A${n(r)} ${n(r)} 0 1 0 ${n(x + r)} ${n(drop)}` +
      `C${n(x + r)} ${n(drop - r * 1.1)} ${n(x + waist)} ${n(thin + (drop - thin) * 0.6)} ${n(x + waist)} ${n(thin)}` +
      `C${n(x + waist)} ${n(top + (thin - top) * 0.3)} ${n(x + flare * 0.4)} ${n(top + 0.5)} ${n(x + flare)} ${n(depth(x + flare) - 0.5)}V0Z`;
    if (r > 4.2) glints.push({ x: x - r * 0.4, y: drop - r * 0.05, r: r * 0.32 });
    beads.push({ x, y: drop, r });
    // Down a strand that has run far enough to have sides: the light on the left of it, and its own shade on the right.
    if (run > r * 3.2) {
      const from = top + (thin - top) * 0.45;
      const to = drop - r * 1.25;
      const bright = Math.max(0.9, waist * 0.42);
      const dark = Math.max(1, waist * 0.6);
      lit.push({ d: `M${n(x - waist + bright / 2 + 0.6)} ${n(from)}V${n(to)}`, w: bright });
      shade.push({ d: `M${n(x + waist - dark / 2 - 0.3)} ${n(from)}V${n(to)}`, w: dark });
    }
    if (fat && far > 0.5 && reach === "long") {
      // One that has let go: round underneath, and drawn out to a point above, where it came away.
      const small = 1.8 + random() * 1.4;
      const at = { x: x + (random() - 0.5) * 2, y: drop + r + 10 + random() * 12 };
      lowest = Math.max(lowest, at.y + small);
      fallen +=
        `M${n(at.x)} ${n(at.y - small * 2.4)}Q${n(at.x + small)} ${n(at.y - small)} ${n(at.x + small)} ${n(at.y)}` +
        `A${n(small)} ${n(small)} 0 0 1 ${n(at.x - small)} ${n(at.y)}Q${n(at.x - small)} ${n(at.y - small)} ${n(at.x)} ${n(at.y - small * 2.4)}Z`;
    }
  }
  return { edge, drips, glints, fallen, lit, shade, beads, width, reach: Math.ceil(lowest) + 1, fine: reach === "edge" || (near >= 3 && near <= 6 && ran) };
}
