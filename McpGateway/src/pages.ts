// The browser pages of the authorization flow and of invite links. One look for all of them, that
// of HerdrUp's own invitation page on guest.herdrup.app (GuestRelay public/i.html and
// static/i.css): its palette, type, cards and buttons, dark as it is. Everything is inline; the
// style and the one script are allowed by a per-response nonce, nothing loads from anywhere else.

import { randomId } from "./bytes";
import { APP_ORIGIN, ISSUER, REQUEST_TTL_MS } from "./env";
import { NO_STORE } from "./http";

const HTML_HEADERS: Record<string, string> = { ...NO_STORE, "Content-Type": "text/html; charset=utf-8", "X-Content-Type-Options": "nosniff", "X-Frame-Options": "DENY" };

const escape = (text: string): string =>
  text.replace(/[&<>"']/g, (char) => ({ "&": "&amp;", "<": "&lt;", ">": "&gt;", '"': "&quot;", "'": "&#39;" })[char]!);

// GuestRelay's tokens (static/i.css). Geist and IBM Plex Mono are used where installed: the CSP
// allows no font file, and inlining them would add about 50 KB to every page.
const STYLE = `
:root{--ground:#13162A;--surface:#1D2038;--raised:#262A45;--hair:#2E3358;--hairq:#232742;
  --ink:#EEF0F7;--dim:#99A0BC;--faint:#666D91;
  --app:"Geist",-apple-system,BlinkMacSystemFont,"Segoe UI",system-ui,sans-serif;
  --mono:"IBM Plex Mono",ui-monospace,SFMono-Regular,Menlo,monospace;color-scheme:dark}
*{box-sizing:border-box;margin:0;padding:0}
html,body{min-height:100%;background:var(--ground);color:var(--ink);font-family:var(--app);line-height:1.5;-webkit-font-smoothing:antialiased}
main{max-width:440px;margin:0 auto;padding:max(28px,env(safe-area-inset-top)) 16px max(34px,env(safe-area-inset-bottom))}
a{color:var(--ink)}
strong{font-weight:600;color:var(--ink)}
.brand{display:flex;align-items:center;justify-content:center;gap:8px;font:600 15px var(--app);color:var(--dim)}
.brand svg{width:28px;height:28px;flex:none}
.hero{margin:34px 8px 0;text-align:center}
.hero h1{font:700 24px/1.25 var(--app);letter-spacing:-.01em;overflow-wrap:anywhere;text-wrap:balance}
.text{margin-top:18px;font-size:15px;color:var(--dim);text-align:center}
.hero p{font-size:15px;color:var(--dim);margin-top:8px;overflow-wrap:anywhere}
.sec{display:flex;align-items:center;gap:8px;margin:28px 0 8px;font:600 12px var(--mono);letter-spacing:.13em;color:var(--faint);text-transform:uppercase}
.sec::after{content:"";flex:1;height:1px;background:var(--hairq)}
.card{background:var(--surface);border:1px solid var(--hair);border-radius:18px}
.card.pad{padding:16px;font-size:15px;color:var(--dim)}
.card.pad>*+*{margin-top:12px}
.note{margin-top:18px;padding:12px 14px;border-radius:14px;background:var(--surface);border:1px solid var(--hair);color:var(--dim);font-size:13.5px;overflow-wrap:anywhere}
.note>*+*{margin-top:8px}
.actions{margin-top:22px;display:flex;flex-direction:column;gap:10px}
.btn{height:50px;border-radius:25px;display:flex;align-items:center;justify-content:center;width:100%;padding:0 20px;border:0;font:600 16px var(--app);text-decoration:none;cursor:pointer;background:var(--raised);color:var(--ink)}
.btn.primary{background:var(--ink);color:var(--ground)}
.btn:disabled{opacity:.55;cursor:default}
.row{display:flex;flex-wrap:wrap;gap:8px}
.btn.small{width:auto;height:38px;border-radius:19px;padding:0 16px;font-size:14px}
.hint{font-size:12.5px;color:var(--faint);text-align:center;margin-top:12px}
.status{font-size:14px;color:var(--dim);text-align:center;min-height:21px}
.code{font:500 30px var(--mono);letter-spacing:.18em;text-align:center;color:var(--ink)}
.field{display:flex;align-items:center;gap:8px;background:var(--surface);border:1px solid var(--hair);border-radius:14px;padding:6px 6px 6px 14px}
.card .field{background:var(--ground)}
.field .value{flex:1;min-width:0;font:500 13px/1.5 var(--mono);color:var(--ink);white-space:nowrap;overflow:hidden;text-overflow:ellipsis;user-select:all}
.field.wrap{align-items:flex-start}
.field.wrap .value{white-space:pre-wrap;overflow-wrap:anywhere;padding:7px 0}
.copy{flex:none;height:34px;padding:0 14px;border-radius:17px;border:0;background:var(--raised);color:var(--ink);font:600 13.5px var(--app);cursor:pointer}
.lead{margin-top:10px;font-size:13.5px;color:var(--faint);text-align:center}
.apps{margin-top:14px;overflow:hidden}
.apps details+details{border-top:1px solid var(--hairq)}
.apps summary{list-style:none;display:flex;align-items:center;justify-content:space-between;gap:12px;padding:14px 16px;font:600 15px var(--app);cursor:pointer}
.apps summary::-webkit-details-marker{display:none}
.apps summary::after{content:"";flex:none;width:7px;height:7px;margin-right:4px;border-right:2px solid var(--faint);border-bottom:2px solid var(--faint);transform:translateY(-2px) rotate(45deg)}
.apps details[open] summary::after{transform:translateY(2px) rotate(-135deg)}
.apps .body{padding:0 16px 16px;font-size:14px;color:var(--dim)}
.apps .body>*+*{margin-top:12px}
ol{padding-left:20px}
li+li{margin-top:4px}
`;

// The HerdrUp mark (GuestRelay static/icon.svg), drawn inline: the CSP allows no image.
const LOGO = `<svg viewBox="0 0 1024 1024" aria-hidden="true"><rect width="1024" height="1024" rx="230" fill="#1A1B26"/><g transform="translate(62,44) scale(9)"><circle cx="50" cy="62" r="26" fill="#B8C1F0"/><ellipse cx="19" cy="60" rx="9" ry="6.5" fill="#B8C1F0"/><ellipse cx="81" cy="60" rx="9" ry="6.5" fill="#B8C1F0"/><circle cx="32" cy="38" r="13" fill="#B8C1F0"/><circle cx="50" cy="30" r="14" fill="#B8C1F0"/><circle cx="68" cy="38" r="13" fill="#B8C1F0"/><g fill="none" stroke="#1A1B26" stroke-width="8" stroke-linecap="round" stroke-linejoin="round"><path d="M40,54 L46,61 L40,68"/><path d="M56,64 L66,64"/></g></g></svg>`;

/** Every button with data-copy="id" copies that element's whole text, even when CSS shortens it. */
const COPY_SCRIPT = `for (const button of document.querySelectorAll("button[data-copy]")) {
  const source = document.getElementById(button.dataset.copy), text = button.textContent;
  button.addEventListener("click", async () => {
    try { await navigator.clipboard.writeText(source.textContent); button.textContent = "Copied"; }
    catch { getSelection().selectAllChildren(source); button.textContent = "Selected"; }
    setTimeout(() => { button.textContent = text; }, 2000);
  });
}`;

function page(title: string, body: string, script = "", status = 200): Response {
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
<meta name="viewport" content="width=device-width, initial-scale=1, viewport-fit=cover">
<meta name="color-scheme" content="dark">
<meta name="theme-color" content="#13162A">
<meta name="robots" content="noindex">
<title>${escape(title)}</title>
<style nonce="${nonce}">${STYLE}</style>
</head>
<body>
<main>
<header class="brand">${LOGO}<span>HerdrUp</span></header>
${body}
</main>
${script === "" ? "" : `<script nonce="${nonce}">${script}</script>`}
</body>
</html>
`;
  return new Response(html, { status, headers: { ...HTML_HEADERS, "Content-Security-Policy": csp } });
}

/** The heading block; both arguments are HTML already escaped. */
const hero = (title: string, lead = ""): string => `<section class="hero"><h1>${title}</h1>${lead === "" ? "" : `<p>${lead}</p>`}</section>`;

/** A value in one box with Copy at its right: shortened with an ellipsis, or wrapped. */
const copyBox = (id: string, value: string, wrap = false, tag = "code"): string =>
  `<div class="field${wrap ? " wrap" : ""}"><${tag} class="value" id="${id}">${escape(value)}</${tag}><button class="copy" type="button" data-copy="${id}">Copy</button></div>`;

/** An error the browser sees instead of a redirect (the redirect URI is not trusted yet, or
 *  the request is gone). */
export function errorPage(status: number, message: string): Response {
  return page("HerdrUp", `${hero("This connection can't continue", escape(message))}\n<p class="hint">Start again from the app you are connecting.</p>`, "", status);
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
  const client = escape(view.clientName);
  const body = `${hero(`Connect ${client} to HerdrUp`, `<strong>${client}</strong> (returns to <strong>${escape(view.redirectHost)}</strong>) wants to read and message HerdrUp agents.`)}
<div class="sec">They are your agents</div>
<div class="card pad">
<p>Open HerdrUp, type this code there and choose the agents.</p>
<p class="code">${escape(view.humanCode)}</p>
<a class="btn primary" href="${escape(appLink(view.rid))}">Open HerdrUp</a>
</div>
<div class="sec">They are someone else's agents</div>
<div class="card pad">
<p>Send them this message. They approve, and this page continues by itself.</p>
${copyBox("message", ownerMessage(view), true, "pre")}
</div>
<div class="sec">Keep this page open</div>
<p id="status" class="status" role="status">Waiting for approval in HerdrUp…</p>
<noscript><div class="actions"><a class="btn" href="${escape(continueUrl)}">I approved it in HerdrUp, continue</a></div></noscript>`;
  const script = `(() => {
${COPY_SCRIPT}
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

/** What whoever is connecting sends to the owner of the agents. The client's name stays out: it
 *  is chosen by whoever registers the client, and plain text shows nowhere where it ends. The
 *  app shows the name and redirect host from the gateway instead. */
function ownerMessage(view: ApprovalView): string {
  return `Please connect an AI app to your HerdrUp agents for me.
1. Open ${ISSUER}/approve/${view.rid}
2. Type this code in HerdrUp: ${view.humanCode}
It works for ${REQUEST_TTL_MS / 60_000} minutes.`;
}

const INVITE_GONE = "It was already used, or it is no longer valid.";

/** The one answer for an invite link that cannot connect: used, expired, withdrawn or never
 *  issued look alike, so the page tells nobody which links exist or what became of them. */
export function inviteGonePage(): Response {
  return page("HerdrUp", `${hero("This link no longer works", escape(INVITE_GONE))}\n<p class="hint">Ask the person who sent it to you for a new one.</p>`, "", 410);
}

/** What an invite shares, in words: the agent's or folder's name the app gave, or how many
 *  agents. Never the invite's label, the owner's own name for the person. */
const sharedThing = (what: string | null, agentCount: number): string => (what !== null ? escape(what) : agentCount === 1 ? "an agent" : `${agentCount} agents`);

export interface InviteAuthorizeView {
  clientName: string;
  redirectHost: string;
  from: string | null;
  what: string | null;
  agentCount: number;
  /** Where the Connect button posts (same origin). */
  connectPath: string;
}

/** An invite's authorize page: no code to pass on, since the owner started this. One button,
 *  a fetch POST the browser's cookie binds, then on to the client. */
export function inviteAuthorizePage(view: InviteAuthorizeView): Response {
  const client = escape(view.clientName);
  const who = view.from === null ? "Someone" : `<strong>${escape(view.from)}</strong>`;
  const what = view.what === null ? sharedThing(null, view.agentCount) : `<strong>${escape(view.what)}</strong>`;
  const body = `${hero(`Connect ${client} to HerdrUp`, `${who} invited you to use ${what}.`)}
<div class="note"><p><strong>${client}</strong> (returns to <strong>${escape(view.redirectHost)}</strong>) will be able to read these agents and give them work.</p></div>
<div class="actions"><button class="btn primary" id="connect" type="button">Connect</button></div>
<p id="status" class="status" role="status"></p>
<noscript><p class="hint">This page needs JavaScript to connect.</p></noscript>`;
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
      // 403 and 410 are final; anything else may work on another try.
      if (response.status !== 403 && response.status !== 410) button.disabled = false;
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

export function aiAppGuides(address: string, what: string | null): AiAppGuide[] {
  const name = what === null ? "HerdrUp" : `HerdrUp ${what}`;
  const claude = `https://claude.ai/customize/connectors?modal=add-custom-connector&connectorName=${encodeURIComponent(name)}&connectorUrl=${encodeURIComponent(address)}`;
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

/** One app's row in the list, folded until opened; one open at a time. */
function guideHtml(guide: AiAppGuide, index: number): string {
  const parts = [`<details name="app">\n<summary>${escape(guide.title)}</summary>\n<div class="body">`];
  const buttons: string[] = [];
  if (guide.link !== null) buttons.push(`<a class="btn small" href="${escape(guide.link.href)}" target="_blank" rel="noreferrer noopener">${escape(guide.link.text)}</a>`);
  if (guide.copy) buttons.push(`<button class="btn small" type="button" data-copy="address">Copy address</button>`);
  if (buttons.length > 0) parts.push(`<div class="row">${buttons.join("")}</div>`);
  if (guide.steps.length > 0) parts.push(`<ol>${guide.steps.map((step) => `<li>${escape(step)}</li>`).join("")}</ol>`);
  if (guide.command !== null) parts.push(copyBox(`command-${index}`, guide.command, true));
  if (guide.note !== null) parts.push(`<p>${escape(guide.note)}</p>`);
  parts.push("</div>\n</details>");
  return parts.join("\n");
}

export interface InviteLinkView {
  /** The invite's MCP address, or null when it can no longer connect. */
  address: string | null;
  from: string | null;
  what: string | null;
  agentCount: number;
  /** The guest chat invitation the link also carries, if any. */
  chatCode: string | null;
}

function linkHeading(view: InviteLinkView): string {
  if (view.from !== null) return `${escape(view.from)} shared ${sharedThing(view.what, view.agentCount)} with you`;
  if (view.what !== null) return `${escape(view.what)} was shared with you`;
  return view.agentCount === 1 ? "An agent was shared with you" : `${view.agentCount} agents were shared with you`;
}

/** What the bare link (/i/S, or /i/S/CODE with a chat invitation) shows a person who opens it.
 *  It only reads: opening it never uses the invite up. */
export function inviteLinkPage(view: InviteLinkView): Response {
  const parts: string[] = [];
  if (view.address === null) parts.push(hero("Chat on HerdrUp"));
  else parts.push(hero(linkHeading(view), view.what !== null && view.agentCount > 1 ? `${view.agentCount} agents` : ""));
  if (view.chatCode !== null) {
    const chat = `${APP_ORIGIN}/i/${encodeURIComponent(view.chatCode)}`;
    parts.push(`<div class="actions"><a class="btn primary" href="${escape(chat)}" rel="noreferrer noopener">Chat in the browser</a></div>`);
  }
  parts.push(`<div class="sec">In an AI app</div>`);
  if (view.address === null) {
    parts.push(`<div class="card pad"><p>${escape(INVITE_GONE_MESSAGE)}</p></div>`);
    return page("HerdrUp", parts.join("\n"));
  }
  parts.push(copyBox("address", view.address));
  parts.push(`<p class="lead">Works with any app that takes an MCP server address.</p>`);
  parts.push(`<div class="card apps">\n${aiAppGuides(view.address, view.what).map(guideHtml).join("\n")}\n</div>`);
  return page("HerdrUp", parts.join("\n"), `(() => {\n${COPY_SCRIPT}\n})();`);
}

/** What that link opens for the owner. It says nothing about the request, not even whether there is
 *  one: whoever holds the link may have it from anywhere, and the app asks with the owner's account. */
export function ownerPage(rid: string): Response {
  return page(
    "Connect to HerdrUp",
    `${hero("Someone wants to connect an AI app to your agents")}
<div class="note">
<p>Whoever sent you this link and the code gets access to the agents you pick, in their own AI app: they can read those agents and give them work.</p>
<p><strong>Continue only if you know them and expected this.</strong></p>
</div>
<p class="text">Open HerdrUp, type the code they sent you, and choose the agents.</p>
<div class="actions"><a class="btn primary" href="${escape(appLink(rid))}">Open HerdrUp</a></div>
<p class="hint">Nothing opens? HerdrUp must be installed on this device, with you signed in.</p>`,
  );
}

/** /continue before the app has approved. */
export function notYetPage(rid: string): Response {
  return page(
    "Connect to HerdrUp",
    `${hero("Not approved yet", "Approve the connection in HerdrUp first.")}\n<div class="actions"><a class="btn primary" href="/oauth/authorize/${escape(rid)}/continue">Continue</a></div>`,
  );
}
