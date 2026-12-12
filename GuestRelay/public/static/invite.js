// The DOM-free part of the invite landing page, imported by i.js and by the tests.

// The Worker serves the page at /i/<payload> only when <payload> is b64url.
var INVITE_PATH = /^\/i\/([^/]+)$/;
// A short link's one path segment: a 12-character id, then a 22-character key.
var SHORT_SEGMENT = /^\/i\/([A-Za-z0-9_-]{12})([A-Za-z0-9_-]{22})$/;
var NONCE_BYTES = 12;
var TAG_BYTES = 16;

/**
 * The invite payload of the page's URL: the path of /i/<payload>, else the fragment of the
 * older /i#<payload> links. Returns "" when the URL carries neither.
 * @param {string} pathname location.pathname
 * @param {string} hash location.hash
 * @returns {string}
 */
export function invitePayload(pathname, hash) {
  var match = INVITE_PATH.exec(pathname);
  return match !== null ? match[1] : hash.replace(/^#/, "");
}

/**
 * The id and key of a short link /i/<id><key>: a path segment of exactly 34 b64url
 * characters. Anything else is a long v1 link, whose payload is always hundreds of
 * characters. Returns null for a long link.
 * @param {string} pathname location.pathname
 * @returns {{ id: string, key: string } | null}
 */
export function shortInvite(pathname) {
  var match = SHORT_SEGMENT.exec(pathname);
  return match !== null ? { id: match[1], key: match[2] } : null;
}

/**
 * Decrypts a short invite's blob, nonce (12) || ciphertext || tag (16), with AES-128-GCM
 * under the link's key and the id as additional data. Returns the b64url of the v1 invite
 * JSON: the same payload a long link carries. Throws when the blob doesn't decrypt, or when
 * the invite's relay isn't `origin`, the relay the blob came from.
 * @param {{ id: string, key: string }} short
 * @param {ArrayBuffer} blob
 * @param {string} origin location.origin
 * @returns {Promise<string>}
 */
export async function openShortInvite(short, blob, origin) {
  var bytes = new Uint8Array(blob);
  if (bytes.length <= NONCE_BYTES + TAG_BYTES) throw new Error("short blob");
  var key = await crypto.subtle.importKey("raw", b64urlBytes(short.key), "AES-GCM", false, ["decrypt"]);
  var plain = new Uint8Array(await crypto.subtle.decrypt(
    { name: "AES-GCM", iv: bytes.subarray(0, NONCE_BYTES), additionalData: new TextEncoder().encode(short.id) },
    key,
    bytes.subarray(NONCE_BYTES),
  ));
  var invite = JSON.parse(new TextDecoder("utf-8", { fatal: true }).decode(plain));
  if (invite === null || typeof invite !== "object" || !isRelay(invite.relay, origin)) {
    throw new Error("relay mismatch");
  }
  var binary = "";
  for (var i = 0; i < plain.length; i++) binary += String.fromCharCode(plain[i]);
  return btoa(binary).replace(/\+/g, "-").replace(/\//g, "_").replace(/=+$/, "");
}

/**
 * The "Open in browser" link: the browser guest on this relay, with the payload the app link
 * carries (a short link's decrypted payload) in the fragment, so it never reaches a server.
 * @param {string} payload b64url invite payload
 * @returns {string}
 */
export function browserLink(payload) {
  return "/web/#" + payload;
}

/** The sole relay origin configured for browser HerdrUp account sign-in (AccountService wrangler.toml). */
export var ACCOUNT_ORIGIN = "https://guest.herdrup.app";
/** The HerdrUp account service origin (AccountService). */
export var ACCOUNT_SERVICE = "https://accounts.herdrup.app";
/** Shared Web Locks name with /web/ (herdrup-desktop src/web/account.ts) so refresh cookie rotations never race across tabs. */
export var REFRESH_LOCK = "herdrup-account-refresh";

/**
 * Whether the vendored browser guest (/web/, built from herdrup-desktop) can redeem this
 * invite. It parses single-agent invites only: its payload parser requires `agent_name`, so a
 * folder invite opened there fails as "not a herdr guest invitation" before any socket opens.
 * Every browser action on the landing page (Open in browser, Only this device, the account
 * sign-in and Add to account links) goes through /web/ and is offered only when this holds;
 * a folder invite keeps the native Open in HerdrUp path alone.
 * @param {object} invite validated invite payload
 * @returns {boolean}
 */
export function browserRedeems(invite) {
  return invite.folder_id === undefined || invite.folder_id === null;
}

/**
 * Whether a decoded invite lets the guest keep the share in a HerdrUp account: the owner's
 * herdr sends `acct: 1` (guest access contract), the page is served from the origin that
 * supports browser account sign-in, and the browser guest can redeem the invite at all
 * (browserRedeems). On legacy relay origins (e.g. guest.herdrup.themartian.app) or invites
 * without `acct: 1`, the landing keeps the plain this-device-only Open in browser flow.
 * @param {object} invite decoded invite payload
 * @param {string} origin location.origin
 * @returns {boolean}
 */
export function accountInvite(invite, origin) {
  return invite.acct === 1 && origin === ACCOUNT_ORIGIN && browserRedeems(invite);
}

/**
 * The install hint under the buttons for this device ("ios", "desktop" or "" as installTarget),
 * naming Open in browser only when the page offers it (browserRedeems).
 * @param {"ios" | "desktop" | ""} target
 * @param {boolean} browser whether Open in browser is offered
 * @returns {string}
 */
export function installHint(target, browser) {
  if (target === "ios") {
    return browser
      ? "No HerdrUp yet? Tap Open in browser, or install it, then come back to this page and tap Open in HerdrUp."
      : "No HerdrUp yet? Install it, then come back to this page and tap Open in HerdrUp.";
  }
  if (target === "desktop") {
    return browser
      ? "No HerdrUp yet? Click Open in browser, or install HerdrUp for desktop, then come back to this page and click Open in HerdrUp."
      : "No HerdrUp yet? Install HerdrUp for desktop, then come back to this page and click Open in HerdrUp.";
  }
  return browser
    ? "No HerdrUp for this device? Tap Open in browser."
    : "This invite opens only in the HerdrUp app on an iPhone, iPad or computer.";
}

/** What the landing says on a device that cannot open a folder invite. */
export const FOLDER_ELSEWHERE_LEAD = "This folder invite opens in HerdrUp on an iPhone or iPad. Open this link there.";

/**
 * What the landing offers for a valid invite on this device ("ios", "desktop" or "" as
 * installTarget). A folder invite opens only in HerdrUp on an iPhone or iPad: HerdrUp
 * Desktop and the browser guest cannot hold a folder share, so anywhere else the page offers
 * no Open in HerdrUp, no install and no browser, and its lead sends the guest to an iPhone or
 * iPad (`lead`; null keeps the invite's own lead). `hint` is the install hint, null to hide it.
 * @param {object} invite validated invite payload
 * @param {"ios" | "desktop" | ""} target
 * @returns {{ open: boolean, install: boolean, browser: boolean, lead: string | null, hint: string | null }}
 */
export function landingActions(invite, target) {
  var browser = browserRedeems(invite);
  if (!browser && target !== "ios") {
    return { open: false, install: false, browser: false, lead: FOLDER_ELSEWHERE_LEAD, hint: null };
  }
  return { open: true, install: target !== "", browser: browser, lead: null, hint: installHint(target, browser) };
}

/**
 * The "Continue with Apple" / "Continue with Google" link: the browser guest with the invite,
 * `bind=1` and the provider in the fragment. The browser guest signs in with that provider when
 * it has no session, then accepts bound to the account.
 * @param {string} payload b64url invite payload
 * @param {"apple" | "google"} provider
 * @returns {string}
 */
export function accountLink(payload, provider) {
  return browserLink(payload) + "&bind=1&provider=" + provider;
}

/**
 * The "Add to your HerdrUp account" link for a browser that is already signed in: the browser
 * guest with the invite and `bind=1` in the fragment (no provider, since the cookie already
 * holds a live session).
 * @param {string} payload b64url invite payload
 * @returns {string}
 */
export function addAccountLink(payload) {
  return browserLink(payload) + "&bind=1";
}

/**
 * Checks whether this browser already holds a live HerdrUp account session cookie on
 * ACCOUNT_SERVICE, serialized with `/web/` via Web Locks so cookie rotation never races with
 * an open tab. Any network error, non-200 status, or timeout resolves to `{ signedIn: false }`.
 * @param {typeof fetch} fetcher
 * @param {{ request<T>(name: string, run: () => Promise<T>): Promise<T> } | null | undefined} locks
 * @param {number} [timeoutMs]
 * @returns {Promise<{ signedIn: boolean, displayHint: string | null }>}
 */
export async function checkSignedIn(fetcher, locks, timeoutMs) {
  var limit = typeof timeoutMs === "number" && timeoutMs > 0 ? timeoutMs : 2500;
  var probe = async function () {
    var controller = typeof AbortController === "function" ? new AbortController() : null;
    var timer = setTimeout(function () { if (controller !== null) controller.abort(); }, limit);
    try {
      var response = await fetcher(ACCOUNT_SERVICE + "/v1/auth/refresh", {
        method: "POST",
        credentials: "include",
        cache: "no-store",
        signal: controller !== null ? controller.signal : undefined,
      });
      if (!response.ok) return { signedIn: false, displayHint: null };
      var body = await response.json();
      if (body === null || typeof body !== "object" || typeof body.account_id !== "string" || body.account_id === "") {
        return { signedIn: false, displayHint: null };
      }
      var hint = typeof body.display_hint === "string" && body.display_hint !== "" ? body.display_hint : null;
      return { signedIn: true, displayHint: hint };
    } catch (e) {
      return { signedIn: false, displayHint: null };
    } finally {
      clearTimeout(timer);
    }
  };
  try {
    if (locks && typeof locks.request === "function") {
      return await locks.request(REFRESH_LOCK, probe);
    }
    return await probe();
  } catch (e) {
    return { signedIn: false, displayHint: null };
  }
}

/**
 * Which of the four agent gradients an agent's avatar tile uses (0 default, 1 claude, 2 codex,
 * 3 gemini), from its name: FNV-1a 64 over the UTF-8 bytes, the high bits folded down, mod 4.
 * The same function as HerdrKit AgentPresentation.colorIndex and herdrup-desktop
 * internal/herdr/board.go TintIndex (src/web/board.ts tintIndex), so the invite shows the
 * colour the agent lists show.
 * @param {string} name
 * @returns {number}
 */
export function tintIndex(name) {
  var h = 0xcbf29ce484222325n;
  for (var b of new TextEncoder().encode(name)) h = BigInt.asUintN(64, (h ^ BigInt(b)) * 0x100000001b3n);
  return Number((h ^ (h >> 32n)) % 4n);
}

/**
 * Which HerdrUp this browser's device installs: "ios" on an iPhone or iPad (iPadOS Safari
 * reports a Mac, told apart by its touch screen), "desktop" on a Windows, Mac or Linux
 * computer (HerdrUp Desktop), "" anywhere else, such as Android, which has no HerdrUp.
 * @param {string} userAgent navigator.userAgent
 * @param {number} maxTouchPoints navigator.maxTouchPoints
 * @returns {"ios" | "desktop" | ""}
 */
export function installTarget(userAgent, maxTouchPoints) {
  if (/iPhone|iPad|iPod/.test(userAgent)) return "ios";
  if (/Macintosh/.test(userAgent)) return maxTouchPoints > 1 ? "ios" : "desktop";
  if (/Android|Mobile/.test(userAgent)) return "";
  if (/Windows|Linux|X11/.test(userAgent)) return "desktop";
  return "";
}

/**
 * Whether an invite's relay names this page's relay: the page origin exactly, with or without
 * one trailing slash, as the app accepts (GuestInvite.Web.isOnRelay). Compared as strings, not
 * parsed: the payload is handed to the app unchanged, and a parser-ambiguous spelling (a
 * backslash, dot segments, credentials) can mean this relay to the browser's URL parser and
 * another host to the app's (review of #608).
 * @param {unknown} relay
 * @param {string} origin
 */
export function isRelay(relay, origin) {
  return typeof relay === "string" && (relay === origin || relay === origin + "/");
}

function isInviteText(value) {
  return typeof value === "string" && value.trim().length > 0 && value.length <= 200;
}

/**
 * Validates the display fields of a decoded v1 invite payload: either a single-agent invite
 * (`agent_name` set, no `folder_id`/`folder_name`) or a dynamic folder invite (`folder_id` set,
 * `agent_name` absent or null, optional `folder_name`).
 * @param {unknown} invite
 * @returns {boolean}
 */
export function validInvite(invite) {
  if (invite === null || typeof invite !== "object" || invite.v !== 1) return false;
  if (!isInviteText(invite.machine_label) || !isInviteText(invite.owner_name) ||
      !isInviteText(invite.guest_name) || typeof invite.expires_unix !== "number") {
    return false;
  }
  var hasFolder = invite.folder_id !== undefined && invite.folder_id !== null;
  var hasAgent = invite.agent_name !== undefined && invite.agent_name !== null;
  if (hasFolder) {
    if (hasAgent) return false;
    if (!isInviteText(invite.folder_id)) return false;
    if (invite.folder_name !== undefined && invite.folder_name !== null && !isInviteText(invite.folder_name)) {
      return false;
    }
    return true;
  }
  if (invite.folder_name !== undefined && invite.folder_name !== null) return false;
  return isInviteText(invite.agent_name);
}

/**
 * Computes the plain-text labels and avatar metadata the /i/ landing page renders for a valid
 * single-agent or dynamic folder invite.
 * @param {object} invite validated v1 invite payload
 * @param {string} device "phone" | "computer" | "device"
 */
export function inviteSummary(invite, device) {
  var isFolder = isInviteText(invite.folder_id);
  if (isFolder) {
    var folderName = isInviteText(invite.folder_name) ? invite.folder_name : invite.folder_id;
    return {
      isFolder: true,
      targetLabel: "Folder",
      targetValue: folderName,
      // A folder is not an agent: no initial and no agent gradient, a neutral folder glyph
      // (as the app's accept hero) instead.
      avatarText: "",
      avatarTint: null,
      avatarGlyph: "folder",
      pageTitle: invite.owner_name + " shared folder " + folderName + " with you · HerdrUp",
      heading: invite.owner_name + " shared folder " + folderName + " with you",
      lead: "You'll see every agent in this folder and send them messages and files from this " + device + ".",
      noteTarget: "agents in folder " + folderName,
    };
  }
  return {
    isFolder: false,
    targetLabel: "Agent",
    targetValue: invite.agent_name,
    avatarText: Array.from(invite.agent_name)[0].toUpperCase(),
    avatarTint: tintIndex(invite.agent_name),
    avatarGlyph: null,
    pageTitle: invite.owner_name + " shared " + invite.agent_name + " with you · HerdrUp",
    heading: invite.owner_name + " shared " + invite.agent_name + " with you",
    lead: "You'll be able to watch it work and send it messages and files from this " + device + ".",
    noteTarget: invite.agent_name,
  };
}

function b64urlBytes(text) {
  var base64 = text.replace(/-/g, "+").replace(/_/g, "/");
  var binary = atob(base64 + "===".slice((base64.length + 3) % 4));
  var bytes = new Uint8Array(binary.length);
  for (var i = 0; i < binary.length; i++) bytes[i] = binary.charCodeAt(i);
  return bytes;
}
