// What the figures' parts share: how far apart lines of text are, how text with code in it is split, and the shape of an arrow's end.

export type Point = [number, number];

// From one line's baseline to the next, for text of 13px.
export const LINE = 18;

export type Part = { text: string; code: boolean };

// Each line of `text`, as its plain parts and the parts in backticks, which are code.
export function lines(text: string): Part[][] {
  return text.split("\n").map(line => line.split("`").map((piece, at) => ({ text: piece, code: at % 2 === 1 })).filter(part => part.text !== ""));
}

// The path through `points`, as straight lines.
export function through(points: Point[]): string {
  return points.map(([x, y], at) => `${at === 0 ? "M" : "L"}${x} ${y}`).join(" ");
}

// The head at the last point, pointing the way the last stretch goes: a filled triangle 8 long and 7 wide.
export function head(points: Point[]): string {
  const [x, y] = points[points.length - 1];
  const [px, py] = points[points.length - 2];
  const length = Math.hypot(x - px, y - py) || 1;
  const [ux, uy] = [(x - px) / length, (y - py) / length];
  const back: Point = [x - ux * 8, y - uy * 8];
  const side: Point = [-uy * 3.5, ux * 3.5];
  return `M${x} ${y} L${back[0] + side[0]} ${back[1] + side[1]} L${back[0] - side[0]} ${back[1] - side[1]} Z`;
}

// A cross of two strokes, 9 wide, centred on the last point: where something is refused.
export function cross(points: Point[]): string {
  const [x, y] = points[points.length - 1];
  return `M${x - 4.5} ${y - 4.5} L${x + 4.5} ${y + 4.5} M${x + 4.5} ${y - 4.5} L${x - 4.5} ${y + 4.5}`;
}

// The points without the last few pixels, so a line ends under its head or its cross rather than through it.
export function shortened(points: Point[], by: number): Point[] {
  const [x, y] = points[points.length - 1];
  const [px, py] = points[points.length - 2];
  const length = Math.hypot(x - px, y - py) || 1;
  return [...points.slice(0, -1), [x - ((x - px) / length) * by, y - ((y - py) / length) * by]];
}
