import type { Env as WorkerEnv } from "../src/env";

// The env of `cloudflare:test` is the Worker's own.
declare global {
  namespace Cloudflare {
    interface Env extends WorkerEnv {}
  }
}
