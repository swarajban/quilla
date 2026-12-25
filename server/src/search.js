import { Worker } from "node:worker_threads";

const unavailable = () => Object.assign(new Error("Search temporarily unavailable"), { status: 503 });

export function searchQueue(path) {
  const pending = [];
  let worker;
  let closed = false;
  function dispatch() {
    while (!closed && pending.length) {
      try {
        worker.postMessage(pending[0].args);
        return;
      } catch {
        pending.shift().reject(unavailable());
      }
    }
  }
  function start() {
    const thread = new Worker(new URL("./search-worker.js", import.meta.url), { workerData: path });
    thread.on("message", page => {
      const job = pending.shift();
      if (page) job.resolve(page);
      else job.reject(unavailable());
      dispatch();
    });
    thread.on("error", () => thread.terminate());
    thread.on("exit", () => {
      worker = undefined;
      for (const job of pending.splice(0)) job.reject(unavailable());
    });
    return thread;
  }
  return {
    async run(args, signal) {
      signal?.throwIfAborted();
      if (closed || pending.length >= 8) throw unavailable();
      worker ??= start();
      const job = { args, ...Promise.withResolvers() };
      function cancel() {
        const index = pending.indexOf(job);
        if (index > 0) pending.splice(index, 1);
        job.reject(signal.reason);
      }
      signal?.addEventListener("abort", cancel, { once: true });
      pending.push(job);
      if (pending.length === 1) dispatch();
      try {
        return await job.promise;
      } finally {
        signal?.removeEventListener("abort", cancel);
      }
    },
    close() {
      closed = true;
      return worker?.terminate();
    },
  };
}
