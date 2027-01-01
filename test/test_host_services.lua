local lu = require('luaunit')

-- Load a second copy so the test runner keeps its own globals and exit guard.
local function loadInHost(host)
    local path = package.searchpath and package.searchpath('luaunit', package.path)
    if not path then -- Lua 5.1
        for template in package.path:gmatch('[^;]+') do
            local candidate = template:gsub('%?', 'luaunit')
            local file = io.open(candidate, 'r')
            if file then
                file:close()
                path = candidate
                break
            end
        end
    end
    assert(path, 'could not locate luaunit.lua')
    local env = {}
    for k, v in pairs(_G) do env[k] = v end
    env._G, env.arg, env.io = env, nil, host.io
    env.os, env.debug = host.os, host.debug
    env.require, env.xpcall = host.require, xpcall
    env.math = setmetatable({randomseed = host.randomseed or function() end}, {__index = math})
    env.print = function() end
    local chunk = assert(loadfile(path, 't', env))
    if _VERSION == 'Lua 5.1' then rawget(_G, 'setfenv')(chunk, env) end
    return chunk(), env
end

local function loadSandboxedLuaUnit()
    local unit, env = loadInHost({})
    local system = unit.system
    system.writeLine = function() end
    system.write = function() end
    system.flush = function() end
    system.exit = function() end
    system.debug = function() return nil end
    system.clock = function() return 0 end
    system.date = function() return '' end
    system.getenv = function() return nil end
    system.open = function() return nil end
    system.seedRandom = function() return nil end
    system.installExitGuard = function() return nil end
    return unit, env
end

local function silentRunner(unit)
    local runner = unit.LuaUnit.new()
    runner:setOutputType('NIL')
    return runner
end

local function passingTest() end
local function brokenTest() error('original error', 0) end

local function hostWithExit()
    local function exit() error('original exit') end
    return {exit = exit, getenv = function() end}
end

TestHostInitialization = {}

local function recordLibraryAccess(name, accesses)
    local function record(_, key)
        table.insert(accesses, name .. '.' .. key)
    end
    return setmetatable({}, {__index = record, __newindex = record})
end

function TestHostInitialization:testHostCanConfigureLuaUnitBeforeAnyServiceIsUsed()
    -- Arrange
    local accesses = {}
    local host = {
        os = recordLibraryAccess('os', accesses),
        io = recordLibraryAccess('io', accesses),
        debug = recordLibraryAccess('debug', accesses),
        randomseed = function() table.insert(accesses, 'math.randomseed') end,
    }

    -- Act
    local unit = loadInHost(host)

    -- Assert
    lu.assertEquals(accesses, {})
    lu.assertIsTable(unit.system)
end

function TestHostInitialization:testLoadingLuaUnitPreservesTheHostExitFunction()
    -- Arrange
    local host = hostWithExit()
    local original = host.exit

    -- Act
    loadInHost({os = host})

    -- Assert
    lu.assertIs(host.exit, original)
end

TestHostExit = {}

function TestHostExit:testExitStaysBlockedWhileAnOuterSuiteIsRunning()
    -- Arrange
    local host = hostWithExit()
    local unit = loadInHost({os = host})
    local outer, inner = unit.LuaUnit.new(), unit.LuaUnit.new()
    outer:registerSuite()
    inner:registerSuite()

    -- Act
    unit.unregisterCurrentSuite()

    -- Assert
    lu.assertErrorMsgContains('still a running instance', host.exit, 0)
end

function TestHostExit:testHostRegainsControlOfExitAfterTheLastSuite()
    -- Arrange
    local host = hostWithExit()
    local original = host.exit
    local unit = loadInHost({os = host})
    local runner = unit.LuaUnit.new()
    runner:registerSuite()

    -- Act
    runner:unregisterSuite()

    -- Assert
    lu.assertIs(host.exit, original)
end

function TestHostExit:testHelpExitsSuccessfullyThroughTheHost()
    -- Arrange
    local unit = loadSandboxedLuaUnit()
    local code
    unit.system.exit = function(status)
        code = status
        error('host stopped the command', 0)
    end

    -- Act
    local ok, message = pcall(unit.LuaUnit.help)

    -- Assert
    lu.assertFalse(ok)
    lu.assertEquals(message, 'host stopped the command')
    lu.assertEquals(code, 0)
end

