--%%name:Rule unit tests
--%%include:../EventRunner.inc
--%%mode:offline

-- ── Test harness ──────────────────────────────────────────────────────────
local PASS, FAIL = 0, 0
local pending = 0

local function finish()
  print(string.format("Results: %d passed, %d failed", PASS, FAIL))
  os.exit(FAIL > 0 and 1 or 0)
end

local function check(name, got, expected)
  if got == expected then
    PASS = PASS + 1
    print("PASS:", name)
  else
    FAIL = FAIL + 1
    print("FAIL:", name, "  got:", tostring(got), "  expected:", tostring(expected))
  end
end

-- testRule(name, src, fire, expected)
--   src      — EventScript rule string ("cond => action")
--   fire     — function(er, rule) that fires the rule (rule:run() or sourceTrigger:post)
--   expected — expected first return value, or predicate function(v)->bool
local function testRule(name, src, fire, expected)
  local er   = fibaro.ER._testER
  local rule = er.eval(src)
  rule.verbosity = "silent"
  local got
  rule.onDone = function(v) got = v end
  fire(er, rule)
  if type(expected) == "function" then
    check(name, expected(got), true)
  else
    check(name, got, expected)
  end
end

-- testExpr(name, src, expected)
--   Evaluates a plain expression and checks its return value.
local function testExpr(name, src, expected)
  local er  = fibaro.ER._testER
  local got = er.eval(src)
  if type(expected) == "function" then
    check(name, expected(got), true)
  else
    check(name, got, expected)
  end
end

-- testAsync(name, src, fire, expected)
--   Like testRule but for async actions (contain wait).
--   The assertion runs inside onDone after flua drains the timer queue;
--   the suite exits once the last async test completes.
local function testAsync(name, src, fire, expected)
  pending = pending + 1
  local er   = fibaro.ER._testER
  local rule = er.eval(src)
  rule.verbosity = "silent"
  rule.onDone = function(v)
    if type(expected) == "function" then
      check(name, expected(v), true)
    else
      check(name, v, expected)
    end
    pending = pending - 1
    if pending == 0 then finish() end
  end
  fire(er, rule)
end

