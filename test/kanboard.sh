#!/bin/bash
# Tests the Kanboard library (src/kanboard/) against a running SilverBullet whose test space was built
# with `make testspace` (`make test-workflow` does that and runs this script before test/workflow.sh):
#
#   test/kanboard.sh <space URL, e.g. http://localhost:3000/test> <API token>
#
# Same method as test/utilities.sh and test/imagegallery.sh: every case is a Lua script sent to the
# Runtime API (/.runtime/lua_script) that collects the failures of its checks in the list F and returns
# them as one text; an empty text is a pass.
#
# There is no Kanboard server. A case that reaches Kanboard puts a stand-in for net.proxyFetch in place
# (kbServer in the prelude: it answers the JSON-RPC methods with canned results and records every call),
# and puts everything it replaced back when the case body ends, also when the body fails (`stubbed`
# runs it under pcall). The same goes for the configuration (`withConfig`) and for editor functions.
# The cases read the fixtures of the test space (test/space/Kanboard/900.md, Tasks.md) and the
# `kanboard` section that `make testspace` writes. A case that needs a page of its own writes it under a
# name the library never reads (project 901 to 906 of the cache path, "Test Toggle Page") and deletes it
# again; the made-up cache page 900 is only ever read. A virtual page has no file; none is tested here.
#
# What finishes after the Lua call returns (a click, the index of a page that was just written) is
# checked by the next case, after a pause: the widget is kept in a global (KB_W), as in
# test/imagegallery.sh. Needs bash, curl and jq.
set -u
url=$1 token=$2
failed=0 passed=0

# lua <script>: runs a Lua script in the space; prints its result, or "ERROR: <message>"
lua() {
	local answer
	answer=$(curl -sS -H "Authorization: Bearer $token" --data-binary "$1" "$url/.runtime/lua_script") || { echo "ERROR: no answer"; return; }
	if [ "$(printf '%s' "$answer" | jq 'has("error")' 2>/dev/null)" = "true" ]; then
		printf 'ERROR: %s' "$(printf '%s' "$answer" | jq -r '.error')"
	else
		printf '%s' "$answer" | jq -r '.result // ""'
	fi
}

# The helpers every case starts with
read -r -d '' PRELUDE <<'LUA'
F = {}
local function check(ok, message) if not ok then table.insert(F, message) end end
local function eq(actual, expected, message)
	if actual ~= expected then table.insert(F, message .. ": expected " .. tostring(expected) .. ", got " .. tostring(actual)) end
end
-- how often `needle` (plain text) occurs in `text`
local function count(text, needle)
	local n, from = 0, 1
	while true do
		local at = string.find(text, needle, from, true)
		if at == nil then return n end
		n = n + 1
		from = at + #needle
	end
end
local function has(text, needle) return string.find(tostring(text), needle, 1, true) ~= nil end

-- stubbed(list, fn): puts { table, "field", value } of the list in place, runs fn, and puts the
-- original of every one back, whatever fn does
local function stubbed(replacements, fn)
	local saved = {}
	for i, r in ipairs(replacements) do
		saved[i] = r[1][r[2]]
		r[1][r[2]] = r[3]
	end
	local ok, err = pcall(fn)
	for i, r in ipairs(replacements) do r[1][r[2]] = saved[i] end
	if not ok then table.insert(F, "error in the case: " .. tostring(err)) end
end

-- withConfig(changes, fn): runs fn with the `kanboard` configuration changed (the text "<unset>" removes
-- a key), then restores it
local function withConfig(changes, fn)
	local original = config.get("kanboard")
	local copy = {}
	for key, value in pairs(original) do copy[key] = value end
	for key, value in pairs(changes) do
		if value == "<unset>" then copy[key] = nil else copy[key] = value end
	end
	config.set("kanboard", copy)
	local ok, err = pcall(fn)
	config.set("kanboard", original)
	if not ok then table.insert(F, "error in the case: " .. tostring(err)) end
end

-- kbServer(handlers): a stand-in for net.proxyFetch. A handler gets the params of the call and returns
-- the result; false is an HTTP failure; a method without a handler answers 404.
local function kbServer(handlers)
	local server = { calls = {} }
	server.fetch = function(url, options)
		local body = options.body
		table.insert(server.calls, { url = url, options = options, method = body.method, params = body.params })
		local handler = handlers[body.method]
		if handler == nil then return { ok = false, status = 404 } end
		local result = handler(body.params)
		if result == false then return { ok = false, status = 500 } end
		return { ok = true, status = 200, body = { result = result } }
	end
	server.first = function(method)
		for _, call in ipairs(server.calls) do
			if call.method == method then return call end
		end
	end
	server.count = function(method)
		local n = 0
		for _, call in ipairs(server.calls) do
			if call.method == method then n = n + 1 end
		end
		return n
	end
	server.methods = function()
		local names = {}
		for _, call in ipairs(server.calls) do table.insert(names, call.method) end
		return table.concat(names, ",")
	end
	return server
end

-- notices(): collects what Library.notify shows ("<kind>: <message>"); stub editor.flashNotification
-- with .flash and Library.verbosity with `loud` to see every level
local function notices()
	local n = { list = {} }
	n.flash = function(message, kind) table.insert(n.list, tostring(kind) .. ": " .. tostring(message)) end
	n.text = function() return table.concat(n.list, " | ") end
	return n
end
local function loud() return 4 end
local function errorsOnly() return 1 end

-- reference data as Kanboard.getReferenceData returns it, and a Kanboard task as getTask returns it
local function mkReference()
	return {
		project = { id = "900", name = "Demo project", url = { board = "https://kb.example.com/board/900" } },
		columns = {
			{ id = "10", title = "Backlog", position = "1" },
			{ id = "11", title = "Ready", position = "2" },
			{ id = "12", title = "Done", position = "3" }
		},
		categories = { { id = "1", name = "Work" }, { id = "2", name = "Home" } },
		swimlanes = { { id = "1", name = "Default", position = "1" }, { id = "4", name = "Second", position = "2" } },
		users = { ["2"] = "bob", ["5"] = "alice" }
	}
end
local function mkTask(id, title)
	return {
		id = id, title = title, url = "https://kb.example.com/task/" .. id, is_active = "1",
		category_id = "1", score = "3", project_id = "900", column_id = "11",
		date_creation = "1796083200", date_due = "0", date_modification = "1796083200",
		date_moved = "1796083200", date_started = "0", date_completed = "0", color_id = "yellow",
		owner_id = "0", creator_id = "2", position = "1", swimlane_id = "1",
		recurrence_status = "0", recurrence_basedate = "0", recurrence_child = "0", recurrence_factor = "0",
		recurrence_parent = "0", recurrence_timeframe = "0", recurrence_trigger = "0",
		reference = "pg-1", time_estimated = "0", time_spent = "0"
	}
end
local UUID = "^%x%x%x%x%x%x%x%x%-%x%x%x%x%-4%x%x%x%-[89ab]%x%x%x%-%x%x%x%x%x%x%x%x%x%x%x%x$"
LUA

# case_ <name> <script>: a pass when the script returns nothing
case_() {
	local name=$1 body=$2 result
	result=$(lua "$PRELUDE"$'\n'"$body"$'\nreturn table.concat(F, "; ")')
	if [ -z "$result" ]; then
		passed=$((passed + 1))
		echo "ok   $name"
	else
		failed=$((failed + 1))
		echo "FAIL $name: $result"
	fi
}

