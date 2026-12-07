-- A minimal Lisp interpreter reusing the ER7 CSP engine.
--
-- Pipeline:
--   string -> tokenizer -> parser (s-expression AST)
--          -> Lisp->CSP compiler -> CSP instruction tree
--          -> CSP vm.eval (the same trampoline/CPS engine EventRunner uses)
--
-- Design: control flow and arithmetic compile straight to CSP opcodes
-- (IF, PROGN, ADD, CALL, LAMBDA, DEFGLOBAL, ...); list primitives (car/cdr/
-- cons/map/...) are plain Lua functions injected as CSP globals and called
-- through the CALL opcode — exactly how ER calls user functions.
--
-- Note on syntax: this parser uses "..." for string literals and (quote ...)
-- for quoting (single-quote ' is kept as an alternate string delimiter by
-- the tokenizer, not as the Lisp quote reader).
--
--%%file:../src/CSP.lua,csp

-- Bootstrap just the CSP module out of the inlined MODULE registry.
-- (CSP.lua registers {name="CSP", code=module} into the global MODULE list.)
local ER = {}
for _, m in ipairs(MODULE) do m.code(ER) end
local vm = assert(ER.csp, "CSP module not found in MODULE registry")

----------------------------------------------------------------------
-- Tokenizer
----------------------------------------------------------------------

local skipSpace = function(str) return 'space', nil, str:match("^[ \t\n]*(.*)") end
local getNum    = function(str, sign) local n, r = str:match("^(%d+%.?%d*)(.*)") return 'number', tonumber(n) * (sign or 1), r end
local getAtom   = function(str) return 'atom', str:match("^(.[%w!$%%&*/:<=>%?^_~%+%-]*)(.*)") end

local tokenTab = {}
for c in (" \t\n"):gmatch(".") do tokenTab[c] = skipSpace end
for c in ("0123456789"):gmatch(".") do tokenTab[c] = getNum end
for c in ("!$%&*/:<=>?^_~abcdefghijklmnopqrstuvxyzwABCDEFGHIJKLMNOPQRSTUVXYZW"):gmatch(".") do tokenTab[c] = getAtom end
tokenTab['('] = function(str) return 'lpar', '(', str:sub(2) end
tokenTab[')'] = function(str) return 'rpar', ')', str:sub(2) end
tokenTab['.'] = function(str) return 'dot', '.', str:sub(2) end
tokenTab[','] = function(str) return 'comma', '.', str:sub(2) end
tokenTab['"'] = function(str) return 'string', str:match('^"([^"]*)"(.*)') end
tokenTab["'"] = function(str) return 'string', str:match("^'([^']*)'(.*)") end
for c in ("+"):gmatch(".") do tokenTab[c] = function(str) return 'atom', str:sub(1, 1), str:sub(2) end end
tokenTab['-'] = function(str)
  if str:sub(2, 2):match("%d") then return getNum(str:sub(2), -1) else return 'atom', '-', str:sub(2) end
end
tokenTab[';'] = function(str) return 'space', nil, str:match("^[^%\n]*(.*)") end

local function nextToken(str)
  if str == "" then return 'eof', nil, str end
  local tf = tokenTab[str:sub(1, 1)]
  if tf then
    local typ, tkn, rest = tf(str)
    if typ == 'space' then return nextToken(rest) end
    return typ, tkn, rest
  end
  error("Unknown token: " .. str:sub(1, 1))
end

local function createTokenizer(str)
  local function nxt()
    local typ, tkn
    typ, tkn, str = nextToken(str)
    local r = { type = typ, value = tkn }
    setmetatable(r, { __tostring = function() return r.value or r.type end })
    return r
  end
  local self, lt = {}, nxt()
  function self.peek() return lt end
  function self.isType(t) return lt.type == t end
  function self.next() local v = lt; lt = nxt() return v end
  function self.mustBeType(t)
    assert(self.isType(t), "Expected '" .. t .. "', got '" .. (lt.value or lt.type) .. "'")
    self.next()
  end
  return self
end

----------------------------------------------------------------------
-- Parser: string -> s-expression AST
--
-- AST shapes:
--   number | boolean      -> self-evaluating value
--   {'lit', v}             -> self-evaluating string literal or nil
--   string                 -> symbol (a bare atom)
--   table {head, args...}  -> a list (function application / special form)
----------------------------------------------------------------------

local parse

local function parseListBody(tkns)
  local lst = {}
  while not (tkns.isType('rpar') or tkns.isType('dot')) do
    table.insert(lst, parse(tkns))
  end
  if tkns.isType('dot') then
    tkns.next()
    lst.cdr = parse(tkns)
  end
  tkns.mustBeType('rpar')
  return lst
end

function parse(tkns)
  local t = tkns.next()
  if t.type == 'atom' then
    if t.value == 't' then return true
    elseif t.value == 'true' then return true
    elseif t.value == 'false' then return false
    elseif t.value == 'nil' then return { 'lit', nil }
    else return t.value end
  elseif t.type == 'number' then
    return t.value
  elseif t.type == 'string' then
    return { 'lit', t.value }
  elseif t.type == 'lpar' then
    return parseListBody(tkns)
  else
    error("Unexpected token: " .. tkns.peek().type)
  end
