// node:cluster with one worker per core this process may use, each running the same server. See ../README.md.
import cluster from "node:cluster";
import { availableParallelism } from "node:os";

if (cluster.isPrimary) {
  for (let i = 0; i < availableParallelism(); i++) cluster.fork();
} else {
  await import("./server.mjs");
}
