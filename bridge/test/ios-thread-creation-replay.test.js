const assert = require("node:assert/strict");
const fs = require("node:fs");
const os = require("node:os");
const path = require("node:path");
const { execFileSync } = require("node:child_process");
const test = require("node:test");

test("a dropped thread/start reply resumes once or restores only the matching draft", {
  skip: process.platform !== "darwin" ? "requires the macOS Swift compiler" : false,
  timeout: 60000,
}, (t) => {
  const directory = fs.mkdtempSync(path.join(os.tmpdir(), "outpost-creation-"));
  t.after(() => fs.rmSync(directory, { recursive: true, force: true }));
  const mobile = path.resolve(__dirname, "../../Outpost/Outpost");
  const service = (file) => fs.readFileSync(path.join(mobile, "Services", file), "utf8");
  const transport = service("CodexService+Transport.swift");
  const incoming = service("CodexService+Incoming.swift");
  const extracted = path.join(directory, "Transport.swift");
  fs.writeFileSync(extracted, [
    "import Foundation", "extension CodexService {",
    transport.slice(transport.indexOf("    func sendRequest("), transport.indexOf("    // Clears a still-pending request")),
    transport.slice(transport.indexOf("    func failAllPendingRequests"), transport.indexOf("    func relayCloseCode(for")),
    "    func receive(_ message: RPCMessage) {",
    incoming.slice(incoming.indexOf("        guard let responseID = message.id"), incoming.indexOf("    // Handles server-initiated RPC requests")),
    "}",
  ].join("\n"));
  const binary = path.join(directory, "creation");
  execFileSync("xcrun", ["swiftc", "-default-isolation", "MainActor", "-parse-as-library",
    "-module-cache-path", path.join(directory, "cache"),
    path.join(mobile, "Models/JSONValue.swift"), path.join(mobile, "Models/RPCMessage.swift"),
    path.join(mobile, "Services/CodexServiceError.swift"),
    path.join(mobile, "Services/OutpostInterruptedReplies.swift"), extracted,
    path.join(__dirname, "fixtures/thread-creation-harness.swift"), "-o", binary], { timeout: 45000 });
  assert.match(execFileSync(binary, { encoding: "utf8", timeout: 10000 }), /creation replay passed/);
});
