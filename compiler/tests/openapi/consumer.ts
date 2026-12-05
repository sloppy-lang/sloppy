// What a TypeScript build gets from the document, by way of `openapi-typescript`. `test.sh` type-checks this, and each `@ts-expect-error` has to be an error or that's a failure too.
import type { components, operations, paths } from "./shop";

type S = components["schemas"];

const date: S["time.PlainDate"] = "2026-01-02";
export const product: S["Product"] = {
  id: 1,
  name: "kettle",
  price: 9.5,
  sizes: ["Small"],
  stock: { north: 3 },
  added: date,
  related: [],
  ratio: 0.5,
  flag: true,
  small: 1,
  letter: "k",
};

// @ts-expect-error `name` has to be there, so what's optional is only what's `T?`.
export const noName: S["Product"] = { ...product, name: undefined };

// A union with something in it can be told apart by its `type`.
export function which(d: S["Delivery"]): string {
  switch (d.type) {
    case "Pickup":
      return "shop";
    case "Courier":
      return d.name;
    case "Note":
      return d.value;
  }
}

// A union of names is those strings.
export const size: S["Size"] = "Medium";
// @ts-expect-error
export const noSize: S["Size"] = "Tiny";

// A body, a response and a parameter of a route.
export const account: paths["/accounts"]["post"]["requestBody"]["content"]["application/json"] = { name: "ann", password: "hunter22", recovery: null };
export const created: paths["/accounts"]["post"]["responses"][201]["content"]["application/json"] = "ann";
export const found: paths["/products/{id}"]["get"]["responses"][200]["content"]["application/json"] = product;
export const search: operations["getProductsSearch"]["parameters"]["query"] = { text: "kettle" };
export const id: paths["/products/{id}"]["get"]["parameters"]["path"] = { id: 7 };
// @ts-expect-error `text` isn't optional.
export const noText: operations["getProductsSearch"]["parameters"]["query"] = {};

// An error says what it is, in a way that a client can go by.
const unauthorized: paths["/accounts"]["post"]["responses"][401]["content"]["application/problem+json"] = { type: "about:blank", title: "Unauthorized", status: 401, code: "unauthorized" };
export const shown = unauthorized.code;
// @ts-expect-error It's always this status.
export const wrongStatus: S["UnauthorizedProblem"] = { type: "about:blank", title: "Unauthorized", status: 403, code: "unauthorized" };

export const invalid: paths["/accounts"]["post"]["responses"][400]["content"]["application/problem+json"] = {
  type: "about:blank",
  title: "Bad Request",
  status: 400,
  code: "invalid_request",
  problems: [{ fields: ["name"], code: "wrong_type", message: "this has to be text, and it's a number", in: "body" }],
};
// @ts-expect-error A problem is in the path, the query or the body.
export const nowhere: S["RequestProblem"] = { fields: [], code: "missing", message: "", in: "header" };

// `http.accepted` is a 202, as its type says.
export const accepted: paths["/accounts/{id}/plan"]["patch"]["responses"][202]["content"]["application/json"] = { seats: 1, label: "seats" };

// A type that holds itself.
export const tree: S["Tree"] = { value: 1, kids: [{ value: 2, kids: [] }] };

// A group is a tag, and a viewer needs nothing else. `Products` has routes under two prefixes.
export const grouped: paths["/catalogue"]["post"] extends operations["addProduct"] ? true : false = true;

// A union whose variants hold something is told apart by its tag, and each variant is a schema with a name, which is what a `discriminator` maps to.
export const courier: S["Delivery.Courier"] = { type: "Courier", name: "Ada" };
export const delivered: S["Delivery"] = courier;
export function carrier(delivery: S["Delivery"]): string {
  return delivery.type === "Courier" ? delivery.name : delivery.type;
}
// @ts-expect-error
export const lost: S["Delivery"] = { type: "Drone", name: "Ada" };

// A union with nothing in it to say which is `oneOf`, of what `Marshal` made sure can be told apart.
export const one: S["Rules"]["either"] = "me";
export const many: S["Rules"]["either"] = ["me", "you"];
// @ts-expect-error
export const neither: S["Rules"]["either"] = 7;
export const left: S["Rules"]["maybeEither"] = undefined;

// A set is an array, a tuple an array of its own length, and bytes are base64 text.
export const packed: S["Packed"] = { labels: ["a", "b"], box: [1, 2, 0.5], photo: "AQID" };