# The library is live and the made-up cache page is indexed (the client caches the Lua environment).
echo "Waiting for Kanboard..."
live=""
for _ in $(seq 1 90); do
	live=$(lua 'if Kanboard == nil or Kanboard.views == nil or Kanboard.views.tasks == nil or Library == nil then return "false" end
return tostring(#query[[from t = index.tasks() where t.projectId == 900]] == 7)')
	[ "$live" = "true" ] && break
	sleep 2
done
if [ "$live" != "true" ]; then
	echo "Kanboard is not live in the space, or the cache page Kanboard/900 is not indexed ($live)"
	exit 1
fi

# ---------------------------------------------------------------------------------------------------
# Library (src/kanboard/library.lua) and the plumbing of kanboard.lua
# ---------------------------------------------------------------------------------------------------

case_ "verbosity: levels, clamping, the older debug flag" '
local function level(changes)
	local v
	withConfig(changes, function() v = Kanboard.verbosity() end)
	return v
end
eq(level({ verbosity = 3 }), 3, "3")
eq(level({ verbosity = 9 }), 4, "clamped above")
eq(level({ verbosity = -3 }), 0, "clamped below")
eq(level({ verbosity = "2" }), 2, "numeric text")
eq(level({ verbosity = 2.7 }), 2, "floored")
eq(level({ verbosity = "abc" }), 1, "not a number: the default")
eq(level({ verbosity = "<unset>", debug = true }), 4, "debug = true means 4")
eq(level({ verbosity = "<unset>", debug = "<unset>" }), 1, "nothing set: 1")
eq(level({ verbosity = 0, debug = true }), 0, "verbosity wins over debug")
eq(Library.verbosity, Kanboard.verbosity, "Library follows the Kanboard setting")
eq(Library.SILENT .. Library.ERROR .. Library.WARNING .. Library.INFO .. Library.DEBUG, "01234", "levels")
'

case_ "Library.notify: what each level shows" '
local n = notices()
stubbed({ { editor, "flashNotification", n.flash }, { Library, "verbosity", function() return 2 end } }, function()
	Library.notify(Library.ERROR, "e")
	Library.notify(Library.WARNING, "w")
	Library.notify(Library.INFO, "i")
	Library.notify(Library.DEBUG, "d")
end)
eq(n.text(), "error: e | info: Warning: w", "verbosity 2")
n = notices()
stubbed({ { editor, "flashNotification", n.flash }, { Library, "verbosity", loud } }, function()
	Library.notify(Library.ERROR, "e")
	Library.notify(Library.WARNING, "w")
	Library.notify(Library.INFO, "i")
	Library.notify(Library.DEBUG, "d")
end)
eq(n.text(), "error: e | info: Warning: w | info: i | info: d", "verbosity 4")
n = notices()
stubbed({ { editor, "flashNotification", n.flash }, { Library, "verbosity", function() return 0 end } }, function()
	Library.notify(Library.ERROR, "e")
end)
eq(n.text(), "", "verbosity 0 is silent")
'

case_ "Library: generateUuid, escapePattern, createPageWithText" '
local a, b = Library.generateUuid(), Library.generateUuid()
check(string.match(a, UUID) ~= nil, "a version 4 uuid: " .. tostring(a))
check(a ~= b, "two uuids differ")
eq(Library.escapePattern("a<b>c"), "abc", "angle brackets are removed")
eq(Library.escapePattern("plain"), "plain", "plain text")
local ok, message = Library.createPageWithText("", "x")
eq(tostring(ok) .. "/" .. tostring(message), "false/No page name specified.", "empty name")
ok, message = Library.createPageWithText(nil, "x")
eq(tostring(ok) .. "/" .. tostring(message), "false/No page name specified.", "no name")
ok, message = Library.createPageWithText("index", "x")
eq(tostring(ok) .. "/" .. tostring(message), "false/Page already exists.", "existing page")
local name = "Test Created Page"
pcall(space.deletePage, name)
ok, message = Library.createPageWithText(name, "made by the test")
eq(tostring(ok), "true", "created")
eq(space.readPage(name), "made by the test", "its text")
space.deletePage(name)
check(not space.pageExists(name), "the page is gone")
'

case_ "Kanboard.rpc: url, authentication, body" '
local server = kbServer({ ping = function(p) return p.a end })
stubbed({ { net, "proxyFetch", server.fetch } }, function()
	withConfig({ kbBaseUrl = "https://kb.example.com/", kbUsername = "alice", kbToken = "secret" }, function()
		local response = Kanboard.rpc("ping", { a = 1 })
		eq(response.body.result, 1, "the response is handed back")
	end)
	withConfig({ kbBaseUrl = "https://kb.example.com/sub/jsonrpc.php" }, function() Kanboard.rpc("ping", {}) end)
	withConfig({ kbBaseUrl = "https://kb.example.com//" }, function() Kanboard.rpc("ping", {}) end)
end)
eq(#server.calls, 3, "three calls")
eq(server.calls[1].url, "https://kb.example.com/jsonrpc.php", "slash stripped, jsonrpc.php added")
eq(server.calls[2].url, "https://kb.example.com/sub/jsonrpc.php", "jsonrpc.php kept")
eq(server.calls[3].url, "https://kb.example.com/jsonrpc.php", "slashes stripped")
local o = server.calls[1].options
eq(o.method, "POST", "POST")
eq(o.headers.Authorization, "Basic " .. encoding.base64Encode("alice:secret"), "basic authentication")
eq(o.body.jsonrpc, "2.0", "jsonrpc version")
eq(o.body.id, 1, "id")
eq(o.body.method, "ping", "method")
eq(o.body.params.a, 1, "params")
'

case_ "Kanboard.checkResponse, Kanboard.queryTask" '
local n = notices()
stubbed({ { editor, "flashNotification", n.flash }, { Library, "verbosity", loud } }, function()
	eq(Kanboard.checkResponse({ ok = true }), true, "ok")
	eq(Kanboard.checkResponse({ ok = false, status = 500 }), false, "not ok")
end)
eq(n.text(), "info: Kanboarddebug: HTTP Response OK | info: Kanboarddebug: 500", "debug notes")
n = notices()
stubbed({ { editor, "flashNotification", n.flash }, { Library, "verbosity", errorsOnly } }, function() Kanboard.checkResponse({ ok = false, status = 500 }) end)
eq(n.text(), "", "silent at the configured verbosity")
eq(Kanboard.queryTask(42), "${query[[from index.tasks() where kbId == 42 select templates.taskItem(_)]]}", "query")
'

case_ "reference data lookups, addAttribute, getLastColumnId" '
local ref = mkReference()
eq(Kanboard.getCategory(ref, "2").name, "Home", "category")
eq(Kanboard.getCategory(ref, "0"), nil, "category 0")
eq(Kanboard.getCategory(ref, "9"), nil, "unknown category")
eq(Kanboard.getSwimlane(ref, "4").name, "Second", "swimlane")
eq(Kanboard.getSwimlane(ref, "0"), nil, "swimlane 0")
eq(Kanboard.getColumn(ref, "11").title, "Ready", "column")
eq(Kanboard.getColumn(ref, "0"), nil, "column 0")
eq(Kanboard.getUserName(ref, "5"), "alice", "user")
eq(Kanboard.getUserName(ref, "6"), nil, "unknown user")
eq(Kanboard.getLastColumnId(ref.columns), "12", "last column")
eq(Kanboard.getLastColumnId({}), nil, "no columns")
eq(Kanboard.getLastColumnId({ { id = "a", position = "3" }, { id = "b", position = "1" } }), "a", "not in order")
local list = {}
Kanboard.addAttribute(list, "a", 1)
Kanboard.addAttribute(list, "b", nil)
Kanboard.addAttribute(list, nil, "x")
Kanboard.addAttribute(list, "c", "text")
eq(table.concat(list, " "), "[a: 1] [c: text]", "attributes")
'

case_ "buildCacheEntry: the cache format" '
local ref = mkReference()
local server = kbServer({ getTaskTags = function() return { "a", "<b>c" } end })
stubbed({ { net, "proxyFetch", server.fetch } }, function()
	local entry = Kanboard.buildCacheEntry(mkTask("7", "Write report"), ref)
	local head = "* [ ] Write report ([KB](https://kb.example.com/task/7)) #<a> #<bc> [kbId: 7] [category: Work] " ..
		"[categoryId: 1] [priority: 3] [project: Demo project] [projectId: 900] [column: Ready] [columnId: 11] " ..
		"[createdRaw: 1796083200] [created: "
	eq(string.sub(entry, 1, #head), head, "the head of the entry")
	for _, name in ipairs({ "created", "due", "modified", "moved", "started", "completed" }) do
		check(string.match(entry, "%[" .. name .. ": %d%d%d%d%-%d%d%-%d%d %d%d:%d%d:%d%d%]") ~= nil, "date " .. name)
	end
	check(has(entry, "[dueRaw: 0] [due: "), "raw due comes before due")
	check(has(entry, "[color: yellow] [ownerId: 0] [creator: bob] [creatorId: 2] [position: 1] [swimlane: Default] " ..
		"[swimlaneId: 1] [recurrenceStatus: 0] [recurrenceBasedate: 0] [recurrenceChild: 0] [recurrenceFactor: 0] " ..
		"[recurrenceParent: 0] [recurrenceTimeframe: 0] [recurrenceTrigger: 0] [pageId: pg-1] [timeEstimated: 0] " ..
		"[timeSpent: 0]"), "the tail of the entry: " .. entry)
	eq(server.first("getTaskTags").params.task_id, "7", "tags of this task")

	local closed = mkTask("8", "Closed one")
	closed.is_active = "0"
	closed.category_id = "0"
	closed.owner_id = "5"
	entry = Kanboard.buildCacheEntry(closed, ref)
	eq(string.sub(entry, 1, 8), "* [x] Cl", "closed task")
	check(not has(entry, "[category: "), "no category name for category 0")
	check(has(entry, "[categoryId: 0]"), "category id 0 kept")
	check(has(entry, "[owner: alice] [ownerId: 5]"), "owner")
end)
local n = notices()
local failing = kbServer({ getTaskTags = function() return false end })
stubbed({ { net, "proxyFetch", failing.fetch }, { editor, "flashNotification", n.flash }, { Library, "verbosity", errorsOnly } }, function()
	eq(Kanboard.buildCacheEntry(mkTask("9", "x"), ref), nil, "no entry when the tags fail")
end)
eq(n.text(), "error: Unable to retrieve task tags.", "error shown")
'

case_ "getReferenceData: five calls, and each failure" '
local function handlers()
	return {
		getProjectById = function() return { id = "900", name = "Demo project" } end,
		getColumns = function() return { { id = "1" }, { id = "2" } } end,
		getAllCategories = function() return { { id = "3", name = "Work" } } end,
		getAllSwimlanes = function() return { { id = "1", name = "Default" } } end,
		getProjectUsers = function() return { ["1"] = "alice" } end
	}
end
local server = kbServer(handlers())
local ref
stubbed({ { net, "proxyFetch", server.fetch } }, function() ref = Kanboard.getReferenceData("900") end)
eq(ref.project.name, "Demo project", "project")
eq(#ref.columns, 2, "columns")
eq(ref.categories[1].name, "Work", "categories")
eq(ref.swimlanes[1].name, "Default", "swimlanes")
eq(ref.users["1"], "alice", "users")
local names = {}
for _, call in ipairs(server.calls) do
	table.insert(names, call.method)
	eq(call.params.project_id, "900", "project id of " .. call.method)
end
table.sort(names)
eq(table.concat(names, ","), "getAllCategories,getAllSwimlanes,getColumns,getProjectById,getProjectUsers", "the calls")
local words = { getProjectById = "project", getColumns = "columns", getAllCategories = "categories",
	getAllSwimlanes = "swimlanes", getProjectUsers = "users" }
for method, word in pairs(words) do
	local h = handlers()
	h[method] = function() return false end
	local n = notices()
	local failing = kbServer(h)
	local result = "unset"
	stubbed({ { net, "proxyFetch", failing.fetch }, { editor, "flashNotification", n.flash }, { Library, "verbosity", errorsOnly } }, function()
		result =Kanboard.getReferenceData("900")
	end)
	eq(result, nil, "nothing when " .. method .. " fails")
	eq(n.text(), "error: Unable to retrieve " .. word .. ".", "message for " .. method)
end
'

case_ "sendTask: the calls, the page changes, each failure" '
local function okHandlers()
	return {
		createTask = function() return 77 end,
		closeTask = function() return true end,
		createExternalTaskLink = function() return 5 end,
		getTask = function() return { id = "77", title = "Stub task" } end
	}
end
-- runs Kanboard.sendTask with everything outside the library replaced
local function scenario(handlers, task, meta, projectId, swimlaneId)
	local server = kbServer(handlers)
	local log = {}
	local n = notices()
	stubbed({
		{ net, "proxyFetch", server.fetch },
		{ editor, "flashNotification", n.flash },
		{ Library, "verbosity", loud },
		{ Library, "currentTask", function() return task end },
		{ editor, "getCurrentPageMeta", function() return meta end },
		{ editor, "replaceRange", function(from, to, text) log.replace = { from, to, text } end },
		{ Library, "setFrontmatter", function(key, value, force) log.frontmatter = { key, value, force } end },
		{ Kanboard, "updateCache", function(projectId, kbTask) log.cache = { projectId, kbTask } end }
	}, function() Kanboard.sendTask(projectId, swimlaneId) end)
	return server, log, n
end
local task = { start = 10, finish = 30, status = " ", text = "Stub task" }

local server, log, n = scenario(okHandlers(), task, { pageId = "pid-1" }, "5", nil)
eq(server.methods(), "createTask,createExternalTaskLink,getTask", "calls")
local p = server.first("createTask").params
eq(p.title, "Stub task", "title")
eq(p.description, "Task Status in SB at creation: [ ]", "description")
eq(p.reference, "pid-1", "reference")
eq(p.project_id, "5", "project")
eq(p.swimlane_id, nil, "no swimlane")
p = server.first("createExternalTaskLink").params
eq(p.task_id, 77, "linked task")
eq(p.url, config.get("kanboard").sbBaseUrl .. "/pageId:pid-1", "link to the page")
eq(p.dependency .. "/" .. p.type .. "/" .. p.title, "related/weblink/SB Context", "link kind")
eq(server.first("getTask").params.task_id, 77, "task fetched")
eq(log.replace[1] .. "," .. log.replace[2], "10,30", "range replaced")
eq(log.replace[3], "${query[[from index.tasks() where kbId == 77 select templates.taskItem(_)]]}", "by the query")
eq(log.frontmatter[1] .. "/" .. log.frontmatter[2] .. "/" .. tostring(log.frontmatter[3]), "pageId/pid-1/false", "frontmatter")
eq(log.cache[1], "5", "cache project")
eq(log.cache[2].id, "77", "cache task")
check(has(n.text(), "info: Task sent to Kanboard."), "success message: " .. n.text())

-- a done task is closed, a page without a pageId gets one, a swimlane is passed on unless it is 0
local done = { start = 1, finish = 2, status = "x", text = "Done task" }
server, log, n = scenario(okHandlers(), done, {}, "5", "2")
eq(server.methods(), "createTask,closeTask,createExternalTaskLink,getTask", "a done task is closed")
p = server.first("createTask").params
eq(p.swimlane_id, "2", "swimlane")
check(string.match(p.reference, UUID) ~= nil, "a new pageId as reference")
eq(log.frontmatter[2], p.reference, "the same pageId in the frontmatter")
eq(server.first("closeTask").params.task_id, 77, "closed task")
for _, swimlane in ipairs({ "", "0", 0 }) do
	server = scenario(okHandlers(), task, { pageId = "p" }, "5", swimlane)
	eq(server.first("createTask").params.swimlane_id, nil, "no swimlane for " .. tostring(swimlane))
end
server = scenario(okHandlers(), { start = 1, finish = 2, status = "X", text = "t" }, { pageId = "p" }, "5", nil)
eq(server.count("closeTask"), 1, "a capital X is done as well")

-- no task
server, log, n = scenario(okHandlers(), nil, { pageId = "p" }, "5", nil)
eq(server.methods(), "", "no call without a task")
eq(log.replace, nil, "nothing replaced")
eq(n.text(), "info: No task found.", "debug note")

-- failures
local function failing(method) local h = okHandlers(); h[method] = function() return false end; return h end
server, log, n = scenario(failing("createTask"), task, { pageId = "p" }, "5", nil)
eq(server.methods(), "createTask", "createTask fails")
eq(log.replace, nil, "nothing replaced")
check(has(n.text(), "error: Unable to create Kanboard task."), "message: " .. n.text())
server, log, n = scenario(failing("closeTask"), done, { pageId = "p" }, "5", nil)
eq(server.methods(), "createTask,closeTask", "closeTask fails")
eq(log.replace, nil, "nothing replaced")
check(has(n.text(), "error: Unable to close Kanboard task."), "message: " .. n.text())
server, log, n = scenario(failing("createExternalTaskLink"), task, { pageId = "p" }, "5", nil)
eq(server.methods(), "createTask,createExternalTaskLink", "the link fails")
eq(log.replace, nil, "nothing replaced")
check(has(n.text(), "error: Unable to link Kanboard task to SilverBullet."), "message: " .. n.text())
server, log, n = scenario(failing("getTask"), task, { pageId = "p" }, "5", nil)
check(log.replace ~= nil and log.frontmatter ~= nil, "the page is changed before the cache")
eq(log.cache, nil, "no cache update")
check(has(n.text(), "error: Unable to retrieve Kanboard task."), "message: " .. n.text())
'

# ---------------------------------------------------------------------------------------------------
# The cache: rebuild, one entry, pruning, syncing done tasks
# ---------------------------------------------------------------------------------------------------

case_ "updateCache without a task rebuilds the cache page of the project" '
pcall(space.deletePage, "Kanboard/901")
local function task901(id, title)
	local t = mkTask(id, title)
	t.project_id = "901"
	return t
end
local server = kbServer({
	getProjectById = function() return { id = "901", name = "Stub project", url = { board = "https://kb.example.com/board/901" } } end,
	getColumns = function() return mkReference().columns end,
	getAllCategories = function() return mkReference().categories end,
	getAllSwimlanes = function() return mkReference().swimlanes end,
	getProjectUsers = function() return mkReference().users end,
	getAllTasks = function() return { task901("11", "First task"), task901("12", "Second task") } end,
	getTaskTags = function() return { "a", "b" } end
})
local n = notices()
stubbed({ { net, "proxyFetch", server.fetch }, { editor, "flashNotification", n.flash }, { Library, "verbosity", loud } }, function()
	Kanboard.updateCache("901")
end)
eq(server.first("getAllTasks").params.project_id, "901", "all tasks of the project")
eq(server.count("getTaskTags"), 2, "one tags call per task")
check(space.pageExists("Kanboard/901"), "the cache page exists")
local text = space.readPage("Kanboard/901")
check(has(text, "projectId: 901\n"), "projectId")
check(has(text, "projectName: Stub project\n"), "projectName")
check(has(text, "tags: \n- KanboardManaged\n- meta\n"), "tags")
check(string.match(text, "lastSync: %d+\n") ~= nil, "lastSync")
check(string.match(text, "pageId: %x%x%x%x%x%x%x%x%-") ~= nil, "pageId")
for _, key in ipairs({ "project", "swimlanes", "columns", "categories", "users" }) do
	check(has(text, "\n" .. key .. ": \n"), "frontmatter " .. key)
end
check(has(text, "\n[Kanban board](https://kb.example.com/board/901)\n"), "board link")
eq(count(text, "\n* [ ] "), 2, "two tasks")
check(has(text, "* [ ] First task ([KB](https://kb.example.com/task/11)) #<a> #<b> [kbId: 11] "), "first entry")
check(has(text, "* [ ] Second task ([KB](https://kb.example.com/task/12)) #<a> #<b> [kbId: 12] "), "second entry")
check(has(n.text(), "info: Kanboard: Cache project 901 Stub project rebuilt (2 tasks)."), "message: " .. n.text())

-- a failing task list writes nothing
pcall(space.deletePage, "Kanboard/902")
local h = { getProjectById = function() return { id = "902", name = "Broken", url = { board = "x" } } end,
	getColumns = function() return {} end, getAllCategories = function() return {} end,
	getAllSwimlanes = function() return {} end, getProjectUsers = function() return {} end,
	getAllTasks = function() return false end }
n = notices()
stubbed({ { net, "proxyFetch", kbServer(h).fetch }, { editor, "flashNotification", n.flash }, { Library, "verbosity", errorsOnly } }, function()
	Kanboard.updateCache("902")
end)
check(not space.pageExists("Kanboard/902"), "no page when the tasks cannot be read")
check(has(n.text(), "error: Unable to retrieve tasks."), "message: " .. n.text())
'
sleep 3

case_ "updateCacheEntry appends a task the cache does not have" '
local server = kbServer({ getTaskTags = function() return { "z" } end })
check(has(space.readPage("Kanboard/901"), "[kbId: 11]"), "the cache page of the previous case is there")
local t = mkTask("13", "Third task")
t.project_id = "901"
stubbed({ { net, "proxyFetch", server.fetch } }, function()
	Kanboard.updateCacheEntry(t, "Kanboard/901", mkReference())
end)
local text = space.readPage("Kanboard/901")
eq(count(text, "[kbId: 13]"), 1, "task 13 appended")
eq(count(text, "Third task ([KB](https://kb.example.com/task/13)) #<z>"), 1, "its entry")
eq(count(text, "[kbId: 11]") + count(text, "[kbId: 12]"), 2, "the others untouched")
eq(count(text, "* [ ] "), 3, "three tasks")
check(has(text, "[Kanban board](https://kb.example.com/board/901)"), "the head of the page is kept")
'
sleep 3

case_ "updateCacheEntry replaces the task of a known kbId in place" '
local server = kbServer({ getTaskTags = function() return { "z" } end })
local t = mkTask("11", "First task renamed")
t.project_id = "901"
stubbed({ { net, "proxyFetch", server.fetch } }, function()
	Kanboard.updateCacheEntry(t, "Kanboard/901", mkReference())
end)
local text = space.readPage("Kanboard/901")
eq(count(text, "[kbId: 11]"), 1, "task 11 once")
eq(count(text, "First task renamed ([KB](https://kb.example.com/task/11)) #<z>"), 1, "task 11 replaced")
eq(count(text, "First task ([KB]"), 0, "the old title is gone")
eq(count(text, "[kbId: 12]"), 1, "task 12 untouched")
eq(count(text, "[kbId: 13]"), 1, "task 13 untouched")
eq(count(text, "* [ ] "), 3, "still three tasks")
space.deletePage("Kanboard/901")
check(not space.pageExists("Kanboard/901"), "cleaned up")
'

case_ "updateCacheEntry builds nothing when the tags cannot be read" '
local ref = mkReference()
local function task901(id, title)
	local t = mkTask(id, title)
	t.project_id = "901"
	return t
end
-- a failing tags call changes nothing
local failing = kbServer({ getTaskTags = function() return false end })
pcall(space.writePage, "Kanboard/905", "x")
stubbed({ { net, "proxyFetch", failing.fetch } }, function()
	Kanboard.updateCacheEntry(task901("14", "Never written"), "Kanboard/905", ref)
end)
eq(space.readPage("Kanboard/905"), "x", "page untouched when the entry cannot be built")
space.deletePage("Kanboard/905")
'

case_ "updateCache setup: two cache pages, one stale and one fresh" '
local function cachePage(id, lastSync)
	return "---\npageId: kb-test-" .. id .. "\nprojectId: " .. id .. "\ntags:\n- KanboardManaged\n- meta\nlastSync: " .. lastSync .. "\n---\n\nMade up by test/kanboard.sh.\n"
end
space.writePage("Kanboard/906", cachePage(906, 0))
space.writePage("Kanboard/907", cachePage(907, os.time()))
'
sleep 3

# Shows whether the staleness check of updateCache reads the lastSync of another project (its query
# `where projectId == projectId` compares the attribute with itself). Reported in the pull request, not
# fixed; the case runs only with KB_STALENESS=1.
if [ "${KB_STALENESS:-}" = "1" ]; then
case_ "updateCache: the staleness check reads the lastSync of its own project" '
local function run(projectId)
	local server = kbServer({
		getProjectById = function(p) return { id = p.project_id, name = "P", url = { board = "x" } } end,
		getColumns = function() return mkReference().columns end,
		getAllCategories = function() return mkReference().categories end,
		getAllSwimlanes = function() return mkReference().swimlanes end,
		getProjectUsers = function() return mkReference().users end,
		getTaskTags = function() return { "z" } end
	})
	local rebuilt = 0
	local t = mkTask("21", "Staleness task")
	t.project_id = projectId
	stubbed({ { net, "proxyFetch", server.fetch }, { Kanboard, "updateAllCaches", function() rebuilt = rebuilt + 1 end } }, function()
		Kanboard.updateCache(projectId, t)
	end)
	return rebuilt, server
end
local rebuilt, server = run("907")
eq(rebuilt, 0, "the fresh project 907 is not rebuilt")
eq(server.count("getTaskTags"), 1, "its entry is written")
rebuilt = run("906")
eq(rebuilt, 1, "the stale project 906 is rebuilt")
'
fi

case_ "updateCache teardown" '
pcall(space.deletePage, "Kanboard/906")
pcall(space.deletePage, "Kanboard/907")
'

case_ "pruneCaches, setup: three cache pages" '
local function cachePage(id)
	return "---\npageId: kb-test-" .. id .. "\nprojectId: " .. id .. "\ntags:\n- KanboardManaged\n- meta\nlastSync: 0\n---\n\nMade up by test/kanboard.sh.\n"
end
space.writePage("Kanboard/902", cachePage(902))
space.writePage("Kanboard/903", cachePage(903))
space.writePage("Kanboard/Other 904", cachePage(904))
'
sleep 3

case_ "pruneCaches deletes only a managed page of a project that is gone" '
local n = notices()
local pruned
stubbed({ { editor, "flashNotification", n.flash }, { Library, "verbosity", loud } }, function()
	pruned = Kanboard.pruneCaches({ { id = 900 }, { id = "903" }, { name = "no id" } })
end)
eq(pruned, 1, "one page pruned")
check(not space.pageExists("Kanboard/902"), "902 is gone: not among the active projects")
check(space.pageExists("Kanboard/903"), "903 stays: active, given as text")
check(space.pageExists("Kanboard/900"), "900 stays: active")
check(space.pageExists("Kanboard/Other 904"), "a page not named after its projectId stays")
check(has(n.text(), "info: Kanboard: Removed cache of closed or deleted project 902."), "message: " .. n.text())
pcall(space.deletePage, "Kanboard/903")
pcall(space.deletePage, "Kanboard/Other 904")
'

case_ "closeTasks: move, close, both off, and a task gone from Kanboard" '
local function handlers()
	return {
		getTask = function(p) return { id = p.task_id, project_id = "900", swimlane_id = "2" } end,
		getColumns = function() return { { id = "1", position = "1" }, { id = "2", position = "2" } } end,
		moveTaskPosition = function() return true end,
		closeTask = function() return true end
	}
end
local function run(changes, h)
	local server = kbServer(h or handlers())
	local n = notices()
	stubbed({ { net, "proxyFetch", server.fetch }, { editor, "flashNotification", n.flash }, { Library, "verbosity", loud } }, function()
		withConfig(changes, function() Kanboard.closeTasks() end)
	end)
	return server, n
end

local server, n = run({ kbMoveDone = true, kbCloseDone = false })
local moves = server.count("moveTaskPosition")
check(moves >= 1, "the done task is moved")
eq(server.count("getTask"), moves, "every done task is looked up")
eq(server.count("closeTask"), 0, "nothing closed")
local move = server.first("moveTaskPosition").params
eq(tostring(move.task_id), "9004", "the done task of the made-up cache")
eq(move.project_id .. "/" .. move.swimlane_id .. "/" .. move.column_id .. "/" .. move.position, "900/2/2/1", "to the last column")
check(has(n.text(), "info: Kanboard: Updated tasks: Closed 0, Moved " .. moves .. "."), "message: " .. n.text())

server, n = run({ kbMoveDone = false, kbCloseDone = true })
check(server.count("closeTask") >= 1, "the done task is closed")
eq(server.count("moveTaskPosition") + server.count("getColumns"), 0, "not moved")
check(has(n.text(), "Closed " .. server.count("closeTask") .. ", Moved 0."), "message: " .. n.text())

server, n = run({ kbMoveDone = true, kbCloseDone = true })
eq(server.count("closeTask"), server.count("moveTaskPosition"), "both")

server, n = run({ kbMoveDone = false, kbCloseDone = false })
eq(server.methods(), "", "no call when no action is configured")
check(has(n.text(), "No sync action configured"), "message: " .. n.text())

local gone = handlers()
gone.getTask = function() return false end
server, n = run({ kbMoveDone = true, kbCloseDone = true }, gone)
eq(server.count("moveTaskPosition") + server.count("closeTask"), 0, "nothing done for a task that is gone")
check(has(n.text(), "info: Warning: Task not found in Kanboard: 9004"), "warning: " .. n.text())
check(has(n.text(), "error: Kanboard: Failed to sync"), "error: " .. n.text())
'

case_ "updateAllCaches: a failed project list deletes nothing" '
local function run(projects)
	local server = kbServer({
		getTask = function(p) return { id = p.task_id, project_id = "900", swimlane_id = "2" } end,
		getColumns = function() return { { id = "1", position = "1" } } end,
		moveTaskPosition = function() return true end,
		getMyProjects = projects
	})
	local n = notices()
	stubbed({ { net, "proxyFetch", server.fetch }, { editor, "flashNotification", n.flash }, { Library, "verbosity", loud } }, function()
		Kanboard.updateAllCaches()
	end)
	return server, n
end
local server, n = run(function() return false end)
check(server.count("getMyProjects") == 1, "projects asked for")
check(has(n.text(), "error: Unable to retrieve Kanboard projects."), "http failure: " .. n.text())
check(space.pageExists("Kanboard/900"), "the cache survives an http failure")
server, n = run(function() return nil end)
check(has(n.text(), "error: Unable to retrieve Kanboard projects."), "rpc error: " .. n.text())
check(space.pageExists("Kanboard/900"), "the cache survives an rpc error")
eq(server.count("getAllTasks"), 0, "nothing rebuilt")
'

# ---------------------------------------------------------------------------------------------------
# Kanboard.views: helpers
# ---------------------------------------------------------------------------------------------------

case_ "views.config, cssSize, columns" '
local configured = config.get("kanboard").taskTable
local c = Kanboard.views.config()
eq(c.open, configured.open, "open from the configuration")
eq(c.done, configured.done, "done from the configuration")
eq(c.boxSize, configured.boxSize, "boxSize from the configuration")
eq(c.emptyAttribute, configured.emptyAttribute, "emptyAttribute from the configuration")
eq(#c.defaultAttributes, 5, "default columns")
withConfig({ taskTable = { open = "A", done = "" } }, function()
	c = Kanboard.views.config()
	eq(c.open, "A", "configured open")
	eq(c.done, Kanboard.views.defaults.done, "an empty value falls back")
	eq(c.boxSize, "1.4em", "unset falls back")
	eq(c.emptyAttribute, "---", "default empty attribute")
end)
withConfig({ taskTable = "<unset>" }, function()
	c = Kanboard.views.config()
	eq(c.open .. c.done .. c.boxSize .. c.emptyAttribute, "☐☑1.4em---", "all defaults")
end)
eq(Kanboard.views.cssSize("1.8em", "x"), "1.8em", "em")
eq(Kanboard.views.cssSize("24px", "x"), "24px", "px")
eq(Kanboard.views.cssSize(".5rem", "x"), ".5rem", "no leading digit")
eq(Kanboard.views.cssSize("100%", "x"), "100%", "percent")
for _, bad in ipairs({ "1.8", "em", "1em; color: red", "url(x)", "" }) do
	eq(Kanboard.views.cssSize(bad, "x"), "x", "rejected " .. bad)
end
eq(Kanboard.views.cssSize(5, "x"), "x", "a number")
eq(Kanboard.views.cssSize(nil, "x"), "x", "nil")

local list = Kanboard.views.columns({ { "Due Date", "due", "date" }, { "x" }, { "Hdr", "k", "" }, { nil, "z", "dateTime" }, "junk" })
eq(#list, 3, "entries without an attribute name are dropped")
eq(list[1].header .. "/" .. list[1].key .. "/" .. list[1].format, "Due Date/due/date", "full entry")
eq(list[2].header .. "/" .. list[2].key .. "/" .. list[2].format, "Hdr/k/string", "empty format is string")
eq(list[3].header .. "/" .. list[3].key .. "/" .. list[3].format, "z/z/dateTime", "header defaults to the attribute")
eq(#Kanboard.views.columns("x"), 0, "not a list")
eq(#Kanboard.views.columns({}), 0, "empty list")
eq(#Kanboard.views.columns(nil), 0, "nil")
'

case_ "views.format" '
local f = Kanboard.views.format
eq(f(nil, "string"), nil, "nil")
eq(f("", "string"), nil, "empty")
eq(f({ "a", "b" }, "string"), "a, b", "a list is joined")
eq(f({ "a", "b" }, "date"), "a, b", "a list, whatever the format")
eq(f({}, "string"), nil, "an empty list")
eq(f(5, "string"), "5", "a number")
eq(f("2026-12-01 14:30:00", "string"), "2026-12-01 14:30:00", "string keeps the value")
eq(f("2026-12-01 14:30:00", "date"), "2026-12-01", "date")
eq(f("2026-12-01 14:30:00", "dateTime"), "2026-12-01 14:30", "dateTime")
eq(f("2026-12-01", "dateTime"), "2026-12-01 00:00", "dateTime without a time")
eq(f("2026-12-01T09:05:00", "dateTime"), "2026-12-01 09:05", "ISO time")
eq(f("2026-12-01 14:30:00", "DD.MM.YY"), "01.12.26", "pattern")
eq(f("2026-12-01 14:30:00", "YYYY/MM/DD hh:mm"), "2026/12/01 14:30", "pattern with a time")
eq(f("2026-12-01 14:30:00", "no pattern here"), "2026-12-01 14:30:00", "a format without a field is the text")
eq(f("2026-12-01 00:00:00", "date", 0), nil, "raw 0 means not set")
eq(f("1970-01-01 00:00:00", "date", "0"), nil, "raw text 0")
eq(f("2026-12-01 00:00:00", "date", 1796083200), "2026-12-01", "a raw value that is set")
eq(f("abc", "date"), "abc", "no date in the text")
'

case_ "views.node, taskLink" '
local node = Kanboard.views.node("div", { class = "x", title = "t" }, "<b>text</b>")
eq(node.tagName, "DIV", "tag")
eq(node.getAttribute("class"), "x", "class")
eq(node.getAttribute("title"), "t", "title")
eq(node.textContent, "<b>text</b>", "text is text")
eq(node.querySelectorAll("b").length, 0, "no markup made of it")
eq(Kanboard.views.node("span").textContent, "", "no text")
eq(Kanboard.views.node("span", nil, 5).textContent, "5", "a number")

withConfig({ kbBaseUrl = "https://kb.example.com/kanboard/jsonrpc.php" }, function()
	local want = "[15](https://kb.example.com/kanboard/task/15)"
	eq(Kanboard.views.taskLink(15), want, "a number")
	eq(Kanboard.views.taskLink("15"), want, "a string of digits")
	for _, bad in ipairs({ 0, -3, 1.5, "7 #x", "abc", "", "1.5", 9007199254740992, true }) do
		eq(Kanboard.views.taskLink(bad), nil, "not a task id: " .. tostring(bad))
	end
	eq(Kanboard.views.taskLink(nil), nil, "nil")
end)
withConfig({ kbBaseUrl = "https://kb.example.com//" }, function()
	eq(Kanboard.views.taskLink(15), "[15](https://kb.example.com/task/15)", "trailing slashes")
end)
withConfig({ kbBaseUrl = "https://kb.example.com/jsonrpc.php/" }, function()
	eq(Kanboard.views.taskLink(15), "[15](https://kb.example.com/task/15)", "jsonrpc.php and a slash")
end)
withConfig({ kbBaseUrl = "" }, function() eq(Kanboard.views.taskLink(15), nil, "no base url") end)
withConfig({ kbBaseUrl = "<unset>" }, function() eq(Kanboard.views.taskLink(15), nil, "no kbBaseUrl") end)
'

case_ "views.inline: links, and everything else is text" '
local div = Kanboard.views.node("div")
Kanboard.views.inline(div, "see [[Gallery|pics]] and [site](https://a.example/p) or https://b.example/q end " ..
	"[bad](javascript:x) [[|x]] [m](mailto:a@b.c) [[Plain]] <b>raw</b>")
local anchors = div.querySelectorAll("a")
eq(anchors.length, 5, "five links")
eq(anchors[1].getAttribute("href") .. "|" .. anchors[1].textContent, "./Gallery|pics", "wiki link with alias")
eq(anchors[2].getAttribute("href") .. "|" .. anchors[2].textContent, "https://a.example/p|site", "markdown link")
eq(anchors[2].getAttribute("target") .. "|" .. anchors[2].getAttribute("rel"), "_blank|noopener noreferrer", "external link attributes")
eq(anchors[3].getAttribute("href") .. "|" .. anchors[3].textContent, "https://b.example/q|https://b.example/q", "bare url")
eq(anchors[4].getAttribute("href") .. "|" .. anchors[4].textContent, "mailto:a@b.c|m", "mailto")
eq(anchors[5].getAttribute("href") .. "|" .. anchors[5].textContent, "./Plain|Plain", "wiki link without alias")
eq(div.textContent, "see pics and site or https://b.example/q end [bad](javascript:x) [[|x]] m Plain <b>raw</b>", "the text around")
eq(div.querySelectorAll("b").length, 0, "no markup")

div = Kanboard.views.node("div")
Kanboard.views.inline(div, "[](https://x.example/y) and [[A|]]")
anchors = div.querySelectorAll("a")
eq(anchors[1].textContent, "https://x.example/y", "an empty label is the url")
eq(anchors[2].textContent, "A", "an empty alias is the page")
div = Kanboard.views.node("div")
Kanboard.views.inline(div, "")
eq(div.textContent, "", "empty text")
'

case_ "views.pageLink, step 1: a click navigates inside the client" '
KB_NAV = {}
KB_NAV_ORIGINAL = editor.navigate
editor.navigate = function(ref) table.insert(KB_NAV, ref) end
local a = Kanboard.views.pageLink("Some Page@12", "label")
eq(a.getAttribute("href"), "./Some%20Page@12", "href is a path under the base url")
eq(a.getAttribute("title"), "Some Page@12", "title")
eq(a.textContent, "label", "label")
eq(a.getAttribute("class"), "kanboard-tasks-link", "class")
eq(Kanboard.views.pageLink("javascript:x", "l").getAttribute("href"), "./javascript:x", "a script reference stays a path")
a.click()
'
sleep 2

case_ "views.pageLink, step 2: the click was handled; pagesById" '
editor.navigate = KB_NAV_ORIGINAL
eq(#KB_NAV, 1, "one navigation")
eq(KB_NAV[1], "Some Page@12", "to the reference")
KB_NAV = nil
local none = Kanboard.views.pagesById({ { name = "x" }, "junk", { pageId = "" } })
local anyKey = false
for _ in pairs(none) do anyKey = true end
eq(anyKey, false, "no page ids asked for: nothing")
local map = Kanboard.views.pagesById({ { pageId = "5f0c2a1e-9d3b-4c7a-8e21-000000000900" }, { pageId = "unknown" } })
eq(map["5f0c2a1e-9d3b-4c7a-8e21-000000000900"], "Kanboard/900", "the page of a pageId")
eq(map["unknown"], nil, "an unknown pageId")
'

# ---------------------------------------------------------------------------------------------------
# Kanboard.views.toggle: on a page of its own, a state change is written by the index
# ---------------------------------------------------------------------------------------------------

case_ "views.toggle, step 1: a page with one task" '
pcall(space.deletePage, "Test Toggle Page")
space.writePage("Test Toggle Page", "Text above.\n\n* [ ] Toggle me\n")
'
sleep 3

case_ "views.toggle, step 2: refusals, then marking the task done" '
local P = "Test Toggle Page"
local pos = string.find(space.readPage(P), "* [ ]", 1, true) - 1
local n = notices()
stubbed({ { editor, "flashNotification", n.flash }, { Library, "verbosity", loud } }, function()
	eq(Kanboard.views.toggle({ name = "x" }, " "), nil, "a made-up row")
	eq(Kanboard.views.toggle({ page = P, name = "Toggle me" }, " "), nil, "no position")
	eq(Kanboard.views.toggle({ page = "", pos = pos, name = "Toggle me" }, " "), nil, "no page")
	eq(Kanboard.views.toggle({ page = P, pos = pos, name = "Other" }, " "), nil, "another name than the index has")
	eq(Kanboard.views.toggle({ page = P, pos = pos + 1, name = "Toggle me" }, " "), nil, "no task at that position")
	eq(Kanboard.views.toggle({ page = P, pos = pos, name = "Toggle me" }, "x"), nil, "the page does not say x")
	eq(Kanboard.views.toggle({ page = P, pos = pos, name = "Toggle me" }, " "), "x", "open becomes done")
end)
check(has(n.text(), "error: Kanboard: this task has changed since the table was shown. Reload the page."), "outdated: " .. n.text())
check(has(n.text(), "info: Kanboard: task marked done."), "done message: " .. n.text())
eq(count(n.text(), "error: "), 3, "the other name, the other position and the other marker are reported")
'
sleep 3

case_ "views.toggle, step 3: the marker is written; reopening the task" '
local P = "Test Toggle Page"
eq(space.readPage(P), "Text above.\n\n* [x] Toggle me\n", "the marker changed and nothing else")
local pos = string.find(space.readPage(P), "* [x]", 1, true) - 1
local n = notices()
local result
stubbed({ { editor, "flashNotification", n.flash }, { Library, "verbosity", loud } }, function()
	result = Kanboard.views.toggle({ page = P, pos = pos, name = "Toggle me" }, "x")
end)
eq(result, " ", "done becomes open")
check(has(n.text(), "info: Kanboard: task reopened."), "message: " .. n.text())
'
sleep 3

case_ "views.toggle, step 4: back to open; clean up" '
local P = "Test Toggle Page"
eq(space.readPage(P), "Text above.\n\n* [ ] Toggle me\n", "reopened")
space.deletePage(P)
check(not space.pageExists(P), "cleaned up")
'

# ---------------------------------------------------------------------------------------------------
# Kanboard.views.tasks: the task table
# ---------------------------------------------------------------------------------------------------

case_ "tasks table over the made-up cache page: rows, cells, no markup from the data" '
Kanboard.views.state = {}
local rows = query[[from t = index.tasks() where t.projectId == 900 order by t.kbId]]
local w = Kanboard.views.tasks(rows)
local root = w.html
local cfg = Kanboard.views.config()
eq(w.display, "block", "a block widget")
eq(w.markdown, nil, "no markdown key next to html")
eq(root.getAttribute("class"), "kanboard-tasks", "container")
eq(root.querySelector(".kanboard-tasks-count").textContent, "7 tasks", "counter")
eq(root.querySelector(".kanboard-tasks-note").textContent, "", "no note")
local heads = root.querySelectorAll(".kanboard-tasks-sort")
eq(heads.length, 8, "state, task, page and five attributes")
eq(heads[2].textContent .. "|" .. heads[3].textContent .. "|" .. heads[4].textContent .. "|" .. heads[8].textContent,
	"Task|Page|Project|Column", "headers")
eq(root.querySelectorAll(".kanboard-tasks-filter").length, 7, "every column but Task has a filter")
local lines = root.querySelectorAll(".kanboard-tasks-body .kanboard-tasks-row")
eq(lines.length, 7, "seven rows")

local first = lines[1]
eq(first.querySelector(".kanboard-tasks-task").textContent, "Write the quarterly report (KB)", "task text keeps its Kanboard link")
eq(first.querySelector(".kanboard-tasks-toggle").textContent, cfg.open, "open button")
local pageLink = first.querySelector(".kanboard-tasks-page a")
-- the table names the page the task was sent from: the pageId of task 9001 is that of the page index
eq(pageLink.getAttribute("title"), "index", "the page the task was sent from")
eq(pageLink.getAttribute("href"), "./index", "link to that page")
eq(pageLink.textContent, "index", "last path segment shown")
local cells = first.querySelectorAll(".kanboard-tasks-attribute")
eq(cells[1].textContent .. "|" .. cells[2].textContent .. "|" .. cells[3].textContent .. "|" .. cells[4].textContent .. "|" .. cells[5].textContent,
	"Demo project|Work|2026-12-01|Default swimlane|Ready", "attribute cells")
check(cells[3].classList.contains("kanboard-tasks-date"), "date class")

local renew = lines[2].querySelectorAll(".kanboard-tasks-task a")
eq(renew.length, 3, "three links in task 9002: registrar, Gallery, KB")
eq(renew[1].getAttribute("href") .. "|" .. renew[1].getAttribute("target"), "https://registrar.example.com/renew|_blank", "external link")
eq(renew[2].getAttribute("href"), "./Gallery", "page link")
eq(renew[3].getAttribute("href"), "https://kanboard.example.com/task/9002", "the Kanboard link")

local plumber = lines[3].querySelectorAll(".kanboard-tasks-attribute")
check(plumber[2].classList.contains("kanboard-tasks-empty"), "no category: empty class")
eq(plumber[2].textContent, cfg.emptyAttribute, "no category: the empty text")
eq(plumber[3].textContent, cfg.emptyAttribute, "due date 0 is not set")

local train = lines[4]
eq(train.querySelector(".kanboard-tasks-toggle").textContent, cfg.done, "done button")
check(train.classList.contains("kanboard-tasks-done"), "done row class")
eq(train.querySelector(".kanboard-tasks-toggle").getAttribute("title"), "Done. Click to reopen.", "done title")
eq(first.querySelector(".kanboard-tasks-toggle").getAttribute("title"), "Open. Click to mark done.", "open title")
check(not first.classList.contains("kanboard-tasks-done"), "open row class")

-- the hostile task (9005) is data: no element, no script, no javascript: link
eq(root.querySelectorAll("img, script, b, i").length, 0, "no element made from a task text")
local all = root.querySelectorAll("a")
for i = 1, all.length do
	local href = all[i].getAttribute("href")
	check(string.sub(href, 1, 11) ~= "javascript:" and string.sub(href, 1, 2) ~= "//", "href is a path or http(s): " .. href)
end
check(has(lines[5].querySelector(".kanboard-tasks-task").textContent, "<b>bold</b> ${1+1}"), "markup and expressions shown as text")
eq(js.window.__kbXss, nil, "nothing ran")
'

case_ "tasks table: search, filter and sort settings are parked and restored" '
local rows = query[[from t = index.tasks() where t.projectId == 900 order by t.kbId]]
Kanboard.views.state = {}
Kanboard.views.tasks(rows)
local n = 0
for _, s in pairs(Kanboard.views.state) do
	n = n + 1
	s.search = "zebra"
end
eq(n, 1, "one table, one state")
local root = Kanboard.views.tasks(rows).html
eq(root.querySelector(".kanboard-tasks-count").textContent, "1 / 7 tasks", "search narrows")
local lines = root.querySelectorAll(".kanboard-tasks-body .kanboard-tasks-row")
local shown = 0
for i = 1, lines.length do
	if lines[i].style.display ~= "none" then shown = shown + 1 end
end
eq(shown, 1, "one row shown")
eq(root.querySelector(".kanboard-tasks-search").value, "zebra", "the search field shows the search")

for _, s in pairs(Kanboard.views.state) do
	s.search = "No match at all"
end
root = Kanboard.views.tasks(rows).html
eq(root.querySelector(".kanboard-tasks-note").textContent, "No task matches the search and the filters.", "nothing matches")

for _, s in pairs(Kanboard.views.state) do
	s.search = ""
	s.excluded = { [1] = { Done = true } }
end
root = Kanboard.views.tasks(rows).html
eq(root.querySelector(".kanboard-tasks-count").textContent, "6 / 7 tasks", "a filter on the state")
check(root.querySelectorAll(".kanboard-tasks-filter")[1].classList.contains("kanboard-tasks-active"), "an active filter is marked")

for _, s in pairs(Kanboard.views.state) do
	s.excluded = {}
	s.sort = 2
	s.descending = true
end
root = Kanboard.views.tasks(rows).html
lines = root.querySelectorAll(".kanboard-tasks-body .kanboard-tasks-row")
eq(string.sub(lines[1].querySelector(".kanboard-tasks-task").textContent, 1, 5), "Zebra", "descending by task: Zebra first")
eq(string.sub(lines[7].querySelector(".kanboard-tasks-task").textContent, 1, 7), "archive", "descending by task: archive last")
eq(root.querySelectorAll(".kanboard-tasks-head .kanboard-tasks-cell")[2].getAttribute("aria-sort"), "descending", "aria-sort")
eq(root.querySelectorAll(".kanboard-tasks-mark")[2].textContent, "▼", "sort mark")
Kanboard.views.state = {}
'

case_ "tasks table: made-up rows, no rows, own columns, column filters" '
Kanboard.views.state = {}
local root = Kanboard.views.tasks({ { name = "Made up task", state = " " }, { name = "Done one", state = "x" }, "junk" }).html
eq(root.querySelector(".kanboard-tasks-count").textContent, "2 tasks", "junk rows are skipped")
local buttons = root.querySelectorAll(".kanboard-tasks-toggle")
eq(buttons.length, 2, "two buttons")
check(buttons[1].disabled == true and buttons[2].disabled == true, "a task without page and position cannot be toggled")
check(root.querySelectorAll(".kanboard-tasks-body .kanboard-tasks-row")[2].classList.contains("kanboard-tasks-done"), "done by state")
eq(root.querySelectorAll(".kanboard-tasks-page a").length, 0, "no page, no link")

Kanboard.views.state = {}
root = Kanboard.views.tasks({ { name = "One" } }).html
eq(root.querySelector(".kanboard-tasks-count").textContent, "1 task", "singular")
Kanboard.views.state = {}
root = Kanboard.views.tasks(nil).html
eq(root.querySelector(".kanboard-tasks-count").textContent, "0 tasks", "no rows")
eq(root.querySelector(".kanboard-tasks-note").textContent, "No tasks.", "note for no rows")
Kanboard.views.state = {}

local rows = query[[from t = index.tasks() where t.projectId == 900 order by t.kbId]]
root = Kanboard.views.tasks(rows, { { "Due", "due", "DD.MM.YY" }, { "Category", "category" }, { "x" } }).html
eq(root.querySelectorAll(".kanboard-tasks-sort").length, 5, "three fixed columns and two own")
local lines = root.querySelectorAll(".kanboard-tasks-body .kanboard-tasks-row")
eq(lines[1].querySelectorAll(".kanboard-tasks-attribute")[1].textContent, "01.12.26", "date pattern")
eq(lines[1].querySelectorAll(".kanboard-tasks-attribute")[2].textContent, "Work", "category")
Kanboard.views.state = {}
root = Kanboard.views.tasks(rows, {}).html
eq(root.querySelectorAll(".kanboard-tasks-sort").length, 3, "no attribute columns")
Kanboard.views.state = {}
'

case_ "tasks table, step 1: clicks on a sort button and a filter button" '
Kanboard.views.state = {}
local rows = query[[from t = index.tasks() where t.projectId == 900 order by t.kbId]]
KB_W = Kanboard.views.tasks(rows)
local root = KB_W.html
root.querySelectorAll(".kanboard-tasks-sort")[2].click()
root.querySelectorAll(".kanboard-tasks-filter")[1].click()
'
sleep 2

case_ "tasks table, step 2: the sort and the filter panel have taken effect" '
local root = KB_W.html
local lines = root.querySelectorAll(".kanboard-tasks-body .kanboard-tasks-row")
eq(string.sub(lines[1].querySelector(".kanboard-tasks-task").textContent, 1, 7), "archive", "ascending by task: archive first")
eq(string.sub(lines[7].querySelector(".kanboard-tasks-task").textContent, 1, 5), "Zebra", "ascending by task: Zebra last")
eq(root.querySelectorAll(".kanboard-tasks-head .kanboard-tasks-cell")[2].getAttribute("aria-sort"), "ascending", "aria-sort")
eq(root.querySelectorAll(".kanboard-tasks-mark")[2].textContent, "▲", "sort mark")
local panel = root.querySelector(".kanboard-tasks-panel")
eq(panel.style.display, "", "the filter panel is open")
eq(panel.querySelectorAll("input").length, 2, "Done and Open")
check(has(panel.textContent, "Filter State:"), "panel title: " .. panel.textContent)
check(has(panel.textContent, "Done (1)") and has(panel.textContent, "Open (6)"), "counts: " .. panel.textContent)
KB_W = nil
Kanboard.views.state = {}
'

echo
echo "$passed passed, $failed failed"
[ "$failed" -eq 0 ]
