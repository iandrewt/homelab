import { challenge, fromBase64url, sha256Hex, toBase64url } from "./statement.js";

const shown = document.getElementById("statement");
const button = document.getElementById("approve");
const status = document.getElementById("status");
const request = location.hash.slice(1);

function say(text) {
  status.textContent = text;
}

async function load() {
  if (!/^[a-z0-9]{1,64}$/.test(request)) {
    return say("This link names no request.");
  }
  const response = await fetch(`/api/requests/${request}`, { cache: "no-store" });
  const body = await response.json();
  if (!response.ok) {
    return say(`Not found: ${body.error}`);
  }
  shown.textContent = body.statement;
  button.hidden = false;
  button.addEventListener("click", () => approve(body).catch((e) => say(`Not sent: ${e.message}`)));
}

// Signs what's shown, never what was fetched: the two are the same string, and the executor rebuilds its own
async function approve({ rp_id, credentials }) {
  button.disabled = true;
  say("Touch your YubiKey, and give its PIN.");
  const credential = await navigator.credentials.get({
    publicKey: {
      challenge: await challenge(shown.textContent),
      rpId: rp_id,
      allowCredentials: credentials.map((id) => ({ type: "public-key", id: fromBase64url(id) })),
      userVerification: "required",
      timeout: 120000,
    },
  });
  const r = credential.response;
  const body = new TextEncoder().encode(JSON.stringify({
    request,
    credential: {
      id: credential.id,
      rawId: toBase64url(credential.rawId),
      type: credential.type,
      response: {
        clientDataJSON: toBase64url(r.clientDataJSON),
        authenticatorData: toBase64url(r.authenticatorData),
        signature: toBase64url(r.signature),
      },
      clientExtensionResults: credential.getClientExtensionResults(),
    },
  }));
  const response = await fetch("/api/approvals", {
    method: "POST",
    headers: { "Content-Type": "application/json", "x-amz-content-sha256": await sha256Hex(body) },
    body,
  });
  const answer = await response.json();
  if (!response.ok) {
    button.disabled = false;
    return say(`Refused: ${answer.error}`);
  }
  say("Sent. The executor mails you once it has acted, or refused.");
}

load().catch((e) => say(`Not loaded: ${e.message}`));