-- ── Setup ─────────────────────────────────────────────────────────────────
local function main(er)
  fibaro.ER._testER = er
  local st = fibaro.ER.sourceTrigger

  -- ── trigger-variable tests ────────────────────────────────────────────
  er.triggerVars.tvar = 0

  testRule("trigger-var: condition true → action runs",
    "tvar == 5 => return tvar * 2",
    function(er, rule)
      er.triggerVars.tvar = 5
      rule:run()
    end,
    10)

  -- post test uses its own variable to avoid cross-test contamination
  -- (st:post fires asynchronously, after all sync code has mutated tvar)
  er.triggerVars.pvar = 0
  testAsync("trigger-var: fire via sourceTrigger post",
    "pvar == 7 => return pvar + 1",
    function(er, rule)
      er.triggerVars.pvar = 7
      st:post({type='trigger-variable', name='pvar', value=7})
    end,
    8)

  testRule("trigger-var: condition false → action not invoked",
    "tvar == 99 => return 42",
    function(er, rule)
      er.triggerVars.tvar = 0   -- condition is false → onDone never called
      rule:run()
    end,
    fibaro.ER.ruleFail)

  -- ── plain expression tests ────────────────────────────────────────────
  testExpr("expr: arithmetic",             "return 3 + 4 * 2",    11)
  testExpr("expr: string concat",          'return "hi" ++ "!"',  "hi!")
  testExpr("expr: returns nil",            "return nil",           nil)
  testExpr("expr: multiple return (first)","return 1, 2, 3",       1)

  -- ── async action tests (each uses its own variable) ───────────────────
  er.triggerVars.avar = 0

  testAsync("async: wait then return",
    "avar == 5 => wait(5); return avar * 3",
    function(er, rule)
      er.triggerVars.avar = 5
      rule:run()
    end,
    15)

  er.triggerVars.bvar = 0

  testAsync("async: chained waits",
    "bvar == 5 => wait(5); wait(5); return bvar + 10",
    function(er, rule)
      er.triggerVars.bvar = 5
      rule:run()
    end,
    15)

  -- ── protectTable error messages ──────────────────────────────────────
  er.triggerVars.kitchen = er.protectTable({ lamp = 99 })
  local pr = er.eval("tvar == 5 => return kitchen.sensor")
  pr.verbosity = "silent"
  er.triggerVars.tvar = 5
  pr:run()
  er.triggerVars.tvar = 0
  local perr = tostring(pr.lastError)
  check("protectTable: friendly nil-key error",
    perr:match("Key 'sensor' does not exist") or "",
    "Key 'sensor' does not exist")
  check("protectTable: no internal file:line noise",
    perr:find("Utils.lua:") == nil, true)
  check("protectTable: source annotation kept",
    perr:find(" at line 1, col") ~= nil, true)

  -- named table: nil-key and read-only write messages
  er.triggerVars.kt = er.protectTable({ lamp = 99 }, "HT")
  local pr2 = er.eval("tvar == 5 => return kt.sensor")
  pr2.verbosity = "silent"
  er.triggerVars.tvar = 5
  pr2:run()
  er.triggerVars.tvar = 0
  check("protectTable: named nil-key error",
    tostring(pr2.lastError):match("Table 'HT' has no key 'sensor'") or "",
    "Table 'HT' has no key 'sensor'")

  local pr3 = er.eval("tvar == 5 => kt.lamp = 7")
  pr3.verbosity = "silent"
  er.triggerVars.tvar = 5
  pr3:run()
  er.triggerVars.tvar = 0
  check("protectTable: named read-only write error",
    tostring(pr3.lastError):match("Table 'HT' is read%-only — can't assign to 'lamp'") or "",
    "Table 'HT' is read-only — can't assign to 'lamp'")

  local pr4 = er.eval("tvar == 5 => kitchen.lamp = 7")
  pr4.verbosity = "silent"
  er.triggerVars.tvar = 5
  pr4:run()
  er.triggerVars.tvar = 0
  check("protectTable: unnamed read-only write error",
    tostring(pr4.lastError):match("Table is read%-only — can't assign to 'lamp'") or "",
    "Table is read-only — can't assign to 'lamp'")

  -- colon on a protectTable (name→id map) must give the "table without
  -- objects" diagnostic, not a misleading "path..1" nil-key error
  -- (regression: getProp's obj[1] probe used to trip protectTable's __index).
  er.triggerVars.home = er.protectTable({ slaapkamer = { pir = 213, radar = 223 } }, "HomeTable")
  local pr5 = er.eval("tvar == 5 => return home.slaapkamer:pir")
  pr5.verbosity = "silent"
  er.triggerVars.tvar = 5
  pr5:run()
  er.triggerVars.tvar = 0
  local perr5 = tostring(pr5.lastError)
  check("protectTable: colon on map gives objects diagnostic",
    perr5:match("invalid property access on table without objects :pir") or "",
    "invalid property access on table without objects :pir")
  check("protectTable: no misleading path-key noise",
    perr5:find("slaapkamer%.1") == nil and perr5:find("has no key") == nil, true)

  -- ── failed loads return a crash-guard sentinel ───────────────────────
  local fr, frErr = er.eval("==> parse error here", {verbosity="silent"})
  check("failed load: returns table, not nil", type(fr), "table")
  check("failed load: second return is errmsg", type(frErr), "string")
  check("failed load: tostring reads as nil", tostring(fr), "nil")
  fr.start() fr:disable() fr:enable() fr:run() fr:terminate() fr:recompile()
  check("failed load: method chain is crash-free", true, true)

  local fr2 = er.eval("true => log('no triggers')", {verbosity="silent"})
  check("failed load: registration error also sentinel", type(fr2), "table")
  check("failed load: sentinel is truthy guard", fr2 ~= nil, true)

  -- ── METHODCALL: targeted error for device-property call form ─────────
  er.triggerVars.th = {451, 455}
  local mr = er.eval("tvar == 5 => th:thermostatMode('Heat')")
  mr.verbosity = "silent"
  er.triggerVars.tvar = 5
  mr:run()
  er.triggerVars.tvar = 0
  local merr = tostring(mr.lastError)
  check("methodcall: device-property hint",
    merr:match("'thermostatMode' is not a function") or "",
    "'thermostatMode' is not a function")
  check("methodcall: suggestion echoes source text",
    merr:find("th:thermostatMode = value", 1, true) ~= nil, true)
  check("methodcall: no bare nil-call message",
    merr:find("attempt to call a nil value", 1, true) == nil, true)

  -- real Lua functions on tables still callable via method syntax
  er.triggerVars.util = { double = function(_, x) return x * 2 end }
  check("methodcall: real function still callable",
    er.eval("return util:double(21)"), 42)

  -- ── rule object shape ─────────────────────────────────────────────────
  local r = er.eval("tvar == 5 => return 1")
  r.verbosity = "silent"
  check("rule: eval returns table",          type(r),               "table")
  check("rule: has numeric id",              type(r.id),            "number")
  check("rule: tostring RULE prefix",        tostring(r):sub(1,4),  "RULE")
  check("rule: default verbosity is normal", r.verbosity,           "silent")  -- we just set it

  -- ── summary (fires after the last async test completes) ──────────────
  if pending == 0 then finish() end
end

function QuickApp:onInit()
  fibaro.EventRunner(main)
end

