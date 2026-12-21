// The browser pages of the authorization flow: plain HTML, neutral styling, one inline script
// and style allowed by a per-response nonce, nothing loaded from anywhere else.

import { randomId } from "./bytes";
import { ISSUER } from "./env";
import { NO_STORE } from "./http";

const HTML_HEADERS: Record<string, string> = { ...NO_STORE, "Content-Type": "text/html; charset=utf-8", "X-Content-Type-Options": "nosniff", "X-Frame-Options": "DENY" };

const escape = (text: string): string =>
  text.replace(/[&<>"']/g, (char) => ({ "&": "&amp;", "<": "&lt;", ">": "&gt;", '"': "&quot;", "'": "&#39;" })[char]!);

const STYLE = `
:root { color-scheme: light dark; font-family: system-ui, -apple-system, sans-serif; }
body { margin: 0; padding: 48px 20px; line-height: 1.5; }
main { max-width: 440px; margin: 0 auto; }
h1 { font-size: 1.35rem; margin: 0 0 16px; }
p { margin: 0 0 14px; }
.code { font: 600 1.6rem ui-monospace, SFMono-Regular, Menlo, monospace; letter-spacing: 0.15em; margin: 8px 0 18px; }
.button { display: inline-block; padding: 10px 16px; border: 1px solid currentColor; border-radius: 8px; color: inherit; text-decoration: none; }
.muted { opacity: 0.7; font-size: 0.92rem; }
`;

function page(title: string, body: string, script = ""): Response {
  const nonce = randomId();
  const csp = [
    "default-src 'none'",
    `script-src 'nonce-${nonce}'`,
    `style-src 'nonce-${nonce}'`,
    "connect-src 'self'",
    "img-src 'none'",
    "form-action 'none'",
    "frame-ancestors 'none'",
    "base-uri 'none'",
  ].join("; ");
  const html = `<!doctype html>
<html lang="en">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<meta name="robots" content="noindex">
<title>${escape(title)}</title>
<style nonce="${nonce}">${STYLE}</style>
</head>
<body>
<main>
${body}
</main>
${script === "" ? "" : `<script nonce="${nonce}">${script}</script>`}
</body>
</html>
`;
  return new Response(html, { status: 200, headers: { ...HTML_HEADERS, "Content-Security-Policy": csp } });
}

/** An error the browser sees instead of a redirect (the redirect URI is not trusted yet, or
 *  the request is gone). */
export function errorPage(status: number, message: string): Response {
  const response = page("HerdrUp", `<h1>This connection can't continue</h1>\n<p>${escape(message)}</p>\n<p class="muted">Start again from the app you are connecting.</p>`);
  return new Response(response.body, { status, headers: response.headers });
}

export interface ApprovalView {
  rid: string;
  clientName: string;
  redirectHost: string;
  humanCode: string;
}

/** The page the client opens: what is connecting, the human code to type in HerdrUp (proof that
 *  whoever approves is looking at this page), and a poll that continues to the client once the
 *  app approves. */
export function approvalPage(view: ApprovalView): Response {
  const appLink = `herdrup://mcp-connect?gateway=${encodeURIComponent(ISSUER)}&request=${encodeURIComponent(view.rid)}`;
  const statusUrl = `/oauth/authorize/${view.rid}/status`;
  const continueUrl = `/oauth/authorize/${view.rid}/continue`;
  const body = `<h1>Connect ${escape(view.clientName)} to HerdrUp</h1>
<p><strong>${escape(view.clientName)}</strong> (returns to <strong>${escape(view.redirectHost)}</strong>) wants to read and message agents you choose.</p>
<p>Open HerdrUp on your Mac, iPhone or iPad to choose the agents.</p>
<p><a class="button" href="${escape(appLink)}">Open HerdrUp</a></p>
<p>HerdrUp asks for this code before it connects anything. Type it there:</p>
<p class="code">${escape(view.humanCode)}</p>
<p id="status" class="muted" role="status">Waiting for approval in HerdrUp…</p>
<noscript><p><a class="button" href="${escape(continueUrl)}">I approved it in HerdrUp, continue</a></p></noscript>`;
  const script = `(() => {
  const status = document.getElementById("status");
  const tick = async () => {
    let state = "pending";
    try {
      const response = await fetch(${JSON.stringify(statusUrl)}, { credentials: "same-origin", cache: "no-store" });
      if (response.ok) state = (await response.json()).status;
      else if (response.status === 429) state = "pending";
      else state = "expired";
    } catch { state = "pending"; }
    if (state === "approved" || state === "denied") { location.replace(${JSON.stringify(continueUrl)}); return; }
    if (state === "expired" || state === "forbidden") { status.textContent = "This request expired. Start again from the app you are connecting."; return; }
    setTimeout(tick, 2000);
  };
  setTimeout(tick, 2000);
})();`;
  return page("Connect to HerdrUp", body, script);
}

/** /continue before the app has approved. */
export function notYetPage(rid: string): Response {
  return page(
    "Connect to HerdrUp",
    `<h1>Not approved yet</h1>\n<p>Approve the connection in HerdrUp first.</p>\n<p><a class="button" href="/oauth/authorize/${escape(rid)}/continue">Continue</a></p>`,
  );
}
