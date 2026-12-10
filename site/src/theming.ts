// The other theme, poured down the page out of the bar. The page as it was stays where it is, whole. Over it is the slime, a layer of
// its own: it swells out of the bar to the window's sides and top, and its front comes down, a front that sags, with drips that each
// form, hang and run in their own time, and drops that have let go. The page as it'll be follows a little after, from the top, cut to
// what the slime has left, so what's between the two is slime. The slime has a shadow on the page under it, light along the edge it
// leaves by and down its drips, and the page it leaves is wet for a moment. Every drip, every drop and the front is a layer of a mask,
// placed by a length with an animation of its own, and all of it is made up again each time, so no two go alike.
//
// The layers, from the bottom: the two pictures of the page, `wet`, which is the wet on the new one, `goo`, the slime, in two parts,
// one cut round at its corners while it swells and one for what hangs under it, and `shine`, the light on it. The bar isn't a layer:
// it's in the page's pictures, and every layer over them has a hole of the bar's shape where it is, so it's over the slime to look at.
// A picture of the bar alone, over the slime, is what this was, and WebKit drew it wrong: cut short at the right by as much as its
// shadow reached past the window's left, and not at all once the page had been scrolled by more than the bar is tall.

const TOTAL = 1150;
const DRIPS = 16;
const DROPS = 7;
const lengths = ["front", "drift", "behind", "back", "swell", ...Array.from({ length: DRIPS }, (_, at) => `d${at}`), ...Array.from({ length: DROPS }, (_, at) => `p${at}`)];

const picture = (view: string, path: string) =>
  `url("data:image/svg+xml,${encodeURIComponent(`<svg xmlns='http://www.w3.org/2000/svg' viewBox='${view}' preserveAspectRatio='none'><path d='${path}'/></svg>`)}")`;

// A neck and the drop at its end, a hundred times as long as it's wide.
const DRIP = picture("0 0 40 4000", "M13 0V3930C13 3950 0 3958 0 3980A20 20 0 0 0 40 3980C40 3958 27 3950 27 3930V0Z");
// The front: a block whose lower edge sags, and repeats across. It starts a little down, as its last row is drawn from its first.
const FRONT = picture("0 0 640 4000", "M0 4H640V3970C560 3992 480 3948 400 3970S240 3994 160 3970S50 3952 0 3970Z");
// The light down the left of a neck, fading out up it, and where it catches the drop.
const LIT = `url("data:image/svg+xml,${encodeURIComponent(
  "<svg xmlns='http://www.w3.org/2000/svg' viewBox='0 0 40 4000' preserveAspectRatio='none'><defs><linearGradient id='g' gradientUnits='userSpaceOnUse' x1='0' y1='3740' x2='0' y2='3930'><stop offset='0' stop-opacity='0'/><stop offset='1'/></linearGradient></defs><rect x='15' y='3740' width='3.6' height='192' rx='1.8' fill='url(#g)'/><ellipse cx='12' cy='3971' rx='3.6' ry='6.6' transform='rotate(28 12 3971)'/></svg>",
)}")`;
const DROP = "radial-gradient(circle closest-side, #000 92%, transparent 100%)";
const FALL = "cubic-bezier(0.55, 0.05, 0.75, 0.7)";

const between = (low: number, high: number) => low + Math.random() * (high - low);
const ms = (part: number) => `${Math.round(TOTAL * part)}ms`;

type Layer = { image: string; size: string; at: string; repeat: string };

const mask = (layers: Layer[]) =>
  `mask-image: ${layers.map(layer => layer.image).join(", ")}; mask-size: ${layers.map(layer => layer.size).join(", ")}; ` +
  `mask-position: ${layers.map(layer => layer.at).join(", ")}; mask-repeat: ${layers.map(layer => layer.repeat).join(", ")};`;

