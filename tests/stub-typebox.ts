// tests/stub-typebox.ts — just enough of typebox for the extension to build its tool schemas.
// esbuild bundles the extension with `--alias:typebox=./tests/stub-typebox.ts`; the schemas
// only have to be constructible, nothing validates them in the harness.
const schema = (type: string) => (props: unknown) => ({ type, ...(props as object) });

export const Type = {
	Object: schema("object"),
	Array: schema("array"),
	Union: schema("union"),
	String: (opts: unknown) => ({ type: "string", ...(opts as object) }),
	Number: (opts: unknown) => ({ type: "number", ...(opts as object) }),
	Boolean: (opts: unknown) => ({ type: "boolean", ...(opts as object) }),
	Literal: (value: unknown) => ({ const: value }),
	Optional: (value: unknown) => value,
};
