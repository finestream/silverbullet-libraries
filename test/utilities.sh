#!/bin/bash
# Tests the Utilities library (src/utilities/) against a running SilverBullet whose test space was built
# with `make testspace` (`make test-workflow` does that and runs this script before test/workflow.sh):
#
#   test/utilities.sh <space URL, e.g. http://localhost:3000/test> <API token>
#
# Same method as test/workflow.sh: every case is a Lua script sent to the Runtime API
# (/.runtime/lua_script) that collects the failures of its checks in the list F and returns them as one
# text; an empty text is a pass. The cases read the made-up pages of test/space/ (Notes/, Drafts/,
# Proposals/, Overdue.md, Kanboard/900.md, MCP Server.md, Conflict demo.md) and the settings the Makefile
# writes for UT_EXCLUDE, UT_PROPOSED_PREFIX and UT_CONFLICT_MARKERS. Needs bash, curl and jq.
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
-- the row of `rows` whose first cell holds `needle` (plain text), or nil
local function rowOf(rows, needle)
	for _, row in ipairs(rows) do
		if string.find(tostring(row[1]), needle, 1, true) then return row end
	end
	return nil
end
local function has(rows, needle) return rowOf(rows, needle) ~= nil end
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

# The library is live, and the made-up pages are indexed (the client caches the Lua environment, and the
# index is built after the start). `make test-workflow` runs this script before test/workflow.sh, so that
# the space still has every page its index lists (workflow.sh creates and deletes pages).
echo "Waiting for Utilities and the index..."
live=""
for _ in $(seq 1 90); do
	live=$(lua 'if utilities == nil or utilities.health == nil then return "false" end
return tostring(#utilities.capitalisedStatus() > 0 and #utilities.proposalRows() > 0)')
	[ "$live" = "true" ] && break
	sleep 2
done
if [ "$live" != "true" ]; then
	echo "Utilities is not live in the space, or the test space is not indexed ($live)"
	exit 1
fi

case_ "configuration: defaults, and the settings of the test space" '
eq(utilities.defaults.exclude[1], "Library/", "default exclude")
eq(utilities.defaults.proposedPrefix, nil, "no default proposedPrefix")
eq(utilities.defaults.proposedDays, 7, "default proposedDays")
eq(utilities.defaults.conflictMarkers, false, "default conflictMarkers")
eq(utilities.defaults.proposals, true, "default proposals")
eq(utilities.defaults.mcpPage, "MCP Server", "default mcpPage")
local c = utilities.config()
eq(c.proposedPrefix, "Drafts/", "configured proposedPrefix")
eq(c.conflictMarkers, true, "configured conflictMarkers")
eq(c.mcpPage, "MCP Server", "a key not configured keeps its default")
eq(c.proposedDays, 7, "proposedDays not configured")
check(utilities.excluded("Library/Finestream/Utilities"), "Library/ excluded")
check(utilities.excluded("Archive/Old"), "Archive/ excluded")
check(not utilities.excluded("Notes/Garden"), "Notes/ not excluded")
check(not utilities.excluded("library/x"), "the prefix is case-sensitive")
'

case_ "safeName: what may be written into a link" '
check(utilities.safeName("Notes/Garden"), "plain name")
check(utilities.safeName("Zürich 🟢"), "non-ASCII name")
check(utilities.safeName("Proposals/1 - Garden"), "spaces and dashes")
for _, bad in ipairs({ "a[b", "a]b", "a|b", "a{b", "a}b", "a$b", "a<b", "a>b", "a`b", "a\nb", "a\rb", "javascript:x", "http://x", "a+b-c:d", "" }) do
	check(not utilities.safeName(bad), "unsafe name")
end
check(not utilities.safeName(nil), "nil")
check(not utilities.safeName(42), "number")
check(utilities.safeName("a b:c") == true, "a colon after a space is no scheme")
check(utilities.safeName("1a:b"), "a name starting with a digit is no scheme")
'

case_ "code: an inert code span" '
eq(utilities.code(nil), "", "nil")
eq(utilities.code(""), "", "empty")
eq(utilities.code("abc"), "` abc `", "plain")
eq(utilities.code(42), "` 42 `", "number")
eq(utilities.code("a|b"), "` a\\|b `", "pipe escaped")
eq(utilities.code("a\nb\r\nc"), "` a b c `", "line breaks become one space each")
eq(utilities.code("a`b"), "`` a`b ``", "fence longer than a run of backticks")
eq(utilities.code("a``b`c"), "``` a``b`c ```", "fence longer than the longest run")
eq(utilities.code("${1+1}"), "` ${1+1} `", "a directive stays text")
'

case_ "link: a wiki link when safe, a code span otherwise" '
eq(utilities.link("Notes/Garden"), "[[Notes/Garden]]", "safe")
eq(utilities.link("a|b"), "` a\\|b `", "pipe")
eq(utilities.link("javascript:alert(1)"), "` javascript:alert(1) `", "scheme")
eq(utilities.link("a]]b"), "` a]]b `", "closing brackets")
eq(utilities.link(nil), "", "nil")
'

case_ "table: markdown rows, and None" '
eq(utilities.table({ "A", "B" }, {}), "*None.*", "no rows")
eq(utilities.table({ "A", "B" }, { { "x", 1 }, { "y" } }),
	"| A | B |\n| --- | --- |\n| x | 1 |\n| y |  |", "rows, numbers, a missing cell")
'

case_ "dates: today, daysAgo, day" '
eq(utilities.today(), os.date("%Y-%m-%d"), "today")
eq(utilities.daysAgo(0), utilities.today(), "daysAgo(0)")
check(string.match(utilities.daysAgo(30), "^%d%d%d%d%-%d%d%-%d%d$") ~= nil, "daysAgo shape")
check(utilities.daysAgo(30) < utilities.today(), "daysAgo(30) is before today")
check(utilities.daysAgo(30) < utilities.daysAgo(7), "daysAgo orders")
eq(utilities.day("2026-03-04"), "2026-03-04", "a date")
eq(utilities.day("2026-03-04 10:00:00"), "2026-03-04", "a timestamp")
eq(utilities.day("2026-03-04T10:00:00Z"), "2026-03-04", "an ISO timestamp")
eq(utilities.day(nil), nil, "nil")
eq(utilities.day("soon"), nil, "no date")
eq(utilities.day("x2026-03-04"), nil, "not at the start")
'

case_ "hasConflictMarkers: the three markers, in order" '
check(utilities.hasConflictMarkers("a\n<<<<<<< x\nb\n=======\nc\n>>>>>>> y\nd"), "complete")
check(utilities.hasConflictMarkers("<<<<<<< x\n=======\n>>>>>>> y"), "at the start of the text")
check(not utilities.hasConflictMarkers("a\n<<<<<<< x\nb\n"), "only the start")
check(not utilities.hasConflictMarkers("a\n<<<<<<< x\nb\n>>>>>>> y\n"), "no separator")
check(not utilities.hasConflictMarkers("a\n>>>>>>> y\n=======\n<<<<<<< x\n"), "wrong order")
check(not utilities.hasConflictMarkers("a <<<<<<< x\n=======\n>>>>>>> y"), "not at the start of a line")
check(not utilities.hasConflictMarkers(""), "empty")
'

case_ "targetName: the page of a proposal target" '
eq(utilities.targetName("[[Notes/Garden]]"), "Notes/Garden", "a link")
eq(utilities.targetName("[[Notes/Garden|Garden]]"), "Notes/Garden", "an aliased link")
eq(utilities.targetName("Notes/Garden"), "Notes/Garden", "a plain name")
eq(utilities.targetName(42), 42, "a number")
eq(utilities.targetName(nil), nil, "nil")
'

case_ "mcpReport: counts and blocked, from the report page" '
local r = utilities.mcpReport()
check(r ~= nil, "a report")
if r then
	eq(r.findings, 2, "findings")
	eq(r.files, 1, "files")
	eq(r.blocked, true, "rendering blocked")
end
local saved = utilities.config
utilities.config = function() local c = saved() c.mcpPage = "No such report page" return c end
local none = utilities.mcpReport()
utilities.config = saved
eq(none, nil, "no report page")
'

case_ "statusWithoutSchema: tagged and untagged pages whose tag defines no status" '
local statusTags, count = utilities.statusTags()
check(count > 0, "some tag defines status (ITAM)")
check(statusTags["dr"], "dr defines status")
local rows = utilities.statusWithoutSchema()
check(rows ~= nil, "shown when a tag defines status")
rows = rows or {}
local garden = rowOf(rows, "[[Notes/Garden]]")
check(garden ~= nil, "Notes/Garden listed")
if garden then
	eq(garden[2], "` active `", "its status as code")
	eq(garden[3], "", "no tags")
end
local cellar = rowOf(rows, "[[Notes/Cellar]]")
check(cellar ~= nil, "Notes/Cellar listed")
if cellar then eq(cellar[3], "` #inventory `", "its tags as code") end
check(has(rows, "[[Decisions/Shed]]"), "Decisions/Shed listed")
check(has(rows, "[[Drafts/Old proposal]]"), "Drafts/ listed")
check(not has(rows, "Archive/Old"), "excluded page left out")
check(not has(rows, "Computer/Decision/001"), "a decision (dr defines status) is not listed")
check(not has(rows, "Notes/Pantry"), "Status is another field")
local saved = utilities.statusTags
utilities.statusTags = function() return {}, 0 end
local hidden = utilities.statusWithoutSchema()
utilities.statusTags = saved
eq(hidden, nil, "hidden when no tag defines status")
'

case_ "capitalisedStatus: the Status key" '
local rows = utilities.capitalisedStatus()
eq(#rows, 1, "one page")
eq(rows[1] and rows[1][1], "[[Notes/Pantry]]", "Notes/Pantry")
eq(rows[1] and rows[1][2], "` done `", "its value")
'

case_ "decisions: proposed, and due for review" '
local proposed = utilities.decisionsProposed()
check(type(proposed) == "table", "proposed is a list")
for _, p in ipairs(proposed) do check(#p == 3, "proposed rows have three cells") end
local due = utilities.decisionsDue()
check(type(due) == "table", "due is a list with ITAM")
for _, p in ipairs(due or {}) do
	check(string.sub(p[1], 1, 2) == "[[" and #p == 3, "due rows are a link, an id and a date")
end
local saved = ITAM
ITAM = nil
local _, without = pcall(utilities.decisionsDue)
ITAM = saved
eq(without, nil, "hidden without ITAM")
'

case_ "tasks: overdue and without a due date, from the Kanboard cache" '
local overdue = utilities.tasksOverdue()
local example = rowOf(overdue, "Overdue example")
check(example ~= nil, "the overdue example")
if example then
	check(string.find(example[1], "<b>not bold</b> ${1+1}", 1, true) ~= nil and string.sub(example[1], 1, 1) == "`", "the text is a code span")
	check(string.match(example[2], "^%d%d%d%d%-%d%d%-%d%d$") ~= nil, "due date shape")
	eq(example[3], "[[Overdue]]", "page")
end
check(not has(overdue, "Call the plumber"), "no due date is not overdue")
check(not has(overdue, "Book the train tickets"), "a done task is not listed")
local without = utilities.tasksWithoutDue()
local plumber = rowOf(without, "Call the plumber")
check(plumber ~= nil, "Call the plumber")
if plumber then
	eq(plumber[2], "` Backlog `", "its column")
	eq(plumber[3], "[[Kanboard/900]]", "its page")
end
check(has(without, "archive the old invoices"), "a second task without a due date")
check(not has(without, "Overdue example"), "a task with a due date")
for _, t in ipairs(utilities.openKanboardTasks()) do check(t.kbId ~= nil and not t.done, "open tasks with a kbId only") end
'

case_ "waitingForReview: proposed pages under the prefix, past the limit" '
local rows = utilities.waitingForReview()
check(rows ~= nil, "shown with a proposedPrefix")
rows = rows or {}
local old = rowOf(rows, "[[Drafts/Old proposal]]")
check(old ~= nil, "the old proposal")
if old then eq(old[2], "2026-01-05", "waiting since") end
check(not has(rows, "Fresh proposal"), "a date in the future")
check(not has(rows, "Undated proposal"), "no date: counts from the last change")
check(not has(rows, "Notes/"), "only under the prefix")
local saved = utilities.config
utilities.config = function() local c = saved() c.proposedPrefix = nil return c end
local none = utilities.waitingForReview()
utilities.config = function() local c = saved() c.proposedPrefix = "" return c end
local empty = utilities.waitingForReview()
utilities.config = saved
eq(none, nil, "hidden without a prefix")
eq(empty, nil, "hidden with an empty prefix")
'

case_ "proposalRows: open proposals, their targets, the review page" '
local rows = utilities.proposalRows()
check(rows ~= nil, "shown")
rows = rows or {}
local one = rowOf(rows, "Proposals/1 - Garden")
check(one ~= nil, "proposal 1")
if one then
	eq(one[1], "[[review:Proposals/1 - Garden|Proposals/1 - Garden]]", "the review link")
	eq(one[2], "[[Notes/Garden]]", "a link target")
end
check(not has(rows, "Kitchen applied"), "an applied proposal is not open")
local numeric = rowOf(rows, "3 - Numeric")
check(numeric ~= nil, "proposal 3")
if numeric then eq(numeric[2], "` 42 `", "a number target is a code span") end
local listed = rowOf(rows, "4 - Listed")
check(listed ~= nil, "proposal 4")
if listed then eq(listed[2], "[[Notes/Garden]], [[Notes/Cellar]]", "a list of targets") end
local aliased = rowOf(rows, "5 - Aliased")
check(aliased ~= nil, "proposal 5")
if aliased then eq(aliased[2], "[[Notes/Garden]]", "the alias is dropped") end
eq(#rows, 4, "four open proposals")
local saved = utilities.config
utilities.config = function() local c = saved() c.proposals = false return c end
local off = utilities.proposalRows()
utilities.config = saved
eq(off, nil, "hidden when proposals is false")
'

case_ "conflicts: copies and conflict markers" '
local rows = utilities.conflicts()
local demo = rowOf(rows, "[[Conflict demo]]")
check(demo ~= nil, "the page with markers")
if demo then eq(demo[2], "conflict markers", "its kind") end
check(not has(rows, "Notes/Garden"), "a clean page")
for _, row in ipairs(rows) do check(not string.find(row[1], "Archive/", 1, true), "excluded pages are left out") end
local saved = utilities.config
utilities.config = function() local c = saved() c.conflictMarkers = false return c end
local off = utilities.conflicts()
utilities.config = saved
check(not has(off, "Conflict demo"), "markers are not read when the setting is off")
'

case_ "conflicts: a page the index lists but that cannot be read is skipped" '
local saved = space.readPage
space.readPage = function(name)
	if name == "Notes/Garden" then error("Not found") end
	return saved(name)
end
local ok, rows = pcall(utilities.conflicts)
space.readPage = saved
check(ok, "conflicts() does not fail: " .. tostring(rows))
if ok then
	check(has(rows, "[[Conflict demo]]"), "the other pages are still checked")
	check(not has(rows, "Notes/Garden"), "the unreadable page is left out")
end
'

case_ "invalidFrontmatter: a list of rows of three" '
local rows = utilities.invalidFrontmatter()
check(type(rows) == "table", "a list")
for _, row in ipairs(rows) do
	check(#row == 3 and string.sub(row[2], 1, 3) == "` #", "page, tag as code, error")
	check(not string.find(row[1], "Library/", 1, true), "excluded pages are left out")
end
'

case_ "checks: the rows of the table, in order" '
local titles = {}
for _, c in ipairs(utilities.checks) do table.insert(titles, c.title) end
eq(table.concat(titles, "|"), "MCP scan: findings|Conflicts|Invalid frontmatter|Status without a schema|Capitalised Status|Decisions proposed|Decisions due for review|Tasks overdue|Tasks without due date|Pages waiting for review|Open proposals|MCP scan: files that are not pages", "titles")
for _, c in ipairs(utilities.checks) do
	if c.report then
		check(c.report == "findings" or c.report == "files", c.title .. ": a report field")
	else
		check(type(c.rows) == "function" and type(c.detail) == "string" and #c.columns >= 2, c.title .. ": detail, columns, rows")
	end
end
'

case_ "health: the table, and the detail pages" '
local text = yaml.stringify(utilities.health())
for _, wanted in ipairs({ "| Check | Count | Detail |", "| MCP scan: findings | 2, rendering blocked | [[MCP Server]] |",
	"| MCP scan: files that are not pages | 1 | [[MCP Server]] |", "| Conflicts |", "[[health:conflicts]]",
	"| Capitalised Status | 1 | [[health:status]] |", "| Open proposals | 4 | [[health:proposals]] |",
	"| Tasks overdue |", "| Tasks without due date |", "| Pages waiting for review | 1 | [[health:proposed]] |" }) do
	check(string.find(text, wanted, 1, true) ~= nil, "the table has " .. wanted)
end
local page = utilities.healthPage("status")
check(string.find(page, "# Health: status", 1, true) == 1, "title")
check(string.find(page, "## Status without a schema (", 1, true) ~= nil, "first section")
check(string.find(page, "## Capitalised Status (1)", 1, true) ~= nil, "second section")
check(string.find(page, "| Page | Status |\n| --- | --- |\n| [[Notes/Pantry]] | ` done ` |", 1, true) ~= nil, "a section is a table")
local tasks = utilities.healthPage("tasks")
check(string.find(tasks, "## Tasks overdue (", 1, true) ~= nil and string.find(tasks, "## Tasks without due date (", 1, true) ~= nil, "both task checks")
eq(utilities.healthPage("a`b"), "# Health\n\nNo such check: `` a`b ``\n", "an unknown detail, made inert")
local proposals = utilities.healthPage("proposals")
check(string.find(proposals, "[[review:Proposals/1 - Garden|Proposals/1 - Garden]]", 1, true) ~= nil, "the proposals page")
'

case_ "virtual page health:<detail>, and the remark function" '
local page = utilities.healthPage("conflicts")
check(type(page) == "string" and string.find(page, "# Health: conflicts", 1, true) == 1, "the page of health:conflicts")
check(type(page) == "string" and string.find(page, "[[Conflict demo]]", 1, true) ~= nil, "it lists the conflict")
check(type(utilities.remark) == "function", "utilities.remark")
'

echo
echo "$passed passed, $failed failed"
[ "$failed" -eq 0 ]
