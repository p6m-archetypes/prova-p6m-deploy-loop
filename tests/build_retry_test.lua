--- Covers `stages.build`'s retry loop against a fake `gh`. The stage's only contact with GitHub is
--- `shell.run`, so a per-attempt script of conclusions drives every path - passes first try, passes on
--- a re-run, exhausts the retries, cannot re-run - with no repo, no runner, and no waiting.

local deploy = require("deploy")

local RUN_ID = "999"
local SHA = "0123456789abcdef0123456789abcdef01234567"

-- A failed-step log tail shaped like the real leaks. GitHub masks *registered* secrets as ***, so what
-- actually reaches the console is what it cannot match: a token minted during the run, the same token
-- embedded in a remote URL, and a credential printed by a tool as a plain assignment.
local LEAKED_TOKEN = "ghs_16C7e42F292c6912E7710c838347Ae178B4a"
local LEAKED_JFROG = "cmVmdGtuOjAxOmFiY2RlZmdoaWprbG1ub3A"
local LEAKY_LOG = table.concat({
  "build\tPublish image\t2026-07-27T10:00:01Z ##[group]Run docker/login-action@v3",
  "build\tPublish image\t2026-07-27T10:00:02Z   password: " .. LEAKED_TOKEN,
  "build\tPublish image\t2026-07-27T10:00:03Z + git remote add origin https://x-access-token:" ..
    LEAKED_TOKEN .. "@github.com/acme/svc.git",
  "build\tPublish image\t2026-07-27T10:00:04Z env: ARTIFACTORY_IDENTITY_TOKEN=" .. LEAKED_JFROG,
  "build\tPublish image\t2026-07-27T10:00:05Z ##[error]Process completed with exit code 1.",
}, "\n")

