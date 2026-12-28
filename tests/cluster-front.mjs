// The load balancer of the two-node run (tests/docker-compose.cluster.yml). Port 8080 sends each
// request to the next node whose /health/ready answers 200, never twice in a row to the same node
// while two are ready. A request that a node did not accept (connection refused) goes to the next
// one; any other break is a 502, so a deploy that cuts a request short is seen. Port 9000 answers
// /nodes with the number of ready nodes and /health/ready with 200 once there is one.
import http from "node:http";
import { lookup } from "node:dns/promises";

const SERVICE = "keycloak";
let ready = [];
let turn = 0;

function isReady(host) {
  return new Promise((resolve) => {
    const request = http.get({ host, port: 9000, path: "/health/ready", timeout: 2000, agent: false }, (response) => {
      response.resume();
      resolve(response.statusCode === 200);
    });
    request.on("timeout", () => request.destroy());
    request.on("error", () => resolve(false));
  });
}

async function poll() {
  const addresses = await lookup(SERVICE, { all: true, family: 4 }).catch(() => []);
  const hosts = [...new Set(addresses.map(({ address }) => address))].sort();
  const states = await Promise.all(hosts.map(isReady));
  const next = hosts.filter((_, index) => states[index]);
  if (next.join() !== ready.join()) console.log(`FRONT ready nodes: ${next.length}`);
  ready = next;
  setTimeout(poll, 250);
}

function forward(hosts, incoming, body, outgoing) {
  const [host, ...rest] = hosts;
  if (!host) {
    console.log(`FRONT 502 no ready node: ${incoming.method} ${incoming.url.split("?")[0]}`);
    outgoing.writeHead(502).end();
    return;
  }
  const request = http.request(
    { host, port: 8080, method: incoming.method, path: incoming.url, headers: incoming.headers, setHost: false, agent: false },
    (response) => {
      outgoing.writeHead(response.statusCode, response.statusMessage, response.rawHeaders);
      response.on("error", () => outgoing.destroy());
      response.pipe(outgoing);
    },
  );
  request.on("error", (error) => {
    if (error.code === "ECONNREFUSED" || error.code === "EHOSTUNREACH") {
      forward(rest, incoming, body, outgoing);
      return;
    }
    console.log(`FRONT 502 ${error.code}: ${incoming.method} ${incoming.url.split("?")[0]}`);
    if (outgoing.headersSent) outgoing.destroy();
    else outgoing.writeHead(502).end();
  });
  request.end(body);
}

http
  .createServer((incoming, outgoing) => {
    const chunks = [];
    incoming.on("data", (chunk) => chunks.push(chunk));
    incoming.on("end", () => {
      const hosts = ready.map((_, index) => ready[(turn + index) % ready.length]);
      turn += 1;
      forward(hosts, incoming, Buffer.concat(chunks), outgoing);
    });
  })
  .listen(8080);

http
  .createServer((incoming, outgoing) => {
    if (incoming.url === "/nodes") outgoing.end(`${ready.length}\n`);
    else outgoing.writeHead(ready.length > 0 ? 200 : 503).end();
  })
  .listen(9000);

process.on("SIGTERM", () => process.exit(0));
poll();
