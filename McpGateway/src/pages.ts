// The browser pages of the authorization flow: plain HTML, neutral styling, one inline script
// and style allowed by a per-response nonce, nothing loaded from anywhere else.

import { randomId } from "./bytes";
import { APP_ORIGIN, ISSUER, REQUEST_TTL_MS } from "./env";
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
ol { margin: 0 0 14px; padding-left: 22px; }
details { margin: 0 0 10px; }
summary { cursor: pointer; font-weight: 600; padding: 4px 0; }
details[open] summary { margin-bottom: 8px; }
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

/** What whoever is connecting sends to the owner of the agents. The client's name stays out: it
 *  is chosen by whoever registers the client, and plain text shows nowhere where it ends. The
 *  app shows the name and redirect host from the gateway instead. */
function ownerMessage(view: ApprovalView): string {
  return `Please connect an AI app to your HerdrUp agents for me.
1. Open ${ISSUER}/approve/${view.rid}
2. Type this code in HerdrUp: ${view.humanCode}
It works for ${REQUEST_TTL_MS / 60_000} minutes.`;
}

/** The one answer for an invite link that cannot connect: used, expired, withdrawn or never
 *  issued look alike, so the page tells nobody which links exist or what became of them. */
export function inviteGonePage(): Response {
  const response = page(
    "HerdrUp",
    `<h1>This link no longer works</h1>\n<p>${escape(INVITE_GONE)}</p>\n<p class="muted">Ask the person who sent it to you for a new one.</p>`,
  );
  return new Response(response.body, { status: 410, headers: response.headers });
}

const INVITE_GONE = "It was already used, or it is no longer valid.";

export interface InviteAuthorizeView {
  clientName: string;
  redirectHost: string;
  label: string;
  from: string | null;
  /** Where the Connect button posts (same origin). */
  connectPath: string;
}

/** An invite's authorize page: no code to pass on, since the owner started this. One button,
 *  a fetch POST the browser's cookie binds, then on to the client. */
export function inviteAuthorizePage(view: InviteAuthorizeView): Response {
  const who = view.from === null ? "Someone" : `<strong>${escape(view.from)}</strong>`;
  const body = `<h1>Connect ${escape(view.clientName)} to HerdrUp</h1>
<p>${who} invited you to use their HerdrUp agents: <strong>${escape(view.label)}</strong>.</p>
<p><strong>${escape(view.clientName)}</strong> (returns to <strong>${escape(view.redirectHost)}</strong>) will be able to read these agents and give them work.</p>
<p><button class="button" id="connect" type="button">Connect</button></p>
<p id="status" class="muted" role="status"></p>
<noscript><p>This page needs JavaScript to connect.</p></noscript>`;
  const script = `(() => {
  const button = document.getElementById("connect"), status = document.getElementById("status");
  button.addEventListener("click", async () => {
    button.disabled = true;
    status.textContent = "Connecting…";
    try {
      const response = await fetch(${JSON.stringify(view.connectPath)}, { method: "POST", credentials: "same-origin", cache: "no-store", headers: { "Content-Type": "application/json" }, body: "{}" });
      const answer = await response.json();
      if (response.ok && typeof answer.redirect === "string") { location.assign(answer.redirect); return; }
      status.textContent = typeof answer.message === "string" ? answer.message : "This didn't work. Try again.";
      if (response.status === 429) button.disabled = false;
    } catch {
      status.textContent = "This didn't work. Check your connection and try again.";
      button.disabled = false;
    }
  });
})();`;
  return page("Connect to HerdrUp", body, script);
}

/** The Connect button's refusals, as the authorize page shows them. */
export const INVITE_GONE_MESSAGE = `This link no longer works. ${INVITE_GONE} Ask the person who sent it to you for a new one.`;
export const INVITE_RESTART_MESSAGE = "This page expired. Start again from the app you are connecting.";

/** How to add the invite's address in one app: a title, short numbered steps, and where it helps
 *  a link, a button that copies the address, a command to paste, or a note. One entry per app,
 *  so the wording is checked in one place. */
interface AiAppGuide {
  title: string;
  link: { text: string; href: string } | null;
  copy: boolean;
  command: string | null;
  steps: string[];
  note: string | null;
}