// How far below the front one drip hangs as the front comes down: it forms, hangs a while, and then runs out to its length, each
// of them when it likes. A drip is never longer than that, however far the front has to go.
function hanging(name: string, long: number): string {
  const forms = between(8, 30);
  const hangs = forms + between(8, 30);
  const runs = Math.min(96, hangs + between(18, 40));
  const formed = long * between(0.1, 0.3);
  const px = (length: number) => `${length.toFixed(0)}px`;
  return `@keyframes goo-${name} { 0% { --goo-${name}: 0px; } ${forms.toFixed(0)}% { --goo-${name}: ${px(formed)}; } ${hangs.toFixed(0)}% { --goo-${name}: ${px(formed * between(1, 1.35))}; } ${runs.toFixed(0)}% { --goo-${name}: ${px(long * between(0.85, 1))}; } 100% { --goo-${name}: ${px(long)}; } }`;
}

function styles(): string {
  const layers: Layer[] = [];
  const lit: Layer[] = [];
  const frames: string[] = [];
  const runs: string[] = [];
  const falls = (name: string, from: string, to: string) => frames.push(`@keyframes goo-${name} { from { --goo-${name}: ${from}; } to { --goo-${name}: ${to}; } }`);

  // Where the bar is, which is where the slime is to begin with: as far in from the window's edges, and as round.
  const bar = document.querySelector(".nav")?.getBoundingClientRect() ?? new DOMRect(0, 0, innerWidth, 64);
  const left = bar.left;
  const right = innerWidth - bar.right;
  const tall = innerHeight;
  // The bar's shape, from its left top corner: what the page behind shows of itself from the start, and where no slime is drawn.
  const nav = document.querySelector(".nav");
  const corner = Math.min(nav ? parseFloat(getComputedStyle(nav).borderTopLeftRadius) || 0 : 0, bar.width / 2, bar.height / 2);
  const n = (length: number) => length.toFixed(2);
  const shape = (x: number, y: number) =>
    `M${n(x + corner)} ${n(y)}H${n(x + bar.width - corner)}A${n(corner)} ${n(corner)} 0 0 1 ${n(x + bar.width)} ${n(y + corner)}V${n(y + bar.height - corner)}` +
    `A${n(corner)} ${n(corner)} 0 0 1 ${n(x + bar.width - corner)} ${n(y + bar.height)}H${n(x + corner)}A${n(corner)} ${n(corner)} 0 0 1 ${n(x)} ${n(y + bar.height - corner)}` +
    `V${n(y + corner)}A${n(corner)} ${n(corner)} 0 0 1 ${n(x + corner)} ${n(y)}Z`;
  const around = `clip-path: path(evenodd, "M-30000 -30000H30000V30000H-30000Z${shape(bar.left, bar.top)}");`;
  const inBar: Layer = { image: picture(`0 0 ${n(bar.width)} ${n(bar.height)}`, shape(0, 0)), size: `${n(bar.width)}px ${n(bar.height)}px`, at: `${n(bar.left)}px ${n(bar.top)}px`, repeat: "no-repeat" };

  // One to a stretch of the window, anywhere in it, so a wide window has more of them and none are in step. Most are thin and short,
  // a few are fat, and a fat one usually runs further, though not always.
  const count = Math.max(5, Math.min(DRIPS, Math.round(innerWidth / between(80, 150))));
  const stretch = innerWidth / count;
  const drips = Array.from({ length: count }, (_, at) => {
    const size = Math.random() ** 2.4;
    return { x: (at + between(0.05, 0.95)) * stretch, wide: Math.round(5 + 33 * size), long: 14 + 190 * size * between(0.45, 1.2) + between(0, 46) };
  });
  drips.forEach((drip, at) => {
    const long = drip.wide * 100;
    const place = { size: `${drip.wide}px ${long}px`, at: `${(drip.x - drip.wide / 2).toFixed(1)}px calc(var(--goo-front) + var(--goo-d${at}) - ${long}px)`, repeat: "no-repeat" };
    frames.push(hanging(`d${at}`, drip.long));
    layers.push({ image: DRIP, ...place });
    if (drip.wide > 8) lit.push({ image: LIT, ...place });
    runs.push(`goo-d${at} ${ms(between(0.55, 0.95))} ease-in-out ${ms(between(0, 0.2))} both`);
  });

  // A few of them let a drop go, which falls away from the front as a thing does that nothing holds.
  const letting = [...drips].sort(() => Math.random() - 0.5).slice(0, Math.round(between(2, Math.min(DROPS, count))));
  letting.forEach((drip, at) => {
    const wide = Math.max(5, drip.wide * between(0.45, 0.85));
    falls(`p${at}`, "0px", `${between(500, 1100).toFixed(0)}px`);
    layers.push({ image: DROP, size: `${wide.toFixed(0)}px ${(wide * between(1.15, 1.45)).toFixed(0)}px`, at: `${(drip.x - wide / 2).toFixed(1)}px calc(var(--goo-front) + var(--goo-p${at}))`, repeat: "no-repeat" });
    runs.push(`goo-p${at} ${ms(between(0.3, 0.5))} cubic-bezier(0.7, 0, 1, 0.55) ${ms(between(0.25, 0.6))} both`);
  });

  // The front starts inside the bar, bulges out under it as the slime swells, and then falls, the last of it off the page. Its sag
  // drifts along it as it comes, one way for the slime and the other for the page behind it, so the slime between them is never the
  // same thickness for long. The page behind starts over the window's top, once the slime has swelled past it.
  const drift = between(0, 640);
  const way = Math.random() < 0.5 ? 1 : -1;
  const back = drift + between(200, 440);
  const swollen = Math.max(left, right) + 150;
  frames.push(
    `@keyframes goo-front { 0% { --goo-front: ${(bar.bottom - 28).toFixed(0)}px; animation-timing-function: cubic-bezier(0.2, 0.7, 0.3, 1); } 24% { --goo-front: ${(bar.bottom + between(34, 52)).toFixed(0)}px; animation-timing-function: ${FALL}; } 100% { --goo-front: ${tall + 40}px; } }`,
  );
  falls("swell", "0px", `${swollen.toFixed(0)}px`);
  falls("drift", `${drift.toFixed(0)}px`, `${(drift + way * between(90, 220)).toFixed(0)}px`);
  // It starts with the last of its picture still in the window, though none of its shape is: a mask that's wholly outside what it
  // masks is drawn as if it weren't.
  falls("behind", "-28px", `${tall + 300}px`);
  falls("back", `${back.toFixed(0)}px`, `${(back - way * between(70, 180)).toFixed(0)}px`);
  runs.push(
    `goo-front ${ms(1)} linear both`,
    `goo-swell ${ms(0.34)} cubic-bezier(0.25, 0.6, 0.3, 1) both`,
    `goo-drift ${ms(1)} linear both`,
    `goo-behind ${ms(0.9)} ${FALL} ${ms(between(0.19, 0.25))} both`,
    `goo-back ${ms(1.14)} linear both`,
  );
  const front: Layer = { image: FRONT, size: "640px 4000px", at: "var(--goo-drift) calc(var(--goo-front) - 3970px)", repeat: "repeat-x" };
  // What the page behind has got to, and the same a little further down.
  const behind = (down: number): Layer => ({ image: FRONT, size: "640px 4000px", at: `var(--goo-back) calc(var(--goo-behind) - 3970px + ${down}px)`, repeat: "repeat-x" });

  // The slime while it swells: the bar's own shape, grown by as much every way but down, where it ends just under its front. Its
  // corners are rounder the more it has grown, up to a point, and what hangs under it hangs only from between them.
  const round = "min(26px + var(--goo-swell), 140px)";
  const side = (from: number, more = "0px") => `calc(${from.toFixed(1)}px - var(--goo-swell) + ${more})`;
  const top = `calc(${bar.top.toFixed(1)}px - var(--goo-swell))`;
  const whole = "width: 100%; height: 100%; animation: none; opacity: 1; mix-blend-mode: normal;";
  // Slime that's darker along its front, where it's thick, and one colour in what hangs under that.
  const body =
    "background: linear-gradient(#9ccc30, #a6d63a calc(100% - 120px), #b6e34a calc(100% - 44px), #86b622) 0 calc(var(--goo-front) - 3974px) / 100% 4000px no-repeat, linear-gradient(100deg, #8fc029, #9dcd31 40%, #8cbc26 70%, #98c82d);";
  return `${frames.join("\n")}
@keyframes goo-hold { from { opacity: 1; } to { opacity: 1; } }
:root.theming::view-transition { animation: ${runs.join(", ")}; }
:root.theming::view-transition-new(root) { ${mask([behind(2), inBar])} }
:root.theming::view-transition-group(wet) { z-index: 1; animation: none; ${around} }
:root.theming::view-transition-group(goo) { z-index: 2; animation: goo-hold ${ms(1.16)} both; filter: drop-shadow(0 12px 14px rgb(12 20 0 / 0.5)); ${around} }
:root.theming::view-transition-group(shine) { z-index: 3; animation: none; ${around} }
:root.theming::view-transition-new(wet) { display: none; }
:root.theming::view-transition-old(wet) { ${whole} background: linear-gradient(rgb(190 235 90 / 0), rgb(190 235 90 / 0.16)) 0 calc(var(--goo-behind) - 130px) / 100% 160px no-repeat; }
:root.theming::view-transition-old(goo) { ${whole} ${body} ${mask([behind(0), front])} mask-composite: exclude, add; clip-path: inset(${top} ${side(right)} calc(${tall}px - var(--goo-front) - 26px) ${side(left)} round ${round}); }
:root.theming::view-transition-new(goo) { ${whole} ${body} ${mask([behind(0), front, ...layers])} mask-composite: exclude${", add".repeat(layers.length + 1)}; clip-path: inset(${top} ${side(right, round)} -1200px ${side(left, round)}); }
:root.theming::view-transition-old(shine) { ${whole} background: rgb(244 255 208 / 0.8); ${mask([behind(7), behind(2)])} mask-composite: exclude, add; }
:root.theming::view-transition-new(shine) { ${whole} background: rgb(255 255 255 / 0.85); ${lit.length ? mask(lit) : "display: none;"} clip-path: inset(calc(var(--goo-front) + 10px) ${side(right, round)} -1200px ${side(left, round)}); }`;
}

