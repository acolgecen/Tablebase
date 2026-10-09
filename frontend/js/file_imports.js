// Serialize picker and native deliveries so each import sees the preceding
// workspace update and only the first import starts an automatic preview.
export function createFileImports({ takePendingFiles, importFiles, onError }) {
  let queue = Promise.resolve();
  function enqueue(operation) {
    queue = queue.then(operation).catch(onError);
    return queue;
  }
  return {
    pick: () => enqueue(() => importFiles()),
    drain: () => enqueue(async () => {
      for (;;) {
        const paths = await takePendingFiles();
        if (paths === null) return;
        try {
          await importFiles(paths);
        } catch (error) {
          // A failed batch must not strand a subsequent drop in this window.
          onError(error);
        }
      }
    }),
  };
}
