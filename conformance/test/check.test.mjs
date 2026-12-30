// check.mjs against real contracts on a local chain. Needs Foundry (forge, anvil) and the contracts' submodules.
//   node --test conformance/test/check.test.mjs
import test, { before, after } from "node:test";
import assert from "node:assert/strict";
import { spawn, execFile, execFileSync, spawnSync } from "node:child_process";
import http from "node:http";
import { mkdtempSync, readFileSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join, dirname } from "node:path";
import { fileURLToPath } from "node:url";
import { RULES, PROPOSED, HOOKS, TARGETS, NOT_HERE, verdict } from "../../contracts/script/conformance-matrix.mjs";
import { foundry, checkCommit, clean } from "../check.mjs";

const here = dirname(fileURLToPath(import.meta.url));
const root = join(here, "..", "..");
const CHECK = join(here, "..", "check.mjs");
const SENDER = "0xf39Fd6e51aad88F6F4ce6aB8827279cffFb92266"; // anvil's first account
const port = 20000 + Math.floor(Math.random() * 20000);
const RPC = `http://127.0.0.1:${port}`;
const tmp = mkdtempSync(join(tmpdir(), "erc8183-check-"));

let anvil;
let at; // name -> address

function check(args, env = {}) {
  const r = spawnSync(process.execPath, [CHECK, ...args], { encoding: "utf8", env: { ...process.env, GITHUB_OUTPUT: "", GITHUB_STEP_SUMMARY: "", ...env } });
  return { code: r.status, out: r.stdout, err: r.stderr };
}

function measure(name, ...more) {
  const r = check(["--rpc", RPC, "--escrow", at[name], "--json", ...more]);
  return { code: r.code, ...JSON.parse(r.out) };
}

before(async () => {
  anvil = spawn(foundry("anvil"), ["--port", String(port), "--silent"], { stdio: "ignore" });
  for (let i = 0; ; i++) {
    try {
      await fetch(RPC, { method: "POST", headers: { "content-type": "application/json" }, body: '{"jsonrpc":"2.0","id":1,"method":"eth_chainId","params":[]}' });
      break;
    } catch (e) {
      if (i > 100) throw e;
      await new Promise((r) => setTimeout(r, 100));
    }
  }
  // --slow sends them one by one. All at once, 5 of 20 runs on a busy machine lost a transaction, and forge waited for it forever.
  const out = execFileSync(foundry("forge"), ["script", "test/conformance/helpers/DeployLocalTargets.s.sol", "--rpc-url", RPC, "--broadcast", "--slow", "--unlocked", "--sender", SENDER, "--json"], {
    cwd: join(root, "contracts"), encoding: "utf8", maxBuffer: 1 << 28, stdio: ["ignore", "pipe", "pipe"],
    env: { ...process.env, FOUNDRY_BROADCAST: join(tmp, "broadcast") },
  });
  const line = out.split("\n").find((l) => l.startsWith("{") && l.includes('"logs"'));
  at = Object.fromEntries(JSON.parse(line).logs.map((l) => l.split("=")));
});

after(() => anvil?.kill());

// The published table was measured with a target written by hand for each implementation.
const published = readFileSync(join(root, "docs", "conformance-matrix.md"), "utf8").split("\n").filter((l) => l.startsWith("| ")).map((l) => l.slice(2, -2).split(" | "));
const column = (suite) => TARGETS.findIndex(([s]) => s === suite);

function expected(suite) {
  const draft = published.filter((c) => c.length === TARGETS.length + 2);
  const proposed = published.filter((c) => c.length === TARGETS.length + 1);
  const cell = (rows, rule, offset) => rows.find((c) => c[0] === rule)[column(suite) + offset];
  return Object.fromEntries([
    ...RULES.map(([t, rule]) => [t, cell(draft, rule, 2)]),
    ...PROPOSED.map(([t, rule]) => [t, cell(proposed, rule, 1)]),
    ...HOOKS.map(([t, rule]) => [t, cell(draft, rule, 2)]),
  ]);
}

const got = (r) => Object.fromEntries(r.rules.map((x) => [x.test, x.result === "fail" ? `FAIL: ${x.why}` : x.result]));

