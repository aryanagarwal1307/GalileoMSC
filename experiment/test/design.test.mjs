import assert from "node:assert/strict";
import { after, test } from "node:test";
import { mkdtempSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { createRequire } from "node:module";
import { build } from "esbuild";

const temporary = mkdtempSync(join(tmpdir(), "galileo-experiment-test-"));
after(() => rmSync(temporary, { recursive: true, force: true }));
await build({ stdin: { contents: ["experiment.config", "design", "allocation", "validate"].map((name) => `export * from './app/${name}';`).join("\n"), resolveDir: new URL("..", import.meta.url).pathname }, bundle: true, platform: "node", format: "cjs", outfile: join(temporary, "logic.cjs") });
const { experimentConfig: config, materialPairs, planTrials, quotaCounts, reserveInState, allocateProbe, completeProbe, probeRecruitment, validateExperiment } = createRequire(import.meta.url)(join(temporary, "logic.cjs"));

test("all study types shuffle baseline and congruent trials together and keep the incongruent probe last", () => {
  for (const type of ["pre", "during", "post"]) for (const pair of materialPairs) {
    const plan = planTrials(type, type === "pre" ? null : pair, () => 0.5);
    assert.equal(plan.length, type === "pre" ? 12 : 13);
    const firstTwelve = plan.slice(0, 12);
    for (const phase of ["baseline", "congruent"]) {
      const trials = firstTwelve.filter((a) => a.phase === phase);
      assert.equal(trials.length, 6);
      assert.deepEqual(new Set(trials.map((a) => a.scene.sceneId)), new Set(materialPairs));
      assert.ok(trials.every((a) => a.scene.kind === "congruent"));
      assert.ok(trials.every((a) => a.probe === (phase === "baseline" ? "baseline" : config.studyProbes[type])));
    }
    // This deterministic draw mixes both phases across the former block boundary.
    for (const half of [firstTwelve.slice(0, 6), firstTwelve.slice(6)]) {
      assert.deepEqual(new Set(half.map((a) => a.phase)), new Set(["baseline", "congruent"]));
    }
    if (type !== "pre") assert.deepEqual(plan[12], { scene: config.scenes.find((s) => s.sceneId === pair && s.kind === "incongruent"), probe: config.studyProbes[type], phase: "incongruent" });
  }
});

test("quotas balance 120 starts, keep reloads stable, and permit an explicit dropout replacement", () => {
  const state = { type: "during", target: 20, reservations: {} };
  for (let i = 0; i < 120; i++) reserveInState(state, `p${i}`);
  assert.ok(quotaCounts(state).every((c) => c.reserved === 20));
  assert.strictEqual(reserveInState(state, "p0"), state.reservations.p0);
  assert.throws(() => reserveInState(state, "overflow"), /places/);
  const pair = state.reservations.p0.pair;
  state.reservations.p0.status = "released";
  assert.equal(reserveInState(state, "replacement").pair, pair);
  assert.ok(quotaCounts(state).every((c) => c.reserved === 20));
});

function batchServer() {
  const data = new Map();
  let version = 0;
  const client = (pid, studyInput) => {
    let seenVersion;
    return { studyInput, urlQueryParameters: { PROLIFIC_PID: pid }, batchSession: {
      get(key) { seenVersion = version; return structuredClone(data.get(key)); },
      async set(key, value) {
        const requestedVersion = seenVersion;
        await new Promise((resolve) => setTimeout(resolve, Math.random() * 3));
        if (requestedVersion !== version) throw new Error("Stale JATOS batch version");
        data.set(key, structuredClone(value));
        version++;
      },
    } };
  };
  return { data, client };
}

test("concurrent JATOS arrivals cannot double-claim slots; completion and reloads are idempotent", async () => {
  const server = batchServer();
  const target = config.recruitment.quotaPerPair;
  for (const type of ["during", "post"]) {
    const clients = Array.from({ length: target * materialPairs.length }, (_, i) => server.client(`${type}${i}`));
    const allocations = await Promise.all(clients.map((api) => allocateProbe(api, type)));
    assert.ok(clients.every((api) => api.batchSessionVersioning === true));
    assert.ok(quotaCounts(server.data.get(allocations[0].key)).every((c) => c.reserved === target));
    assert.deepEqual(await allocateProbe(clients[0], type), allocations[0]);
    await Promise.all(clients.map((api, i) => completeProbe(api, allocations[i], type)));
    await completeProbe(clients[0], allocations[0], type);
    assert.ok(quotaCounts(server.data.get(allocations[0].key)).every((c) => c.completed === target && c.reserved === 0));
    await assert.rejects(allocateProbe(server.client("overflow"), type), /places/);
  }
  assert.equal(await allocateProbe({ urlQueryParameters: {} }, "pre"), null);
});

test("study JSON validates targeted recruitment settings and preserves the default plan", () => {
  assert.deepEqual(probeRecruitment(undefined, "post"), {
    pairs: materialPairs, quotaPerPair: config.recruitment.quotaPerPair,
  });
  assert.deepEqual(probeRecruitment({ probe_pairs: ["wood_to_metal"], probe_quota_per_pair: 5 }, "during"), {
    pairs: ["wood_to_metal"], quotaPerPair: 5,
  });
  for (const pairs of [[], "wood_to_metal", ["wood_metal"], ["wood_to_metal", "wood_to_metal"], null]) {
    assert.throws(() => probeRecruitment({ probe_pairs: pairs }, "post"), /probe_pairs/);
  }
  for (const quota of [0, -1, 1.5, "5", null, config.recruitment.quotaPerPair + 1]) {
    assert.throws(() => probeRecruitment({ probe_quota_per_pair: quota }, "post"), /probe_quota_per_pair/);
  }
  assert.throws(() => probeRecruitment({ probe_pairs: ["wood_to_metal"] }, "pre"), /no incongruent probe/);
});

test("five targeted arrivals share one probe; later waves preserve earlier assignments and counts", async () => {
  const server = batchServer();
  const firstWave = { probe_pairs: ["wood_to_metal"], probe_quota_per_pair: 5 };
  const allocations = [];
  for (let i = 0; i < 5; i++) {
    const api = server.client(`pilot${i}`, firstWave);
    // Production assignment comes from study JSON, not participant URL parameters.
    api.urlQueryParameters.probe_pair = "metal_to_wood";
    const allocation = await allocateProbe(api, "post");
    assert.equal(allocation.pair, "wood_to_metal");
    allocations.push(allocation);
    await completeProbe(api, allocation, "post");
  }
  await assert.rejects(allocateProbe(server.client("overflow", firstWave), "post"), /places/);
  assert.deepEqual(await allocateProbe(server.client("pilot0", firstWave), "post"), allocations[0]);

  const laterWave = { probe_pairs: materialPairs.filter((pair) => pair !== "wood_to_metal"), probe_quota_per_pair: 5 };
  for (let i = 0; i < 10; i++) {
    const allocation = await allocateProbe(server.client(`later${i}`, laterWave), "post");
    assert.notEqual(allocation.pair, "wood_to_metal");
  }
  const counts = quotaCounts(server.data.get(allocations[0].key));
  assert.equal(counts.find((count) => count.pair === "wood_to_metal").completed, 5);
  assert.ok(counts.filter((count) => count.pair !== "wood_to_metal").every((count) => count.reserved === 2));
  // Reloading an earlier run still uses its original probe after the pool changes.
  assert.equal((await allocateProbe(server.client("pilot0", laterWave), "post")).pair, "wood_to_metal");
  // Removing the restriction resumes balancing without deleting the pilot counts.
  const balanced = await allocateProbe(server.client("balanced"), "post");
  assert.notEqual(balanced.pair, "wood_to_metal");
  assert.equal(Object.keys(server.data.get(balanced.key).reservations).length, 16);
});

test("concurrent targeted arrivals cannot exceed five places; released dropouts can be replaced", async () => {
  const server = batchServer();
  const settings = { probe_pairs: ["wood_to_metal"], probe_quota_per_pair: 5 };
  const clients = Array.from({ length: 12 }, (_, i) => server.client(`targeted${i}`, settings));
  const results = await Promise.allSettled(clients.map((api) => allocateProbe(api, "during")));
  const admitted = results.filter((result) => result.status === "fulfilled").map((result) => result.value);
  assert.equal(admitted.length, 5);
  assert.ok(admitted.every((allocation) => allocation.pair === "wood_to_metal"));
  assert.equal(results.filter((result) => result.status === "rejected").length, 7);
  const state = server.data.get(admitted[0].key);
  assert.equal(quotaCounts(state).find((count) => count.pair === "wood_to_metal").reserved, 5);
  state.reservations[admitted[0].owner].status = "released";
  const replacement = await allocateProbe(server.client("replacement", settings), "during");
  assert.equal(replacement.pair, "wood_to_metal");
  assert.equal(quotaCounts(server.data.get(replacement.key)).find((count) => count.pair === "wood_to_metal").reserved, 5);
});

test("manifest validation accepts new exact probes and rejects obsolete probe timing", () => {
  const entryFor = (scene) => ({
    condition_id: scene.kind === "practice" ? scene.sceneId : `${scene.sceneId}_${scene.kind === "congruent" ? "congruent" : "violation"}`,
    video_path: scene.video, fps: 60, frame_count: 330, trajectory_frame_offset: 60, first_contact_time_seconds: 3.275,
    probes: Object.fromEntries(Object.entries(config.probeOffsetsMs).map(([probe, offset]) => {
      const trajectoryFrame = Math.floor((3.275 + offset / 1000) * 60 + 0.5 + 1e-9);
      return [probe, { frame: trajectoryFrame + 60, trajectory_frame: trajectoryFrame, time_seconds: (trajectoryFrame + 60) / 60, offset_ms: offset, image_path: `${scene.sceneId}_${probe}.png` }];
    })),
  });
  const manifest = { conditions: config.scenes.map(entryFor), practice: entryFor(config.onboarding.practice.scene) };
  assert.deepEqual(validateExperiment(config, manifest), []);
  manifest.conditions[0].probes.collision.offset_ms = 250;
  delete manifest.conditions[0].probes.baseline;
  assert.ok(validateExperiment(config, manifest).some((e) => e.includes("baseline")));
  assert.ok(validateExperiment(config, manifest).some((e) => e.includes("invalid collision")));
});
