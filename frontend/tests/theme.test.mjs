import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import vm from "node:vm";
import test from "node:test";

const source = readFileSync(new URL("../js/theme.js", import.meta.url), "utf8");

function setup({ dark = false, stored = null, blocked = false } = {}) {
  const storage = new Map(stored === null ? [] : [["tablebase.theme", stored]]);
  const windowEvents = new Map();
  const documentEvents = new Map();
  const mediaEvents = new Map();
  const nativeCalls = [];
  const controls = ["light", "system", "dark", "light", "system", "dark"].map((value) => ({
    dataset: { themeOption: value },
    attributes: {},
    setAttribute(name, value) { this.attributes[name] = value; },
    addEventListener(name, callback) { this[name] = callback; },
  }));
  const media = {
    matches: dark,
    addEventListener: (name, callback) => mediaEvents.set(name, callback),
  };
  const document = {
    documentElement: { dataset: {} },
    querySelectorAll: () => controls,
    addEventListener: (name, callback) => documentEvents.set(name, callback),
  };
  const window = {
    matchMedia: () => media,
    addEventListener: (name, callback) => windowEvents.set(name, callback),
    localStorage: {
      getItem: (key) => {
        if (blocked) throw new Error("storage unavailable");
        return storage.get(key) ?? null;
      },
      setItem: (key, value) => {
        if (blocked) throw new Error("storage unavailable");
        storage.set(key, value);
      },
    },
    __TAURI_INTERNALS__: {
      invoke: async (command, args) => nativeCalls.push({ command, ...args }),
    },
  };
  vm.runInNewContext(source, { window, document, console });
  documentEvents.get("DOMContentLoaded")();
  return {
    get theme() { return document.documentElement.dataset.theme; },
    controls, storage, nativeCalls,
    selected(group = 0) {
      const buttons = controls.slice(group * 3, group * 3 + 3);
      const selected = buttons.filter((button) => button.attributes["aria-pressed"] === "true");
      assert.equal(selected.length, 1);
      return selected[0].dataset.themeOption;
    },
    choose(value, group = 0) {
      controls.slice(group * 3, group * 3 + 3).find((button) => button.dataset.themeOption === value).click();
    },
    systemChange(dark) { media.matches = dark; mediaEvents.get("change")(); },
    storageChange(value, key = "tablebase.theme") {
      windowEvents.get("storage")({ key, newValue: value });
    },
  };
}

test("starts with the system appearance and follows system changes", async () => {
  const app = setup({ dark: true });
  assert.equal(app.theme, "dark");
  assert.equal(app.selected(), "system");
  app.systemChange(false);
  assert.equal(app.theme, "light");
  await new Promise(setImmediate);
  assert.equal(app.nativeCalls[0].theme, null);
});

test("remembers an explicit choice and ignores later system changes", async () => {
  const app = setup({ dark: true });
  app.choose("light");
  assert.equal(app.theme, "light");
  assert.equal(app.selected(1), "light");
  app.systemChange(true);
  assert.equal(app.theme, "light");
  assert.equal(app.storage.get("tablebase.theme"), "light");
  assert.equal(setup({ dark: true, stored: "light" }).theme, "light");
  await new Promise(setImmediate);
  assert.equal(app.nativeCalls.at(-1).theme, "light");
});

test("switching back to System resumes automatic appearance", async () => {
  const app = setup({ stored: "dark" });
  app.choose("system", 1);
  assert.equal(app.selected(), "system");
  assert.equal(app.theme, "light");
  app.systemChange(true);
  assert.equal(app.theme, "dark");
  await new Promise(setImmediate);
  assert.equal(app.nativeCalls.at(-1).theme, null);
});

test("other windows' choices sync, while unrelated storage changes are ignored", () => {
  const app = setup();
  app.storageChange("dark", "unrelated");
  assert.equal(app.theme, "light");
  app.storageChange("dark");
  assert.equal(app.theme, "dark");
  assert.equal(app.selected(1), "dark");
  app.systemChange(false);
  assert.equal(app.theme, "dark");
  app.storageChange(null, null);
  assert.equal(app.theme, "light");
  assert.equal(app.selected(), "system");
});

test("invalid or unavailable storage falls back to System without disabling selection", () => {
  assert.equal(setup({ stored: "invalid", dark: true }).theme, "dark");
  const app = setup({ blocked: true });
  app.choose("dark");
  assert.equal(app.theme, "dark");
  assert.equal(app.selected(1), "dark");
});
