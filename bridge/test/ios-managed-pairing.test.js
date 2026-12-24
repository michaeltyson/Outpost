const assert = require("node:assert/strict");
const {execFileSync} = require("node:child_process");
const {randomBytes, randomUUID} = require("node:crypto");
const fs = require("node:fs");
const os = require("node:os");
const path = require("node:path");
const test = require("node:test");
const {describe} = require("../src/managed-access");
const {createPairingWindow} = require("../src/pairing-window");

test("Swift accepts managed Mac invitations and proves enrollment with the advertised VPN profile", {
  skip: process.platform !== "darwin", timeout: 60000,
}, t => {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), "outpost-pairing-"));
  t.after(() => fs.rmSync(dir, {recursive: true, force: true}));
  const models = fs.readFileSync(path.resolve(__dirname,
    "../../Outpost/Outpost/Services/CodexSecureTransportModels.swift"), "utf8");
  const source = path.join(dir, "main.swift");
  fs.writeFileSync(source, `import Foundation
import CryptoKit
enum CodexSecureTransportError: Error { case invalidQR(String) }
${models.slice(models.indexOf("struct ManagedRemote:"), models.indexOf("struct CodexPhoneIdentityState:"))}
${models.slice(models.indexOf("extension Data {"))}
struct Input: Decodable {
    let invitation: HomePairingInvitation
    let profile: ManagedConnectionProfile
}
let input = try JSONDecoder().decode(Input.self, from: FileHandle.standardInput.readDataToEndOfFile())
precondition(input.profile.valid && input.profile.revision == 1)
precondition(input.invitation.remote == input.profile.remote && input.profile.remote?.label == "WireGuard")
for host in ["127.0.0.1", "010.1.2.3", "10.0.0.3/path", "user@10.0.0.3", "::1", "239.0.0.1"] {
    precondition(!ManagedRemote(host: host, port: 9000, provider: .vpn).valid)
}
print(try input.invitation.proof(for: Data("fixture".utf8)))
`);
  const binary = path.join(dir, "pair");
  execFileSync("xcrun", ["swiftc", source, "-o", binary], {timeout: 45000});
  const profile = describe({mode: "vpn", revision: 1, host: "10.0.0.3", port: 9000, provider: "wireguard"});
  const window = createPairingWindow({remote: () => profile.remote});
  t.after(() => window.invalidate());
  const {payload: invitation} = window.request({action: "open"}, {
    macDeviceId: randomUUID(), macIdentityPublicKey: randomBytes(32).toString("base64"),
  });
  const proof = execFileSync(binary, [], {input: JSON.stringify({invitation, profile}), encoding: "utf8"}).trim();
  assert.equal(window.authorize(invitation.invitationId, Buffer.from("fixture"), proof), true);
  window.invalidate();
  assert.equal(window.authorize(invitation.invitationId, Buffer.from("fixture"), proof), false);
});