// The lengths are said to be lengths as the page opens, and not at the first press: a property that's inherited, once it's said what it
// is, has every element of the page worked out again, which a long page takes a while over, and at the press that's a wait before
// anything moves. As the page opens it's worked out for the first time anyway.
const registered = typeof CSS !== "undefined" && "registerProperty" in CSS;
if (registered) for (const name of lengths) CSS.registerProperty({ name: `--goo-${name}`, syntax: "<length>", inherits: true, initialValue: "0px" });

// Changes the theme with `change`, behind slime where the browser can show two pictures of a page at once, and at once where it can't
// or where the reader has asked for less to move.
export function theming(change: () => void) {
  const root = document.documentElement;
  if (!document.startViewTransition || !registered || matchMedia("(prefers-reduced-motion: reduce)").matches) return change();
  const made = document.head.appendChild(document.createElement("style"));
  made.textContent = styles();
  // Three sheets with nothing on them, each over the whole window: a layer of the slime is what's drawn in the place of one's picture.
  const sheets = ["wet", "goo", "shine"].map(name => {
    const sheet = document.body.appendChild(document.createElement("div"));
    sheet.style.cssText = "position: fixed; inset: 0; pointer-events: none;";
    sheet.style.setProperty("view-transition-name", name, "important");
    return sheet;
  });
  root.classList.add("theming");
  document.startViewTransition(change).finished.finally(() => {
    root.classList.remove("theming");
    made.remove();
    for (const sheet of sheets) sheet.remove();
  });
}
