// The other theme, run down the page by slime. Behind the two pictures of the page is slime. The page as it was is cut away by the
// slime's shape, which is a front that sags, drips that each form, hang and run in their own time, and drops that have let go. The
// page as it'll be follows a little after, so what's between them is slime. Every drip, every drop and the front is a layer of one
// mask, placed by a length of its own with an animation of its own, and all of it is made up again each time, so no two go alike.

const TOTAL = 1150;
const DRIPS = 16;
const DROPS = 7;
const lengths = ["front", "drift", "behind", "back", ...Array.from({ length: DRIPS }, (_, at) => `d${at}`), ...Array.from({ length: DROPS }, (_, at) => `p${at}`)];

const picture = (view: string, path: string) =>
  `url("data:image/svg+xml,${encodeURIComponent(`<svg xmlns='http://www.w3.org/2000/svg' viewBox='${view}' preserveAspectRatio='none'><path d='${path}'/></svg>`)}")`;

// A neck and the drop at its end, a hundred times as long as it's wide.
const DRIP = picture("0 0 40 4000", "M13 0V3930C13 3950 0 3958 0 3980A20 20 0 0 0 40 3980C40 3958 27 3950 27 3930V0Z");
// The front: a block whose lower edge sags, and repeats across. It starts a little down, as its last row is drawn from its first.
const FRONT = picture("0 0 640 4000", "M0 4H640V3970C560 3992 480 3948 400 3970S240 3994 160 3970S50 3952 0 3970Z");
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
  const frames: string[] = [];
  const runs: string[] = [];
  const falls = (name: string, from: string, to: string) => frames.push(`@keyframes goo-${name} { from { --goo-${name}: ${from}; } to { --goo-${name}: ${to}; } }`);

  // One to a stretch of the window, anywhere in it, so a wide window has more of them and none are in step. Most are thin and short,
  // a few are fat, and a fat one usually runs further, though not always.
  const count = Math.max(5, Math.min(DRIPS, Math.round(innerWidth / between(80, 150))));
  const stretch = innerWidth / count;
  const drips = Array.from({ length: count }, (_, at) => {
    const size = Math.random() ** 2.4;
    return { x: (at + between(0.05, 0.95)) * stretch, wide: Math.round(5 + 33 * size), long: 14 + 190 * size * between(0.45, 1.2) + between(0, 46) };
  });
  drips.forEach((drip, at) => {
    const tall = drip.wide * 100;
    frames.push(hanging(`d${at}`, drip.long));
    layers.push({ image: DRIP, size: `${drip.wide}px ${tall}px`, at: `${(drip.x - drip.wide / 2).toFixed(1)}px calc(var(--goo-front) + var(--goo-d${at}) - ${tall}px)`, repeat: "no-repeat" });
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

  // The front starts inside the bar and is the last of it off the page, and its sag drifts along it as it comes, one way for the slime
  // and the other for the page behind it, so the slime between them is never the same thickness for long.
  const drift = between(0, 640);
  const way = Math.random() < 0.5 ? 1 : -1;
  const back = drift + between(200, 440);
  falls("front", "44px", "calc(100vh + 40px)");
  falls("drift", `${drift.toFixed(0)}px`, `${(drift + way * between(90, 220)).toFixed(0)}px`);
  falls("behind", "44px", "calc(100vh + 300px)");
  falls("back", `${back.toFixed(0)}px`, `${(back - way * between(70, 180)).toFixed(0)}px`);
  layers.push({ image: FRONT, size: "640px 4000px", at: "var(--goo-drift) calc(var(--goo-front) - 3970px)", repeat: "repeat-x" });
  runs.push(`goo-front ${ms(0.9)} ${FALL} ${ms(0.1)} both`, `goo-drift ${ms(1)} linear both`);

  // The page as it was is everything but the slime: a layer that's all of it, with the rest taken out of it.
  const whole: Layer = { image: "linear-gradient(#000, #000)", size: "100% 100%", at: "0 0", repeat: "no-repeat" };
  const behind: Layer = { image: FRONT, size: "640px 4000px", at: `var(--goo-back) calc(var(--goo-behind) - 3970px - ${between(50, 95).toFixed(0)}px)`, repeat: "repeat-x" };
  return `${frames.join("\n")}
:root.theming::view-transition-old(root) { ${mask([whole, ...layers])} mask-composite: exclude${", add".repeat(layers.length)}; animation: ${runs.join(", ")}; }
:root.theming::view-transition-new(root) { ${mask([behind])} animation: goo-behind ${ms(0.9)} ${FALL} ${ms(between(0.19, 0.25))} both, goo-back ${ms(1.14)} linear both; }`;
}

let registered = false;

// Changes the theme with `change`, behind slime where the browser can show two pictures of a page at once, and at once where it can't
// or where the reader has asked for less to move.
export function theming(change: () => void) {
  const root = document.documentElement;
  if (!document.startViewTransition || !("registerProperty" in CSS) || matchMedia("(prefers-reduced-motion: reduce)").matches) return change();
  if (!registered) {
    for (const name of lengths) CSS.registerProperty({ name: `--goo-${name}`, syntax: "<length>", inherits: false, initialValue: "0px" });
    registered = true;
  }
  const made = document.head.appendChild(document.createElement("style"));
  made.textContent = styles();
  root.classList.add("theming");
  document.startViewTransition(change).finished.finally(() => {
    root.classList.remove("theming");
    made.remove();
  });
}