for (const [name, suite, ...more] of [
  ["published", "ConformanceReferenceImplementation"],
  ["pr2144", "ConformanceReferencePR2144"],
  ["pr2144Narrowed", "ConformanceReferencePR2144Narrowed"],
  ["pr2439", "ConformanceReferencePR2439"],
  ["baseContracts", "ConformanceBaseContracts142e669", "--token"],
]) {
  test(`${name}: from the address alone, the same results as the target written for it`, () => {
    const r = measure(name, "--proposed", "--hooks", ...(more.length ? ["--token", at.token] : []));
    assert.equal(r.measured, true, r.why);
    assert.deepEqual(got(r), expected(suite));
  });
}

test("an escrow that follows every rule: exit 0, and the count says so", () => {
  const r = measure("spec");
  assert.equal(r.code, 0);
  assert.deepEqual(r.shall, { passed: 29, of: 29 });
  assert.equal(r.proposed, null, "the proposed rules are only counted when asked for");
});

test("an escrow that writes every call another way is measured too", () => {
  const r = measure("terse");
  assert.equal(r.code, 0);
  assert.deepEqual(r.shall, { passed: 29, of: 29 });
  assert.equal(r.forms.complete, "complete(uint256,string)");
  assert.equal(r.forms.read, "jobs(uint256)");
  assert.equal(r.token.toLowerCase(), at.token.toLowerCase(), "found although no getter has a name it knows");
});

test("an escrow with two tokens: it names both and asks which, and measures once told", () => {
  const r = measure("twoTokens");
  assert.equal(r.code, 2);
  assert.match(r.why, new RegExp(`more than one token.*${at.token}`, "i"));
  assert.deepEqual(measure("twoTokens", "--token", at.token).shall, { passed: 29, of: 29 });
});

test("it says when submitted work becomes refundable", () => {
  assert.equal(measure("spec").refundOfSubmittedWork, "from expiredAt");
  assert.equal(measure("baseContracts", "--token", at.token).refundOfSubmittedWork, "3600 seconds after expiredAt");
});

const FOUR = ["test_setBudget_theClientMaySetIt", "test_fund_revertsWhenTheBudgetIsZero", "test_fund_revertsWhenTheBudgetIsNotTheExpectedOne", "test_submit_revertsUnlessFunded"];

test("a broken rule: exit 1, with the rule, what happened and the name to accept it by", () => {
  const r = check(["--rpc", RPC, "--escrow", at.published]);
  assert.equal(r.code, 1);
  assert.match(r.out, /25 of 29/);
  assert.match(r.out, /FAIL {2}fund reverts if the budget is zero/);
  assert.match(r.out, /a zero-budget job was funded/);
  for (const t of FOUR) assert.ok(r.out.includes(t), t);
  assert.match(r.out, /not by itself a vulnerability/);
});

test("accepted rules do not fail the run, and are still counted as not followed", () => {
  const r = measure("published", "--accept", FOUR.join(","));
  assert.equal(r.code, 0);
  assert.deepEqual(r.shall, { passed: 25, of: 29 });
  const three = measure("published", "--accept", FOUR.slice(0, 3).join(","));
  assert.equal(three.code, 1, "the fourth is not accepted");
});

test("an accepted rule that passes is pointed out, so the list can shrink", () => {
  const r = check(["--rpc", RPC, "--escrow", at.spec, "--accept", FOUR[0]]);
  assert.equal(r.code, 0);
  assert.match(r.out, new RegExp(`${FOUR[0]}.*passes`));
});

test("a rule nobody knows cannot be accepted", () => {
  const r = check(["--rpc", RPC, "--escrow", at.spec, "--accept", "test_no_such_rule"]);
  assert.equal(r.code, 2);
  assert.match(r.err, /test_no_such_rule/);
});

test("the proposed rules never decide the draft's count, and fail the run only when asked for", () => {
  const without = measure("pr2144");
  assert.equal(without.code, 0);
  const with_ = measure("pr2144", "--proposed");
  assert.equal(with_.code, 1);
  assert.deepEqual(with_.shall, { passed: 29, of: 29 });
  assert.deepEqual(with_.proposed, { passed: 4, of: PROPOSED.length });
});

// ── hooks: optional in the draft, so only when asked for, and counted apart ──

