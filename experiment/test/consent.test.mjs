import assert from "node:assert/strict";
import { test } from "node:test";
import { mkdtempSync, readFileSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { createRequire } from "node:module";
import { build } from "esbuild";
import { JSDOM } from "jsdom";

test("consent precedes loading; reload counts down for 15s and cannot overlap an active load", async (t) => {
  const directory = mkdtempSync(join(tmpdir(), "galileo-consent-test-"));
  const dom = new JSDOM('<main id="app"></main>', { url: "http://localhost/", pretendToBeVisual: true });
  const originals = new Map();
  for (const key of ["window", "document", "navigator", "HTMLElement", "Element", "Node", "fetch"]) {
    originals.set(key, Object.getOwnPropertyDescriptor(globalThis, key));
    if (key !== "fetch") Object.defineProperty(globalThis, key, { configurable: true, value: dom.window[key] });
  }
  dom.window.scrollTo = () => {};
  const consent = readFileSync(new URL("../assets/consent.html", import.meta.url), "utf8");
  globalThis.fetch = async (url) => {
    assert.equal(url, "consent-test.html");
    return new Response(consent);
  };
  const waitFor = async (condition) => {
    for (let i = 0; i < 200; i++) {
      if (condition()) return;
      await new Promise((resolve) => setTimeout(resolve, 5));
    }
    assert.fail("Timed out waiting for the experiment state");
  };
  try {
    await build({ stdin: { contents: "export { initJsPsych, ParameterType } from 'jspsych'; export * from './app/consent'; export * from './app/preparation';", resolveDir: new URL("..", import.meta.url).pathname }, bundle: true, platform: "node", format: "cjs", outfile: join(directory, "consent.cjs") });
    const { initJsPsych, ParameterType, createConsentTrial, PreparationPlugin } = createRequire(import.meta.url)(join(directory, "consent.cjs"));
    let now = Date.now();
    let countdown;
    t.mock.method(Date, "now", () => now);
    t.mock.method(dom.window, "setInterval", (callback) => { countdown = callback; return 1; });
    t.mock.method(dom.window, "clearInterval", () => { countdown = undefined; });
    const display = document.querySelector("#app");
    const jsPsych = initJsPsych({ display_element: display });
    let attempts = 0;
    let plan;
    let failSlowLoad;
    class AfterPreparation {
      static info = { name: "test-prepared-plan", version: "1.0.0", parameters: { assignment: { type: ParameterType.OBJECT, default: undefined } }, data: {} };
      constructor(instance) { this.jsPsych = instance; }
      trial(_display, trial) { this.jsPsych.finishTrial({ record_type: "prepared_plan", assignment: trial.assignment }); }
    }
    const run = jsPsych.run([
      createConsentTrial("consent-test.html", display),
      { type: PreparationPlugin, prepare: async () => {
        attempts++;
        if (attempts === 1) throw new Error("Temporary loading failure");
        if (attempts === 2) await new Promise((_resolve, reject) => { failSlowLoad = reject; });
        plan = { scene: "wood_to_brick", phase: "baseline" };
      } },
      { type: AfterPreparation, assignment: () => plan },
    ]);
    await waitFor(() => document.querySelector("#consent-error"));
    const checkbox = document.querySelector("#consent_checkbox");
    const begin = document.querySelector("#start");
    assert.equal(checkbox.checked, false);
    begin.click();
    assert.match(document.querySelector("#consent-error").textContent, /agreement box/);
    assert.equal(attempts, 0);
    assert.equal(jsPsych.data.get().count(), 0);
    checkbox.checked = true;
    checkbox.dispatchEvent(new dom.window.Event("change"));
    assert.equal(document.querySelector("#consent-error").textContent, "");
    // Checking once must not permit proceeding after subsequently unchecking.
    checkbox.checked = false;
    begin.click();
    assert.equal(attempts, 0);
    checkbox.checked = true;
    begin.click();
    await waitFor(() => display.textContent.includes("Temporary loading failure"));
    const reload = display.querySelector("button");
    assert.equal(reload.hidden, false);
    assert.equal(reload.disabled, true);
    assert.equal(reload.textContent, "Reload in 15s");
    reload.click();
    assert.equal(attempts, 1);
    now += 14_000;
    countdown();
    assert.equal(reload.disabled, true);
    assert.equal(reload.textContent, "Reload in 1s");
    now += 1000;
    countdown();
    assert.equal(reload.disabled, false);
    assert.equal(reload.textContent, "Reload stimuli");
    const consentRecord = jsPsych.data.get().values()[0];
    assert.equal(consentRecord.record_type, "consent");
    assert.equal(consentRecord.trial_type, "external-html");
    assert.equal(consentRecord.consented, true);
    assert.equal(consentRecord.url, "consent-test.html");
    assert.ok(Number.isFinite(Date.parse(consentRecord.consented_at)));
    assert.ok(consentRecord.rt >= 0);
    assert.match(display.textContent, /Temporary loading failure/);
    assert.equal(attempts, 1);
    reload.click();
    assert.equal(attempts, 2);
    assert.equal(reload.disabled, true);
    assert.equal(reload.textContent, "Reload in 15s");
    // Even a synthetic click must not start a second concurrent request.
    reload.dispatchEvent(new dom.window.Event("click"));
    assert.equal(attempts, 2);
    now += 15_000;
    countdown();
    assert.equal(reload.disabled, true);
    assert.equal(reload.textContent, "Loading stimuli…");
    reload.dispatchEvent(new dom.window.Event("click"));
    assert.equal(attempts, 2);
    failSlowLoad(new Error("Slow loading failure"));
    await waitFor(() => display.textContent.includes("Slow loading failure"));
    assert.equal(reload.disabled, false);
    reload.click();
    await run;
    assert.equal(attempts, 3);
    assert.equal(countdown, undefined); // Successful loading clears the timer immediately.
    assert.equal(jsPsych.data.get().filter({ record_type: "consent" }).count(), 1);
    assert.deepEqual(jsPsych.data.get().last(1).values()[0].assignment, plan);
    assert.equal(display.classList.contains("consent-active"), false);
  } finally {
    dom.window.close();
    for (const [key, descriptor] of originals) {
      if (descriptor) Object.defineProperty(globalThis, key, descriptor);
      else delete globalThis[key];
    }
    rmSync(directory, { recursive: true, force: true });
  }
});
