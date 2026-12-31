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
h2 { font-size: 1.05rem; margin: 28px 0 8px; }
p { margin: 0 0 14px; }
.code { font: 600 1.6rem ui-monospace, SFMono-Regular, Menlo, monospace; letter-spacing: 0.15em; margin: 8px 0 18px; }
.button { display: inline-block; padding: 10px 16px; border: 1px solid currentColor; border-radius: 999px; background: none; color: inherit; font: inherit; text-decoration: none; cursor: pointer; }
.message { white-space: pre-wrap; overflow-wrap: anywhere; user-select: all; padding: 12px 14px; border: 1px solid color-mix(in srgb, currentColor 25%, transparent); border-radius: 8px; font: inherit; font-size: 0.92rem; margin: 0 0 14px; }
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

const appLink = (rid: string): string => `herdrup://mcp-connect?gateway=${encodeURIComponent(ISSUER)}&request=${encodeURIComponent(rid)}`;

/** The page the client opens: what is connecting, the human code to type in HerdrUp (proof that
 *  whoever approves sees this page or was sent the code by who does), and a poll that continues to
 *  the client once the app approves. The agents may be someone else's: then this page's own address
 *  is no use to them (opened again, it starts another request with another code), so it offers a
 *  message to send instead. */
export function approvalPage(view: ApprovalView): Response {
  const statusUrl = `/oauth/authorize/${view.rid}/status`;
  const continueUrl = `/oauth/authorize/${view.rid}/continue`;
  const body = `<h1>Connect ${escape(view.clientName)} to HerdrUp</h1>
<p><strong>${escape(view.clientName)}</strong> (returns to <strong>${escape(view.redirectHost)}</strong>) wants to read and message HerdrUp agents.</p>
<h2>They are your agents</h2>
<p>Open HerdrUp, type this code there and choose the agents.</p>
<p class="code">${escape(view.humanCode)}</p>
<p><a class="button" href="${escape(appLink(view.rid))}">Open HerdrUp</a></p>
<h2>They are someone else's agents</h2>
<p>Send them this message. They approve, and this page continues by itself.</p>
<pre class="message" id="message">${escape(ownerMessage(view))}</pre>
<p><button class="button" id="copy" type="button">Copy message</button></p>
<h2>Keep this page open</h2>
<p id="status" class="muted" role="status">Waiting for approval in HerdrUp…</p>
<noscript><p><a class="button" href="${escape(continueUrl)}">I approved it in HerdrUp, continue</a></p></noscript>`;
  const script = `(() => {
  const status = document.getElementById("status");
  const copy = document.getElementById("copy"), message = document.getElementById("message");
  copy.addEventListener("click", async () => {
    try { await navigator.clipboard.writeText(message.textContent); copy.textContent = "Copied"; }
    catch { getSelection().selectAllChildren(message); copy.textContent = "Selected: copy it now"; }
    setTimeout(() => { copy.textContent = "Copy message"; }, 4000);
  });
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

/** What whoever is connecting sends to the owner of the agents. */
function ownerMessage(view: ApprovalView): string {
  return `Please connect ${view.clientName} to your HerdrUp agents for me.
1. Open ${ISSUER}/approve/${view.rid}
2. Type this code in HerdrUp: ${view.humanCode}
It works for 15 minutes.`;
}

/** What that link opens for the owner. It says nothing about the request, not even whether there is
 *  one: whoever holds the link may have it from anywhere, and the app asks with the owner's account. */
export function ownerPage(rid: string): Response {
  return page(
    "Connect to HerdrUp",
    `<h1>Someone wants to connect an AI app to your agents</h1>
<p>Open HerdrUp, type the code they sent you, and choose the agents. The app can then read those agents and give them work.</p>
<p><a class="button" href="${escape(appLink(rid))}">Open HerdrUp</a></p>
<p>Only do this if you know who sent you the link and expected it.</p>
<p class="muted">Nothing opens? HerdrUp must be installed on this device, with you signed in.</p>`,
  );
}

/** /continue before the app has approved. */
export function notYetPage(rid: string): Response {
  return page(
    "Connect to HerdrUp",
    `<h1>Not approved yet</h1>\n<p>Approve the connection in HerdrUp first.</p>\n<p><a class="button" href="/oauth/authorize/${escape(rid)}/continue">Continue</a></p>`,
  );
}