function TestHostExit:testHelpCannotContinueWhenTheHostReturnsFromExit()
    -- Arrange
    local unit = loadSandboxedLuaUnit()
    unit.system.exit = function() end

    -- Act
    local ok, message = pcall(unit.LuaUnit.help)

    -- Assert
    lu.assertFalse(ok)
    lu.assertStrContains(message, 'exit handler returned')
end

TestHostExecution = {}

function TestHostExecution:testReadOnlyHostDistinguishesPassFailureErrorAndSkip()
    -- Arrange
    local unit, env = loadSandboxedLuaUnit()
    local function rejectWrite() error('read-only library') end
    env.os = setmetatable({}, {__newindex = rejectWrite})
    local runner = silentRunner(unit)
    local tests = {
        {'testPass', passingTest},
        {'testFail', function() unit.fail('wrong answer') end},
        {'testError', brokenTest},
        {'testSkip', function() unit.skip('later') end},
    }

    -- Act
    runner:runSuiteByInstances(tests)

    -- Assert
    local result = runner.result
    lu.assertEquals(result.successCount, 1)
    lu.assertEquals(result.failureCount, 1)
    lu.assertEquals(result.errorCount, 1)
    lu.assertEquals(result.skippedCount, 1)
    lu.assertEquals(result.errorTests[1].msg, 'original error')
end

local function recordProtectedCalls(unit)
    local calls = {count = 0}
    unit.system.xpcall = function(fn, handler)
        calls.count = calls.count + 1
        return xpcall(fn, handler)
    end
    return calls
end

function TestHostExecution:testHostProtectsStandaloneTests()
    -- Arrange
    local unit = loadSandboxedLuaUnit()
    local calls = recordProtectedCalls(unit)

    -- Act
    local result = unit.LuaUnit:protectedCall(nil, passingTest)

    -- Assert
    lu.assertEquals(calls.count, 1)
    lu.assertEquals(result.status, unit.NodeStatus.SUCCESS)
end

function TestHostExecution:testHostProtectsTestMethodsWithoutChangingSelf()
    -- Arrange
    local unit = loadSandboxedLuaUnit()
    local calls = recordProtectedCalls(unit)
    local object, receiver = {}, nil
    local function method(self) receiver = self end

    -- Act
    local result = unit.LuaUnit:protectedCall(object, method)

    -- Assert
    lu.assertEquals(calls.count, 1)
    lu.assertEquals(result.status, unit.NodeStatus.SUCCESS)
    lu.assertIs(receiver, object)
end

function TestHostExecution:testAssertionFailureRetainsItsMessage()
    -- Arrange
    local unit = loadSandboxedLuaUnit()
    local function failingTest() unit.fail('method failed') end

    -- Act
    local result = unit.LuaUnit:protectedCall({}, failingTest)

    -- Assert
    lu.assertEquals(result.status, unit.NodeStatus.FAIL)
    lu.assertStrContains(result.msg, 'method failed')
end

TestHostRandomSeed = {}

local function countSeeds(unit)
    local seeds = {count = 0}
    unit.system.seedRandom = function() seeds.count = seeds.count + 1 end
    return seeds
end

local function runPair(unit, ...)
    local tests = {{'testOne', passingTest}, {'testTwo', passingTest}}
    silentRunner(unit):runSuiteByInstances(tests, ...)
end

function TestHostRandomSeed:testOrderedRunsLeaveTheHostRandomSeedAlone()
    -- Arrange
    local unit = loadSandboxedLuaUnit()
    local seeds = countSeeds(unit)

    -- Act
    runPair(unit)

    -- Assert
    lu.assertEquals(seeds.count, 0)
end

function TestHostRandomSeed:testShuffledSuitesShareOneRandomSeed()
    -- Arrange
    local unit = loadSandboxedLuaUnit()
    local seeds = countSeeds(unit)

    -- Act
    runPair(unit, '--shuffle')
    runPair(unit, '--shuffle')

    -- Assert
    lu.assertEquals(seeds.count, 1)
end

TestHostClock = {}

function TestHostClock:testSuiteDurationUsesHostClock()
    -- Arrange
    local unit = loadSandboxedLuaUnit()
    local runner = silentRunner(unit)
    local now = 5
    unit.system.clock = function() return now end
    local function advanceClock() now = now + 3 end

    -- Act
    runner:runSuiteByInstances({{'testTimed', advanceClock}})

    -- Assert
    lu.assertEquals(runner.result.duration, 3)
