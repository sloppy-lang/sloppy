// The library's packages by what they're for, which is how its pages list them. `sloppy doc` doesn't say, so it's said here, and a package
// that's on no shelf, or a shelf's package that `doc` doesn't have, stops the build.
import { packages } from "./library";

const written = [
  { name: "Always there", packages: ["prelude"] },
  { name: "Basics", packages: ["collections", "tasks", "test", "time", "math", "decimal", "money", "uuid", "random", "regex", "crypto", "resilience", "cache"] },
  { name: "Data", packages: ["json", "shape", "layout", "jsonschema", "csv", "xml", "xsd", "yaml", "toml", "format", "proto", "semver", "binary", "gzip", "zstd", "brotli", "archive", "zip", "tar"] },
  { name: "Web", packages: ["http", "fetch", "url", "html", "openapi", "grpc", "jwt", "session", "oidc", "s3", "mail"] },
  { name: "Programs", packages: ["fs", "io", "env", "program", "cli", "term", "config", "log", "otel", "process", "system", "paths", "watch", "net", "container", "build", "gherkin"] },
  { name: "Databases", packages: ["sql", "queue", "queue/admin", "notify", "dynamicsql", "pgparse"] },
  { name: "Desktop", packages: ["gooey", "dbus"] },
];

export type Shelf = { name: string; packages: { name: string; summary: string }[] };

let made: Shelf[] | undefined;

export function shelves(): Shelf[] {
  if (made) return made;
  const all = packages();
  const placed = written.flatMap(shelf => shelf.packages);
  const missing = all.filter(each => !placed.includes(each.name)).map(each => each.name);
  if (missing.length > 0) throw new Error(`src/shelves.ts puts no package on a shelf for ${missing.join(", ")}`);
  const unknown = placed.filter(name => !all.some(each => each.name === name));
  if (unknown.length > 0) throw new Error(`src/shelves.ts has ${unknown.join(", ")}, which \`sloppy doc\` doesn't list`);
  return (made = written.map(shelf => ({ name: shelf.name, packages: shelf.packages.map(name => all.find(each => each.name === name)!) })));
}
