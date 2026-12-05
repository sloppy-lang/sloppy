// What a real `EventSource` makes of `/wire`, which sends its events and ends, so it reconnects, saying the last id it saw. Prints each event as JSON, for test.sh to compare.
const stream = new EventSource(process.argv[2]);
const seen = [];
const note = (name, event) => {
  seen.push([name, event.data, event.lastEventId]);
  if (name === "seen" && event.data !== "no id") {
    stream.close();
    for (const one of seen) console.log(JSON.stringify(one));
    process.exit(0);
  }
};
stream.onmessage = event => note("message", event);
for (const name of ["note", "seen", "json", "forged"]) stream.addEventListener(name, event => note(name, event));
stream.onerror = () => seen.push(["error"]);
setTimeout(() => {
  console.log(JSON.stringify(["timed out", seen]));
  process.exit(1);
}, 20000);
