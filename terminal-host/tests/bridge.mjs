import {connectTerminalHost} from "../../bridge/src/terminal-host-client.js";

// Simulate process loss without running bridge shutdown or sharing its memory.
const owner = new AbortController();
let client;
process.on("message", async message => {
  try {
    if (message.connect) {
      client = await connectTerminalHost(message.root, message.identity, owner.signal);
      process.send({connected:true});
    } else {
      if (message.dropOwner) owner.abort();
      if (message.abortAfterWrite) {
        const pending = client.request(message.abortAfterWrite);
        owner.abort();
        await pending;
        return;
      }
      process.send(await client.request(message));
    }
  } catch (error) {
    process.send({unavailable:true, code:error.code});
  }
});