test("an escrow with the draft's hooks: every hook rule is followed, and the 29 are counted as before", () => {
  const r = measure("hooked", "--hooks");
  assert.equal(r.code, 0, JSON.stringify(r.rules?.filter((x) => x.why)));
  assert.deepEqual(r.shall, { passed: 29, of: 29 });
  assert.deepEqual(r.hooks, { passed: 18, of: 18, gasLimit: true });
  assert.equal(measure("hooked").hooks, null, "not asked for, not counted");
});

test("the published reference code with hooks: what it does another way, without touching the draft's count", () => {
  const args = ["--rpc", RPC, "--escrow", at.published, "--hooks", "--accept", FOUR.join(",")];
  const r = check(args);
  assert.equal(r.code, 1);
  assert.match(r.out, /25 of 29 SHALL rules followed/);
  assert.match(r.out, /Hooks \(optional in the draft\): 11 of 17 rules followed, no gas limit/);
  assert.match(r.out, /FAIL {2}complete: data is abi\.encode\(reason, optParams\) \(hooks\)\n +the caller comes first/);
  const j = JSON.parse(check([...args, "--json"]).out);
  assert.deepEqual([j.shall, j.hooks], [{ passed: 25, of: 29 }, { passed: 11, of: 17, gasLimit: false }]);
  const known = [...FOUR, ...HOOKS.filter(([t]) => j.rules.some((x) => x.test === t && x.result === "fail")).map(([t]) => t)];
  assert.equal(check(["--rpc", RPC, "--escrow", at.published, "--hooks", "--accept", known.join(",")]).code, 0, "hook rules can be accepted by name too");
});

test("an escrow that never calls its hook has none: the hook rules do not apply, and nothing fails", () => {
  const r = measure("deafToHooks", "--hooks");
  assert.equal(r.code, 0);
  assert.deepEqual(r.shall, { passed: 29, of: 29 });
  assert.match(r.hooks.why, /never called/);
  assert.equal(r.hooks.of, 0);
});

test("an escrow that refuses the hook of the tests: the hook rules are not measured, in one line, and never broken", () => {
  const r = check(["--rpc", RPC, "--escrow", at.spec, "--hooks"]);
  assert.equal(r.code, 2);
  assert.match(r.out, /29 of 29 SHALL rules followed/);
  assert.match(r.out, /Hooks \(optional in the draft\): not measured: createJob refuses the hook of the test/);
  assert.match(r.out, /leave --hooks out/);
  assert.doesNotMatch(r.out, /FAIL/);
  assert.equal((r.out.match(/refuses the hook/g) ?? []).length, 1, "said once, not once per rule");
});

test("an escrow that takes no job without a hook is measured with one that does nothing, and the answer says so", () => {
  const r = check(["--rpc", RPC, "--escrow", at.needsAHook]);
  assert.equal(r.code, 0, r.err);
  assert.match(r.out, /29 of 29 SHALL rules followed/);
  assert.match(r.out, /takes no job without a hook, so every job of this run had one that does nothing/);
  const j = measure("needsAHook", "--hooks");
  assert.equal(j.code, 1);
  assert.deepEqual(j.rules.filter((x) => x.result === "fail").map((x) => x.why), ["a job without a hook is refused"]);
  assert.equal(measure("spec").needsAHook, false);
});

// ── not measured: never a list of broken rules ──

for (const [what, address, says] of [
  ["an address without a contract", () => "0x000000000000000000000000000000000000bEEF", /no contract at this address/],
  ["a contract that is not an escrow", () => at.token, /which token it pays in/],
  ["an escrow that takes only evaluators it knows", () => at.picky, /createJob by the client.*0x[0-9a-f]{8}/],
  ["a paused escrow", () => at.paused, /createJob by the client.*Pausable: paused/],
  ["a contract that accepts any call and does nothing", () => at.silent, /createJob by the client/],
  ["an escrow whose states are numbered another way", () => at.shifted, /Open, Funded, Submitted, Completed as 0, 1, 2, 3/],
]) {
  test(`${what}: not measured, exit 2, no rule reported`, () => {
    const r = check(["--rpc", RPC, "--escrow", address(), "--json"]);
    assert.equal(r.code, 2, r.out + r.err);
    const j = JSON.parse(r.out);
    assert.equal(j.measured, false);
    assert.match(j.why, says);
    assert.equal(j.rules, undefined);
    const text = check(["--rpc", RPC, "--escrow", address()]);
    assert.equal(text.code, 2);
    assert.doesNotMatch(text.out + text.err, /FAIL/);
  });
}