end

local function parseProgram(str)
  local tkns = createTokenizer(str)
  local forms = {}
  while not tkns.isType('eof') do
    forms[#forms + 1] = parse(tkns)
  end
  return forms
end

----------------------------------------------------------------------
-- Lisp -> CSP instruction-tree compiler
----------------------------------------------------------------------

-- quoteVal: turn an AST subtree into a literal Lua value (for quote).
local function quoteVal(x)
  if type(x) == 'table' then
    if x[1] == 'lit' then return x[2] end
    local r = {}
    for i = 1, #x do r[i] = quoteVal(x[i]) end
    return r
  end
  return x -- number, boolean, or symbol string
end

-- compSeq: compile ast[from..] into a single expression (PROGN if >1 form).
local function compSeq(ast, from)
  from = from or 2
  if from > #ast then return { 'CONST', nil } end
  if from == #ast then return comp(ast[from]) end
  local t = { 'PROGN' }
  for i = from, #ast do t[#t + 1] = comp(ast[i]) end
  return t
end

-- primOps: binary CSP opcodes for arithmetic/comparison heads (left-folded
-- when given more than two arguments).
local primOps = {
  ['+'] = 'ADD',  ['-'] = 'SUB',  ['*'] = 'MUL',  ['/'] = 'DIV',
  ['mod'] = 'MOD', ['expt'] = 'POW', ['^'] = 'POW',
  ['='] = 'EQ', ['eq?'] = 'EQ',
  ['<'] = 'LT', ['<='] = 'LTE', ['>'] = 'GT', ['>='] = 'GTE',
}

local function compPrim(op, ast)
  local n = #ast
  if n < 2 then error("operator '" .. tostring(ast[1]) .. "' needs arguments") end
  if n == 2 then
    -- unary: only '-' means negation; everything else passes its one arg through
    if ast[1] == '-' then return { 'NEG', comp(ast[2]) } end
    return comp(ast[2])
  end
  local acc = { op, comp(ast[2]), comp(ast[3]) }
  for i = 4, n do acc = { op, acc, comp(ast[i]) } end
  return acc
end

local specials = {}

specials.quote = function(ast) return { 'CONST', quoteVal(ast[2]) } end

specials['if'] = function(ast)
  local e = ast[4] ~= nil and comp(ast[4]) or { 'CONST', nil }
  return { 'IF', comp(ast[2]), comp(ast[3]), e }
end

specials.begin = function(ast) return compSeq(ast, 2) end

specials.define = function(ast)
  if type(ast[2]) == 'string' then
    return { 'DEFGLOBAL', ast[2], comp(ast[3]) }
  else
    -- (define (f a b) body)  =>  (define f (lambda (a b) body))
    local sig, name, params = ast[2], ast[2][1], {}
    for i = 2, #sig do params[#params + 1] = sig[i] end
    return { 'DEFGLOBAL', name, { 'LAMBDA', params, compSeq(ast, 3) } }
  end
end

specials['set!'] = function(ast) return { 'SET', ast[2], comp(ast[3]) } end

specials.let = function(ast)
  local names, vals = {}, {}
  for i = 1, #ast[2] do
    names[i] = ast[2][i][1]
    vals[i] = comp(ast[2][i][2])
  end
  return { 'LETS', names, vals, compSeq(ast, 3) }
end

specials.lambda = function(ast)
  local params = {}
  for i = 1, #ast[2] do params[i] = ast[2][i] end
  return { 'LAMBDA', params, compSeq(ast, 3) }
end

local function foldLogical(op, ast)
  if #ast < 3 then return comp(ast[2]) end
  local acc = { op, comp(ast[2]), comp(ast[3]) }
  for i = 4, #ast do acc = { op, acc, comp(ast[i]) } end
  return acc
end
specials['and'] = function(ast) return foldLogical('AND', ast) end
specials['or']  = function(ast) return foldLogical('OR', ast) end
specials['not'] = function(ast) return { 'NOT', comp(ast[2]) } end

specials.cond = function(ast)
  local result = { 'CONST', nil }
  for i = #ast, 2, -1 do
    local clause = ast[i]
    local test = clause[1]
    local body = compSeq(clause, 2)
    if type(test) == 'string' and test == 'else' then
      result = body
    else
      result = { 'IF', comp(test), body, result }
    end
  end
  return result
end

function comp(ast)
  local at = type(ast)
  if at == 'number' or at == 'boolean' then
    return { 'CONST', ast }
  elseif at == 'table' then
    if ast[1] == 'lit' then return { 'CONST', ast[2] } end
    if ast.cdr ~= nil then error("dotted pairs are not supported in this minimal Lisp") end
    local head = ast[1]
    if type(head) == 'string' then
      local sf = specials[head]
      if sf then return sf(ast) end
      local op = primOps[head]
      if op then return compPrim(op, ast) end
    end
    local call = { 'CALL', comp(head) }
    for i = 2, #ast do call[#call + 1] = comp(ast[i]) end
    return call
  elseif at == 'string' then
    return { 'GET', ast }
  else
    error("cannot compile value of type " .. at)
  end
end

local function compProgram(forms)
  if #forms == 0 then return { 'CONST', nil } end
  if #forms == 1 then return comp(forms[1]) end
  local t = { 'PROGN' }
  for i = 1, #forms do t[#t + 1] = comp(forms[i]) end
  return t
end

----------------------------------------------------------------------
-- Builtins (plain Lua functions, injected as CSP globals)
----------------------------------------------------------------------

local function seedBuiltins()
  local def = function(name, fn) vm.defGlobal(name, fn) end

  def('car', function(x) return x and x[1] end)
  def('cdr', function(x)
    if x == nil then return nil end
    local r = {}
    for i = 2, #x do r[#r + 1] = x[i] end
    return r
  end)
  def('cons', function(x, y)
    local r = { x }
    if type(y) == 'table' then
      for i = 1, #y do r[#r + 1] = y[i] end
    end
    return r
  end)
  def('list', function(...)
    local r = {}
    for i = 1, select('#', ...) do r[i] = select(i, ...) end
    return r
  end)
  def('null?', function(x) return x == nil or (type(x) == 'table' and next(x) == nil) end)
  def('list?', function(x) return type(x) == 'table' end)
  def('number?', function(x) return type(x) == 'number' end)
  def('symbol?', function(x) return type(x) == 'string' end)
  def('len', function(x) return #x end)
  def('map', function(f, lst)
    local r = {}
    for i = 1, #lst do r[i] = f(lst[i]) end
    return r
  end)
  def('print', print)
end

seedBuiltins()

----------------------------------------------------------------------
-- Evaluation entry point
----------------------------------------------------------------------

local function lisp(src)
  local tree = compProgram(parseProgram(src))
  local status, val = vm.eval(vm.compile(tree))
  assert(status == 'ok', "eval status: " .. tostring(status))
  return val
end

----------------------------------------------------------------------
-- Tests
----------------------------------------------------------------------

local PASS, FAIL = 0, 0

local function listEq(got, expected)
  if type(got) ~= 'table' or #got ~= #expected then return false end
  for i = 1, #expected do
    if got[i] ~= expected[i] then return false end
  end
  return true
end

local function check(name, got, expected)
  local ok = type(expected) == 'function' and expected(got) or got == expected
  if ok then
    PASS = PASS + 1
    print(("PASS: %s"):format(name))
  else
    FAIL = FAIL + 1
    print(("FAIL: %s  (got %s, expected %s)"):format(name, tostring(got), tostring(expected)))
  end
end

check("arithmetic +",          lisp("(+ 1 2)"), 3)
check("arithmetic *",          lisp("(* 3 4)"), 12)
check("left-fold -",           lisp("(- 10 4 2)"), 4)
check("unary negation",        lisp("(- 5)"), -5)
check("comparison <",          lisp("(< 1 2)"), true)
check("if-then",               lisp("(if (> 3 2) \"big\" \"small\")"), "big")
check("if-else",               lisp("(if (> 2 3) \"big\" \"small\")"), "small")
check("begin value",           lisp("(begin 1 2 3)"), 3)
check("quote list car",        lisp("(car (quote (1 2 3)))"), 1)
check("quote list cdr",        lisp("(car (cdr (quote (1 2 3))))"), 2)
check("null? of cdr",          lisp("(null? (cdr (quote (1))))"), true)
check("cons",                  lisp("(car (cons 0 (quote (1 2))))"), 0)
check("define + use",          lisp("(define x 5) (+ x 3)"), 8)
check("let scoping",           lisp("(let ((a 2) (b 3)) (* a b))"), 6)
check("lambda apply",          lisp("((lambda (a b) (+ a b)) 3 4)"), 7)
check("named function",        lisp("(define (sq n) (* n n)) (sq 7)"), 49)
check("recursion (factorial)", lisp("(define (fact n) (if (<= n 1) 1 (* n (fact (- n 1))))) (fact 5)"), 120)
check("cond",                  lisp("(define y 0) (cond ((= y 0) \"zero\") (else \"other\"))"), "zero")
check("map + lambda",          lisp("(map (lambda (x) (* x x)) (quote (1 2 3)))"), function(g) return listEq(g, { 1, 4, 9 }) end)
check("and short-circuit",     lisp("(and true false)"), false)
check("or short-circuit",      lisp("(or false 42)"), 42)
check("not",                   lisp("(not false)"), true)

-- an error still surfaces as a clear runtime error through the CSP engine
local ok, err = pcall(lisp, "(+ 1 undefined)")
check("undefined variable errors", ok == false and tostring(err):match("Undefined variable") ~= nil, true)

print(("Results: %d passed, %d failed"):format(PASS, FAIL))
os.exit(FAIL > 0 and 1 or 0)
