import { Worker } from "node:worker_threads";

const unavailable = () => Object.assign(new Error("Search temporarily unavailable"), { status: 503 });

export function searchQueue(path) {
  const pending = [];
  let worker;
  let closed = false;
  function start() {
    const thread = new Worker(new URL("./search-worker.js", import.meta.url), { workerData: path });
    thread.on("message", page => {
      const job = pending.shift();
      if (page) job.resolve(page);
      else job.reject(unavailable());
    });
    thread.on("error", () => thread.terminate());
    thread.on("exit", () => {
      worker = undefined;
      for (const job of pending.splice(0)) job.reject(unavailable());
    });
    return thread;
  }
  return {
    async run(args) {
      if (closed || pending.length >= 8) throw unavailable();
      worker ??= start();
      worker.postMessage(args);
      return new Promise((resolve, reject) => pending.push({ resolve, reject }));
    },
    close() {
      closed = true;
      return worker?.terminate();
    },
  };
}