test("a call this tool has no form for: that rule is left open, and the run does not pass until somebody accepts that", () => {
  const rule = "test_setProvider_clientOnlyOnceAndNeverZero";
  const r = measure("renamedCall");
  assert.equal(r.code, 2);
  assert.deepEqual(r.shall, { passed: 28, of: 28 });
  assert.equal(r.rules.find((x) => x.test === rule).result, "not measured");
  const text = check(["--rpc", RPC, "--escrow", at.renamedCall]);
  assert.equal(text.code, 2);
  assert.match(text.out, /28 of 28 SHALL rules followed, 1 not measured/);
  assert.match(text.out, /no known form of setProvider works/);
  assert.ok(text.out.includes(rule), "the name to accept it by");
  assert.doesNotMatch(text.out, /FAIL/);
  assert.equal(measure("renamedCall", "--accept", rule).code, 0);
});

test("text from a contract is printed as text: one line, no workflow commands, no markup", () => {
  const summary = join(tmp, "talkative");
  writeFileSync(summary, "");
  const r = check(["--rpc", RPC, "--escrow", at.talkative], { GITHUB_STEP_SUMMARY: summary });
  assert.equal(r.code, 2);
  const printed = r.out + r.err;
  assert.match(printed, /forged error/, "what the contract said is still shown");
  assert.equal(printed.trim().split("\n").length, 1);
  for (const place of [printed, readFileSync(summary, "utf8")]) assert.doesNotMatch(place, /::error|##\[/);
  assert.match(readFileSync(summary, "utf8"), /\n`[^`\n]*forged error[^`\n]*`\n$/, "in the summary it is a code span");
});

test("logs that the escrow or its token emits are not taken for what this tool learned", () => {
  const r = check(["--rpc", RPC, "--escrow", at.forging]);
  assert.equal(r.code, 0, r.err);
  assert.doesNotMatch(r.out + r.err, /forged|another|a line of its own|::|##\[/);
  assert.match(r.out, /^Called as: createJob\(address,address,uint256,string,address\), setProvider/m);
  assert.deepEqual(Object.keys(measure("forging").forms), ["createJob", "setProvider", "setBudget", "fund", "submit", "complete", "reject", "claimRefund", "read"]);
});

test("a token that answers with Foundry's own word for a skipped test cannot wave a rule off, and its words are not printed", () => {
  const r = check(["--rpc", RPC, "--escrow", at.skipping]);
  assert.equal(r.code, 2, r.out + r.err);
  assert.match(r.out, /^ {2}\? {5}complete pays the provider.*\n +not measured: the payment token does not say what somebody holds$/m);
  assert.doesNotMatch(r.out, /^ {2}n\/a/m);
  assert.doesNotMatch(r.out, /FAIL/);
  assert.doesNotMatch(r.out + r.err, /forged|::error|SKIP/);
});

test("a skipped test counts as a rule that does not apply only for a reason of the suite's own", () => {
  const suite = ["ERC8183Conformance", "ERC8183Hooks"].map((f) => readFileSync(join(root, "contracts/test/conformance", `${f}.sol`), "utf8")).join("");
  const own = [...suite.matchAll(/(?:NO_LATER_PROVIDER = |_notApplicable\(|whyNot = )"(?!not measured: )([^"]+)"/g)].map((m) => m[1]);
  assert.deepEqual([...new Set(own)].sort(), [...NOT_HERE].sort());
  assert.equal(verdict({ status: "Skipped", reason: "a job cannot start without a provider here" }), "n/a");
  for (const reason of [undefined, null, "", "no", "the hook is not called here "]) assert.equal(verdict({ status: "Skipped", reason }), "not run", String(reason));
});

test("Foundry 1.7 calls a skipped test failed if a call reverted before the skip: the same answer as from the other versions", () => {
  const late = (words) => verdict({ status: "Failure", reason: `FOUNDRY::SKIP${words}` });
  for (const reason of NOT_HERE) assert.equal(late(reason), "n/a");
  assert.equal(late("no\n::error title=forged::a forged error"), "not run", "and other words count for as little");
  assert.equal(verdict({ status: "Failure", reason: "a stranger set the provider" }), "FAIL: a stranger set the provider");
});

// The worst thing this tool could do is blame an escrow for an RPC that gave out halfway.
/** An RPC in front of the local chain. `answer` may say something itself, as [status, text], or null to hang up. */
async function between(answer) {
  const server = http.createServer((req, res) => {
    let body = "";
    req.on("data", (d) => (body += d));
    req.on("end", async () => {
      const own = answer(JSON.parse(body));
      if (own === null) return req.destroy();
      const [status, text] = own ?? [200, await (await fetch(RPC, { method: "POST", headers: { "content-type": "application/json" }, body })).text()];
      res.writeHead(status, { "content-type": "application/json" }).end(text);
    });
  });
  await new Promise((r) => server.listen(0, "127.0.0.1", r));
  return { url: `http://127.0.0.1:${server.address().port}/v2/my-secret-key-0123456789`, close: () => server.close() };
}

/** Runs the tool without blocking this process, which is also the RPC that it asks. */
const run = (args, env = {}, nodeArgs = []) => new Promise((done) => execFile(process.execPath, [...nodeArgs, CHECK, ...args], {
  encoding: "utf8", maxBuffer: 1 << 28, env: { ...process.env, GITHUB_OUTPUT: "", GITHUB_STEP_SUMMARY: "", FOUNDRY_NO_STORAGE_CACHING: "true", ...env },
}, (e, out, err) => done({ code: e?.code ?? 0, out, err })));

test("an RPC that gives out during the run, whenever that is: not measured, never a broken rule", async () => {
  let asked = 0, until = Infinity, cut = 0;
  const rpc = await between(() => (++asked > until ? [500, "limited"] : undefined));
  try {
    assert.equal((await run(["--rpc", rpc.url, "--escrow", at.spec, "--json"])).code, 0, "the whole run through the proxy");
    const all = asked;
    for (const share of [0.05, 0.3, 0.6, 0.7, 0.8, 0.9, 0.98]) {
      asked = 0;
      until = Math.floor(all * share);
      const r = await run(["--rpc", rpc.url, "--escrow", at.spec, "--json"]);
      // The tests share what they fetch, so one run asks a little more than the next: this one may have been done by then.
      const refused = asked > until;
      cut += refused;
      assert.equal(r.code, refused ? 2 : 0, `${until} of about ${all} requests answered, ${asked} made: ${r.out}`);
      assert.equal(JSON.parse(r.out).measured, !refused);
      if (refused) assert.match(JSON.parse(r.out).why, /the RPC failed during the run/, "and it says why");
      assert.doesNotMatch(r.out + r.err, /my-secret-key/);
    }
    assert.ok(cut >= 4, `only ${cut} runs were cut short`);
  } finally {
    rpc.close();
  }
});

// Foundry can take a read that failed for a call that reverts, and a test that expects a revert may then pass. This stands in for a
// version that says nothing at all: it asks one question and reports every rule as followed.
test("a forge that keeps quiet about a read without an answer: not measured all the same", async () => {
  const dir = mkdtempSync(join(tmp, "quiet-"));
  // Only this CLI child substitutes the "forge test" subprocess. No shell, PATH lookup for the stub or executable bit.
  const stub = join(dir, "quiet.cjs");
  writeFileSync(stub, `
const cp = require("node:child_process");
const spawn = cp.spawn;
cp.spawn = (file, args, options) => {
  if (require("node:path").basename(file, ".exe") !== "forge" || args[0] !== "test") return spawn(file, args, options);
  const script = 'fetch(process.env.ERC8183_RPC, { method: "POST", body: process.env.ASKS }).then(r => r.text()).catch(() => {}).then(() => console.log(process.env.SAYS))';
  return spawn(process.execPath, ["-e", script], options);
};
require("node:module").syncBuiltinESMExports();
`);
  const call = "f(uint256)";
  const learned = { createJob: call, setProvider: call, setBudget: call, fund: call, submit: call, complete: call, reject: call, claimRefund: call, read: call, token: at.token, hook: "none", refundDelay: "0" };
  const results = Object.fromEntries(RULES.map(([t]) => [`${t}()`, { status: "Success", reason: null }]));
  results["test_forms()"] = { status: "Success", reason: null, decoded_logs: Object.entries(learned).map((l) => l.join(": ")) };
  const env = { SAYS: JSON.stringify({ "test/DeployedEscrow.t.sol:DeployedEscrow": { test_results: results } }) };
  let says;
  const reads = [];
  const rpc = await between(({ id, method, params }) => {
    if (/^eth_(chainId|blockNumber)$/.test(method)) return;
    reads.push({ id, method, params });
    return says?.(id);
  });
  const error = (code, message) => (id) => [200, JSON.stringify({ jsonrpc: "2.0", id, error: { code, message } })];
  const asks = async (method, params, answer) => {
    says = answer;
    const r = await run(["--rpc", rpc.url, "--escrow", at.spec, "--json"], { ...env, ASKS: JSON.stringify({ jsonrpc: "2.0", id: 7, method, params }) }, ["--require", stub]);
    assert.deepEqual(reads.splice(0), [{ id: 7, method, params }], "the stand-in sent just the requested read");
    assert.doesNotMatch(r.out + r.err, /my-secret-key/);
    return { code: r.code, ...JSON.parse(r.out) };
  };
  const slot = ["eth_getStorageAt", [at.spec, "0x0", "latest"]];
  try {
    assert.equal((await asks(...slot)).code, 0, "with an answer, what forge says counts");
    for (const [answer, why] of [
      [() => [500, "limited"], /the RPC failed during the run.*eth_getStorageAt: HTTP 500 limited/],
      [error(-32000, "missing trie node"), /eth_getStorageAt: missing trie node/],
      [(id) => [200, JSON.stringify({ jsonrpc: "2.0", id, result: "zebra" })], /eth_getStorageAt: .*zebra/],
      [(id) => [200, JSON.stringify({ jsonrpc: "2.0", id, result: null })], /eth_getStorageAt/],
      [() => [200, "<html>a page</html>"], /eth_getStorageAt: .*a page/],
      [() => null, /eth_getStorageAt/],
    ]) {
      const r = await asks(...slot, answer);
      assert.deepEqual([r.code, r.measured], [2, false], String(why));
      assert.match(r.why, why);
    }
    assert.match((await asks("eth_getBlockByNumber", ["0x1", false], () => [200, "{}"])).why, /eth_getBlockByNumber: \{\}/);
    for (const [method, params] of [["eth_getBalance", [at.spec, "latest"]], ["eth_getTransactionCount", [at.spec, "latest"]], ["eth_getCode", [at.spec, "latest"]], ["eth_getBlockByNumber", ["latest", false]]]) {
      assert.equal((await asks(method, params)).code, 0, method);
      assert.equal((await asks(method, params, () => [500, ""])).measured, false, method);
    }
    assert.equal((await asks("anvil_nodeInfo", [], error(-32601, "method not found"))).code, 0, "forge asks other things too, and can do without them");
  } finally {
    rpc.close();
  }
});

test("an RPC that is too busy for a moment is asked again", async () => {
  let refused = 0;
  const rpc = await between(({ id, method }) => {
    if (method === "eth_getStorageAt" && refused < 2) return ++refused === 1 ? [429, "slow down"] : [200, JSON.stringify({ jsonrpc: "2.0", id, error: { code: -32005, message: "rate limit" } })];
  });
  try {
    const r = await run(["--rpc", rpc.url, "--escrow", at.spec, "--json"]);
    assert.equal(r.code, 0, r.out);
    assert.equal(refused, 2);
  } finally {
    rpc.close();
  }
});

test("a proxy for the internet does not get in the way of a chain on this computer", () => {
  const nowhere = "http://127.0.0.1:9";
  const r = check(["--rpc", RPC, "--escrow", at.spec], { HTTP_PROXY: nowhere, http_proxy: nowhere, ALL_PROXY: nowhere, NO_PROXY: "", no_proxy: "example.org" });
  assert.equal(r.code, 0, r.err);
});

test("an RPC that answers nonsense: not measured, and not the exit code of a broken rule", async () => {
  const rpc = await between(() => [200, '{"jsonrpc":"2.0","id":1,"result":"zebra"}']);
  try {
    const r = await run(["--rpc", rpc.url, "--escrow", at.spec]);
    assert.equal(r.code, 2, r.err);
    assert.match(r.err, /^Not measured: /);
  } finally {
    rpc.close();
  }
});

test("--name=value works too, and a wrong argument is refused without repeating it: it may be the RPC address", () => {
  assert.equal(check([`--rpc=${RPC}`, `--escrow=${at.spec}`]).code, 0);
  for (const args of [["https://example.com/v2/my-secret-key"], ["--rcp=https://example.com/v2/my-secret-key"], ["--rcp", "https://example.com/v2/my-secret-key"]]) {
    const r = check(args);
    assert.equal(r.code, 2);
    assert.match(r.err, /usage:/);
    assert.doesNotMatch(r.out + r.err, /my-secret-key/);
  }
});

test("the RPC address is taken out of outside words before they are cut to length, whole or in parts", () => {
  const [inPath, inQuery, password] = ["p", "q", "w"].map((c) => c.repeat(20));
  const rpc = `https://user:${password}@host.example/v2/${inPath}?key=${inQuery}`;
  for (const said of [`${"x".repeat(590)} ${rpc}`, `no such key: ${inPath}`, `GET /v2/${inPath}?key=${inQuery}`, inQuery, password]) {
    assert.doesNotMatch(clean(said, rpc), /pppp|qqqq|wwww/, said.slice(-60));
  }
  assert.equal(clean("the escrow says no", rpc), "the escrow says no");
});

test("forge-std is used only at the commit this was tested with", () => {
  const dir = mkdtempSync(join(tmp, "other-"));
  const git = (...a) => execFileSync("git", ["-C", dir, "-c", "user.name=t", "-c", "user.email=t@example.com", ...a], { encoding: "utf8" });
  git("init", "-q");
  git("commit", "-q", "--allow-empty", "-m", "x");
  assert.throws(() => checkCommit(dir, "bf647bd6046f2f7da30d0c2bf435e5c76a780c1b"), /not the commit/);
  checkCommit(dir, git("rev-parse", "HEAD").trim());
});

test("an RPC that does not answer: exit 2, and its address, which may hold a key, is not printed", () => {
  const r = check(["--rpc", "http://127.0.0.1:1/v2/my-secret-key", "--escrow", at.spec]);
  assert.equal(r.code, 2);
  assert.doesNotMatch(r.out + r.err, /my-secret-key/);
  assert.match(r.out + r.err, /RPC/);
});

test("wrong arguments: exit 2 and how to use it", () => {
  for (const args of [[], ["--escrow", "0x12", "--rpc", RPC], ["--escrow", "0x000000000000000000000000000000000000bEEF"], ["--nonsense"]]) {
    const r = check(args, { ERC8183_ESCROW: "", ERC8183_RPC: "" });
    assert.equal(r.code, 2, args.join(" "));
    assert.match(r.err, /usage/i);
  }
});

test("in GitHub Actions: settings from the environment, a summary and outputs", () => {
  const output = join(tmp, "output"), summary = join(tmp, "summary");
  writeFileSync(output, "");
  writeFileSync(summary, "");
  const r = check([], { ERC8183_ESCROW: at.published, ERC8183_RPC: RPC, ERC8183_TOKEN: "", ERC8183_BLOCK: "", ERC8183_ACCEPT: `${FOUR.slice(0, 2).join(", ")}\n${FOUR.slice(2).join("\n")}`, ERC8183_PROPOSED: "false", GITHUB_OUTPUT: output, GITHUB_STEP_SUMMARY: summary });
  assert.equal(r.code, 0, r.err);
  assert.equal(readFileSync(output, "utf8"), `measured=true\npassed=25\nof=29\nfailed=${FOUR.join(",")}\nunmeasured=\n`);
  const md = readFileSync(summary, "utf8");
  assert.match(md, /25 of 29/);
  assert.match(md, /\| fund reverts if the budget is zero \| not followed, accepted: `a zero-budget job was funded` \|/);
});
