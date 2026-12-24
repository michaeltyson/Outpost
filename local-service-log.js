// Only persist known operational events. Raw bridge output includes QR pairing data.
const fs = require("node:fs");
const readline = require("node:readline");

function diagnostic(line) {
  if (/^\[outpost\] (connecting|connected|disconnected|watchdog delayed delayMs=\d{1,15}|relay heartbeat stalled; forcing reconnect)$/.test(line)
    || /^\[local\] (starting|invalid connection settings|wifi unavailable|(bridge|relay|service) exit=\d+)$/.test(line)
    || /^\[relay\] (mac|iphone|android) (opened|closed code=\d+ reason=[a-z-]+ durationMs=\d+(?: transport=(?:heartbeat|fin|reset|error|unknown) idleMs=\d+ pongAgeMs=(?:none|\d+))?|error code=[A-Z_0-9]{1,32})$/.test(line)) {
    return line;
  }
  const heartbeat = line.match(/^\[relay\] heartbeat terminated (mac|iphone|android) /);
  if (heartbeat) return heartbeat[0].trim();
  const error = line.match(/\b(EADDRINUSE|EADDRNOTAVAIL|ECONNREFUSED|ECONNRESET|ETIMEDOUT|ENETUNREACH|EHOSTUNREACH|MODULE_NOT_FOUND)\b/);
  if (error) return '[local] error ' + error[1];
}

function append(file, message, limit = 1024 * 1024) {
  const entry = new Date().toISOString() + ' ' + message + '\n';
  if ((fs.statSync(file, { throwIfNoEntry: false })?.size || 0) + Buffer.byteLength(entry) > limit) {
    for (let i = 4; i > 0; --i) {
      const source = i === 1 ? file : file + '.' + (i - 1);
      if (fs.existsSync(source)) fs.renameSync(source, file + '.' + i);
    }
  }
  fs.appendFileSync(file, entry, { mode: 0o600 });
}

if (require.main === module) {
  readline.createInterface({ input: process.stdin }).on('line', line => {
    const message = diagnostic(line);
    if (!message) return;
    // Keep draining the pipe even if the disk fills up.
    try { append(process.argv[2], message); }
    catch (error) { console.error('Local diagnostic write failed', error.code); }
  });
}
module.exports = { diagnostic, append };