export function aiAppGuides(address: string, label: string): AiAppGuide[] {
  const claude = `https://claude.ai/customize/connectors?modal=add-custom-connector&connectorName=${encodeURIComponent(`HerdrUp ${label}`)}&connectorUrl=${encodeURIComponent(address)}`;
  const none = { link: null, copy: false, command: null, steps: [], note: null };
  return [
    {
      ...none,
      title: "Claude",
      link: { text: "Use in Claude", href: claude },
      note: "Claude opens with everything filled in. Confirm, then press Connect. In a company account, only its owner can add it.",
    },
    {
      ...none,
      title: "ChatGPT",
      link: { text: "Open ChatGPT Plugins", href: "https://chatgpt.com/plugins" },
      copy: true,
      steps: [
        "Open Plugins in ChatGPT on the web.",
        "Press the plus button, then \u201cAdd custom MCP server\u201d.",
        "Enter any name and paste the address as Server URL.",
        "Choose \u201cI understand and want to continue\u201d, then \u201cCreate as a plugin\u201d.",
      ],
    },
    {
      ...none,
      title: "Orca",
      copy: true,
      steps: ["Open Settings, then MCP servers.", "Press \u201cAdd a server\u201d, then \u201cCustom server\u201d.", "Paste the address and press Add."],
      note: "The sign-in opens in your browser. It applies to new sessions.",
    },
    {
      ...none,
      title: "Claude Code",
      command: `claude mcp add --transport http herdrup ${address}`,
      steps: ["Run this command.", "In Claude Code, type /mcp to sign in."],
    },
    {
      ...none,
      title: "Codex",
      command: `codex mcp add herdrup --url ${address}\ncodex mcp login herdrup`,
      steps: ["Run these commands; the second one signs in."],
    },
    { ...none, title: "Another app", copy: true, note: "Add it as a remote MCP server." },
  ];
}

/** One app's help, folded until opened. */
function guideHtml(guide: AiAppGuide): string {
  const parts = [`<details>\n<summary>${escape(guide.title)}</summary>`];
  const buttons: string[] = [];
  if (guide.link !== null) buttons.push(`<a class="button" href="${escape(guide.link.href)}" target="_blank" rel="noreferrer noopener">${escape(guide.link.text)}</a>`);
  if (guide.copy) buttons.push(`<button class="button" type="button" data-copy>Copy address</button>`);
  if (buttons.length > 0) parts.push(`<p>${buttons.join(" ")}</p>`);
  if (guide.steps.length > 0) parts.push(`<ol>${guide.steps.map((step) => `<li>${escape(step)}</li>`).join("")}</ol>`);
  if (guide.command !== null) parts.push(`<pre class="message">${escape(guide.command)}</pre>`);
  if (guide.note !== null) parts.push(`<p>${escape(guide.note)}</p>`);
  parts.push("</details>");
  return parts.join("\n");
}

export interface InviteLinkView {
  /** The invite's MCP address, or null when it can no longer connect. */
  address: string | null;
  label: string;
  from: string | null;
  agentCount: number;
  /** The guest chat invitation the link also carries, if any. */
  chatCode: string | null;
}

/** What the bare link (/i/S, or /i/S/CODE with a chat invitation) shows a person who opens it.
 *  It only reads: opening it never uses the invite up. */
export function inviteLinkPage(view: InviteLinkView): Response {
  const parts: string[] = [];
  if (view.address === null) parts.push("<h1>Chat on HerdrUp</h1>");
  else if (view.from === null) parts.push(`<h1>${escape(view.label)} was shared with you</h1>`);
  else parts.push(`<h1>${escape(view.from)} shared ${escape(view.label)} with you</h1>`);
  if (view.chatCode !== null) {
    const chat = `${APP_ORIGIN}/i/${encodeURIComponent(view.chatCode)}`;
    parts.push(`<p><a class="button" href="${escape(chat)}" rel="noreferrer noopener">Chat in the browser</a></p>`);
  }
  if (view.address === null) {
    parts.push(`<h2>In an AI app</h2>\n<p>${escape(INVITE_GONE_MESSAGE)}</p>`);
    return page("HerdrUp", parts.join("\n"));
  }
  const agents = view.agentCount === 1 ? "1 agent" : `${view.agentCount} agents`;
  parts.splice(1, 0, `<p>${escape(agents)}.</p>`);
  parts.push(`<h2>In an AI app</h2>
<pre class="message" id="address">${escape(view.address)}</pre>
<p><button class="button" type="button" data-copy>Copy</button></p>
<p class="muted">Works with any app that takes an MCP server address.</p>`);
  for (const guide of aiAppGuides(view.address, view.label)) parts.push(guideHtml(guide));
  const script = `(() => {
  const address = document.getElementById("address");
  for (const button of document.querySelectorAll("button[data-copy]")) {
    const text = button.textContent;
    button.addEventListener("click", async () => {
      try { await navigator.clipboard.writeText(address.textContent); button.textContent = "Copied"; }
      catch { getSelection().selectAllChildren(address); button.textContent = "Selected: copy it now"; }
      setTimeout(() => { button.textContent = text; }, 4000);
    });
  }
})();`;
  return page("HerdrUp", parts.join("\n"), script);
}

/** What that link opens for the owner. It says nothing about the request, not even whether there is
 *  one: whoever holds the link may have it from anywhere, and the app asks with the owner's account. */
export function ownerPage(rid: string): Response {
  return page(
    "Connect to HerdrUp",
    `<h1>Someone wants to connect an AI app to your agents</h1>
<p>Whoever sent you this link and the code gets access to the agents you pick, in their own AI app: they can read those agents and give them work.</p>
<p><strong>Continue only if you know them and expected this.</strong></p>
<p>Open HerdrUp, type the code they sent you, and choose the agents.</p>
<p><a class="button" href="${escape(appLink(rid))}">Open HerdrUp</a></p>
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
