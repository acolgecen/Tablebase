import assert from "node:assert/strict";
import test from "node:test";
import { createFileImports } from "../js/file_imports.js";

test("startup drains files delivered before the frontend loaded, once and in order", async () => {
  const pending = [["/tmp/first file.csv"], ["/tmp/second.csv"]];
  const imported = [];
  const files = createFileImports({
    takePendingFiles: async () => pending.shift() ?? null,
    importFiles: async (paths) => imported.push(paths),
    onError: (error) => { throw error; },
  });
  await Promise.all([files.drain(), files.drain()]);
  assert.deepEqual(imported, [["/tmp/first file.csv"], ["/tmp/second.csv"]]);
});

test("drops wait for a picker import to finish updating the workspace", async () => {
  let finishPicker;
  const pickerFinished = new Promise((resolve) => { finishPicker = resolve; });
  const pending = [["/tmp/drop.csv"]];
  const calls = [];
  const files = createFileImports({
    takePendingFiles: async () => pending.shift() ?? null,
    importFiles: async (paths) => {
      calls.push(paths ?? "picker started");
      if (!paths) {
        await pickerFinished;
        calls.push("picker finished");
      }
    },
    onError: (error) => { throw error; },
  });
  const picking = files.pick();
  const dropping = files.drain();
  await Promise.resolve();
  assert.deepEqual(calls, ["picker started"]);
  finishPicker();
  await Promise.all([picking, dropping]);
  assert.deepEqual(calls, ["picker started", "picker finished", ["/tmp/drop.csv"]]);
});

test("a failed delivery does not strand later drops or disable the picker", async () => {
  const pending = [["broken.csv"], ["valid.csv"]];
  const imported = [];
  const errors = [];
  const files = createFileImports({
    takePendingFiles: async () => pending.shift() ?? null,
    importFiles: async (paths) => {
      if (paths?.[0] === "broken.csv") throw new Error("cannot import");
      imported.push(paths ?? "picker");
    },
    onError: (error) => errors.push(error.message),
  });
  await files.drain();
  await files.pick();
  assert.deepEqual(errors, ["cannot import"]);
  assert.deepEqual(imported, [["valid.csv"], "picker"]);
});
