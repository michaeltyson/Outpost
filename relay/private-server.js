const { validate } = require("./connection-settings");
const { createPrivateRelay } = require("./local-listeners");

async function main() {
  const [host, peer, lanInterface, port] = process.argv.slice(2);
  const relay = await createPrivateRelay(validate({ host, peer, lanInterface, port: Number(port) }));
  process.once("SIGINT", relay.close);
  process.once("SIGTERM", relay.close);
}

main().catch(error => {
  console.error("[relay] Could not start private relay", error.code || error.message);
  process.exitCode = 1;
});
