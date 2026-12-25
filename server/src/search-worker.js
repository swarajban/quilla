import { DatabaseSync } from "node:sqlite";
import { parentPort, workerData } from "node:worker_threads";
import { listing } from "./listing.js";

const db = new DatabaseSync(workerData, { readOnly: true, timeout: 3000 });
const list = listing(db);
parentPort.on("message", args => {
  try {
    parentPort.postMessage(list(args));
  } catch {
    parentPort.postMessage(null);
  }
});
