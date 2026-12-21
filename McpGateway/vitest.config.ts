import { cloudflareTest } from "@cloudflare/vitest-plugin";
import { defineConfig } from "vitest/config";
import { unstable_readConfig } from "wrangler";

// Tests run inside workerd against the real Worker and Durable Objects declared in
// wrangler.toml, as GuestRelay's do. Three kinds of binding are replaced in the test isolate:
// the rate limits (test/setup.ts swaps each for a per-key counter holding the limit configured
// in wrangler.toml, reset before each test), and the two service bindings, RELAY and
// ACCOUNTS_SVC, which test/helpers.ts points at an in-isolate relay running a Noise responder
// with a scripted herdr, and an in-isolate account service. The seal keys are Worker secrets in
// production; the tests set fixed ones, with a retired kid "k0" beside the current "k1".

// Typed here: wrangler's declarations import its Config type from a package it bundles.
const ratelimits: { name: string; simple: { limit: number } }[] = unstable_readConfig({ config: "./wrangler.toml" }).ratelimits;

export default defineConfig({
  plugins: [
    cloudflareTest({
      wrangler: { configPath: "./wrangler.toml" },
      miniflare: {
        bindings: {
          MCP_SEAL_KEYS: JSON.stringify({ k0: "AAECAwQFBgcICQoLDA0ODxAREhMUFRYXGBkaGxwdHh8", k1: "ICEiIyQlJicoKSorLC0uLzAxMjM0NTY3ODk6Ozw9Pj8" }),
          MCP_SEAL_KID: "k1",
        },
        // The production services are other Workers; the tests replace both bindings in the
        // isolate (test/helpers.ts), so these only satisfy the declaration.
        serviceBindings: {
          RELAY: () => new Response("unused", { status: 500 }),
          ACCOUNTS_SVC: () => new Response("unused", { status: 500 }),
        },
      },
    }),
  ],
  test: {
    include: ["test/**/*.test.ts"],
    testTimeout: 20_000,
    setupFiles: ["test/setup.ts"],
    provide: { rateLimits: Object.fromEntries(ratelimits.map(({ name, simple }) => [name, simple.limit])) },
  },
});