end

function TestHostClock:testSuiteDatesUseHostFormatAndIsoFormat()
    -- Arrange
    local unit = loadSandboxedLuaUnit()
    local runner = silentRunner(unit)
    unit.system.getenv = function(key)
        if key == 'LUAUNIT_DATEFMT' then return 'short' end
    end
    unit.system.date = function(format)
        if format == 'short' then return 'today' end
        if format == '%Y-%m-%dT%H:%M:%S' then return '2000-01-01T00:00:00' end
    end

    -- Act
    runner:runSuiteByInstances({{'testExample', passingTest}})

    -- Assert
    lu.assertEquals(runner.result.startDate, 'today')
    lu.assertEquals(runner.result.startIsodate, '2000-01-01T00:00:00')
end

TestHostReporting = {}

function TestHostReporting:testSilentRunsStillReportResultsToTheHost()
    -- Arrange
    local unit, env = loadSandboxedLuaUnit()
    local writes = 0
    local function recordWrite() writes = writes + 1 end
    env.print = recordWrite
    env.io = {stdout = {write = recordWrite, flush = function() end}}
    unit.system.getenv = function(key)
        if key == 'LUAUNIT_OUTPUT' then return 'nil' end
    end
    local runner = unit.LuaUnit.new()

    -- Act
    runner:runSuiteByInstances({{'testExample', passingTest}})

    -- Assert
    lu.assertEquals(writes, 0)
    lu.assertEquals(runner.result.successCount, 1)
end

function TestHostReporting:testHostReceivesJUnitReport()
    -- Arrange
    local unit = loadSandboxedLuaUnit()
    local runner = unit.LuaUnit.new()
    runner:setOutputType('junit', 'report')
    local xml, closed = {}, false
    local path, mode
    unit.system.open = function(name, access)
        path, mode = name, access
        return {
            write = function(_, text) table.insert(xml, text) end,
            close = function() closed = true end,
        }
    end

    -- Act
    runner:runSuiteByInstances({{'testExample', passingTest}})

    -- Assert
    lu.assertEquals(path, 'report.xml')
    lu.assertEquals(mode, 'w')
    lu.assertStrContains(table.concat(xml), 'testExample')
    lu.assertTrue(closed)
end

TestHostDiagnostics = {}

function TestHostDiagnostics:testHostTraceNamesTheFailingTest()
    -- Arrange
    local unit, env = loadSandboxedLuaUnit()
    local function failAtSource() error('host.lua:42: boom', 0) end
    local function traceback()
        return "\nstack traceback:\n\thost.lua:42: in function 'methodInstance'"
    end
    unit.system.debug = function() return {traceback = traceback} end

    -- Act
    local result = unit.LuaUnit:protectedCall(nil, failAtSource, 'myTest')

    -- Assert
    lu.assertNil(env.debug)
    lu.assertEquals(result.trace, "stack traceback:\n\thost.lua:42: in function 'myTest'")
end

function TestHostDiagnostics:testTracebackFailurePreservesOriginalError()
    -- Arrange
    local unit = loadSandboxedLuaUnit()
    local attempted = false
    local function unavailable()
        attempted = true
        error('trace unavailable')
    end
    unit.system.debug = function() return {traceback = unavailable} end

    -- Act
    local result = unit.LuaUnit:protectedCall(nil, brokenTest)

    -- Assert
    lu.assertTrue(attempted)
    lu.assertEquals(result.msg, 'original error')
    lu.assertEquals(result.trace, '')
end

function TestHostDiagnostics:testLateDebuggerAttachmentEnablesTracebacks()
    -- Arrange
    local unit, env = loadInHost({})
    env.debug = {traceback = function() return '\nstack traceback:' end}

    -- Act
    local result = unit.LuaUnit:protectedCall(nil, brokenTest)

    -- Assert
    lu.assertEquals(result.trace, 'stack traceback:')
end

function TestHostDiagnostics:testDetachingTheDebuggerPreservesTheOriginalError()
    -- Arrange
    local unit, env = loadInHost({debug = debug})
    env.debug = nil

    -- Act
    local result = unit.LuaUnit:protectedCall(nil, brokenTest)

    -- Assert
    lu.assertEquals(result.msg, 'original error')
    lu.assertEquals(result.trace, '')
end
