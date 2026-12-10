# Code structure

Every project decides its own structure, and different areas of one project can follow different patterns (a Rust backend and a React frontend, say). Your job is to notice the pattern and place code by it, not to invent a structure or put code wherever is closest.

## Before adding code

Before adding a file, module, type, or function:

1. Find the pattern the area follows. Check the project's instructions and conventions for that area, then its module tree: how existing concepts are split into modules and files, and how they're named.
2. Decide where the new code belongs under that pattern, and which module owns the concept it serves.
3. Name things by the concept, not by the first case that needed them or by code you copied from.

When the area has no clear pattern, or the change doesn't fit the one it has, stop and propose a structure before writing the code. Offer to record it in the project's instructions, scoped to that area, so the next change follows it too.

## One concept, one owner

- A concept lives in one module, under one name. Other code uses it through that module's public surface and doesn't reach into its internals.
- Extending a concept to a new case reshapes the shared model: name the concept, its variants, the module that owns it, and the existing names that change. "Make X also accept Y" isn't a design.

## Warning signs

You're likely scattering a concept when:

- one concept appears under several names (`settings`, `prefs`, `config`), or across unrelated modules;
- an optional argument's default picks a variant (`load(kind = "invoice")`);
- text or code aliases one name to mean another ("`Invoice` here also covers credit notes");
- near-identical functions or types exist per variant (`parseInvoice` and `parseCreditNote`);
- shared code is still named after the variant that came first;
- a domain concept has a generic name (`items`, `entities`, `data`, `records`) that doesn't say what it is: qualify it by its domain (`tracker_items`, `workflow_entities`), in every layer that names it.

Fix these where the concept lives: reshape the shared model and update its callers, instead of adding another alias, parameter, or copy.
