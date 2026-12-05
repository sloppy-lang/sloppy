// What Node's own `WebSocket`, the one browsers have, makes of the server: `node browser.mjs URL SCENARIO`. Prints one JSON line for each thing it hears, for test.sh to compare.
const [url, scenario] = process.argv.slice(2);
const out = (...what) => console.log(JSON.stringify(what));
const done = code => setTimeout(() => process.exit(code), 10);
setTimeout(() => {
  out("timed out");
  process.exit(1);
}, scenario === "hold" ? 60000 : 15000);

const open = (path, protocols) => new WebSocket(url + path, protocols);
const listen = (socket, onMessage) => {
  let opened = false;
  socket.onopen = () => {
    opened = true;
    out("open", socket.protocol);
  };
  socket.onmessage = event => onMessage(event.data);
  // A handshake that's refused ends at the error. A browser fires `close` with 1006 after it, and so does Node from 26, where an
  // older one fires nothing more: that `close` says nothing the error didn't, so it isn't printed, and which Node this is doesn't
  // change what's compared.
  socket.onerror = () => {
    out("error");
    if (!opened) done(0);
  };
  socket.onclose = event => {
    if (opened) out("close", event.code, event.reason, event.wasClean);
    done(0);
  };
};

switch (scenario) {
  case "echo": {
    const socket = open("/echo");
    let heard = 0;
    listen(socket, data => {
      out("message", data);
      if (++heard === 3) socket.close(4000, "that's all");
    });
    socket.addEventListener("open", () => {
      socket.send("one");
      socket.send("twø");
      socket.send("x".repeat(70000 - 70000 + 200));
    });
    break;
  }
  case "notes": {
    const socket = open("/notes");
    listen(socket, data => {
      out("message", data);
      socket.close();
    });
    socket.addEventListener("open", () => socket.send(JSON.stringify({ text: "quiet" })));
    break;
  }
  case "bad-note": {
    const socket = open("/notes");
    listen(socket, data => out("message", data));
    socket.addEventListener("open", () => socket.send(JSON.stringify({ words: "no text" })));
    break;
  }
  case "binary": {
    const socket = open("/echo");
    listen(socket, data => out("message", data));
    socket.addEventListener("open", () => socket.send(new Uint8Array([1, 2, 3])));
    break;
  }
  case "bytes": {
    const socket = open("/bytes");
    socket.binaryType = "arraybuffer";
    let heard = 0;
    listen(socket, data => {
      out("message", typeof data === "string" ? data : Array.from(new Uint8Array(data)));
      if (++heard === 1) socket.send("text");
    });
    socket.addEventListener("open", () => socket.send(new Uint8Array([1, 2, 3])));
    break;
  }
  case "too-big": {
    const socket = open("/echo");
    listen(socket, data => out("message", data));
    socket.addEventListener("open", () => socket.send("y".repeat(70000)));
    break;
  }
  case "large": {
    const socket = open("/echo");
    const sent = "z".repeat(60000);
    listen(socket, data => {
      out("message", data.length, data === sent);
      socket.close();
    });
    socket.addEventListener("open", () => socket.send(sent));
    break;
  }
  case "many": {
    const socket = open("/echo");
    let heard = 0;
    listen(socket, data => {
      if (data !== `n${heard}`) out("out of order", heard, data);
      if (++heard === 2000) {
        out("heard", heard);
        socket.close();
      }
    });
    socket.addEventListener("open", () => {
      for (let i = 0; i < 2000; i++) socket.send(`n${i}`);
    });
    break;
  }
  case "not-a-socket": {
    listen(open("/count"), data => out("message", data));
    break;
  }
  case "room":
  case "missing":
  case "fails-late":
  case "panics":
  case "closes":
  case "nothing":
  case "elsewhere": {
    const path = { room: "/room/kitchen", missing: "/room/missing" }[scenario] ?? `/${scenario}`;
    const socket = open(path);
    listen(socket, data => {
      out("message", data);
      if (scenario === "room" || scenario === "elsewhere") socket.close();
    });
    break;
  }
  case "protocol": {
    const socket = open("/protocol", ["chat.v0", "chat.v1"]);
    listen(socket, data => {
      out("message", data);
      socket.close();
    });
    break;
  }
  case "plain": {
    const socket = open("/plain");
    listen(socket, data => {
      out("message", data);
      socket.close();
    });
    socket.addEventListener("open", () => socket.send("hi"));
    break;
  }
  case "ticks": {
    const socket = open("/ticks");
    let heard = 0;
    listen(socket, data => {
      if (++heard === 3) {
        out("heard", heard);
        socket.close();
      }
    });
    break;
  }
  case "quiet": {
    const socket = open("/quiet");
    listen(socket, data => {
      out("message", data);
      socket.close();
    });
    socket.addEventListener("open", () => setTimeout(() => socket.send("after a while"), 350));
    break;
  }
  case "hold": {
    // Opens and waits, for test.sh to stop the server, and then says how it was closed.
    const socket = open("/quiet");
    listen(socket, data => out("message", data));
    break;
  }
  default:
    out("no such scenario", scenario);
    process.exit(2);
}
