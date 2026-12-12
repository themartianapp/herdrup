// Renders a guest invite from the URL: the path of /i/<payload>, or the fragment of older
// /i#<payload> links. The payload is b64url(JSON) as defined in the guest access contract.
// A short link /i/<id><key> instead names an encrypted blob on this relay: the page fetches
// /v1/invite/<id> (never the key), decrypts it here, and renders the payload inside.
// Every field is written with textContent, and only a b64url payload is ever placed in the
// app link and the browser links (/web/#<payload>, and /web/#<payload>&bind=1&provider=… for an
// account invite), which all carry it in the fragment, so no request ever sends it to a server.
import { accountInvite, accountLink, addAccountLink, browserLink, checkSignedIn, installHint, installTarget, invitePayload, inviteSummary, landingActions, openShortInvite, shortInvite, validInvite } from "./invite.js";

(async function () {
  var APP_LINK = "herdrup://guest-invite#";
  var B64URL = /^[A-Za-z0-9_-]+$/;
  var $ = function (id) { return document.getElementById(id); };

  // The App Store app is for iPhone and iPad only; a computer gets HerdrUp Desktop instead.
  var target = installTarget(navigator.userAgent, navigator.maxTouchPoints);
  var device = target === "ios" ? "phone" : target === "desktop" ? "computer" : "device";
  var install = target === "ios" ? $("store") : target === "desktop" ? $("desktop") : null;
  if (target === "desktop") {
    $("lead").textContent = "Open this link on the computer or iPhone where HerdrUp is installed.";
    $("hint").textContent = installHint(target, true);
  } else if (target !== "ios") {
    $("lead").textContent = "Open this link on the iPhone or computer where HerdrUp is installed.";
    $("hint").textContent = installHint(target, true);
  }

  // Where to get HerdrUp, chosen once the page knows what it shows (an invite, or a problem):
  // under an account invite's choice, one line naming the install capsule's own link and words;
  // anywhere else, the capsule and the hint (none where this device can't open the invite).
  function offerInstall(account, installs) {
    if (!account) {
      if (install !== null && installs) install.hidden = false;
      return;
    }
    $("hint").hidden = true;
    if (install === null) return;
    var getLink = $("get-link");
    getLink.href = install.href;
    getLink.textContent = install.textContent;
    $("get").hidden = false;
  }

  function decode(payload) {
    var base64 = payload.replace(/-/g, "+").replace(/_/g, "/");
    var binary = atob(base64 + "===".slice((base64.length + 3) % 4));
    var bytes = new Uint8Array(binary.length);
    for (var i = 0; i < binary.length; i++) bytes[i] = binary.charCodeAt(i);
    return JSON.parse(new TextDecoder("utf-8", { fatal: true }).decode(bytes));
  }

  function problem(text) {
    var el = $("problem");
    el.textContent = text;
    el.hidden = false;
    offerInstall(false, true);
  }

  function expiryText(expiresUnix) {
    var seconds = expiresUnix - Date.now() / 1000;
    if (seconds <= 0) return null;
    var hours = Math.floor(seconds / 3600);
    if (hours >= 1) return "Works once · expires in " + hours + " h";
    return "Works once · expires in " + Math.max(1, Math.floor(seconds / 60)) + " min";
  }

  // Following an older /i#… invite link while this page is open changes only the hash.
  window.addEventListener("hashchange", function () { location.reload(); });

  var short = shortInvite(location.pathname);
  var payload;
  if (short !== null) {
    var blob = null;
    var status = 0;
    try {
      var response = await fetch("/v1/invite/" + short.id, { cache: "no-store", credentials: "omit" });
      status = response.status;
      if (response.ok) blob = await response.arrayBuffer();
    } catch (e) {
      blob = null;
    }
    if (status === 404) {
      problem("This invite has expired or was revoked.");
      return;
    }
    if (blob === null) {
      problem("Couldn't load this invite. Check your connection, then reload this page.");
      return;
    }
    try {
      payload = await openShortInvite(short, blob, location.origin);
    } catch (e) {
      problem("This invite link is damaged. Ask for the link again, or paste the whole link into HerdrUp.");
      return;
    }
  } else {
    payload = invitePayload(location.pathname, location.hash);
    if (payload === "") {
      problem("This page opens HerdrUp invites. The link you followed has no invite in it. Ask for the link again.");
      return;
    }
    if (!B64URL.test(payload)) {
      problem("This invite link is damaged. Ask for the link again, or paste the whole link into HerdrUp.");
      return;
    }
  }

  var open = $("open");
  open.href = APP_LINK + payload;
  var browser = $("browser");
  browser.href = browserLink(payload);

  var invite;
  try {
    invite = decode(payload);
  } catch (e) {
    invite = null;
  }
  if (!validInvite(invite)) {
    open.hidden = false;
    browser.hidden = false;
    problem("This invite link looks incomplete. Try opening it in HerdrUp, or ask for the link again.");
    return;
  }

  var summary = inviteSummary(invite, device);
  document.title = summary.pageTitle;
  var avatar = $("avatar");
  if (summary.avatarGlyph === "folder") {
    // A folder: the neutral folder glyph (a CSS mask in the ink token, i.css), as the app's
    // accept hero, not an agent gradient.
    avatar.textContent = "";
    var glyph = document.createElement("span");
    glyph.className = "glyph";
    glyph.setAttribute("aria-hidden", "true");
    avatar.appendChild(glyph);
    avatar.classList.add("folder");
  } else {
    avatar.textContent = summary.avatarText;
    // The target's own gradient, as its avatar tile in the agent lists.
    avatar.classList.add("tint-" + summary.avatarTint);
  }
  $("title").textContent = summary.heading;
  $("lead").textContent = summary.lead;
  $("machine").textContent = invite.machine_label;
  $("target-label").textContent = summary.targetLabel;
  $("agent").textContent = summary.targetValue;
  $("guest").textContent = invite.guest_name;
  $("note-agent").textContent = summary.noteTarget;
  $("note-prefix").textContent = invite.guest_name + " (via HerdrUp):";
  $("note-owner").textContent = invite.owner_name;

  var expiry = $("expiry");
  var remaining = expiryText(invite.expires_unix);
  if (remaining === null) {
    expiry.textContent = "This invite has expired. Ask " + invite.owner_name + " for a new one.";
    expiry.classList.add("expired");
  } else {
    expiry.textContent = remaining;
  }
  $("details").hidden = false;

  // An account invite (acct: 1) checks if this browser is already signed in to HerdrUp. When
  // signed in, the primary button adds the agent directly to the signed-in account without
  // asking to sign in again; otherwise it offers Open in HerdrUp plus Apple/Google sign-in.
  // A folder invite offers no browser action at all, and opens only in HerdrUp on an iPhone
  // or iPad: anywhere else the page offers nothing to open or install and says so
  // (landingActions).
  var actions = landingActions(invite, target);
  if (actions.lead !== null) $("lead").textContent = actions.lead;
  if (actions.hint === null) $("hint").hidden = true;
  else $("hint").textContent = actions.hint;
  var account = accountInvite(invite, location.origin);
  if (account) {
    var session = await checkSignedIn(fetch, navigator.locks, 2500);
    if (session.signedIn) {
      $("signed-in-lead").textContent = session.displayHint
        ? "Signed in as " + session.displayHint
        : "Signed in to your HerdrUp account in this browser.";
      $("add-account").href = addAccountLink(payload);
      $("signed-in").hidden = false;
      open.classList.remove("primary");
      open.classList.add("quiet");
      open.textContent = "Open in HerdrUp app";
      open.hidden = false;
    } else {
      open.hidden = false;
      $("apple").href = accountLink(payload, "apple");
      $("google").href = accountLink(payload, "google");
      $("choice").hidden = false;
    }
    var deviceOnly = $("device");
    deviceOnly.href = browserLink(payload);
    deviceOnly.hidden = false;
  } else {
    open.hidden = !actions.open;
    browser.hidden = !actions.browser;
  }
  offerInstall(account, actions.install);
})();