-- Answer the handful of `gh` commands stages.build issues. `opts.conclusions[n]` is attempt n's outcome
-- and `gh run rerun` advances the attempt - as a real re-run does, in place on the same run. The other
-- options reproduce environments that broke this stage for real:
--   opts.no_attempt_field - an OLDER gh, which rejects the whole --json query with "Unknown JSON field:
--     attempt" and exits 1. Asking for that field unconditionally made a SUCCESSFUL Build time out.
--   opts.unreadable - the state read fails outright (a token that cannot see the repo).
--   opts.rerun_fails - GitHub refuses the re-run (e.g. a startup_failure run).
--   opts.stale_after_rerun - the first N state reads after a re-run still show the previous, finished
--     attempt, as GitHub does for a moment after `gh run rerun` returns.
local function fake_gh(opts)
  local conclusions = opts.conclusions or {}
  local calls, attempt, clock, real = { reruns = 0, failures_logged = 0, state_reads = 0 }, 1, 100, shell.run
  local stale = 0   -- reads left that still show the attempt before the latest re-run
  local function res(code, stdout, stderr)
    return {
      code = code, stdout = stdout or "", stderr = stderr or "",
      ok = function() return code == 0 end,
    }
  end
  ---@diagnostic disable-next-line: duplicate-set-field
  shell.run = function(command)
    local cmd = type(command) == "table" and table.concat(command, " ") or tostring(command)
    if cmd:find("run list", 1, true) then return res(0, RUN_ID .. "\n") end
    if cmd:find("--json url", 1, true) then return res(0, "https://github.test/run/" .. RUN_ID .. "\n") end
    if cmd:find("--json status,conclusion", 1, true) then
      calls.state_reads = calls.state_reads + 1
      if opts.unreadable then return res(1, "", "could not find any workflow run") end
      -- gh exits 0 but prints nothing parseable. `blank_reads` makes it transient (the first N reads),
      -- `always_blank` makes it permanent.
      if opts.always_blank or (opts.blank_reads or 0) >= calls.state_reads then
        return res(0, opts.blank_output or "")
      end
      local asks_attempt = cmd:find("attempt", 1, true) ~= nil
      if asks_attempt and opts.no_attempt_field then
        return res(1, "", 'Unknown JSON field: "attempt"\nAvailable fields:\n  conclusion\n  status')
      end
      -- Emit only the fields actually requested, as gh does.
      local shown_attempt, shown_clock = attempt, clock
      if stale > 0 then stale = stale - 1; shown_attempt, shown_clock = attempt - 1, clock - 1 end
      local fields = { string.format('"conclusion":%q', conclusions[shown_attempt] or "failure"),
        '"status":"completed"' }
      if cmd:find("updatedAt", 1, true) then
        fields[#fields + 1] = string.format('"updatedAt":"2026-07-27T10:%02d:00Z"', shown_clock)
      end
      if asks_attempt then fields[#fields + 1] = string.format('"attempt":%d', shown_attempt) end
      return res(0, "{" .. table.concat(fields, ",") .. "}")
    end
    if cmd:find("--log-failed", 1, true) then
      calls.failures_logged = calls.failures_logged + 1
      return res(0, LEAKY_LOG)
    end
    if cmd:find("run rerun", 1, true) then
      calls.reruns = calls.reruns + 1
      if opts.rerun_fails then return res(1, "", "cannot rerun a run with a startup failure") end
      attempt = attempt + 1
      clock = clock + 1   -- a re-run bumps the run's updatedAt, as GitHub does
      stale = opts.stale_after_rerun or 0
      return res(0)
    end
    return res(0)
  end
  return calls, function() shell.run = real end
end

-- Drive stages.build against the fake; returns pcall's (ok, err) + the recorded calls.
-- A fresh copy of the module for each stage run. `build_run_state` keeps the field set gh last
-- accepted for the rest of the process (deploy.lua's `build_fields` ladder), so without a reload a test
-- that steps it down would change what every later test reads, and a read-count bound would hold or
-- fail depending on test order.
local function fresh_deploy()
  package.loaded["deploy"] = nil
  return require("deploy")
end

local function build(t, opts)
  local deploy = fresh_deploy()
  local calls, restore = fake_gh(opts)
  local run = {
    cfg = deploy.resolve{ build_retries = opts.retries,
      -- No waiting in tests: poll gaps of 1s, and no gap between the up-front read's probes.
      timeouts = { poll_interval = 1, stability_interval = 0 } },
    state = { repo = "acme/svc", head_sha = SHA },
  }
  local ok, err = pcall(deploy.stages.build, t, run)
  restore()
  return ok, tostring(err), calls
end

prova.test("build passes on the first attempt without re-running", function(t)
  local ok, err, calls = build(t, { conclusions = { "success" }, retries = 3 })
  t:expect(ok, "stage passed: " .. err):is_true()
  t:expect(calls.reruns, "no re-run when the first attempt succeeds"):equals(0)
  t:expect(calls.failures_logged, "nothing logged as failed"):equals(0)
end)

prova.test("a first-attempt success continues on a gh with no `attempt` field", function(t)
  -- The regression. An older gh rejects the whole --json query when it is asked for `attempt`, so the
  -- state read failed on every poll and a SUCCESSFUL Build ran to the full timeouts.build before
  -- reporting a timeout. The wait must not depend on any optional field to recognize a finished run.
  local ok, err, calls = build(t, { conclusions = { "success" }, retries = 3, no_attempt_field = true })
  t:expect(ok, "stage passed instead of timing out: " .. err):is_true()
  t:expect(calls.reruns, "and it did not re-run a Build that had already succeeded"):equals(0)
end)

prova.test("re-runs still work on a gh with no `attempt` field", function(t)
  -- With `attempt` unavailable the finished-attempt check falls back to updatedAt, so a re-run is still
  -- told apart from the failure already seen - it must neither hang nor double-count. The first read
  -- after the re-run still shows the failed attempt, so only updatedAt tells the two apart.
  local ok, err, calls = build(t, { conclusions = { "failure", "success" }, retries = 3,
    no_attempt_field = true, stale_after_rerun = 1 })
  t:expect(ok, "stage passed on attempt 2: " .. err):is_true()
  t:expect(calls.reruns, "exactly one re-run"):equals(1)
end)

prova.test("a blank read does not fail a Build that is fine", function(t)
  -- The reported failure: gh exited 0 but printed nothing parseable, and the up-front probe treated that
  -- as fatal - killing the stage on a Build that was progressing normally. gh exiting 0 is not a verdict,
  -- so the wait must ride it out.
  local ok, err, calls = build(t, { conclusions = { "success" }, retries = 3, blank_reads = 4 })
  t:expect(ok, "stage passed once the run became readable: " .. err):is_true()
  t:expect(calls.reruns, "and it did not re-run anything"):equals(0)
end)

prova.test("a notice printed alongside the JSON is tolerated", function(t)
  -- Anything gh prints around the object must not make the read fail; the object is extracted, not the
  -- whole stream parsed.
  local ok, err = build(t, { conclusions = { "success" }, retries = 3, blank_reads = 1,
    blank_output = "A new release of gh is available: 2.40.0 -> 2.96.0\n" })
  t:expect(ok, "stage passed: " .. err):is_true()
end)

prova.test("a persistently unreadable run gives up quickly, not after the full timeout", function(t)
  -- The other direction: exit-0-but-blank forever must not become a 30-minute wait either. It gives up
  -- after a handful of consecutive strikes, and the error names what gh actually printed.
  local ok, err, calls = build(t, { conclusions = { "success" }, retries = 3, always_blank = true })
  t:expect(ok, "stage failed"):is_false()
  t:expect(err, "the error says the run could not be read"):contains("cannot read Build run")
  t:expect(err, "it names the consecutive-failure count"):contains("consecutive attempts failed")
  t:expect(err, "and what gh returned"):contains("exited 0 with no JSON")
  t:expect(err, "it is not reported as a timeout"):never():contains("timed out")
  t:expect(calls.state_reads < 20, "gave up in a handful of reads, not " .. calls.state_reads):is_true()
end)

prova.test("an unreadable run fails immediately rather than timing out", function(t)
  -- Fail fast with gh's own message: a broken state read used to become a silent 30-minute timeout.
  local ok, err, calls = build(t, { conclusions = { "success" }, retries = 3, unreadable = true })
  t:expect(ok, "stage failed"):is_false()
  t:expect(err, "the error says the run could not be read"):contains("cannot read Build run")
  t:expect(err, "and carries gh's reason"):contains("could not find any workflow run")
  t:expect(err, "it is not reported as a timeout"):never():contains("timed out")
  -- The up-front check probes up to 3 times (a transient blip must not fail the stage). Each probe of
  -- an unreadable run reads 3 times: the full field set, then each rung below it on the ladder, all
  -- refused. So 3 probes make 9 reads, from a fresh module (`build` reloads it). What matters is that
  -- it gave up in a handful of calls instead of polling for timeouts.build.
  t:expect(calls.state_reads <= 9, "gave up in <= 9 gh calls, not " .. calls.state_reads):is_true()
end)

prova.test("build re-runs a failed workflow and passes on the retry", function(t)
  local ok, err, calls = build(t, { conclusions = { "failure", "success" }, retries = 3 })
  t:expect(ok, "stage passed on attempt 2: " .. err):is_true()
  t:expect(calls.reruns, "one re-run of the same run"):equals(1)
  t:expect(calls.failures_logged, "the failed attempt was still logged in full"):equals(1)
end)

prova.test("build survives a cancelled attempt too", function(t)
  local ok, _, calls = build(t, { conclusions = { "cancelled", "failure", "success" }, retries = 3 })
  t:expect(ok, "any non-success conclusion is retried"):is_true()
  t:expect(calls.reruns, "two re-runs"):equals(2)
end)

prova.test("build fails after exhausting the retries", function(t)
  local ok, err, calls = build(t, { retries = 3 })   -- no conclusions scripted: every attempt fails
  t:expect(ok, "stage failed"):is_false()
  t:expect(err, "the error names the attempt count"):contains("after 4 attempts")
  t:expect(calls.reruns, "3 retries = 3 re-runs, then it gives up"):equals(3)
  t:expect(calls.failures_logged, "every attempt's failure was logged"):equals(4)
end)

prova.test("build_retries = 0 fails on the first failure", function(t)
  local ok, err, calls = build(t, { retries = 0 })
  t:expect(ok, "stage failed"):is_false()
  t:expect(err, "single-attempt wording"):contains("after 1 attempt")
  t:expect(calls.reruns, "no re-run attempted"):equals(0)
end)

prova.test("the failed-step log it echoes carries no credentials", function(t)
  -- The end of the leak path: a real workflow log goes in, and what the stage actually writes to the
  -- console comes out. A recording `t` captures it (the stage only ever calls t:log).
  local logged = {}
  local recorder = { log = function(_, message) logged[#logged + 1] = tostring(message) end }
  local ok = build(recorder, { retries = 0 })
  local console = table.concat(logged, "\n")

  t:expect(ok, "the stage still failed the build"):is_false()
  t:expect(console, "the log tail was echoed at all"):contains("Process completed with exit code 1")
  t:expect(console, "the runtime-minted token is gone"):never():contains(LEAKED_TOKEN)
  t:expect(console, "the token embedded in the remote URL is gone too"):never():contains(LEAKED_TOKEN)
  t:expect(console, "the Artifactory token is gone"):never():contains(LEAKED_JFROG)
  t:expect(console, "the run URL is still there to click"):contains("https://github.test/run/999")
end)

prova.test("build surfaces a re-run that GitHub rejects", function(t)
  local ok, err, calls = build(t, { retries = 3, rerun_fails = true })
  t:expect(ok, "stage failed"):is_false()
  t:expect(err, "the error says the re-run itself failed"):contains("could not re-run Build run")
  t:expect(calls.reruns, "it stops at the first rejected re-run"):equals(1)
end)
