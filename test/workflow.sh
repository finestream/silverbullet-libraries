#!/bin/bash
# Tests the decision lifecycle of the ITAM library (src/itam/workflow.lua) against a running SilverBullet
# whose test space was built with `make testspace ITAM_DR_WORKFLOW=default` (`make test-workflow` does both):
#
#   test/workflow.sh <space URL, e.g. http://localhost:3000/test> <API token>
#
# Every case is a Lua script sent to the Runtime API (/.runtime/lua_script). It collects the failures of its
# checks in the list F and returns them as one text; an empty text is a pass. Needs bash, curl and jq.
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
ME = identity.own().name
BOB = { name = "bob" }
-- readPage and not pageExists: that lags behind a delete followed by a write
local function get(name) local ok, text = pcall(space.readPage, name) if ok and type(text) == "string" then return text end return nil end
-- through ITAM.io.write: a page the library deleted a moment ago, written again with the same text, is a new page
local function put(name, text) ITAM.io.write(name, text) end
local function fmOf(name)
	local text = get(name)
	if not text then return nil end
	local block = string.match(string.gsub(text, "\r\n", "\n"), "^%-%-%-\n(.-)\n%-%-%-")
	if not block then return {} end
	return yaml.parse(block)
end
local function wipe(name) if get(name) ~= nil then space.deletePage(name) end end
-- every page a case may have made for the decision `short`
local function clean(short)
	wipe("Decision/Drafts/" .. short)
	wipe("Decision/Approved/" .. short)
	wipe("Decision/Archive/" .. short)
	for n = 1, 8 do wipe("Decision/Archive/" .. short .. " v" .. n) end
end
-- a draft: owner and deciders as given (default: the logged-in user alone)
local function draftText(deciders, extra)
	return "---\ntags: dr\nstatus: draft\nversion: 1\nowner: \"@" .. ME .. "\"\ndeciders: \"" .. (deciders or ("@" .. ME))
		.. "\"\n# a comment that has to survive\n" .. (extra or "") .. "---\n# Title\n\nBody\n"
end
local function votes(name)
	local list = fmOf(name).approvals
	if list == nil then return 0 end
	local n = 0
	for _ in ipairs(list) do n = n + 1 end
	return n
end
local function run(name, transition, me)
	local opts = {}
	if me then opts.me = me end
	return ITAM.run(name, transition, opts)
end
LUA

# case <name> <script>: a pass when the script returns nothing
case_() {
	local name=$1 body=$2 result
	# every case starts from the default workflow and no unfinished run, whatever an earlier case left behind
	result=$(lua "$PRELUDE"$'\nITAM.useWorkflow(ITAM.workflows.default)\nif ITAM.realConfig then ITAM.config = ITAM.realConfig end\nif ITAM.unfinishedJournal() then ITAM.rewind(nil, true) end\nITAM.running = false\n'"$body"$'\nreturn table.concat(F, "; ")')
	if [ -z "$result" ]; then
		passed=$((passed + 1))
		echo "ok   $name"
	else
		failed=$((failed + 1))
		echo "FAIL $name: $result"
	fi
}

# The new code is live when the workflow is active (the client caches the Lua environment)
echo "Waiting for the workflow to be live..."
live=""
for _ in $(seq 1 90); do
	live=$(lua 'return tostring(ITAM ~= nil and ITAM.workflow ~= nil and ITAM.workflow() ~= nil)')
	[ "$live" = "true" ] && break
	sleep 2
done
if [ "$live" != "true" ]; then
	echo "The workflow is not active in the space ($live)"
	exit 1
fi

case_ "configuration: the states replace the statuses" '
eq(ITAM.drStatuses[1], "draft", "first state")
eq(#ITAM.drStatuses, 6, "number of states")
eq(ITAM.drStatusOf("accepted").inForce, true, "inForce")
eq(ITAM.drDots["proposed"], "🟡", "dot")
check(ITAM.drActive["proposed"] and ITAM.drActive["accepted"] and not ITAM.drActive["draft"], "active states")
eq(#ITAM.workflowCheck.errors, 0, "check errors")
'

case_ "frontmatter: a targeted change keeps comments, other keys and line endings" '
local text = "---\ntags: dr\nstatus: draft  # the state\nnote: [a, b]\n---\nBody\n"
local out = ITAM.setFrontmatter(text, { status = "proposed", version = 2 })
eq(out, "---\ntags: dr\nstatus: proposed  # the state\nnote: [a, b]\nversion: 2\n---\nBody\n", "set and add")
local gone = ITAM.setFrontmatter(out, {}, { "version" })
eq(gone, "---\ntags: dr\nstatus: proposed  # the state\nnote: [a, b]\n---\nBody\n", "remove")
local crlf = ITAM.setFrontmatter(string.gsub(text, "\n", "\r\n"), { status = "x" })
check(string.find(crlf, "status: x", 1, true) and string.find(crlf, "\r\n", 1, true), "CRLF kept")
check(not string.find(string.gsub(crlf, "\r\n", ""), "\n", 1, true), "no bare LF in a CRLF text")
local list = ITAM.setFrontmatter("---\napprovals:\n  - by: a\n  - by: b\ntags: dr\n---\n", { approvals = { { by = "c" } } })
check(string.find(list, "by: c", 1, true) and not string.find(list, "by: a", 1, true) and string.find(list, "tags: dr", 1, true), "a list is replaced as a whole")
'

case_ "seals: a one-character change is caught, line endings are ignored, read-back" '
local name = "Decision/Drafts/SealT"
clean("SealT")
put(name, draftText())
eq(ITAM.sealState(name), "unsealed", "before")
ITAM.seal(name)
eq(ITAM.sealState(name), "sealed", "after sealing")
local entry = ITAM.sealOf(name)
eq(entry.version, 1, "version of the seal")
eq(#entry.sha256, 64, "sha256 length")
put(name, string.gsub(get(name), "\n", "\r\n"))
eq(ITAM.sealState(name), "sealed", "CRLF against LF")
put(name, string.gsub(draftText(), "Body", "Bodx"))
eq(ITAM.sealState(name), "changed", "one character")
clean("SealT")
'

case_ "default workflow: draft, submit, votes at different times, accept" '
clean("Alpha")
local deciders = "@" .. ME .. ", @bob"
put("Decision/Drafts/Alpha", draftText(deciders))
local ok, why = run("Decision/Drafts/Alpha", "submit")
check(ok, "submit: " .. tostring(why))
local fm = fmOf("Decision/Drafts/Alpha")
eq(fm.status, "proposed", "status after submit")
check(type(fm.id) == "number", "id assigned at submit")
eq(#fm.recipients, 2, "recipients copied from the deciders")
eq(ITAM.sealState("Decision/Drafts/Alpha"), "sealed", "sealed after submit")
check(string.find(get("Decision/Drafts/Alpha"), "# a comment that has to survive", 1, true), "comment survives")
ok, why = run("Decision/Drafts/Alpha", "approve")
check(ok, "first approval: " .. tostring(why))
eq(fmOf("Decision/Drafts/Alpha").status, "proposed", "still proposed after one vote")
eq(votes("Decision/Drafts/Alpha"), 1, "one vote")
eq(ITAM.sealState("Decision/Drafts/Alpha"), "sealed", "re-sealed after the vote")
ok, why = run("Decision/Drafts/Alpha", "approve")
check(not ok, "the same person cannot vote twice")
check(why and string.find(why, "voted", 1, true), "the reason is shown: " .. tostring(why))
ok, why = run("Decision/Drafts/Alpha", "approve", BOB)
check(ok, "second approval: " .. tostring(why))
eq(get("Decision/Drafts/Alpha"), nil, "the draft is gone")
eq(fmOf("Decision/Approved/Alpha").status, "accepted", "accepted")
eq(ITAM.sealState("Decision/Approved/Alpha"), "sealed", "accepted page sealed")
eq(ITAM.unfinishedJournal(), nil, "no journal left")
'

case_ "accept: links to the draft point to the page in force" '
clean("Lk")
wipe("LinkerA")
wipe("LinkerB")
put("LinkerA", "# Index\n\nSee [[Decision/Drafts/Lk]], [[Decision/Drafts/Lk|the draft]] and [[Decision/Drafts/Lk#Title]]. Not [[Decision/Drafts/Lkx]].\n")
put("LinkerB", "---\nrelated: \"[[Decision/Drafts/Lk]]\"\n---\nNothing\n")
put("Decision/Drafts/Lk", draftText())
local ok, why = run("Decision/Drafts/Lk", "submit")
check(ok, "submit: " .. tostring(why))
eq(get("LinkerA"):find("Decision/Drafts/Lk]]", 1, true) ~= nil, true, "unchanged while it is under vote")
ok, why = run("Decision/Drafts/Lk", "approve")
check(ok, "approve: " .. tostring(why))
eq(get("Decision/Drafts/Lk"), nil, "the draft is gone")
eq(get("LinkerA"), "# Index\n\nSee [[Decision/Approved/Lk]], [[Decision/Approved/Lk|the draft]] and [[Decision/Approved/Lk#Title]]. Not [[Decision/Drafts/Lkx]].\n", "links in the text")
check(string.find(get("LinkerB"), "[[Decision/Approved/Lk]]", 1, true) and not string.find(get("LinkerB"), "Drafts", 1, true), "links in the frontmatter")
-- a new version: the links to the page in force stay, the links to the new draft move with its acceptance
put("LinkerA", "See [[Decision/Approved/Lk]]\n")
ok, why = run("Decision/Approved/Lk", "modify")
check(ok, "modify: " .. tostring(why))
put("LinkerA", "See [[Decision/Approved/Lk]] and [[Decision/Drafts/Lk]]\n")
ok, why = run("Decision/Drafts/Lk", "submit")
check(ok, "submit v2: " .. tostring(why))
ok, why = run("Decision/Drafts/Lk", "approve")
check(ok, "approve v2: " .. tostring(why))
eq(get("LinkerA"), "See [[Decision/Approved/Lk]] and [[Decision/Approved/Lk]]\n", "version 2")
wipe("LinkerA")
wipe("LinkerB")
clean("Lk")
'

case_ "withdraw: owner and decider may, others are hidden and refused; votes cleared, version and id kept" '
clean("Wd")
local P = "Decision/Drafts/Wd"
put(P, draftText("@" .. ME .. ", @bob"))
local ok, why = run(P, "submit")
check(ok, "submit: " .. tostring(why))
ok, why = run(P, "approve")
check(ok, "one vote: " .. tostring(why))
eq(votes(P), 1, "one vote cast")
local id = fmOf(P).id
-- someone else: hidden, refused with the reason
local stranger = { name = "stranger" }
local hidden = false
for _, e in ipairs(ITAM.available(P, { me = stranger })) do
	if e.name == "withdraw" then hidden = e.hidden end
end
check(hidden, "withdraw is hidden from someone else")
ok, why = run(P, "withdraw", stranger)
check(not ok and why ~= nil, "refused for someone else: " .. tostring(why))
eq(fmOf(P).status, "proposed", "still proposed")
-- a decider
ok, why = run(P, "withdraw", BOB)
check(ok, "withdraw by a decider: " .. tostring(why))
eq(fmOf(P).status, "draft", "status draft")
eq(fmOf(P).approvals, nil, "approvals gone")
eq(fmOf(P).version, 1, "version unchanged")
eq(fmOf(P).id, id, "id unchanged")
eq(ITAM.sealState(P), "unsealed", "unsealed")
-- the owner
ok, why = run(P, "submit")
check(ok, "submit again: " .. tostring(why))
eq(fmOf(P).id, id, "submit keeps the id")
ok, why = run(P, "approve")
check(ok, "vote again: " .. tostring(why))
ok, why = run(P, "withdraw")
check(ok, "withdraw by the owner: " .. tostring(why))
eq(fmOf(P).status, "draft", "draft after the owner withdrew")
eq(fmOf(P).approvals, nil, "approvals gone (owner)")
eq(fmOf(P).version, 1, "version unchanged (owner)")
eq(fmOf(P).id, id, "id unchanged (owner)")
eq(ITAM.sealState(P), "unsealed", "unsealed (owner)")
clean("Wd")
'

case_ "withdraw: the typo in deciders is corrected and the decision is accepted" '
clean("Wt")
local P = "Decision/Drafts/Wt"
put(P, draftText("@nobody"))
local ok, why = run(P, "submit")
check(ok, "submit: " .. tostring(why))
local id = fmOf(P).id
eq(fmOf(P).status, "proposed", "proposed")
ok, why = run(P, "withdraw")
check(ok, "withdraw: " .. tostring(why))
put(P, ITAM.setFrontmatter(get(P), { deciders = "@bob" }))
ok, why = run(P, "submit")
check(ok, "submit again: " .. tostring(why))
eq(fmOf(P).id, id, "the id is kept")
ok, why = run(P, "approve", BOB)
check(ok, "approve: " .. tostring(why))
eq(fmOf("Decision/Approved/Wt").status, "accepted", "accepted")
clean("Wt")
'

case_ "withdraw: the confirmation, Cancel writes nothing" '
ITAM.bar.quiet = true
local confirm0 = ITAM.bar.confirm
clean("Wc")
local P = "Decision/Drafts/Wc"
put(P, draftText())
local ok, why = run(P, "submit")
check(ok, "submit: " .. tostring(why))
local question
for _, e in ipairs(ITAM.available(P)) do
	if e.name == "withdraw" then question = e.question end
end
eq(question, "Withdraw this decision from the vote? It goes back to draft; the votes so far are cleared.", "the question")
local asked = 0
ITAM.bar.confirm = function(q) asked = asked + 1 return false end
local before = get(P)
ok = ITAM.bar.invoke(P, "withdraw")
ITAM.bar.confirm = confirm0
check(not ok, "Cancel refuses")
eq(asked, 1, "asked once")
eq(get(P), before, "nothing written")
eq(fmOf(P).status, "proposed", "still proposed")
clean("Wc")
'

case_ "draft-making only from a state in force; withdraw is not one" '
clean("Wf")
local P = "Decision/Drafts/Wf"
put(P, draftText())
local ok, why = run(P, "submit")
check(ok, "submit: " .. tostring(why))
eq(ITAM.bar.draftMaking(get(P)), nil, "none for a proposed page")
local plan = ITAM.versionPlan(P, get(P), get(P) .. "More.\n")
check(plan ~= nil and plan.refuse ~= nil and string.find(plan.refuse, "proposed", 1, true), "versionPlan refuses: " .. tostring(plan and plan.refuse))
local accepted = ITAM.setFrontmatter(get(P), { status = "accepted" })
local t = ITAM.bar.draftMaking(accepted)
eq(t and t.name, "modify", "modify for an accepted page")
clean("Wf")
-- a workflow without an inForce state has no draft-making transition and says so
local wf = { states = { a = {}, b = { sealed = true } }, transitions = { { name = "go", from = "a", to = "b" }, { name = "back", from = "b", to = "a" } } }
local res = ITAM.useWorkflow(wf)
check(#res.errors == 0, "valid: " .. table.concat(res.errors, "|"))
local told = false
for _, line in ipairs(res.info) do if string.find(line, "inForce", 1, true) then told = true end end
check(told, "checkWorkflow reports it: " .. table.concat(res.info, "|"))
eq(ITAM.bar.draftMaking("---\ntags: dr\nstatus: b\n---\nx\n"), nil, "no draft-making transition")
'

case_ "default workflow: modify, supersede, request changes, reject, retire" '
clean("Alpha")
local deciders = "@" .. ME .. ", @bob"
local function accept(version)
	local ok, why = run("Decision/Drafts/Alpha", "submit")
	check(ok, "submit: " .. tostring(why))
	ok, why = run("Decision/Drafts/Alpha", "approve")
	check(ok, "approve: " .. tostring(why))
	ok, why = run("Decision/Drafts/Alpha", "approve", BOB)
	check(ok, "approve by bob: " .. tostring(why))
end
put("Decision/Drafts/Alpha", draftText(deciders))
accept()
-- modify: a draft of version 2, the page in force untouched
local ok, why = run("Decision/Approved/Alpha", "modify")
check(ok, "modify: " .. tostring(why))
eq(fmOf("Decision/Drafts/Alpha").version, 2, "draft version")
eq(fmOf("Decision/Drafts/Alpha").status, "draft", "draft status")
eq(fmOf("Decision/Approved/Alpha").status, "accepted", "the page in force stays")
ok, why = run("Decision/Approved/Alpha", "modify")
check(not ok and string.find(why, "open as a draft", 1, true), "modify refused with an open draft: " .. tostring(why))
ok, why = run("Decision/Approved/Alpha", "retire")
check(not ok and string.find(why, "open as a draft", 1, true), "retire refused with an open draft: " .. tostring(why))
-- version 2 comes into force, version 1 is superseded
accept()
eq(fmOf("Decision/Approved/Alpha").version, 2, "version in force")
eq(fmOf("Decision/Archive/Alpha v1").status, "superseded", "previous version superseded")
eq(ITAM.sealState("Decision/Archive/Alpha v1"), "sealed", "the copy is sealed")
check(string.find(get("Decision/Approved/Alpha"), "[[Decision/Archive/Alpha v1]]", 1, true), "supersedes links the copy")
eq(get("Decision/Drafts/Alpha"), nil, "no draft left")
-- request changes: the attempt is archived, a new draft of the next version
ok, why = run("Decision/Approved/Alpha", "modify")
check(ok, "modify again: " .. tostring(why))
ok, why = run("Decision/Drafts/Alpha", "submit")
check(ok, "submit v3: " .. tostring(why))
ok, why = run("Decision/Drafts/Alpha", "requestChanges", BOB)
check(ok, "request changes: " .. tostring(why))
eq(fmOf("Decision/Archive/Alpha v3").status, "rejected", "the attempt is archived")
eq(fmOf("Decision/Drafts/Alpha").status, "draft", "back to a draft")
eq(fmOf("Decision/Drafts/Alpha").version, 4, "next version")
eq(fmOf("Decision/Drafts/Alpha").approvals, nil, "votes cleared")
eq(fmOf("Decision/Approved/Alpha").status, "accepted", "the page in force stays")
-- reject of a later version: archived, the page in force stays
ok, why = run("Decision/Drafts/Alpha", "submit")
check(ok, "submit v4: " .. tostring(why))
ok, why = run("Decision/Drafts/Alpha", "reject", BOB)
check(ok, "reject: " .. tostring(why))
eq(fmOf("Decision/Archive/Alpha v4").status, "rejected", "rejected copy")
eq(get("Decision/Drafts/Alpha"), nil, "draft gone after the rejection")
eq(fmOf("Decision/Approved/Alpha").status, "accepted", "still in force")
-- retire: the archive copy is named with the version
local inForce = fmOf("Decision/Approved/Alpha").version
ok, why = run("Decision/Approved/Alpha", "retire")
check(ok, "retire: " .. tostring(why))
eq(fmOf("Decision/Archive/Alpha v" .. tostring(inForce)).status, "deprecated", "retired, named with the version")
eq(get("Decision/Archive/Alpha"), nil, "no archive copy without a version")
eq(get("Decision/Approved/Alpha"), nil, "no longer in force")
clean("Alpha")
'

case_ "default workflow: reject of a first version deletes the draft and keeps earlier rounds" '
clean("Beta")
local deciders = "@" .. ME .. ", @bob"
put("Decision/Drafts/Beta", draftText(deciders))
local ok, why = run("Decision/Drafts/Beta", "submit")
check(ok, "submit: " .. tostring(why))
ok, why = run("Decision/Drafts/Beta", "requestChanges", BOB)
check(ok, "request changes: " .. tostring(why))
eq(fmOf("Decision/Drafts/Beta").version, 2, "new version")
ok, why = run("Decision/Drafts/Beta", "submit")
check(ok, "submit v2: " .. tostring(why))
ok, why = run("Decision/Drafts/Beta", "reject", BOB)
check(ok, "reject: " .. tostring(why))
eq(get("Decision/Drafts/Beta"), nil, "draft deleted")
eq(ITAM.sealOf("Decision/Drafts/Beta"), nil, "seal removed")
eq(fmOf("Decision/Archive/Beta v1").status, "rejected", "the earlier round is kept")
eq(get("Decision/Approved/Beta"), nil, "nothing in force")
clean("Beta")
'

case_ "votes: no deciders, and a vote on changed text stops counting" '
clean("Gamma")
local ok, why = (function()
	put("Decision/Drafts/Gamma", draftText(""))
	return run("Decision/Drafts/Gamma", "submit")
end)()
check(not ok and string.find(why, "no deciders", 1, true), "submit refuses without deciders: " .. tostring(why))
eq(fmOf("Decision/Drafts/Gamma").status, "draft", "unchanged")
put("Decision/Drafts/Gamma", draftText("@" .. ME .. ", @bob"))
ok, why = run("Decision/Drafts/Gamma", "submit")
check(ok, "submit: " .. tostring(why))
ok, why = run("Decision/Drafts/Gamma", "approve")
check(ok, "first approval: " .. tostring(why))
put("Decision/Drafts/Gamma", string.gsub(get("Decision/Drafts/Gamma"), "Body", "Changed body"))
ok, why = run("Decision/Drafts/Gamma", "approve", BOB)
check(ok, "second approval: " .. tostring(why))
eq(fmOf("Decision/Drafts/Gamma").status, "proposed", "the first vote was consumed by the change")
ok, why = run("Decision/Drafts/Gamma", "approve")
check(ok, "the first decider votes again on the new text: " .. tostring(why))
eq(fmOf("Decision/Approved/Gamma").status, "accepted", "accepted on votes of the current text")
clean("Gamma")
'

case_ "order: the first automatic transition that holds fires" '
local always = function() return true end
local wf = {
	states = { a = {}, b = {}, c = {}, d = {} },
	transitions = {
		{ name = "go", from = "a", to = "b" },
		{ name = "toC", from = "b", to = "c", auto = true, when = { always } },
		{ name = "toD", from = "b", to = "d", auto = true, when = { always } },
	},
}
local check1 = ITAM.useWorkflow(wf)
eq(#check1.errors, 0, "errors")
check(#check1.info >= 1 and string.find(table.concat(check1.info, "|"), "toC, toD", 1, true), "the order is reported")
put("Decision/Drafts/OrderT", "---\ntags: dr\nstatus: a\n---\nx\n")
local ok, why = ITAM.run("Decision/Drafts/OrderT", "go")
check(ok, "run: " .. tostring(why))
eq(fmOf("Decision/Drafts/OrderT").status, "c", "only the first fires")
wipe("Decision/Drafts/OrderT")
-- the same state twice in a run
wf.transitions[3] = { name = "back", from = "c", to = "b", auto = true, when = { always } }
ITAM.useWorkflow(wf)
put("Decision/Drafts/OrderT", "---\ntags: dr\nstatus: a\n---\nx\n")
ok, why = ITAM.run("Decision/Drafts/OrderT", "go")
check(not ok and string.find(why, "second time", 1, true), "an automatic transition may not enter a state twice: " .. tostring(why))
eq(fmOf("Decision/Drafts/OrderT").status, "a", "rewound")
wipe("Decision/Drafts/OrderT")
ITAM.useWorkflow(ITAM.workflows.default)
'

case_ "order: a variant that rejects only after everyone voted" '
clean("Delta")
local cond, act = ITAM.cond, ITAM.actions
local wf = {}
for key, value in pairs(ITAM.workflows.default) do wf[key] = value end
wf.transitions = {}
for _, t in ipairs(ITAM.workflows.default.transitions) do
	local copy = {}
	for key, value in pairs(t) do copy[key] = value end
	if t.name == "rejectedFirst" then copy.when = { cond.allVoted("deciders"), cond.anyVote("reject"), cond.noPageInForce } end
	if t.name == "rejected" then copy.when = { cond.allVoted("deciders"), cond.anyVote("reject") } end
	table.insert(wf.transitions, copy)
end
eq(#ITAM.useWorkflow(wf).errors, 0, "variant is valid")
put("Decision/Drafts/Delta", draftText("@" .. ME .. ", @bob"))
local ok, why = run("Decision/Drafts/Delta", "submit")
check(ok, "submit: " .. tostring(why))
ok, why = run("Decision/Drafts/Delta", "reject", BOB)
check(ok, "reject: " .. tostring(why))
eq(fmOf("Decision/Drafts/Delta").status, "proposed", "one objection does not decide yet")
ok, why = run("Decision/Drafts/Delta", "approve")
check(ok, "approve: " .. tostring(why))
eq(get("Decision/Drafts/Delta"), nil, "decided when everyone voted")
clean("Delta")
ITAM.useWorkflow(ITAM.workflows.default)
'

case_ "New Decision: suggested name and id line" '
local plain = ITAM.pagePrefix() .. "Decision/"
local function idLine() return "id: " .. tostring(ITAM.drNextId()) .. "  # the next free number" end
local function use(wf)
	local res = ITAM.useWorkflow(wf)
	eq(#res.errors, 0, "workflow is valid: " .. table.concat(res.errors, ","))
end
ITAM.useWorkflow(nil)
eq(ITAM.drSuggestedName(), plain, "without a workflow")
eq(ITAM.drIdLine(), idLine(), "id line without a workflow")
ITAM.useWorkflow(ITAM.workflows.default)
eq(ITAM.drSuggestedName(), "Decision/Drafts/", "shipped workflow")
eq(ITAM.drAssignsId(), true, "the shipped workflow assigns the id")
eq(ITAM.drIdLine(), "", "no id with the shipped workflow")
-- other folders, and a transition that assigns the id
use({ states = { a = {}, b = { sealed = true, inForce = true } }, transitions = {
	{ name = "go", from = "a", to = "b", actions = { ITAM.actions.assignId } },
	{ name = "edit", from = "b", to = "a", actions = { ITAM.actions.copyToDraft("Mine/Work/") } } } })
eq(ITAM.drSuggestedName(), "Mine/Work/", "workflow with other folders")
eq(ITAM.drIdLine(), "", "no id when the workflow assigns it")
-- no transition assigns the id: the template keeps the line
use({ states = { a = {}, b = { sealed = true, inForce = true } }, transitions = {
	{ name = "edit", from = "b", to = "a", actions = { ITAM.actions.copyToDraft("Mine/Work/") } } } })
eq(ITAM.drSuggestedName(), "Mine/Work/", "other folders, no assignId")
eq(ITAM.drAssignsId(), false, "this workflow assigns no id")
eq(ITAM.drIdLine(), idLine(), "id line with a workflow that has no assignId")
-- an action of the space that calls assignId: found only when it is marked
local wrapped = function(ctx) ITAM.actions.assignId(ctx) end
use({ states = { a = {}, b = { sealed = true, inForce = true } }, transitions = {
	{ name = "go", from = "a", to = "b", actions = { wrapped } } } })
eq(ITAM.drAssignsId(), false, "an unmarked function is not looked into")
eq(ITAM.drIdLine(), idLine(), "id line with an unmarked action")
local marked = ITAM.assigningId(wrapped)
eq(marked, wrapped, "assigningId returns the function")
use({ states = { a = {}, b = { sealed = true, inForce = true } }, transitions = {
	{ name = "go", from = "a", to = "b", actions = { marked } } } })
eq(ITAM.drAssignsId(), true, "a marked action of the space assigns the id")
eq(ITAM.drIdLine(), "", "no id with a marked action of the space")
eq(ITAM.actionLabel(marked), "custom", "the mark gives no label")
local entries = #ITAM.actionInfo
ITAM.assigningId(wrapped)
eq(#ITAM.actionInfo, entries, "marking twice adds no entry")
local described = ITAM.assigningId(ITAM.actions.moveTo("Mine/Ids/"))
eq(#ITAM.actionInfo, entries + 1, "an action that has an entry keeps it (moveTo made one)")
eq(ITAM.infoOfAction(described).kind, "moveTo", "and its kind")
eq(ITAM.infoOfAction(described).folder, "Mine/Ids/", "and what else it had")
use({ states = { a = {}, b = { sealed = true, inForce = true } }, transitions = {
	{ name = "go", from = "a", to = "b", actions = { described } } } })
eq(ITAM.drAssignsId(), true, "a marked action made by a factory assigns the id")
check(not pcall(ITAM.assigningId, "assignId"), "anything but a function is an error")
eq(ITAM.actionLabel(ITAM.actions.assignId), "assignId", "the label of assignId")
-- the draft-making transition has no copyToDraft: not the folder of a later one
use({ states = { a = {}, b = { sealed = true, inForce = true } }, transitions = {
	{ name = "reopen", from = "b", to = "a" },
	{ name = "edit", from = "b", to = "a", actions = { ITAM.actions.copyToDraft("Mine/Work/") } } } })
eq(ITAM.draftMakingFrom("b").name, "reopen", "the first manual transition is the draft-making one")
eq(ITAM.drDraftFolder(), nil, "no folder from a later transition")
eq(ITAM.drSuggestedName(), plain, "the plain name when the draft-making transition names no folder")
-- several states in force: each has its own draft-making transition, the first in the workflow decides
use({ states = { a = {}, b = { sealed = true, inForce = true }, c = { sealed = true, inForce = true } }, transitions = {
	{ name = "editC", from = "c", to = "a" },
	{ name = "laterC", from = "c", to = "a", actions = { ITAM.actions.copyToDraft("Other/C/") } },
	{ name = "editB", from = "b", to = "a", actions = { ITAM.actions.copyToDraft("Mine/Work/") } } } })
eq(ITAM.draftMakingFrom("c").name, "editC", "draft-making transition of c")
eq(ITAM.draftMakingFrom("b").name, "editB", "draft-making transition of b")
eq(ITAM.draftMakingFrom("a"), nil, "none from a state that is not in force")
eq(ITAM.drDraftFolder(), nil, "the first draft-making transition decides, and it names no folder")
ITAM.useWorkflow(ITAM.workflows.default)
'

case_ "accept rewrites the links to the draft; the votes on another decision under vote still count" '
clean("RlA")
clean("RlB")
wipe("RelinkNote")
wipe("RelinkCode")
local A, B, NOTE, CODE = "Decision/Drafts/RlA", "Decision/Drafts/RlB", "RelinkNote", "RelinkCode"
put(A, draftText() .. "See [[Decision/Drafts/RlA]] itself.\n")
local inCode = "In code: `[[Decision/Drafts/RlA]]`\n\n```\n[[Decision/Drafts/RlA]]\n```\n"
put(CODE, inCode)
put(B, draftText("@" .. ME .. ", @bob", "related: \"[[Decision/Drafts/RlA]]\"\n"))
put(NOTE, "See [[Decision/Drafts/RlA|the draft]] and [[Decision/Drafts/RlA#Title]], not [[Decision/Drafts/RlAx]].\n")
local ok, why = run(B, "submit")
check(ok, "submit B: " .. tostring(why))
ok, why = run(B, "approve")
check(ok, "approve B: " .. tostring(why))
eq(fmOf(B).status, "proposed", "B waits for the second vote")
eq(#ITAM.io.validVotes(fmOf(B), get(B)), 1, "one vote counts on B")
local before = get(B)
ok, why = run(A, "submit")
check(ok, "submit A: " .. tostring(why))
ok, why = run(A, "approve")
check(ok, "approve A: " .. tostring(why))
eq(get(A), nil, "A left the drafts")
check(get("Decision/Approved/RlA") ~= nil, "A is accepted")
eq(get(NOTE), "See [[Decision/Approved/RlA|the draft]] and [[Decision/Approved/RlA#Title]], not [[Decision/Drafts/RlAx]].\n", "links in a text, alias and header kept")
eq(get(CODE), inCode, "a link inside code is left as it is")
check(string.find(get("Decision/Approved/RlA"), "See [[Decision/Approved/RlA]] itself.", 1, true) ~= nil, "the link of the page to itself")
eq(ITAM.sealState("Decision/Approved/RlA"), "sealed", "the accepted page is sealed with its rewritten text")
check(get(B) ~= before, "B was rewritten")
check(string.find(get(B), "[[Decision/Approved/RlA]]", 1, true) ~= nil, "the link in the frontmatter of B")
eq(fmOf(B).status, "proposed", "B is still under vote")
eq(ITAM.sealState(B), "sealed", "B is sealed again")
eq(votes(B), 1, "the vote on B is still there")
eq(#ITAM.io.validVotes(fmOf(B), get(B)), 1, "and still counts")
ok, why = run(B, "approve", BOB)
check(ok, "second approval of B: " .. tostring(why))
check(get("Decision/Approved/RlB") ~= nil, "B is accepted with the first vote and the second")
clean("RlA")
clean("RlB")
wipe(NOTE)
wipe(CODE)
'

case_ "relinkText: alias, header and position are kept; code spans and fenced blocks are left alone" '
local function t(label, text, want)
	local got, hit = ITAM.relinkText(text, "D/A", "P/A")
	eq(got, want, label)
	eq(hit, text ~= want, label .. ", changed")
end
t("plain", "x [[D/A]] [[D/A|al]] [[D/A#H]] [[D/Ax]]\n", "x [[P/A]] [[P/A|al]] [[P/A#H]] [[D/Ax]]\n")
t("code span", "a `[[D/A]]` b [[D/A]] ``c ` [[D/A]]`` [[D/A@3]]", "a `[[D/A]]` b [[P/A]] ``c ` [[D/A]]`` [[P/A@3]]")
t("a backtick that is not closed", "a ` b [[D/A]]\n[[D/A]]", "a ` b [[P/A]]\n[[P/A]]")
t("fence", "[[D/A]]\n```lua\n[[D/A]]\n```\n[[D/A]]\n", "[[P/A]]\n```lua\n[[D/A]]\n```\n[[P/A]]\n")
t("tilde fence", "~~~\n[[D/A]]\n```\n[[D/A]]\n~~~\n[[D/A]]", "~~~\n[[D/A]]\n```\n[[D/A]]\n~~~\n[[P/A]]")
t("longer fence", "````\n```\n[[D/A]]\n```\n[[D/A]]\n````\n[[D/A]]\n", "````\n```\n[[D/A]]\n```\n[[D/A]]\n````\n[[P/A]]\n")
t("CRLF", "[[D/A]]\r\n```\r\n[[D/A]]\r\n```\r\n[[D/A]]\r\n", "[[P/A]]\r\n```\r\n[[D/A]]\r\n```\r\n[[P/A]]\r\n")
t("three backticks within a line", "```[[D/A]]``` and [[D/A]]\n[[D/A]]\n", "```[[D/A]]``` and [[P/A]]\n[[P/A]]\n")
t("an escaped backtick", "a \\` [[D/A]] ` [[D/A]]` [[D/A]]", "a \\` [[P/A]] ` [[D/A]]` [[P/A]]")
t("a fence in a list item", "- item\n\n    ```\n    [[D/A]]\n    ```\n- [[D/A]]\n", "- item\n\n    ```\n    [[D/A]]\n    ```\n- [[P/A]]\n")
t("a fence indented by a tab", "\t~~~\n[[D/A]]\n\t~~~\n[[D/A]]\n", "\t~~~\n[[D/A]]\n\t~~~\n[[P/A]]\n")
t("a code span in the alias", "x [[D/A|the `foo` draft]] `[[D/A]]` [[D/A]]", "x [[P/A|the `foo` draft]] `[[D/A]]` [[P/A]]")
t("brackets that are no link", "a [[ b ` [[D/A]] ` c [[D/A]] [[x]y]] [[D/A", "a [[ b ` [[D/A]] ` c [[P/A]] [[x]y]] [[D/A")
t("a code span over two lines", "a `x\n[[D/A]]` [[D/A]]\n", "a `x\n[[D/A]]` [[P/A]]\n")
t("a code span ends with its paragraph", "a ` x\n\n[[D/A]] ` b\n", "a ` x\n\n[[P/A]] ` b\n")
t("a fence in a quote", "> ```\n> [[D/A]]\n> ```\n> [[D/A]]\n", "> ```\n> [[D/A]]\n> ```\n> [[P/A]]\n")
t("a fence in a quote in a quote", "> > ~~~\n> > [[D/A]]\n> > ~~~\n[[D/A]]\n", "> > ~~~\n> > [[D/A]]\n> > ~~~\n[[P/A]]\n")
t("a link over a fence line is none", "[[D/A\n```\n]]\n```\n[[D/A]]\n", "[[D/A\n```\n]]\n```\n[[P/A]]\n")
t("brackets inside a code span over two lines", "a ` [[ b\n[[D/A]] ` [[D/A]]\n", "a ` [[ b\n[[D/A]] ` [[P/A]]\n")
t("a bracket left open does not take the link of the next line", "a `c` [[ b\n[[D/A]]\n", "a `c` [[ b\n[[P/A]]\n")
t("a backtick in a list item does not reach the next item", "- uses ` as a quote\n- see [[D/A]] and `x`\n", "- uses ` as a quote\n- see [[P/A]] and `x`\n")
t("nor from a heading, a table row or a numbered item", "# a ` b\n[[D/A]] ` c\n| ` | [[D/A]] |\n| [[D/A]] ` |\n1. `\n2. [[D/A]] `\n", "# a ` b\n[[P/A]] ` c\n| ` | [[P/A]] |\n| [[P/A]] ` |\n1. `\n2. [[P/A]] `\n")
t("nor out of a quote", "> a `\n[[D/A]] `\n", "> a `\n[[P/A]] `\n")
t("a fence in a quote ends with the quote", "> ```\n> [[D/A]]\n\n[[D/A]]\n", "> ```\n> [[D/A]]\n\n[[P/A]]\n")
t("the lines of the frontmatter on their own", "---\na: \"`\"\nrelated: \"[[D/A]]\"\nb: \"`\"\n---\n[[D/A]] `x\ny` [[D/A]]\n", "---\na: \"`\"\nrelated: \"[[P/A]]\"\nb: \"`\"\n---\n[[P/A]] `x\ny` [[P/A]]\n")
t("a rule ends the paragraph", "a `\n***\n[[D/A]] `\nb `\n---\n[[D/A]] `\nc `\n_ _ _\n[[D/A]] `\n", "a `\n***\n[[P/A]] `\nb `\n---\n[[P/A]] `\nc `\n_ _ _\n[[P/A]] `\n")
t("a line that starts with a tag is no heading", "#tag `x\n[[D/A]]` [[D/A]]\n", "#tag `x\n[[D/A]]` [[P/A]]\n")
t("a first line --- that nothing closes is a rule", "---\n\n```\n[[D/A]]\n```\n`x\n[[D/A]]` [[D/A]]\n", "---\n\n```\n[[D/A]]\n```\n`x\n[[D/A]]` [[P/A]]\n")
t("frontmatter closed by --- and a space", "---\na: \"`\"\nrelated: \"[[D/A]]\"\nb: \"`\"\n--- \nx\n", "---\na: \"`\"\nrelated: \"[[P/A]]\"\nb: \"`\"\n--- \nx\n")
t("frontmatter closed at the end of the text", "----\na: \"`\"\nrelated: \"[[D/A]]\"\nb: \"`\"\n----", "----\na: \"`\"\nrelated: \"[[P/A]]\"\nb: \"`\"\n----")
t("seven # are no heading", "a `x\n####### [[D/A]]` [[D/A]]\n", "a `x\n####### [[D/A]]` [[P/A]]\n")
t("an empty list item is a line of its own", "a `\n-\n[[D/A]] `\n", "a `\n-\n[[P/A]] `\n")
t("nothing to do", "nothing `here`\n", "nothing `here`\n")
t("empty", "", "")
'

case_ "retire rewrites the links of the other decisions; a vote that counted still counts, one that did not does not" '
clean("RlD")
clean("RlC")
clean("RlE")
local D, C, E = "Decision/Drafts/RlD", "Decision/Drafts/RlC", "Decision/Drafts/RlE"
put(D, draftText())
local ok, why = run(D, "submit")
check(ok, "submit D: " .. tostring(why))
ok, why = run(D, "approve")
check(ok, "approve D: " .. tostring(why))
D = "Decision/Approved/RlD"
check(get(D) ~= nil, "D is accepted")
for _, name in ipairs({ C, E }) do
	put(name, draftText("@" .. ME .. ", @bob", "related: \"[[Decision/Approved/RlD]]\"\n"))
	ok, why = run(name, "submit")
	check(ok, "submit " .. name .. ": " .. tostring(why))
	ok, why = run(name, "approve")
	check(ok, "approve " .. name .. ": " .. tostring(why))
end
-- the text of E changes after the vote: that vote no longer counts
put(E, (string.gsub(get(E), "Body", "Another body")))
eq(#ITAM.io.validVotes(fmOf(C), get(C)), 1, "the vote on C counts")
eq(#ITAM.io.validVotes(fmOf(E), get(E)), 0, "the vote on E does not")
-- relink reads the decisions from the index: wait until it holds both links
local indexed, started = false, os.time()
while os.time() - started < 60 do
	local n = 0
	for _, page in ipairs(ITAM.pages("dr")) do
		if (page.name == C or page.name == E) and page.status == "proposed" and page.related ~= nil then n = n + 1 end
	end
	if n == 2 then indexed = true break end
	get(C)
end
check(indexed, "the index holds C and E")
ok, why = run(D, "retire")
check(ok, "retire D: " .. tostring(why))
check(get("Decision/Archive/RlD v1") ~= nil, "D is in the archive")
for _, name in ipairs({ C, E }) do
	check(string.find(get(name), "[[Decision/Archive/RlD v1]]", 1, true) ~= nil, "the link of " .. name)
	eq(fmOf(name).status, "proposed", name .. " is still under vote")
	eq(votes(name), 1, "the vote is still on " .. name)
end
eq(ITAM.sealState(C), "sealed", "C is sealed again")
eq(#ITAM.io.validVotes(fmOf(C), get(C)), 1, "the vote on C still counts")
eq(#ITAM.io.validVotes(fmOf(E), get(E)), 0, "the vote on E still does not")
clean("RlD")
clean("RlC")
clean("RlE")
'

case_ "built-in actions on their own" '
local function single(action, text, name)
	ITAM.useWorkflow({ states = { a = {}, b = { sealed = true } }, transitions = { { name = "go", from = "a", to = "b", actions = { action } } } })
	put(name, text)
	local ok, why = ITAM.run(name, "go")
	ITAM.useWorkflow(ITAM.workflows.default)
	return ok, why
end
local base = "---\ntags: dr\nstatus: a\ndeciders: \"@x, @y\"\ninformed: [\"@z\"]\n---\nx\n"
local ok, why = single(ITAM.actions.assignId, base, "Decision/Drafts/ActT")
check(ok, "assignId: " .. tostring(why))
check(type(fmOf("Decision/Drafts/ActT").id) == "number", "assignId")
ok, why = single(ITAM.actions.requestVotes("deciders"), base, "Decision/Drafts/ActT")
check(ok, "requestVotes: " .. tostring(why))
eq(fmOf("Decision/Drafts/ActT").recipients[2], "@y", "requestVotes")
ok, why = single(ITAM.actions.inform("informed"), base .. "", "Decision/Drafts/ActT")
check(ok, "inform: " .. tostring(why))
eq(fmOf("Decision/Drafts/ActT").recipients[1], "@z", "inform")
ok, why = single(ITAM.actions.moveTo("Decision/Approved/"), base, "Decision/Drafts/ActT")
check(ok, "moveTo: " .. tostring(why))
check(get("Decision/Approved/ActT") ~= nil and get("Decision/Drafts/ActT") == nil, "moveTo")
eq(ITAM.sealState("Decision/Approved/ActT"), "sealed", "the target state seals the moved page")
wipe("Decision/Approved/ActT")
ok, why = single(ITAM.actions.copyToDraft("Decision/Approved/"), base, "Decision/Drafts/ActT")
check(ok, "copyToDraft: " .. tostring(why))
check(get("Decision/Approved/ActT") ~= nil and get("Decision/Drafts/ActT") ~= nil, "copyToDraft keeps the page")
eq(fmOf("Decision/Approved/ActT").status, "b", "copyToDraft sets the status")
wipe("Decision/Approved/ActT")
ok, why = single(ITAM.actions.newVersion, base, "Decision/Drafts/ActT")
check(ok, "newVersion: " .. tostring(why))
eq(fmOf("Decision/Drafts/ActT").version, 2, "newVersion")
ok, why = single(ITAM.actions.deleteDraft { rounds = true }, base, "Decision/Drafts/ActT")
put("Decision/Archive/ActT v1", "x")
check(ok, "deleteDraft: " .. tostring(why))
eq(get("Decision/Drafts/ActT"), nil, "deleteDraft")
wipe("Decision/Archive/ActT v1")
ok, why = single(ITAM.actions.archiveSelf("Decision/Archive/", "rejected"), base, "Decision/Drafts/ActT")
check(ok and fmOf("Decision/Archive/ActT v1").status == "rejected", "archiveSelf: " .. tostring(why))
-- an archive name that is taken by another text is refused, naming the page
put("Decision/Drafts/ActT", base)
put("Decision/Archive/ActT v1", "another page")
ok, why = single(ITAM.actions.archiveSelf("Decision/Archive/", "rejected"), base, "Decision/Drafts/ActT")
check(not ok and string.find(why, "Decision/Archive/ActT v1", 1, true), "a taken archive name is refused: " .. tostring(why))
check(get("Decision/Drafts/ActT") ~= nil, "nothing changed")
wipe("Decision/Drafts/ActT")
wipe("Decision/Archive/ActT v1")
'

case_ "conditions on their own" '
local c = ITAM.cond
local function ctx(fm, me) return { fm = fm, text = "", me = { name = me }, original = "X/Y", page = "X/Y" } end
check(c.isIn("deciders")(ctx({ deciders = "@a, @b" }, "b")), "isIn")
check(not c.isIn("deciders")(ctx({ deciders = "@a, @b" }, "c")), "not in the role")
check(c.isOwner(ctx({ owner = "@a" }, "a")), "isOwner")
check(c.isOwnerOr("deciders")(ctx({ owner = "@a", deciders = "@b" }, "b")), "isOwnerOr")
check(not c.hasDeciders(ctx({ deciders = "" }, "a")), "hasDeciders on empty")
check(c.hasDeciders(ctx({ deciders = "@a" }, "a")), "hasDeciders")
check(not c.quorum("approve")(ctx({ deciders = "" }, "a")), "quorum with no deciders never holds")
check(not c.allVoted("deciders")(ctx({ deciders = "" }, "a")), "allVoted with no deciders never holds")
check(not c.majority("approve")(ctx({ deciders = "" }, "a")), "majority with no deciders never holds")
check(not c.anyVote("reject")(ctx({ deciders = "@a" }, "a")), "anyVote without votes")
check(c.notYetVoted(ctx({ deciders = "@a" }, "a")), "notYetVoted")
'

case_ "rewind: a failing action leaves the space as before" '
clean("RewT")
wipe("Decision/Drafts/RewMade")
local original = draftText()
put("Decision/Drafts/RewT", original)
ITAM.useWorkflow({ states = { a = {}, b = { sealed = true } }, transitions = {
	{ name = "go", from = "a", to = "b", actions = {
		function(ctx) ctx.setFrontmatter(ctx.page, { touched = "yes" }) end,
		function(ctx) ctx.write("Decision/Drafts/RewMade", "new page") end,
		function(ctx) error("boom") end,
	} },
} })
local text = string.gsub(original, "status: draft", "status: a")
put("Decision/Drafts/RewT", text)
local ok, why = ITAM.run("Decision/Drafts/RewT", "go")
check(not ok and string.find(why, "boom", 1, true), "the run fails with the message: " .. tostring(why))
eq(get("Decision/Drafts/RewT"), text, "the page is as before")
eq(get("Decision/Drafts/RewMade"), nil, "the created page is gone")
eq(ITAM.unfinishedJournal(), nil, "the journal is cleared")
eq(ITAM.sealOf("Decision/Drafts/RewT"), nil, "no seal")
ITAM.useWorkflow(ITAM.workflows.default)
clean("RewT")
'

case_ "concurrency: a page changed before the first write is run again, once" '
clean("Conc")
put("Decision/Drafts/Conc", draftText())
local calls = 0
local ok, why = ITAM.run("Decision/Drafts/Conc", "submit", { beforeFirstWrite = function()
	calls = calls + 1
	if calls == 1 then put("Decision/Drafts/Conc", get("Decision/Drafts/Conc") .. "\nAdded meanwhile\n") end
end })
check(ok, "the second round succeeds: " .. tostring(why))
eq(calls, 2, "two rounds")
check(string.find(get("Decision/Drafts/Conc"), "Added meanwhile", 1, true), "the change is kept")
eq(fmOf("Decision/Drafts/Conc").status, "proposed", "submitted")
clean("Conc")
put("Decision/Drafts/Conc", draftText())
calls = 0
ok, why = ITAM.run("Decision/Drafts/Conc", "submit", { beforeFirstWrite = function()
	calls = calls + 1
	put("Decision/Drafts/Conc", get("Decision/Drafts/Conc") .. "\nAgain " .. calls .. "\n")
end })
check(not ok and string.find(why, "changed", 1, true), "it gives up after one retry: " .. tostring(why))
eq(calls, 2, "no third round")
eq(fmOf("Decision/Drafts/Conc").status, "draft", "nothing written")
clean("Conc")
'

case_ "configuration check: each refusal and each piece of information" '
local fn = function() return true end
local function errors(wf) return table.concat(ITAM.checkWorkflow(wf).errors, "|") end
local states = { a = {}, b = {} }
check(string.find(errors({ states = states, transitions = { { name = "t", from = "a", to = "nope" } } }), "unknown state", 1, true), "unknown to")
check(string.find(errors({ states = states, transitions = { { name = "t", from = "nope", to = "a" } } }), "unknown state", 1, true), "unknown from")
check(string.find(errors({ states = states, transitions = { { name = "t", from = "a", to = "b", actions = { "x" } } } }), "not a function", 1, true), "action not a function")
check(string.find(errors({ states = states, transitions = { { name = "t", from = "a", to = "b", when = { 1 } } } }), "not a function", 1, true), "condition not a function")
check(string.find(errors({ states = states, transitions = { { name = "t", from = "a", to = "b", auto = true } } }), "no conditions", 1, true), "automatic without when")
check(string.find(errors({ states = states, transitions = { { name = "t", from = "a", to = "a", auto = true, when = { fn } } } }), "does not change", 1, true), "automatic with to = from")
local info = table.concat(ITAM.checkWorkflow({ states = { a = {}, b = {}, c = {} }, transitions = {
	{ name = "one", from = "a", to = "b", auto = true, when = { fn } },
	{ name = "two", from = "a", to = "b", auto = true, when = { fn } },
	{ name = "lost", from = "c", to = "a" },
} }).info, "|")
check(string.find(info, "State c cannot be reached", 1, true), "unreachable state: " .. info)
check(string.find(info, "lost cannot run", 1, true), "transition nobody can run: " .. info)
check(string.find(info, "one, two", 1, true), "two automatic transitions: " .. info)
-- a refused workflow is not in use, the lifecycle is the configured statuses again
local checked = ITAM.useWorkflow({ states = states, transitions = { { name = "t", from = "a", to = "nope" } } })
check(#checked.errors > 0, "refused")
eq(ITAM.workflow(), nil, "none in use")
local ok, why = ITAM.run("Decision/Drafts/Whatever", "t")
check(not ok, "no run with a refused workflow")
ITAM.useWorkflow(ITAM.workflows.default)
check(ITAM.workflow() ~= nil, "default again")
'

case_ "interrupted journal: offered, and rewound" '
clean("Jour")
local original = draftText()
put("Decision/Drafts/Jour", original)
-- what a run that died after its first write leaves behind
put("Decision/Drafts/Jour", original .. "half done\n")
put("Decision/Drafts/JourMade", "made by the run")
local seals = ITAM.config().dr.seals
put(seals, "# ITAM seals\n\n```yaml\n" .. yaml.stringify({ pages = {}, acks = {}, journal = { run = "x", entries = {
	{ kind = "page", name = "Decision/Drafts/Jour", existed = true, old = original },
	{ kind = "page", name = "Decision/Drafts/JourMade", existed = false },
} } }) .. "```\n")
check(ITAM.unfinishedJournal() ~= nil, "the journal is found")
eq(ITAM.rewind(), 2, "entries replayed")
eq(get("Decision/Drafts/Jour"), original, "the page is back")
eq(get("Decision/Drafts/JourMade"), nil, "the made page is gone")
eq(ITAM.unfinishedJournal(), nil, "journal cleared")
clean("Jour")
'

case_ "roles: @name strings, the @ and the case do not count" '
local list = ITAM.identities("@Anna @ben,@Carla")
eq(#list, 3, "three names")
eq(list[1], "Anna", "without the @, case kept")
eq(#ITAM.identities(nil), 0, "nil is nobody")
eq(#ITAM.identities({ "@a b", "@c" }), 3, "a list of strings")
check(ITAM.sameIdentity("@Anna", "anna"), "same person")
check(not ITAM.sameIdentity("@anna", "ben"), "other person")
local c = ITAM.cond
local function ctx(fm, me) return { fm = fm, text = "", me = { name = me }, original = "X/Y", page = "X/Y" } end
check(c.isIn("deciders")(ctx({ deciders = "@Anna @ben" }, "anna")), "isIn ignores the case")
check(c.isIn("security")(ctx({ security = "@carla" }, "@CARLA")), "any field is a role, also with the @ in the name")
check(not c.isIn("security")(ctx({ deciders = "@carla" }, "carla")), "another role does not count")
check(c.hasRole("security")(ctx({ security = "@carla" }, "x")), "hasRole")
check(not c.hasRole("security")(ctx({}, "x")), "hasRole on empty")
local yamlText = ITAM.setFrontmatter("---\ntags: dr\n---\nx\n", { deciders = "@anna @ben" })
check(string.find(yamlText, "deciders: .@anna @ben.") ~= nil, "written quoted: " .. yamlText)
'

case_ "areas: names and tables, merged across areas and the page; resolve at submit" '
ITAM.realConfig = ITAM.realConfig or ITAM.config
local real = ITAM.realConfig
local AREAS = {
	"knowledge",
	{ name = "infrastructure", deciders = "@anna @ben", informed = "@ops" },
	{ name = "security", deciders = "@Carla @anna", informed = "@ops @audit", security = "@dave" },
}
ITAM.config = function() local c = real() c.dr.areas = AREAS return c end
eq(table.concat(ITAM.areaNames(), ","), "knowledge,infrastructure,security", "names of both forms")
eq(ITAM.hint("areas"), "knowledge, infrastructure, security", "hint")
local fm = { area = { "infrastructure", "security" }, deciders = "@zed @BEN" }
eq(table.concat(ITAM.areaRole(fm, "deciders"), " "), "anna ben Carla", "areas without duplicates")
eq(table.concat(ITAM.areaRole(fm, "informed"), " "), "ops audit", "informed")
eq(#ITAM.areaRole({ area = "knowledge" }, "deciders"), 0, "an area given as a name has no lists")
eq(#ITAM.areaRole({}, "deciders"), 0, "no area")
clean("Epsilon")
put("Decision/Drafts/Epsilon", draftText("@zed @BEN", "area: [infrastructure, security]\n"))
local ok, why = run("Decision/Drafts/Epsilon", "submit")
check(ok, "submit: " .. tostring(why))
local out = fmOf("Decision/Drafts/Epsilon")
eq(out.status, "proposed", "submitted")
eq(out.deciders, "@zed @BEN @anna @Carla", "the list of the page and of the areas is written")
eq(out.recipients[1], "@zed", "the recipients are the resolved deciders")
check(string.find(get("Decision/Drafts/Epsilon"), "# a comment that has to survive", 1, true) ~= nil, "comments survive")
-- a later change of the configuration does not change a running approval
AREAS[2].deciders = "@nobody"
eq(fmOf("Decision/Drafts/Epsilon").deciders, "@zed @BEN @anna @Carla", "stays")
clean("Epsilon")
ITAM.config = real
'

case_ "areas: a custom role is required in the quorum; informed is resolved on accept" '
ITAM.realConfig = ITAM.realConfig or ITAM.config
local real = ITAM.realConfig
ITAM.config = function()
	local c = real()
	c.dr.areas = { { name = "security", security = "@dave", informed = "@ops @audit" } }
	return c
end
local cond, act = ITAM.cond, ITAM.actions
local wf = {}
for key, value in pairs(ITAM.workflows.default) do wf[key] = value end
wf.transitions = {}
for _, t in ipairs(ITAM.workflows.default.transitions) do
	local copy = {}
	for key, value in pairs(t) do copy[key] = value end
	if t.name == "submit" then
		copy.actions = { act.assignId, act.resolve("deciders"), act.resolve("security"), act.requestVotes("deciders") }
	end
	if t.name == "accept" then copy.when = { cond.quorum("approve"), cond.quorum("approve", "security") } end
	table.insert(wf.transitions, copy)
	if t.name == "reject" then
		table.insert(wf.transitions, { name = "approveSecurity", from = "proposed", to = "proposed",
			when = { cond.isIn("security"), cond.notYetVoted }, actions = { act.vote("approve") } })
	end
end
eq(#ITAM.useWorkflow(wf).errors, 0, "variant is valid")
clean("Zeta")
put("Decision/Drafts/Zeta", draftText(nil, "area: security\n"))
local ok, why = run("Decision/Drafts/Zeta", "submit")
check(ok, "submit: " .. tostring(why))
eq(fmOf("Decision/Drafts/Zeta").security, "@dave", "the custom role is written")
ok, why = run("Decision/Drafts/Zeta", "approve")
check(ok, "approve: " .. tostring(why))
eq(fmOf("Decision/Drafts/Zeta").status, "proposed", "the deciders alone are not enough")
ok, why = run("Decision/Drafts/Zeta", "approve", { name = "dave" })
check(not ok, "dave is no decider")
ok, why = run("Decision/Drafts/Zeta", "approveSecurity", { name = "Dave" })
check(ok, "approveSecurity: " .. tostring(why))
local done = fmOf("Decision/Approved/Zeta")
check(done ~= nil, "accepted and moved")
if done then
	eq(done.status, "accepted", "accepted")
	eq(done.informed, "@ops @audit", "informed is resolved from the area")
	eq(done.recipients[2], "@audit", "and informed")
end
clean("Zeta")
ITAM.config = real
ITAM.useWorkflow(ITAM.workflows.default)
'

case_ "areas: a configuration without area tables behaves as before" '
ITAM.realConfig = ITAM.realConfig or ITAM.config
local real = ITAM.realConfig
ITAM.config = function() local c = real() c.dr.areas = { "infrastructure", "knowledge" } return c end
eq(table.concat(ITAM.areaNames(), ","), "infrastructure,knowledge", "names")
eq(ITAM.hint("areas"), "infrastructure, knowledge", "hint")
eq(#ITAM.areaRole({ area = { "infrastructure" } }, "deciders"), 0, "no role lists")
clean("Eta")
put("Decision/Drafts/Eta", draftText("@" .. ME, "area: infrastructure\n"))
local ok, why = run("Decision/Drafts/Eta", "submit")
check(ok, "submit: " .. tostring(why))
eq(fmOf("Decision/Drafts/Eta").deciders, "@" .. ME, "deciders as they were")
clean("Eta")
ITAM.config = real
'

case_ "bar: state, seal, roles, votes so far and the buttons with their reasons" '
clean("Qd")
local name = "Decision/Drafts/Qd"
put(name, draftText("@" .. ME .. " @bob"))
local m = ITAM.bar.model(name)
eq(m.state, "draft", "draft")
eq(m.seal, "unsealed", "a draft is not sealed")
eq(m.version, 1, "version")
local submit = nil
for _, b in ipairs(m.buttons) do if b.name == "submit" then submit = b end end
check(submit and submit.ok, "submit is offered")
eq(ITAM.bar.model("Decision/Drafts/NoSuchPage"), nil, "no model for a missing page")
local ok, why = run(name, "submit")
check(ok, "submit: " .. tostring(why))
m = ITAM.bar.model(name)
eq(m.state, "proposed", "proposed")
eq(m.seal, "sealed", "sealed")
eq(m.progress and m.progress.text, "0 of 2", "no vote yet")
eq(m.roles[1] and m.roles[1].role, "deciders", "the role comes from the workflow")
eq(m.roles[1] and #m.roles[1].people, 2, "the deciders resolved")
ok, why = run(name, "approve")
check(ok, "approve: " .. tostring(why))
m = ITAM.bar.model(name)
eq(m.progress.text, "1 of 2", "one vote")
local approve = nil
for _, b in ipairs(m.buttons) do if b.name == "approve" then approve = b end end
check(approve == nil, "approve is hidden for the person who voted")
local avail = nil
for _, b in ipairs(ITAM.available(name)) do if b.name == "approve" then avail = b end end
check(avail and not avail.ok and avail.hidden and string.find(avail.reason or "", "voted", 1, true), "approve is hidden, with its reason")
local html = ITAM.bar.render(name).outerHTML
check(string.find(html, "1 of 2 voted", 1, true), "the progress stays: " .. html)
check(not string.find(html, "approve", 1, true), "no vote button once voted: " .. html)
check(not string.find(ITAM.bar.render("Decision/Drafts/NoSuchPage").outerHTML, "button", 1, true), "an empty bar for another page")
clean("Qd")
'

case_ "typing: a page in approval gets its sealed text back; bar runs and reloads do not call invoke" '
ITAM.bar.quiet = true
local invoke0 = ITAM.bar.invoke
local asked = 0
ITAM.bar.invoke = function(...)
	asked = asked + 1
	return invoke0(...)
end
local function pause(ms)
	js.window.eval("new Promise(function (r) { setTimeout(r, " .. ms .. "); })")
end
local function open(name)
	editor.navigate(name)
	for _ = 1, 40 do
		if editor.getCurrentPage() == name then break end
		pause(250)
	end
	pause(500)
end
clean("Qa")
clean("Qb")
local name = "Decision/Drafts/Qa"
put(name, draftText("@" .. ME .. " @bob"))
local ok, why = run(name, "submit")
check(ok, "submit: " .. tostring(why))
open(name)
ITAM.bar.load(name)
local kept = ITAM.bar.kept()
check(kept and kept.verified, "the sealed text is kept in memory")
-- a vote through the open page
ok, why = run(name, "approve")
check(ok, "approve: " .. tostring(why))
local sealed = editor.getText()
eq(ITAM.bar.kept().text, sealed, "the text in memory is the text sealed after the vote")
check(string.find(sealed, "approvals", 1, true), "the vote is in the open page")
editor.replaceRange(#sealed, #sealed, "TYPED")
check(ITAM.bar.needsQuestion(name, editor.getText()), "a change asks")
ITAM.bar.modified()
eq(asked, 0, "no draft-making transition from proposed: invoke is not called")
eq(editor.getText(), sealed, "the text as sealed after the vote is back")
eq(ITAM.sealState(name), "sealed", "sealed again")
-- SilverBullet reloads the page with a text that has been sealed elsewhere: no question
local reloaded = sealed .. "ELSEWHERE"
editor.replaceRange(#sealed, #sealed, "ELSEWHERE")
ITAM.seal(name)
ITAM.bar.modified()
eq(asked, 0, "a reloaded sealed text does not call invoke")
eq(ITAM.bar.kept().text, editor.getText(), "and becomes the text in memory")
-- a transition from the bar does not ask
local other = "Decision/Drafts/Qb"
put(other, draftText("@" .. ME .. " @bob"))
ok, why = run(other, "submit")
check(ok, "submit Qb: " .. tostring(why))
open(other)
ITAM.bar.load(other)
ok, why = ITAM.bar.invoke(other, "approve")
check(ok, "approve from the bar: " .. tostring(why))
ITAM.bar.modified()
eq(asked, 1, "after the bar run (one call) the handler calls invoke no more")
eq(ITAM.bar.kept().text, editor.getText(), "the text in memory follows the run")
ITAM.bar.invoke = invoke0
ITAM.bar.quiet = false
clean("Qa")
clean("Qb")
'

case_ "confirm: asked after the conditions, No changes nothing, forms of confirm, the check" '
ITAM.bar.quiet = true
local confirm0 = ITAM.bar.confirm
local asked, question, answer = 0, nil, false
ITAM.bar.confirm = function(q) asked = asked + 1 question = q return answer end
clean("Cf")
local name = "Decision/Approved/Cf"
put(name, "---\ntags: dr\nstatus: accepted\nversion: 1\nowner: \"@" .. ME .. "\"\ndeciders: \"@" .. ME .. "\"\n---\n# Title\n\nBody\n")
ITAM.seal(name)
local before = yaml.stringify(ITAM.io.readSeals())
-- No: nothing runs
local ok, why = ITAM.bar.invoke(name, "retire")
check(not ok, "No refuses the run")
eq(asked, 1, "retire asks once")
check(question and string.find(question, "Retire this decision", 1, true), "the configured question: " .. tostring(question))
check(get(name) ~= nil, "the page stays in Approved")
eq(get("Decision/Archive/Cf v1"), nil, "no archive page")
eq(yaml.stringify(ITAM.io.readSeals()), before, "the seals page is unchanged")
-- Yes: as before
answer = true
ok, why = ITAM.bar.invoke(name, "retire")
check(ok, "retire after Yes: " .. tostring(why))
eq(get(name), nil, "the page left Approved")
check(get("Decision/Archive/Cf v1") ~= nil, "the archive page exists")
clean("Cf")
-- an open draft: blocked, no question (the picker is a stand-in that cancels)
put(name, "---\ntags: dr\nstatus: accepted\nversion: 1\nowner: \"@" .. ME .. "\"\ndeciders: \"@" .. ME .. "\"\n---\n# Title\n")
ITAM.seal(name)
put("Decision/Drafts/Cf", draftText())
asked = 0
local pick0 = ITAM.bar.pick
ITAM.bar.pick = function(spec) return nil end
ok, why = ITAM.bar.invoke(name, "retire")
ITAM.bar.pick = pick0
check(not ok and string.find(tostring(why), "open as a draft", 1, true), "refused with its reason: " .. tostring(why))
eq(asked, 0, "a refused transition does not ask")
clean("Cf")
-- the forms of confirm
local function variant(confirm)
	local wf = { states = { a = {}, b = {} }, transitions = { { name = "go", from = "a", to = "b", confirm = confirm } } }
	check(#ITAM.useWorkflow(wf).errors == 0, "variant is valid")
	put("Decision/Drafts/Cf", "---\ntags: dr\nstatus: a\n---\nBody\n")
	asked, question, answer = 0, nil, false
	local q = ITAM.available("Decision/Drafts/Cf")[1].question
	ITAM.bar.invoke("Decision/Drafts/Cf", "go")
	wipe("Decision/Drafts/Cf")
	return q
end
eq(variant(nil), nil, "no confirm: no question")
eq(asked, 0, "no confirm: stand-in not called")
eq(variant(false), nil, "confirm = false: no question")
eq(variant(true), "go \"Cf\"?", "confirm = true: the generic question")
eq(question, "go \"Cf\"?", "the stand-in gets the generic question")
eq(variant("Really?"), "Really?", "a string is the question")
eq(question, "Really?", "the stand-in gets the string")
eq(variant(function(ctx) return "Page " .. ctx.page .. "?" end), "Page Decision/Drafts/Cf?", "a function gets ctx")
eq(question, "Page Decision/Drafts/Cf?", "the stand-in gets the function question")
eq(variant(function(ctx) return nil end), nil, "a function returning nil: no question")
eq(asked, 0, "nil question: stand-in not called")
-- the check
local function errors(wf) return table.concat(ITAM.checkWorkflow(wf).errors, "|") end
local states = { a = {}, b = {} }
check(string.find(errors({ states = states, transitions = { { name = "t", from = "a", to = "b", confirm = 42 } } }), "confirm", 1, true), "confirm = 42 is refused")
check(string.find(errors({ states = states, transitions = { { name = "t", from = "a", to = "b", auto = true, confirm = true, when = { function() return true end } } } }), "nobody to ask", 1, true), "confirm on an automatic transition is refused")
ITAM.useWorkflow(ITAM.workflows.default)
ITAM.bar.confirm = confirm0
ITAM.bar.quiet = false
clean("Cf")
'

case_ "confirm picker, hidden and blocked transitions" '
ITAM.bar.quiet = true
local confirm0, pick0, go0 = ITAM.bar.confirm, ITAM.bar.pick, ITAM.bar.go
-- confirmOptions: Cancel first
local spec = ITAM.bar.confirmOptions("Retire this decision?", "Decision/Approved/Pk", "retire")
eq(spec.label, "Retire \"Pk\"?", "the label is the generic question")
eq(spec.help, "Retire this decision?", "the help text is the configured question")
eq(spec.options[1].name, "Cancel", "Cancel first")
eq(spec.options[2].name, "Retire", "then the transition, by its label")
eq(spec.options[2].transition, "retire", "and its id")
check(spec.options[1].orderId < spec.options[2].orderId, "Cancel has the lower orderId")
-- the default confirm: only the transition option runs it
local picked = nil
ITAM.bar.pick = function(s) return picked end
picked = { name = "Cancel" }
eq(ITAM.bar.confirm("Q?", "retire", "Decision/Approved/Pk"), false, "Cancel does not confirm")
picked = nil
eq(ITAM.bar.confirm("Q?", "retire", "Decision/Approved/Pk"), false, "Escape does not confirm")
picked = { name = "Retire", transition = "retire" }
eq(ITAM.bar.confirm("Q?", "retire", "Decision/Approved/Pk"), true, "the transition option confirms")
-- retire through invoke: Cancel runs nothing, the transition runs it
clean("Pk")
local name = "Decision/Approved/Pk"
put(name, "---\ntags: dr\nstatus: accepted\nversion: 1\nowner: \"@" .. ME .. "\"\ndeciders: \"@" .. ME .. "\"\n---\n# Title\n\nBody\n")
ITAM.seal(name)
local before = yaml.stringify(ITAM.io.readSeals())
picked = { name = "Cancel" }
local ok, why = ITAM.bar.invoke(name, "retire")
check(not ok, "Cancel: nothing runs")
check(get(name) ~= nil and get("Decision/Archive/Pk v1") == nil, "Cancel: nothing written")
eq(yaml.stringify(ITAM.io.readSeals()), before, "Cancel: seals unchanged")
-- bob is neither owner nor decider: modify and retire are hidden
local hidden = {}
for _, b in ipairs(ITAM.available(name, { me = BOB })) do hidden[b.name] = b.hidden end
eq(hidden.modify, true, "modify is hidden for bob")
eq(hidden.retire, true, "retire is hidden for bob")
picked = { name = "Retire", transition = "retire" }
ok, why = ITAM.bar.invoke(name, "retire")
check(ok, "retire after picking it: " .. tostring(why))
clean("Pk")
-- the owner with an open draft: modify and retire are blocked, with the offer
put(name, "---\ntags: dr\nstatus: accepted\nversion: 1\nowner: \"@" .. ME .. "\"\ndeciders: \"@" .. ME .. "\"\n---\n# Title\n\nBody\n")
ITAM.seal(name)
put("Decision/Drafts/Pk", draftText())
local blocked = {}
for _, b in ipairs(ITAM.available(name)) do blocked[b.name] = b end
for _, which in ipairs({ "modify", "retire" }) do
	local b = blocked[which]
	check(b and not b.ok and not b.hidden, which .. " is blocked, not hidden")
	check(b and string.find(b.reason or "", "make the change there, or delete the draft first", 1, true), which .. " reason says what to do: " .. tostring(b and b.reason))
	eq(b and b.offer and b.offer.name, "Continue working on version 1", which .. " offer")
	eq(b and b.offer and b.offer.page, "Decision/Drafts/Pk", which .. " offer names the draft")
end
local html = ITAM.bar.render(name).outerHTML
check(not string.find(html, "disabled", 1, true), "blocked buttons are drawn, not disabled: " .. html)
check(string.find(html, "Continue working on version 1", 1, true), "the offer is the button: " .. html)
check(blocked.modify.asOffer and not blocked.retire.asOffer, "only the first of two offering the same page is the offer button")
local model = ITAM.bar.model(name)
local mbuttons = {}
for _, b in ipairs(model.buttons) do mbuttons[b.name] = b end
check(mbuttons.modify and mbuttons.modify.asOffer, "the bar model: modify is the offer button")
check(mbuttons.retire and not mbuttons.retire.asOffer and not mbuttons.retire.ok, "the bar model: retire is blocked, muted")
check(string.find(html, "opacity:0.5", 1, true), "retire is muted")
check(not string.find(html, "danger", 1, true), "no danger style on the bar")
-- a click on the offer button: opens the draft directly, nothing is written, no picker
local seen, went = nil, nil
ITAM.bar.go = function(page) went = page end
ITAM.bar.pick = function(s) seen = s return { name = "Cancel" } end
local textBefore, sealsBefore = get(name), yaml.stringify(ITAM.io.readSeals())
local rendered = ITAM.bar.render(name)
local domButtons = rendered.querySelectorAll("button")
for i = 1, domButtons.length do
	if string.find(domButtons[i].textContent, "Continue working", 1, true) then domButtons[i].click() end
end
eq(seen, nil, "no picker for the offer button")
eq(went, "Decision/Drafts/Pk", "ITAM.bar.go gets the draft")
eq(get(name), textBefore, "nothing written to the page")
eq(yaml.stringify(ITAM.io.readSeals()), sealsBefore, "nothing written to the seals")
-- the command (invoke) on blocked modify: the picker, offer first, not a direct go
went = nil
ok, why = ITAM.bar.invoke(name, "modify")
check(not ok, "blocked modify does not run")
eq(seen and seen.label, "Modify is not possible yet", "the command shows the blocked picker")
eq(seen and seen.options[1].name, "Continue working on version 1", "the offer is first")
eq(went, nil, "Cancel: go is not called")
ITAM.bar.pick = function(s) return { name = "Continue working on version 1" } end
ITAM.bar.invoke(name, "modify")
eq(went, "Decision/Drafts/Pk", "picking the offer opens the draft")
eq(get(name), textBefore, "still nothing written to the page")
-- a click on muted retire: the blocked picker, offer first, then Cancel
went = nil
ITAM.bar.pick = function(s) seen = s return { name = "Cancel" } end
ITAM.bar.invoke(name, "retire")
eq(seen and seen.label, "Retire is not possible yet", "the label of the blocked picker")
check(seen and string.find(seen.help or "", "open as a draft", 1, true), "the help text is the reason")
eq(seen and seen.options[1].name, "Continue working on version 1", "the offer comes first")
eq(seen and seen.options[2].name, "Cancel", "then Cancel")
eq(went, nil, "Cancel: nothing happens")
clean("Pk")
-- a state condition first and a person condition second, the person condition failing: hidden
local function plain(conditions)
	local wf = { states = { a = {}, b = {} }, transitions = { { name = "go", from = "a", to = "b", when = conditions } } }
	check(#ITAM.useWorkflow(wf).errors == 0, "custom workflow is valid")
	put("Decision/Drafts/Pk", "---\ntags: dr\nstatus: a\n---\nBody\n")
	local entry = ITAM.available("Decision/Drafts/Pk")[1]
	wipe("Decision/Drafts/Pk")
	return entry
end
local stateFails = function(ctx) return false, "State is wrong." end
local personFails = function(ctx) return false, "Not you.", { person = true } end
local e = plain({ stateFails, personFails })
check(e and e.hidden and not e.ok, "the person condition hides the transition, whatever the order")
eq(e and e.reason, "State is wrong.", "the first reason is kept")
e = plain({ personFails, stateFails })
check(e and e.hidden, "the same in the other order")
e = plain({ function(ctx) return false, "Do X first.", { offer = { name = "Open X", page = "X" } } end })
check(e and not e.ok and not e.hidden, "a custom offer is blocked, not hidden")
eq(e and e.offer and e.offer.name, "Open X", "the custom offer")
eq(e and e.offer and e.offer.page, "X", "the custom offer page")
-- typing runs the button code: the draft-making transition is blocked by a custom offer, typing opens the offer
local offering = function(ctx) return false, "Do X first.", { offer = { name = "Open X", page = "X" } } end
local ofwf = { states = { a = { sealed = true, inForce = true }, b = {} }, transitions = {
	{ name = "change", from = "a", to = "b", when = { offering } },
	{ name = "change2", from = "a", to = "b", when = { offering } },
} }
check(#ITAM.useWorkflow(ofwf).errors == 0, "offer workflow is valid")
put("Decision/Drafts/Pk", "---\ntags: dr\nstatus: a\n---\nBody\n")
eq(ITAM.bar.draftMaking(get("Decision/Drafts/Pk")).name, "change", "the first manual transition to an unsealed state")
local offerEntries = ITAM.available("Decision/Drafts/Pk")
check(offerEntries[1].asOffer and not offerEntries[2].asOffer, "the same page offered twice: one offer button")
wipe("Decision/Drafts/Pk")
-- destructive: always asks, the marks, the check, the bar style, escaping
local function dvariant(confirm)
	local wf = { states = { a = {}, b = {} }, transitions = { { name = "go", from = "a", to = "b", destructive = true, confirm = confirm } } }
	check(#ITAM.useWorkflow(wf).errors == 0, "destructive variant is valid")
	put("Decision/Drafts/Pk", "---\ntags: dr\nstatus: a\n---\nBody\n")
	local entry = ITAM.available("Decision/Drafts/Pk")[1]
	local q, d = entry.question, entry.destructive
	local html = ITAM.bar.render("Decision/Drafts/Pk").outerHTML
	wipe("Decision/Drafts/Pk")
	return q, d, html
end
local q, d, bhtml = dvariant(nil)
eq(q, "go \"Pk\"?", "destructive without confirm: the generic question")
eq(d, true, "destructive is reported")
check(not string.find(bhtml, "danger", 1, true), "the destructive button has no danger style")
eq(dvariant("Sure?"), "Sure?", "destructive with a string: that text")
eq(dvariant(function(ctx) return nil end), "go \"Pk\"?", "destructive with a function returning nil: the generic question")
local dspec = ITAM.bar.confirmOptions("Q?", "Decision/Approved/Pk", "go", true)
check(not string.find(dspec.label, "⚠", 1, true), "destructive: the label has no warning sign")
eq(dspec.options[1].name, "Cancel", "destructive: Cancel first")
check(dspec.options[1].orderId < dspec.options[2].orderId, "destructive: Cancel has the lower orderId")
eq(dspec.options[2].name, "go", "destructive: the name stays the transition")
eq(dspec.options[2].prefix, "⚠ ", "destructive: the option has the prefix")
check(dspec.options[2].hint == nil and dspec.options[2].cssClass == nil, "destructive: no chip, no class")
local plainSpec = ITAM.bar.confirmOptions("Q?", "Decision/Approved/Pk", "go")
check(plainSpec.options[2].prefix == nil, "a plain transition has no prefix")
local _, _, phtml = (function()
	local wf = { states = { a = {}, b = {} }, transitions = { { name = "go", from = "a", to = "b" } } }
	ITAM.useWorkflow(wf)
	put("Decision/Drafts/Pk", "---\ntags: dr\nstatus: a\n---\nBody\n")
	local h = ITAM.bar.render("Decision/Drafts/Pk").outerHTML
	wipe("Decision/Drafts/Pk")
	return nil, nil, h
end)()
check(string.find(phtml, "go", 1, true) and not string.find(phtml, "danger", 1, true), "a plain button has no danger style")
eq(ITAM.bar.confirmOptions("a <b>x</b> & y", "P", "go").help, "a &lt;b&gt;x&lt;/b&gt; &amp; y", "the confirm help text is escaped")
eq(ITAM.bar.blockedOptions({ name = "go", reason = "open as <b>X</b>" }).help, "open as &lt;b&gt;X&lt;/b&gt;", "the blocked help text is escaped")
-- Cancel on the default retire: nothing runs
ITAM.useWorkflow(ITAM.workflows.default)
local rname = "Decision/Approved/Pk"
put(rname, "---\ntags: dr\nstatus: accepted\nversion: 1\nowner: \"@" .. ME .. "\"\ndeciders: \"@" .. ME .. "\"\n---\n# Title\n")
ITAM.seal(rname)
local rs = yaml.stringify(ITAM.io.readSeals())
local rseen = nil
ITAM.bar.pick = function(s) rseen = s return { name = "Cancel" } end
local rok = ITAM.bar.invoke(rname, "retire")
check(not rok and get(rname) ~= nil and yaml.stringify(ITAM.io.readSeals()) == rs, "destructive retire: Cancel writes nothing")
check(rseen and rseen.options[2].name == "Retire" and rseen.options[2].transition == "retire" and rseen.options[2].prefix == "⚠ " and not string.find(rseen.label, "⚠", 1, true), "retire is destructive: prefix on its option")
-- the check
local function errors(wf) return table.concat(ITAM.checkWorkflow(wf).errors, "|") end
local st = { a = {}, b = {} }
check(string.find(errors({ states = st, transitions = { { name = "t", from = "a", to = "b", destructive = "yes" } } }), "destructive", 1, true), "destructive = yes is refused")
check(string.find(errors({ states = st, transitions = { { name = "t", from = "a", to = "b", auto = true, destructive = true, when = { function() return true end } } } }), "nobody to ask", 1, true), "destructive on an automatic transition is refused")
check(string.find(errors({ states = st, transitions = { { name = "t", from = "a", to = "b", destructive = true, confirm = false } } }), "contradicts", 1, true), "destructive with confirm = false is refused")
ITAM.useWorkflow(ITAM.workflows.default)
ITAM.bar.confirm, ITAM.bar.pick, ITAM.bar.go = confirm0, pick0, go0
ITAM.bar.quiet = false
clean("Pk")
'

case_ "typing: the first change calls invoke with the draft-making transition" '
ITAM.bar.quiet = true
local went = nil
local go0, invoke0, confirm0 = ITAM.bar.go, ITAM.bar.invoke, ITAM.bar.confirm
ITAM.bar.go = function(page) went = page end
local calls, question, answer = {}, nil, false
ITAM.bar.invoke = function(n, t, opts)
	table.insert(calls, { name = n, transition = t, change = opts and opts.change })
	return invoke0(n, t, opts)
end
ITAM.bar.confirm = function(q) question = q return answer end
local pick0 = ITAM.bar.pick
local picked, pickAnswer, textAtPick = nil, nil, nil
ITAM.bar.pick = function(s)
	picked, textAtPick = s, editor.getText()
	return pickAnswer
end
local function pause(ms)
	js.window.eval("new Promise(function (r) { setTimeout(r, " .. ms .. "); })")
end
local function open(name)
	editor.navigate(name)
	for _ = 1, 40 do
		if editor.getCurrentPage() == name then break end
		pause(250)
	end
	pause(500)
end
clean("Qc")
local name = "Decision/Approved/Qc"
local base = "---\ntags: dr\nstatus: accepted\nversion: 3\nowner: \"@" .. ME .. "\"\ndeciders: \"@" .. ME .. "\"\n---\n# Title\n\nBody\n"
put(name, base)
ITAM.seal(name)
local asDraft = string.gsub(base, "accepted", "draft")
local asNext = string.gsub(asDraft, "version: 3", "version: 4")
put("Decision/Drafts/Qc", asNext)
open(name)
ITAM.bar.load(name)
check(ITAM.bar.kept() and ITAM.bar.kept().verified, "kept")
local text = editor.getText()
editor.replaceRange(#text, #text, "CHANGE\n")
local draftBefore = get("Decision/Drafts/Qc")
ITAM.bar.modified()
eq(#calls, 1, "the first change calls invoke once")
eq(calls[1] and calls[1].transition, "modify", "with the draft-making transition")
check(calls[1] and calls[1].change and string.find(calls[1].change, "CHANGE", 1, true), "with the change")
eq(picked and picked.label, "Modify is not possible yet", "the blocked picker is asked")
eq(picked and picked.options[1].name, "Continue working on version 4", "the offer is first")
eq(textAtPick, base, "the sealed text is back before the picker is asked")
eq(went, nil, "Cancel (nil): the editor stays")
eq(question, nil, "no confirmation for a blocked transition")
eq(editor.getText(), base, "the page has its sealed text back")
eq(get("Decision/Drafts/Qc"), draftBefore, "nothing is written to the draft")
-- the offer picked: the draft is opened, nothing is written
ITAM.bar.load(name)
text = editor.getText()
editor.replaceRange(#text, #text, "CHANGE\n")
pickAnswer = { name = "Continue working on version 4" }
ITAM.bar.modified()
eq(went, "Decision/Drafts/Qc", "the offer picked: the draft is opened")
eq(editor.getText(), base, "the sealed text stays back")
eq(get("Decision/Drafts/Qc"), draftBefore, "nothing is written to the draft either way")
pickAnswer, went = nil, nil
-- without the draft, modify asks (version 3 -> 4); Cancel puts the sealed text back
wipe("Decision/Drafts/Qc")
went, calls = nil, {}
ITAM.bar.load(name)
text = editor.getText()
local at = string.find(text, "status: accepted", 1, true) - 1
editor.replaceRange(at, at, "note: hello\n")
text = editor.getText()
editor.replaceRange(#text, #text, "CHANGE\n")
ITAM.bar.modified()
eq(question, "Start version 4 as a draft? This version stays in force.", "modify asks with the next version")
eq(editor.getText(), base, "Cancel: the sealed text is back")
eq(get("Decision/Drafts/Qc"), nil, "Cancel: there is no draft")
eq(went, nil, "Cancel: the editor stays")
-- the same change, modify picked: the draft holds the change
answer = true
ITAM.bar.load(name)
text = editor.getText()
at = string.find(text, "status: accepted", 1, true) - 1
editor.replaceRange(at, at, "note: hello\n")
text = editor.getText()
editor.replaceRange(#text, #text, "CHANGE\n")
ITAM.bar.modified()
eq(went, "Decision/Drafts/Qc", "the new draft is opened")
local draft = get("Decision/Drafts/Qc")
check(draft ~= nil, "the draft exists")
if draft then
	check(string.find(draft, "CHANGE", 1, true), "the change is in the draft")
	local fm = fmOf("Decision/Drafts/Qc")
	eq(fm.note, "hello", "the frontmatter change is in the draft")
	eq(fm.status, "draft", "draft state")
	eq(fm.version, 4, "new version")
end
eq(editor.getText(), base, "the sealed page has its text back")
eq(ITAM.sealState(name), "sealed", "and is still sealed")
-- modify hidden for the person (owner and deciders are bob): the sealed text is back, no draft
clean("Qc")
clean("Qd")
local others = string.gsub(base, "@" .. ME, "@bob")
local nameOthers = "Decision/Approved/Qd"
put(nameOthers, others)
ITAM.seal(nameOthers)
open(nameOthers)
ITAM.bar.load(nameOthers)
local sealedOthers = editor.getText()
went, calls = nil, {}
editor.replaceRange(#sealedOthers, #sealedOthers, "CHANGE\n")
ITAM.bar.modified()
eq(#calls, 1, "hidden: invoke is called")
eq(editor.getText(), sealedOthers, "hidden: the sealed text is back")
eq(get("Decision/Drafts/Qd"), nil, "hidden: no draft")
-- the notification of a person who is neither owner nor decider: no "add yourself"
local flash0, flashed = editor.flashNotification, {}
editor.flashNotification = function(message) flashed[#flashed + 1] = tostring(message) end
went, calls = nil, {}
editor.replaceRange(#sealedOthers, #sealedOthers, "CHANGE\n")
ITAM.bar.modified()
ITAM.bar.invoke(nameOthers, "retire")
editor.flashNotification = flash0
eq(#flashed, 2, "hidden: typing and the command each notify")
for _, m in ipairs(flashed) do
	check(string.find(m, "ask one of them.", 1, true), "notification says to ask: " .. m)
	check(not string.find(m, "add yourself", 1, true), "notification has no add yourself: " .. m)
end
ITAM.bar.go, ITAM.bar.invoke, ITAM.bar.confirm, ITAM.bar.pick = go0, invoke0, confirm0, pick0
ITAM.bar.quiet = false
clean("Qc")
clean("Qd")
'

case_ "typing: a change made while a question is open is not kept" '
ITAM.bar.quiet = true
local go0, confirm0, pick0 = ITAM.bar.go, ITAM.bar.confirm, ITAM.bar.pick
ITAM.bar.go = function(page) end
local function pause(ms)
	js.window.eval("new Promise(function (r) { setTimeout(r, " .. ms .. "); })")
end
local function open(name)
	editor.navigate(name)
	for _ = 1, 40 do
		if editor.getCurrentPage() == name then break end
		pause(250)
	end
	pause(500)
end
local function typeMore()
	local t = editor.getText()
	editor.replaceRange(#t, #t, "X")
end
clean("Qe")
local name = "Decision/Approved/Qe"
local base = "---\ntags: dr\nstatus: accepted\nversion: 3\nowner: \"@" .. ME .. "\"\ndeciders: \"@" .. ME .. "\"\n---\n# Title\n\nBody\n"
put(name, base)
ITAM.seal(name)
put("Decision/Drafts/Qe", string.gsub(string.gsub(base, "accepted", "draft"), "version: 3", "version: 4"))
open(name)
ITAM.bar.load(name)
-- blocked picker: a second change while it is open
local t = editor.getText()
editor.replaceRange(#t, #t, "CHANGE\n")
ITAM.bar.pick = function(s)
	typeMore()
	ITAM.bar.modified() -- busy: returns at once
	return nil
end
ITAM.bar.modified()
eq(editor.getText(), base, "blocked: the page has its sealed text after Escape")
check(ITAM.bar.kept() and ITAM.bar.kept().verified, "blocked: verified stays true")
eq(ITAM.sealState(name), "sealed", "blocked: the seal still matches")
t = editor.getText()
editor.replaceRange(#t, #t, "AGAIN\n")
local asked = false
ITAM.bar.pick = function(s) asked = true return nil end
ITAM.bar.modified()
check(asked, "a third change asks again")
-- allowed modify: Cancel
wipe("Decision/Drafts/Qe")
ITAM.bar.load(name)
t = editor.getText()
editor.replaceRange(#t, #t, "CHANGE\n")
ITAM.bar.confirm = function() typeMore() ITAM.bar.modified() return false end
ITAM.bar.modified()
eq(editor.getText(), base, "Cancel: the page has its sealed text")
eq(ITAM.sealState(name), "sealed", "Cancel: still sealed")
-- allowed modify: picked
ITAM.bar.load(name)
t = editor.getText()
editor.replaceRange(#t, #t, "CHANGE\n")
ITAM.bar.confirm = function() typeMore() ITAM.bar.modified() return true end
ITAM.bar.modified()
local draft = get("Decision/Drafts/Qe")
check(draft ~= nil and string.find(draft, "CHANGE", 1, true), "Modify: the draft holds the first change")
eq(get(name), base, "Modify: the page in force has its sealed text")
eq(ITAM.sealState(name), "sealed", "Modify: the seal matches")
-- a run that moves the page during the question is not written back
clean("Qe")
put(name, base)
ITAM.seal(name)
open(name)
ITAM.bar.load(name)
t = editor.getText()
editor.replaceRange(#t, #t, "CHANGE\n")
ITAM.bar.confirm = function() return true end
local invoke0 = ITAM.bar.invoke
ITAM.bar.invoke = function(n, tr, opts)
	local r1, r2 = ITAM.run(n, "retire")
	return r1, r2
end
ITAM.bar.modified()
ITAM.bar.invoke = invoke0
check(get(name) == nil, "retire: the moved page is not written back")
-- the same change twice: the second text equals the first (same text, same place)
local function sameChange()
	local s = editor.getText()
	editor.replaceRange(#s, #s, "CHANGE\n")
end
clean("Qe")
put(name, base)
ITAM.seal(name)
put("Decision/Drafts/Qe", string.gsub(string.gsub(base, "accepted", "draft"), "version: 3", "version: 4"))
open(name)
ITAM.bar.load(name)
t = editor.getText()
editor.replaceRange(#t, #t, "CHANGE\n")
ITAM.bar.pick = function(s)
	sameChange()
	ITAM.bar.modified()
	return nil
end
ITAM.bar.modified()
eq(editor.getText(), base, "same letter, blocked: the page has its sealed text after Escape")
eq(ITAM.sealState(name), "sealed", "same letter, blocked: the seal matches")
-- same letter, allowed modify: Cancel
wipe("Decision/Drafts/Qe")
ITAM.bar.load(name)
t = editor.getText()
editor.replaceRange(#t, #t, "CHANGE\n")
ITAM.bar.confirm = function() sameChange() ITAM.bar.modified() return false end
ITAM.bar.modified()
eq(editor.getText(), base, "same letter, Cancel: the page has its sealed text")
eq(ITAM.sealState(name), "sealed", "same letter, Cancel: still sealed")
-- same letter, allowed modify: picked
ITAM.bar.load(name)
t = editor.getText()
editor.replaceRange(#t, #t, "CHANGE\n")
ITAM.bar.confirm = function() sameChange() ITAM.bar.modified() return true end
ITAM.bar.modified()
draft = get("Decision/Drafts/Qe")
check(draft ~= nil and string.find(draft, "CHANGE", 1, true), "same letter, Modify: the draft holds the change")
eq(get(name), base, "same letter, Modify: the page in force has its sealed text")
eq(ITAM.sealState(name), "sealed", "same letter, Modify: the seal matches")
-- a refused run puts the change back on purpose: it is not restored
wipe("Decision/Drafts/Qe")
ITAM.bar.load(name)
t = editor.getText()
editor.replaceRange(#t, #t, "CHANGE\n")
ITAM.bar.confirm = function() return true end
local run0 = ITAM.run
ITAM.run = function() return false, "refused for the test" end
ITAM.bar.modified()
ITAM.run = run0
eq(editor.getText(), base .. "CHANGE\n", "refused run: the page keeps the change")
ITAM.bar.go, ITAM.bar.confirm, ITAM.bar.pick = go0, confirm0, pick0
ITAM.bar.quiet = false
clean("Qe")
'

case_ "detection page: one page per category, Seal all, Remove, Rewind" '
local function accepted(extra)
	return "---\ntags: dr\nstatus: accepted\nversion: 1\nowner: \"@" .. ME .. "\"\ndeciders: \"@" .. ME .. "\"\n" .. (extra or "") .. "---\n# Title\n\nBody\n"
end
local function listed(list, page)
	for _, entry in ipairs(list) do
		if type(entry) == "table" then
			if entry.page == page then return true end
		elseif entry == page then
			return true
		end
	end
	return false
end
local changed, unsealed, voted, odd, orphan = "Decision/Approved/DetChanged", "Decision/Approved/DetUnsealed",
	"Decision/Drafts/DetVotes", "Decision/Drafts/DetStatus", "Decision/Approved/DetOrphan"
for _, short in ipairs({ "DetChanged", "DetUnsealed", "DetVotes", "DetStatus", "DetOrphan" }) do clean(short) end
local pages = { changed, unsealed, voted, odd, orphan }
-- changed since sealed: one character
put(changed, accepted())
ITAM.seal(changed)
put(changed, string.gsub(accepted(), "Body", "Bodx"))
-- in a sealed state, never sealed
put(unsealed, accepted())
-- a vote that is not for this text
local extra = "approvals:\n  - by: \"@bob\"\n    vote: approve\n    date: \"2026-01-01\"\n    version: 1\n    sha256: deadbeef\n"
local proposedText = string.gsub(draftText("@" .. ME .. " @bob", extra), "status: draft", "status: proposed")
put(voted, proposedText)
ITAM.seal(voted)
-- a status that is no state
local oddText = string.gsub(draftText(), "status: draft", "status: bogus")
put(odd, oddText)
-- a seal whose page is gone
put(orphan, accepted())
ITAM.seal(orphan)
space.deletePage(orphan)

local report = ITAM.drReport({ pages = pages })
check(listed(report.changed, changed), "changed since sealed")
check(not listed(report.changed, unsealed) and not listed(report.changed, voted), "only the changed page is changed")
check(listed(report.unsealed, unsealed), "not sealed")
check(not listed(report.unsealed, voted) and not listed(report.unsealed, changed), "sealed pages are not listed as unsealed")
check(listed(report.votes, voted), "a vote that does not count")
eq(report.votes[1] and report.votes[1].by, "@bob", "who voted")
check(listed(report.status, odd), "a status that is no state")
eq(report.status[1] and report.status[1].status, "bogus", "the status")
check(listed(report.orphans, orphan), "the seal of a page that is gone")
eq(report.journal, nil, "no journal")
-- the view shows every section, and the buttons that apply
local html = ITAM.views.drChanged().html.outerHTML
for _, title in ipairs({ "Changed since sealed", "not sealed", "Votes that no longer count", "Status that is not a state",
	"Seals of pages that no longer exist", "Unfinished run", "Configuration check" }) do
	check(string.find(html, title, 1, true), "section " .. title)
end
check(string.find(html, "Remove", 1, true), "Remove is offered")
-- Seal all: only what was listed
local count, failures = ITAM.drSealAll({ unsealed })
eq(count, 1, "sealed one page")
eq(#failures, 0, "no failures")
eq(ITAM.sealState(unsealed), "sealed", "now sealed")
report = ITAM.drReport({ pages = pages })
check(not listed(report.unsealed, unsealed), "gone from the list")
check(listed(report.changed, changed), "the changed page is not sealed by Seal all")
count, failures = ITAM.drSealAll({ "Decision/Approved/NoSuchPage" })
eq(count, 0, "a missing page is not sealed")
eq(#failures, 1, "and is reported")
-- Remove: a page that exists keeps its seal, a page that is gone loses it
local ok, why = ITAM.drRemoveSeal(changed)
check(not ok, "a seal of an existing page stays")
check(ITAM.sealOf(changed) ~= nil, "still sealed")
ok, why = ITAM.drRemoveSeal(orphan)
check(ok, "remove: " .. tostring(why))
eq(ITAM.sealOf(orphan), nil, "the seal is gone")
check(not listed(ITAM.drReport({ pages = pages }).orphans, orphan), "no longer listed")
-- Rewind: an unfinished run is listed and replayed
local original = draftText()
put("Decision/Drafts/DetJournal", original .. "half done\n")
space.writePage(ITAM.config().dr.seals .. "/Run x", "```yaml\n" .. yaml.stringify({ run = "x", at = "2026-01-01T10:00:00", by = "bob",
	entries = { { kind = "page", name = "Decision/Drafts/DetJournal", existed = true, old = original } } }) .. "```\n")
report = ITAM.drReport({ pages = pages })
eq(#report.journals, 1, "the unfinished run is listed")
eq(report.journals[1] and report.journals[1].entries, 1, "its entries")
check(string.find(ITAM.views.drChanged().html.outerHTML, "started 2026-01-01T10:00:00 by bob", 1, true), "when and by whom")
check(string.find(ITAM.views.drChanged().html.outerHTML, "Rewind", 1, true), "Rewind is offered")
eq(ITAM.rewind(), 1, "replayed")
eq(get("Decision/Drafts/DetJournal"), original, "the page is back")
eq(#ITAM.drReport({ pages = pages }).journals, 0, "journal cleared")
-- the check of the configuration
ITAM.useWorkflow({ states = { a = {}, b = {}, c = {} }, transitions = {
	{ name = "one", from = "a", to = "b" }, { name = "lost", from = "c", to = "a" } } })
report = ITAM.drReport({ pages = {} })
check(string.find(table.concat(report.info, "|"), "State c cannot be reached", 1, true), "information of the check")
ITAM.useWorkflow({ states = { a = {} }, transitions = { { name = "t", from = "a", to = "nope" } } })
report = ITAM.drReport({ pages = {} })
check(#report.errors > 0, "a refusal of the check")
eq(#report.changed + #report.unsealed, 0, "nothing is read without a workflow")
ITAM.useWorkflow(ITAM.workflows.default)
wipe("Decision/Drafts/DetJournal")
for _, short in ipairs({ "DetChanged", "DetUnsealed", "DetVotes", "DetStatus", "DetOrphan" }) do clean(short) end
'

case_ "diagram: the default workflow, a variant with a custom role, a problem" '
local text, check1 = ITAM.drLifecycleText(ITAM.workflows.default)
check(text ~= nil, "a diagram")
local function has(part, message) check(string.find(text, part, 1, true), (message or part) .. " in: " .. tostring(text)) end
has("stateDiagram-v2")
has("[*] --> draft")
has("draft --> proposed : Submit [isOwnerOr(deciders), hasRole(deciders)]")
has("proposed --> proposed : Approve [isIn(deciders), notYetVoted]")
has("proposed --> [*] : (auto 1) Rejected, first version [anyVote(reject), noPageInForce]")
has("proposed --> rejected : (auto 2) Rejected [anyVote(reject)]")
has("proposed --> draft : (auto 3) Changes requested [anyVote(changes)]")
has("proposed --> accepted : (auto 4) Accepted [quorum(approve, deciders)]")
has("proposed --> draft : Withdraw [isOwnerOr(deciders)]")
has("accepted --> draft : Modify [isOwnerOr(deciders), noOpenDraft]")
has("accepted --> deprecated : Retire [isOwnerOr(deciders), noOpenDraft]")
has("note right of superseded : reached by archiveCurrent(Decision/Archive/, superseded) in accept")
has("note right of rejected : reached by archiveSelf(Decision/Archive/, rejected) in toDraft")
check(not string.find(text, "classDef", 1, true), "no problem in the default workflow")
eq(#check1.info, 1, "one piece of information (the order of the automatic transitions): " .. table.concat(check1.info, "|"))
local view = ITAM.views.drLifecycle()
check(view ~= nil, "the view")

local cond, act = ITAM.cond, ITAM.actions
local variant = { states = { draft = {}, proposed = { sealed = true }, accepted = { sealed = true, inForce = true }, lost = {} },
	transitions = {
		{ name = "submit", from = "draft", to = "proposed", when = { cond.isOwnerOr("security") }, actions = { act.resolve("security") } },
		{ name = "sign", from = "proposed", to = "proposed", when = { cond.isIn("security"), cond.notYetVoted }, actions = { act.vote("approve") } },
		{ name = "accept", from = "proposed", to = "accepted", auto = true, when = { cond.quorum("approve", "security") },
			actions = { act.moveTo("Decision/Approved/"), act.inform("audit") } },
	} }
local other = ITAM.drLifecycleText(variant)
check(other ~= nil, "a diagram of the variant")
check(string.find(other, "draft --> proposed : submit [isOwnerOr(security)]", 1, true), "role in a condition: " .. tostring(other))
check(string.find(other, "proposed --> accepted : (auto 1) accept [quorum(approve, security)]", 1, true), "role in the quorum")
check(string.find(other, "classDef problem", 1, true) and string.find(other, "class lost problem", 1, true), "the unreachable state is marked")
local none, refused = ITAM.drLifecycleText({ states = { a = {} }, transitions = { { name = "t", from = "a", to = "nope" } } })
eq(none, nil, "a refused workflow has no diagram")
check(#refused.errors > 0, "and says why")
'

case_ "mine: votes to cast for a decider, versions to acknowledge for an informed person" '
local function accepted(version, informed)
	return "---\ntags: dr\nstatus: accepted\nversion: " .. version .. "\nowner: \"@" .. ME .. "\"\ndeciders: \"@" .. ME
		.. "\"\ninformed: \"" .. informed .. "\"\n---\n# Title\n\nBody\n"
end
for _, short in ipairs({ "MineA", "MineB", "MineC" }) do clean(short) end
local a, b, c = "Decision/Drafts/MineA", "Decision/Approved/MineB", "Decision/Drafts/MineC"
-- votes: a decider of a decision in approval
put(a, draftText("@" .. ME .. " @bob"))
local ok, why = run(a, "submit")
check(ok, "submit: " .. tostring(why))
local mine = ITAM.drMineData({ pages = { a } })
eq(#mine.votes, 1, "a vote to cast")
eq(mine.votes[1] and mine.votes[1].role, "deciders", "in the role of the quorum")
eq(mine.votes[1] and mine.votes[1].page, a, "on the page")
eq(#ITAM.drMineData({ pages = { a }, me = { name = "bob" } }).votes, 1, "bob has one too")
eq(#ITAM.drMineData({ pages = { a }, me = { name = "nobody" } }).votes, 0, "somebody who is no decider has none")
ok, why = run(a, "approve")
check(ok, "approve: " .. tostring(why))
eq(#ITAM.drMineData({ pages = { a } }).votes, 0, "voted: nothing more to cast")
eq(#ITAM.drMineData({ pages = { a }, me = { name = "bob" } }).votes, 1, "bob still has to")
-- acknowledge: the role of the inform action
put(b, accepted(2, "@carol @dave"))
local carol = { name = "carol" }
mine = ITAM.drMineData({ pages = { b }, me = carol })
eq(#mine.acks, 1, "a version to acknowledge")
eq(mine.acks[1] and mine.acks[1].version, 2, "its version")
eq(mine.acks[1] and mine.acks[1].role, "informed", "in the role of the inform action")
eq(#ITAM.drMineData({ pages = { b } }).acks, 0, "somebody who is not informed has none")
ok, why = ITAM.drAcknowledge(b, { me = { name = "erin" } })
check(not ok, "somebody who is not informed cannot acknowledge")
ok, why = ITAM.drAcknowledge(b, { me = carol })
check(ok, "acknowledge: " .. tostring(why))
local acks = ITAM.io.readSeals().acks
eq(acks[b] and acks[b].carol and acks[b].carol.version, 2, "recorded in the seals page")
eq(#ITAM.drMineData({ pages = { b }, me = carol }).acks, 0, "acknowledged")
eq(#ITAM.drMineData({ pages = { b }, me = { name = "dave" } }).acks, 1, "dave still has to")
put(b, accepted(3, "@carol @dave"))
eq(#ITAM.drMineData({ pages = { b }, me = carol }).acks, 1, "a new version has to be acknowledged again")
ok, why = ITAM.drAcknowledge(b, { me = carol })
check(ok, "acknowledge the new version: " .. tostring(why))
check(string.find(ITAM.views.drMine().html.outerHTML, "Votes to cast", 1, true), "the view")
-- a custom role named by the quorum
local cond, act = ITAM.cond, ITAM.actions
ITAM.useWorkflow({ states = { draft = {}, proposed = { sealed = true }, accepted = { sealed = true, inForce = true } },
	transitions = {
		{ name = "submit", from = "draft", to = "proposed" },
		{ name = "accept", from = "proposed", to = "accepted", auto = true, when = { cond.quorum("approve", "security") } },
	} })
put(c, "---\ntags: dr\nstatus: proposed\nversion: 1\nsecurity: \"@" .. ME .. "\"\n---\n# T\n")
mine = ITAM.drMineData({ pages = { c } })
eq(#mine.votes, 1, "a vote in a custom role")
eq(mine.votes[1] and mine.votes[1].role, "security", "its role")
ITAM.useWorkflow(ITAM.workflows.default)
for _, short in ipairs({ "MineA", "MineB", "MineC" }) do clean(short) end
'

case_ "no workflow: the lifecycle is the configured statuses, nothing runs" '
ITAM.useWorkflow(nil)
eq(ITAM.workflow(), nil, "none in use")
check(string.find(table.concat(ITAM.drStatuses, ","), "provisional", 1, true) ~= nil, "dr.statuses again")
local ok, why = ITAM.run("Decision/Drafts/Nothing", "submit")
check(not ok and string.find(why, "no workflow", 1, true), "ITAM.run refuses: " .. tostring(why))
eq(#ITAM.available("Decision/Drafts/Nothing"), 0, "no transitions offered")
ITAM.useWorkflow(ITAM.workflows.default)
'

case_ "ids come from a counter in the seals page, journaled and rewound" '
for _, short in ipairs({ "IdA", "IdB", "IdC" }) do clean(short) end
local ids = {}
for _, short in ipairs({ "IdA", "IdB", "IdC" }) do
	put("Decision/Drafts/" .. short, draftText())
	local ok, why = run("Decision/Drafts/" .. short, "submit")
	check(ok, "submit " .. short .. ": " .. tostring(why))
	table.insert(ids, fmOf("Decision/Drafts/" .. short).id)
end
check(ids[1] ~= ids[2] and ids[2] ~= ids[3] and ids[1] ~= ids[3], "three ids in a row differ: " .. table.concat(ids, ","))
check(ids[1] < ids[2] and ids[2] < ids[3], "and rise")
eq(ITAM.io.readSeals().nextId, ids[3] + 1, "the counter is in the seals page")
-- a failing run puts the counter back
local before = ITAM.io.readSeals().nextId
ITAM.useWorkflow({ states = { a = {}, b = { sealed = true } }, transitions = { { name = "go", from = "a", to = "b",
	actions = { ITAM.actions.assignId, function() error("boom") end } } } })
put("Decision/Drafts/IdD", "---\ntags: dr\nstatus: a\n---\nx\n")
local ok = ITAM.run("Decision/Drafts/IdD", "go")
check(not ok, "the run fails")
eq(ITAM.io.readSeals().nextId, before, "the counter is rewound")
eq(fmOf("Decision/Drafts/IdD").id, nil, "and the page too")
wipe("Decision/Drafts/IdD")
ITAM.useWorkflow(ITAM.workflows.default)
for _, short in ipairs({ "IdA", "IdB", "IdC" }) do clean(short) end
'

case_ "seals: no null entry after a move, Remove touches one entry; votes only where they are counted" '
for _, short in ipairs({ "SealM", "SealOld", "SealGone" }) do clean(short) end
put("Decision/Drafts/SealM", draftText())
local ok, why = run("Decision/Drafts/SealM", "submit")
check(ok, "submit: " .. tostring(why))
ok, why = run("Decision/Drafts/SealM", "approve")
check(ok, "approve: " .. tostring(why))
check(get("Decision/Approved/SealM") ~= nil and get("Decision/Drafts/SealM") == nil, "moved to Approved")
local raw = get(ITAM.config().dr.seals)
check(not string.find(raw, "null", 1, true), "no null in the seals page: " .. tostring(raw))
eq(ITAM.sealOf("Decision/Drafts/SealM"), nil, "the old name has no seal")
-- two orphans: Remove drops exactly one
for _, short in ipairs({ "SealOld", "SealGone" }) do
	put("Decision/Approved/" .. short, "---\ntags: dr\nstatus: accepted\n---\nx\n")
	ITAM.seal("Decision/Approved/" .. short)
	space.deletePage("Decision/Approved/" .. short)
end
ok = ITAM.drRemoveSeal("Decision/Approved/SealOld")
check(ok, "remove one")
check(ITAM.sealOf("Decision/Approved/SealGone") ~= nil, "the other orphan keeps its entry")
ITAM.drRemoveSeal("Decision/Approved/SealGone")
-- votes of a page in force are not listed, those of a proposed page are
local vote = "approvals:\n  - by: \"@bob\"\n    vote: approve\n    date: \"2026-01-01\"\n    version: 1\n    sha256: deadbeef\n"
local inForceText = "---\ntags: dr\nstatus: accepted\nversion: 1\n" .. vote .. "---\nx\n"
put("Decision/Approved/SealOld", inForceText)
ITAM.seal("Decision/Approved/SealOld")
local report = ITAM.drReport({ pages = { "Decision/Approved/SealOld" } })
eq(#report.votes, 0, "votes of a page in force are not checked")
put("Decision/Approved/SealOld", string.gsub(inForceText, "status: accepted", "status: proposed"))
report = ITAM.drReport({ pages = { "Decision/Approved/SealOld" } })
eq(#report.votes, 1, "votes of a proposed page are")
wipe("Decision/Approved/SealOld")
ITAM.drRemoveSeal("Decision/Approved/SealOld")
clean("SealM")
'

case_ "a space whose readPage lags behind deletePage: version 2 is accepted, Modify works right after an acceptance" '
clean("LagM")
local realRead, realDelete, realWrite = space.readPage, space.deletePage, space.writePage
local stale = {}
space.deletePage = function(name)
	local ok, text = pcall(realRead, name)
	if ok and type(text) == "string" then stale[name] = text end
	return realDelete(name)
end
-- the lag ends with the next write of the page
space.writePage = function(name, text)
	stale[name] = nil
	return realWrite(name, text)
end
space.readPage = function(name)
	if stale[name] then return stale[name] end
	return realRead(name)
end
local ok, why = pcall(function()
	put("Decision/Drafts/LagM", draftText())
	local ok1, why1 = run("Decision/Drafts/LagM", "submit")
	check(ok1, "submit: " .. tostring(why1))
	ok1, why1 = run("Decision/Drafts/LagM", "approve")
	check(ok1, "accept version 1: " .. tostring(why1))
	-- Modify right after the acceptance: the old draft is still readable
	ok1, why1 = run("Decision/Approved/LagM", "modify")
	check(ok1, "modify right after the acceptance: " .. tostring(why1))
	stale["Decision/Drafts/LagM"] = nil
	for name in pairs(stale) do stale[name] = nil end
	ok1, why1 = run("Decision/Drafts/LagM", "submit")
	check(ok1, "submit version 2: " .. tostring(why1))
	ok1, why1 = run("Decision/Drafts/LagM", "approve")
	check(ok1, "accept version 2 with a lagging readPage: " .. tostring(why1))
	check(realRead("Decision/Archive/LagM v1") ~= nil, "the archive copy of version 1 exists")
	eq(fmOf("Decision/Approved/LagM").version, 2, "version 2 is in force")
end)
space.readPage, space.deletePage, space.writePage = realRead, realDelete, realWrite
check(ok, "the case ran: " .. tostring(why))
clean("LagM")
'

case_ "a delete is synchronized before the run goes on, and a sync that fails does not stop it" '
clean("SyncM")
put("Decision/Drafts/SyncM", draftText())
local realSync = sync.performFileSync
local synced = {}
local ok, why = pcall(function()
	local ok1, why1 = run("Decision/Drafts/SyncM", "submit")
	check(ok1, "submit: " .. tostring(why1))
	sync.performFileSync = function(path)
		-- the delete has been made when the sync is asked for
		local okRead, text = pcall(space.readPage, (string.gsub(path, "%.md$", "")))
		table.insert(synced, { path = path, gone = not (okRead and type(text) == "string") })
		error("no service worker")
	end
	ok1, why1 = run("Decision/Drafts/SyncM", "approve")
	check(ok1, "accept with a sync that fails: " .. tostring(why1))
end)
sync.performFileSync = realSync
check(ok, "the case ran: " .. tostring(why))
local found = false
for _, s in ipairs(synced) do
	if s.path == "Decision/Drafts/SyncM.md" then found = true check(s.gone, "the page is deleted before its sync") end
end
check(found, "the deleted draft is synchronized by its file name")
check(get("Decision/Approved/SyncM") ~= nil, "the decision is in force")
clean("SyncM")
'

case_ "a delete that fails is an error naming the page" '
clean("LagF")
put("Decision/Drafts/LagF", draftText())
local realDelete = space.deletePage
local ok1, why1 = run("Decision/Drafts/LagF", "submit")
check(ok1, "submit: " .. tostring(why1))
space.deletePage = function() error("refused by the space") end
local ok2, why2 = run("Decision/Drafts/LagF", "approve")
space.deletePage = realDelete
check(not ok2, "the run fails")
check(why2 and string.find(why2, "cannot delete Decision/Drafts/LagF", 1, true), "the reason names the page: " .. tostring(why2))
eq(#ITAM.unfinishedJournals(), 0, "the rewound run is not listed, although its journal page could not be deleted")
eq(fmOf("Decision/Drafts/LagF").status, "proposed", "the page is as before")
eq(ITAM.sealState("Decision/Drafts/LagF"), "sealed", "and sealed")
clean("LagF")
'

case_ "a run that deletes the open page sends the editor away first; the diagram uses mermaid when there is one" '
clean("OpenM")
put("Decision/Drafts/OpenM", draftText())
local ok = run("Decision/Drafts/OpenM", "submit")
check(ok, "submit")
local left = {}
local realLeave = ITAM.leave
ITAM.leave = function(name, to) table.insert(left, name .. ">" .. tostring(to)) end
editor.navigate("Decision/Drafts/OpenM")
if editor.getCurrentPage() == "Decision/Drafts/OpenM" then
	local ok2, why = run("Decision/Drafts/OpenM", "approve")
	check(ok2, "approve: " .. tostring(why))
	eq(left[1], "Decision/Drafts/OpenM>Decision/Approved/OpenM", "the editor leaves for the page the run moves to")
end
ITAM.leave = realLeave
editor.navigate("index")
clean("OpenM")
-- the diagram
mermaid = { diagram = function(text) return { drawn = text } end }
local view = ITAM.views.drLifecycle()
check(view.drawn and string.find(view.drawn, "stateDiagram-v2", 1, true), "mermaid.diagram draws it")
mermaid = nil
view = ITAM.views.drLifecycle()
check(view.drawn == nil and view.html ~= nil or view.markdown ~= nil or view.drawn == nil, "without mermaid the source stays")
'

case_ "the workflow as a function: called once, an error, an invalid result" '
local calls = 0
local result = ITAM.useWorkflow(function()
	calls = calls + 1
	local cond = ITAM.cond
	return { states = { a = {}, b = {} }, transitions = { { name = "go", from = "a", to = "b", when = { cond.isOwner } } } }
end)
eq(calls, 1, "the function is called once")
eq(#result.errors, 0, "a valid result is used")
check(ITAM.workflow() ~= nil and ITAM.workflow().transitions[1].name == "go", "the workflow of the function is in use")
ITAM.workflow()
ITAM.available("Decision/Drafts/Nothing")
eq(calls, 1, "using it does not call the function again")
-- a function that raises an error
result = ITAM.useWorkflow(function() error("boom") end)
check(#result.errors == 1 and string.find(result.errors[1], "boom", 1, true), "the error message is the refusal: " .. table.concat(result.errors, "|"))
eq(ITAM.workflow(), nil, "an error: none in use")
-- no table
result = ITAM.useWorkflow(function() return "default" end)
check(#result.errors == 1 and string.find(result.errors[1], "did not return a table", 1, true), "a non-table is refused: " .. table.concat(result.errors, "|"))
eq(ITAM.workflow(), nil, "a non-table: none in use")
-- an invalid workflow is refused as the same table is
local bad = { states = { a = {} }, transitions = { { name = "t", from = "a", to = "nope" } } }
local asTable = table.concat(ITAM.checkWorkflow(bad).errors, "|")
result = ITAM.useWorkflow(function() return bad end)
eq(table.concat(result.errors, "|"), asTable, "the same errors as the table")
check(asTable ~= "", "and there are some")
eq(ITAM.workflow(), nil, "an invalid result: none in use")
-- config keeps a function and does not call it
local fn = function() calls = calls + 100 return bad end
local c0 = ITAM.config
ITAM.config = function() local cfg = c0() cfg.dr.workflow = fn return cfg end
ITAM.config()
ITAM.config()
ITAM.config = c0
eq(calls, 1, "ITAM.config does not call the function")
ITAM.useWorkflow(ITAM.workflows.default)
'

case_ "label: bar, picker, command text, diagram, check" '
local wf = { states = { a = {}, b = { sealed = true } }, transitions = {
	{ name = "go", label = "Go ahead", from = "a", to = "b", confirm = "Sure?" },
	{ name = "plain", from = "b", to = "b" },
} }
eq(#ITAM.useWorkflow(wf).errors, 0, "valid")
eq(ITAM.labelOf("go"), "Go ahead", "the label")
eq(ITAM.labelOf("plain"), "plain", "without a label: the name")
clean("Lb")
put("Decision/Drafts/Lb", "---\ntags: dr\nstatus: a\n---\nBody\n")
local entries = ITAM.available("Decision/Drafts/Lb")
eq(entries[1].name, "go", "the id stays the name")
eq(entries[1].label, "Go ahead", "the entry carries the label")
local model = ITAM.bar.model("Decision/Drafts/Lb")
eq(model.buttons[1].label, "Go ahead", "the bar model has the label")
check(string.find(ITAM.bar.render("Decision/Drafts/Lb").outerHTML, ">Go ahead<", 1, true), "the button shows the label")
local spec = ITAM.bar.confirmOptions("Sure?", "Decision/Drafts/Lb", "go", true)
eq(spec.label, "Go ahead \"Lb\"?", "the picker title")
eq(spec.options[2].name, "Go ahead", "the option shows the label")
eq(spec.options[2].transition, "go", "and carries the id")
eq(spec.options[2].prefix, "⚠ ", "destructive prefix")
local blocked = ITAM.bar.blockedOptions({ name = "go", label = "Go ahead", reason = "no" })
eq(blocked.label, "Go ahead is not possible yet", "the blocked title")
-- picking the option runs the transition, by id
local pick0 = ITAM.bar.pick
ITAM.bar.pick = function(s) return s.options[2] end
local ok, why = ITAM.bar.invoke("Decision/Drafts/Lb", "go")
ITAM.bar.pick = pick0
check(ok, "picking the labelled option runs the transition: " .. tostring(why))
eq(fmOf("Decision/Drafts/Lb").status, "b", "the page moved")
wipe("Decision/Drafts/Lb")
-- the diagram
local text = ITAM.drLifecycleText(wf)
check(text and string.find(text, "a --> b : Go ahead", 1, true), "the diagram shows the label: " .. tostring(text))
check(text and string.find(text, "b --> b : plain", 1, true), "and the name without one")
-- the check
local function errors(w) return table.concat(ITAM.checkWorkflow(w).errors, "|") end
local st = { a = {}, b = {} }
check(string.find(errors({ states = st, transitions = { { name = "t", label = "", from = "a", to = "b" } } }), "label", 1, true), "an empty label is refused")
check(string.find(errors({ states = st, transitions = { { name = "t", label = 5, from = "a", to = "b" } } }), "label", 1, true), "a label that is no string is refused")
check(string.find(errors({ states = st, transitions = { { name = "t", label = "X", from = "a", to = "b" }, { name = "u", label = "X", from = "a", to = "b" } } }), "same label", 1, true), "two names, one label: refused")
check(string.find(errors({ states = st, transitions = { { name = "t", from = "a", to = "b" }, { name = "u", label = "t", from = "a", to = "b" } } }), "same label", 1, true), "a label that is another name: refused")
eq(errors({ states = st, transitions = { { name = "t", label = "X", from = "a", to = "b" }, { name = "t", label = "X", from = "b", to = "a" } } }), "", "one name on two transitions may share its label")
-- the default workflow has its labels
ITAM.useWorkflow(ITAM.workflows.default)
local expected = { submit = "Submit", approve = "Approve", requestChanges = "Request changes", reject = "Reject", modify = "Modify",
	retire = "Retire", rejectedFirst = "Rejected, first version", rejected = "Rejected", toDraft = "Changes requested", accept = "Accepted", withdraw = "Withdraw" }
for _, t in ipairs(ITAM.workflow().transitions) do eq(t.label, expected[t.name], "the label of " .. t.name) end
'

case_ "combinators: all, any, none" '
local cond = ITAM.cond
local ctx = { refresh = function() end }
local yes = function() return true end
local no1 = function() return false, "one" end
local no2 = function() return false, "two" end
local person = function() return false, "me", { person = true } end
local person2 = function() return false, "you", { person = true } end
local offering = function() return false, "see", { offer = { name = "Open X", page = "X" } } end
local offering2 = function() return false, "see2", { offer = { name = "Open Y", page = "Y" } } end
-- all
local ok, reason, info = cond.all(yes, yes)(ctx)
eq(ok, true, "all holds when every one holds")
ok, reason, info = cond.all(yes, no1, no2)(ctx)
check(not ok and reason == "one", "all: the first failing reason: " .. tostring(reason))
check(not (info and info.person), "all: not hidden without person")
ok, reason, info = cond.all(no1, person)(ctx)
check(info and info.person, "all: hidden when any failing one says person")
ok, reason, info = cond.all(no1, offering, offering2)(ctx)
eq(info and info.offer and info.offer.page, "X", "all: the first offer")
ok, reason, info = cond.all(no1, "mine", { person = true })(ctx)
check(not ok and reason == "mine" and info and info.person, "all: given reason and info replace the defaults")
-- any
ok = cond.any(no1, yes)(ctx)
eq(ok, true, "any holds when one holds")
ok, reason, info = cond.any(no1, no2)(ctx)
check(not ok and reason == "one Or: two", "any: reasons joined: " .. tostring(reason))
ok, reason, info = cond.any(person, no1)(ctx)
check(not (info and info.person), "any: not hidden when one failing is not about the person")
ok, reason, info = cond.any(person, person2)(ctx)
check(info and info.person, "any: hidden when every failing one says person")
ok, reason, info = cond.any(no1, offering2, offering)(ctx)
eq(info and info.offer and info.offer.page, "Y", "any: the first offer")
ok, reason, info = cond.any(no1, no2, "either", { offer = { name = "O", page = "P" } })(ctx)
check(reason == "either" and info.offer.page == "P" and not info.person, "any: given reason and info")
-- none
ok = cond.none(no1, no2, "x")(ctx)
eq(ok, true, "none holds when none holds")
ok, reason, info = cond.none(no1, yes, "A condition holds.", { person = true })(ctx)
check(not ok and reason == "A condition holds." and info.person, "none: the given reason and info")
local built, message = pcall(cond.none, no1)
check(not built and string.find(tostring(message), "reason", 1, true), "none without a reason raises an error: " .. tostring(message))
-- nesting
ok = cond.all(cond.any(no1, yes), cond.none(no2, "n"))(ctx)
eq(ok, true, "any inside all")
ok, reason = cond.any(cond.none(yes, "none: x"), no2)(ctx)
check(not ok and reason == "none: x Or: two", "none inside any: " .. tostring(reason))
-- the order does not change hidden or blocked
local a, _, ia = cond.all(person, no1, offering)(ctx)
local b, _, ib = cond.all(offering, no1, person)(ctx)
check(a == b and ia.person == ib.person, "all: order does not change hidden")
a, _, ia = cond.any(person, person2)(ctx)
b, _, ib = cond.any(person2, person)(ctx)
check(a == b and ia.person == ib.person, "any: order does not change hidden")
-- a combinator in a workflow: a refused none is a refused workflow
local result = ITAM.useWorkflow(function() return { states = { a = {}, b = {} }, transitions = { { name = "t", from = "a", to = "b", when = { cond.none(yes) } } } } end)
check(#result.errors == 1 and string.find(result.errors[1], "reason", 1, true), "none without a reason refuses the workflow: " .. table.concat(result.errors, "|"))
-- in a transition: four eyes, hidden for the owner
clean("Fe")
put("Decision/Drafts/Fe", "---\ntags: dr\nstatus: a\nowner: \"@" .. ME .. "\"\n---\nBody\n")
result = ITAM.useWorkflow({ states = { a = {}, b = {} }, transitions = { { name = "t", from = "a", to = "b",
	when = { cond.none(cond.isOwner, "You own this decision: someone else has to approve it.", { person = true }) } } } })
eq(#result.errors, 0, "four eyes is a valid workflow")
local mine = ITAM.available("Decision/Drafts/Fe")[1]
check(mine and not mine.ok and mine.hidden, "hidden for the owner")
local theirs = ITAM.available("Decision/Drafts/Fe", { me = BOB })[1]
check(theirs and theirs.ok, "possible for somebody else")
wipe("Decision/Drafts/Fe")
ITAM.useWorkflow(ITAM.workflows.default)
'

case_ "the workflow function set in the configuration: setLuaValue works, config.set is refused" '
local function build() return ITAM.workflows.default end
-- the configuration hands a Lua function to useWorkflow as it is
local c0 = ITAM.config
ITAM.config = function() local cfg = c0() cfg.dr.workflow = build return cfg end
local fn = ITAM.config().dr.workflow
ITAM.config = c0
check(not ITAM.isCopyingFunction(fn), "a Lua function is not a copying one: " .. tostring(fn))
local result = ITAM.useWorkflow(fn)
eq(#result.errors, 0, "the function from the configuration is valid: " .. table.concat(result.errors, "|"))
clean("CfgFn")
put("Decision/Drafts/CfgFn", draftText("@" .. ME .. ", @bob"))
local ok, why = run("Decision/Drafts/CfgFn", "submit")
check(ok, "submit: " .. tostring(why))
ok, why = run("Decision/Drafts/CfgFn", "approve")
check(ok, "approve: " .. tostring(why))
ok, why = run("Decision/Drafts/CfgFn", "approve", BOB)
check(ok, "approve by bob: " .. tostring(why))
eq(get("Decision/Drafts/CfgFn"), nil, "the draft is gone")
eq((fmOf("Decision/Approved/CfgFn") or {}).status, "accepted", "accepted, moved to Decision/Approved/")
ok, why = run("Decision/Approved/CfgFn", "retire")
check(ok, "retire: " .. tostring(why))
eq(get("Decision/Approved/CfgFn"), nil, "retired: gone from Decision/Approved/")
eq((fmOf("Decision/Archive/CfgFn v1") or {}).status, "deprecated", "retired: in the archive as v1")
clean("CfgFn")
-- config.set hands copies to the function: refused with the message. Read it as ITAM does, through
-- ITAM.config(): config.get("itam.dr.workflow") returns another wrapper whose text has no [native code]
local set = pcall(config.set, "itam.dr.workflow", build)
check(set, "config.set takes the workflow function")
local copied = ITAM.config().dr.workflow
check(ITAM.isCopyingFunction(copied), "the function from config.set is recognised: " .. tostring(copied))
result = ITAM.useWorkflow(copied)
check(#result.errors == 1 and string.find(result.errors[1], "config.setLuaValue", 1, true), "refused with the message: " .. table.concat(result.errors, "|"))
eq(ITAM.workflow(), nil, "none in use")
-- restore
pcall(config.set, "itam.dr.workflow", "default")
ITAM.useWorkflow(ITAM.workflows.default)
'

# ---- a new version of a decision under the workflow (ITAM.versionPlan, ITAM.newVersion): the draft-making
# transition runs and the change goes into the draft inside the same run
read -r -d '' VER <<'LUA'
local A = "Decision/Approved/VerT"
local DRAFT = "Decision/Drafts/VerT"
local CAROL = { name = "carol" }
local function cleanAll()
	clean("VerT")
	for _, n in ipairs({ "Decision/Archive/VerT7", "Elsewhere/VerT", "Mine/VerT", "Decision/Drafts/VerT6" }) do wipe(n) end
end
-- every page involved and the seals page, as one text
local function snap(...)
	local out = {}
	for _, n in ipairs({ ... }) do table.insert(out, tostring(get(n))) end
	table.insert(out, tostring(get(ITAM.config().dr.seals)))
	return table.concat(out, "\n=====\n")
end
-- a decision with a note, a comment and a body, sealed
local function sealedDoc(name, version, status, seal)
	put(name, "---\ntags: dr\nstatus: " .. status .. "\n" .. (version and ("version: " .. version .. "\n") or "")
		.. "owner: \"@" .. ME .. "\"\ndeciders: \"@" .. ME .. ", @bob\"\nnote: old\n# a comment that has to survive\n---\n# Title\n\nBody\n")
	if seal ~= false then ITAM.seal(name) end
end
-- the text a person would write: another note and another body
local function changed(text)
	local out = string.gsub(text, "note: old", "note: new")
	out = string.gsub(out, "\nBody\n", "\nNew body\n")
	return out
end
local function reasonOf(page, me, transition)
	for _, entry in ipairs(ITAM.available(page, { me = me })) do
		if entry.name == transition then return entry.reason, entry.ok end
	end
	return nil
end
local function has(text, needle) return text ~= nil and string.find(text, needle, 1, true) ~= nil end
LUA

case_ "new version, workflow: the plan, newVersion, and through to acceptance" "$VER"'
cleanAll()
sealedDoc(A, 2, "accepted")
local old = get(A)
local new = changed(old)
local before = snap(A, DRAFT)
local plan = ITAM.versionPlan(A, old, new)
check(plan ~= nil and plan.refuse == nil, "a plan: " .. tostring(plan and plan.refuse))
eq(plan.transition, "modify", "transition")
eq(plan.label, "Modify", "label")
eq(plan.from, 2, "from")
eq(plan.to, 3, "to")
eq(plan.draft, DRAFT, "draft name")
eq(plan.question, "Start version 3 as a draft? This version stays in force.", "question")
check(has(plan.text, "status: draft") and has(plan.text, "version: 3") and has(plan.text, "note: new")
	and has(plan.text, "New body") and not has(plan.text, "approvals"), "the text of the draft: " .. tostring(plan.text))
check(has(plan.text, "# a comment that has to survive"), "the comment of the frontmatter stays")
eq(snap(A, DRAFT), before, "the plan writes nothing")
local name, why = ITAM.newVersion(A, { text = new })
eq(name, DRAFT, "newVersion returns the draft: " .. tostring(why))
local fm = fmOf(DRAFT)
eq(fm.status, "draft", "draft status")
eq(fm.version, 3, "draft version")
eq(fm.approvals, nil, "no approvals")
eq(fm.note, "new", "the changed key")
check(has(get(DRAFT), "New body") and not has(get(DRAFT), "\nBody\n"), "the proposed body")
eq(get(DRAFT), plan.text, "the draft is the text of the plan")
eq(get(A), old, "the page in force is byte-identical")
eq(ITAM.sealState(A), "sealed", "and still sealed")
eq(ITAM.unfinishedJournal(), nil, "no journal left")
-- through to acceptance
local ok
ok, why = run(DRAFT, "submit")
check(ok, "submit: " .. tostring(why))
ok, why = run(DRAFT, "approve")
check(ok, "approve: " .. tostring(why))
ok, why = run(DRAFT, "approve", BOB)
check(ok, "approve by bob: " .. tostring(why))
eq(fmOf("Decision/Archive/VerT v2").status, "superseded", "the old version is archived")
eq(get(DRAFT), nil, "the draft is gone")
eq(fmOf(A).status, "accepted", "the draft is the page in force")
eq(fmOf(A).version, 3, "at version 3")
check(has(get(A), "New body"), "with the proposed body")
cleanAll()
'

case_ "new version, workflow: refused by a condition, or by an open draft; changed between plan and apply" "$VER"'
cleanAll()
sealedDoc(A, 2, "accepted")
local old = get(A)
local new = changed(old)
-- a person who is neither owner nor decider
local why, ok = reasonOf(A, CAROL, "modify")
check(ok == false and why ~= nil, "the condition does not hold for carol")
local before = snap(A, DRAFT)
local plan = ITAM.versionPlan(A, old, new, { me = CAROL })
check(plan ~= nil and plan.refuse == why, "versionPlan refuses with the reason of the condition: " .. tostring(plan and plan.refuse))
local name, err = ITAM.newVersion(A, { text = new, me = CAROL })
eq(name, nil, "newVersion refuses")
eq(err, why, "with the same reason")
eq(snap(A, DRAFT), before, "nothing written")
-- a draft is open: the condition of the transition says so and names it
plan = ITAM.versionPlan(A, old, new)
check(plan ~= nil and plan.refuse == nil, "a plan before the draft")
put(DRAFT, "---\ntags: dr\nstatus: draft\nversion: 3\nowner: \"@" .. ME .. "\"\n---\n# Open\n")
before = snap(A, DRAFT)
plan = ITAM.versionPlan(A, old, new)
check(plan ~= nil and has(plan.refuse, DRAFT) and has(plan.refuse, "open as a draft"), "an open draft refuses, naming it: " .. tostring(plan and plan.refuse))
name, err = ITAM.newVersion(A, { text = new })
eq(name, nil, "newVersion refuses with a draft open (changed between plan and apply)")
check(has(err, DRAFT) and has(err, "open as a draft"), "the reason names the draft: " .. tostring(err))
eq(snap(A, DRAFT), before, "nothing written")
cleanAll()
'

case_ "new version, workflow: a draft, states without a draft-making transition, a seal that does not hold" "$VER"'
cleanAll()
-- a draft is edited in place: a body change is no plan, status, version and approvals are the workflow'"'"'s
local D6 = "Decision/Drafts/VerT6"
sealedDoc(D6, 1, "draft", false)
local d = get(D6)
eq(ITAM.versionPlan(D6, d, changed(d)), nil, "a body and key change of a draft is no plan")
local p = ITAM.versionPlan(D6, d, ITAM.setFrontmatter(d, { status = "proposed" }))
check(p ~= nil and p.refuse ~= nil, "status of a draft")
p = ITAM.versionPlan(D6, d, ITAM.setFrontmatter(d, { version = 2 }))
check(p ~= nil and p.refuse ~= nil, "version of a draft")
p = ITAM.versionPlan(D6, d, ITAM.setFrontmatter(d, { approvals = { { by = "@x" } } }))
check(p ~= nil and p.refuse ~= nil, "approvals of a draft")
local name, err = ITAM.newVersion(D6, { text = changed(d) })
eq(name, nil, "newVersion on a draft")
eq(err, "no new version: write the page", "the caller writes the page")
wipe(D6)
-- sealed states the workflow makes no draft from
for _, state in ipairs({ "proposed", "superseded", "rejected", "deprecated" }) do
	local page = "Decision/Archive/VerT7"
	sealedDoc(page, 2, state)
	local text = get(page)
	local before = snap(page)
	p = ITAM.versionPlan(page, text, changed(text))
	check(p ~= nil and has(p.refuse, state), state .. ": refused, naming the state: " .. tostring(p and p.refuse))
	name, err = ITAM.newVersion(page, { text = changed(text) })
	eq(name, nil, state .. ": newVersion refuses")
	check(has(err, state), state .. ": the reason names the state: " .. tostring(err))
	eq(snap(page), before, state .. ": nothing written")
end
wipe("Decision/Archive/VerT7")
-- the seal does not hold: changed after sealing, and no seal
sealedDoc(A, 2, "accepted")
put(A, get(A) .. "Edited after sealing.\n")
eq(ITAM.sealState(A), "changed", "the seal does not match")
local text = get(A)
local before = snap(A)
p = ITAM.versionPlan(A, text, changed(text))
check(p ~= nil and p.refuse ~= nil, "a changed page is refused")
name, err = ITAM.newVersion(A, { text = changed(text) })
eq(name, nil, "newVersion refuses a changed page")
eq(snap(A), before, "nothing written (changed)")
-- a page of another name, which never had a seal
local U = "Decision/Approved/VerT8"
sealedDoc(U, 2, "accepted", false)
eq(ITAM.sealState(U), "unsealed", "no seal")
text = get(U)
before = snap(U)
p = ITAM.versionPlan(U, text, changed(text))
check(p ~= nil and p.refuse ~= nil, "a page without a seal is refused")
name, err = ITAM.newVersion(U, { text = changed(text) })
eq(name, nil, "newVersion refuses a page without a seal")
eq(snap(U), before, "nothing written (unsealed)")
wipe(U)
cleanAll()
'

case_ "new version, client without the workflow: a page with a seal is refused" "$VER"'
cleanAll()
sealedDoc(A, 2, "accepted")
local text = get(A)
local before = snap(A)
local c0 = ITAM.config
ITAM.config = function() local cfg = c0() cfg.dr.workflow = nil return cfg end
local p = ITAM.versionPlan(A, text, changed(text))
local name, err = ITAM.newVersion(A, { text = changed(text) })
ITAM.config = c0
check(p ~= nil and p.refuse ~= nil and has(p.refuse, "Reload"), "versionPlan refuses, naming the reload: " .. tostring(p and p.refuse))
eq(name, nil, "newVersion refuses")
check(has(err, "Reload"), "newVersion names the reload: " .. tostring(err))
eq(snap(A), before, "nothing written")
cleanAll()
'

case_ "new version, workflow: the version, status and approvals of the proposed text" "$VER"'
cleanAll()
sealedDoc(A, 2, "accepted")
local old = get(A)
local new = changed(old)
local function plan(text) return ITAM.versionPlan(A, old, text) end
local function withVersion(v) return ITAM.setFrontmatter(new, { version = v }) end
local p = plan(new)
check(p ~= nil and p.refuse == nil and p.to == 3, "version unchanged: a plan")
p = plan(withVersion(2))
check(p ~= nil and p.refuse == nil and p.to == 3, "version written as 2: a plan")
p = plan(withVersion(3))
check(p ~= nil and p.refuse == nil and p.to == 3, "version n+1: a plan")
check(not has(p.text, "version: 4") and has(p.text, "version: 3"), "the draft gets n+1")
p = plan(withVersion(4))
check(p ~= nil and has(p.refuse, "status, version and approvals"), "n+2 is refused")
p = plan(withVersion(1))
check(p ~= nil and p.refuse ~= nil, "lowered is refused")
p = plan(ITAM.setFrontmatter(new, {}, { "version" }))
check(p ~= nil and p.refuse ~= nil, "removed while n > 1 is refused")
p = plan(ITAM.setFrontmatter(new, { status = "draft" }))
check(p ~= nil and has(p.refuse, "status, version and approvals"), "status is refused")
p = plan(ITAM.setFrontmatter(new, { approvals = { { by = "@x" } } }))
check(p ~= nil and has(p.refuse, "status, version and approvals"), "approvals are refused")
local before = snap(A, DRAFT)
local name, err = ITAM.newVersion(A, { text = withVersion(4) })
eq(name, nil, "newVersion refuses n+2")
eq(snap(A, DRAFT), before, "nothing written")
cleanAll()
'

case_ "new version, workflow: a failure inside the run rewinds everything" "$VER"'
cleanAll()
sealedDoc(A, 2, "accepted")
local old = get(A)
local new = changed(old)
local before = snap(A, DRAFT)
local carry0 = ITAM.carryText
local calls = 0
-- the first call is the plan (outside the run), the second the carry-over inside it
ITAM.carryText = function(...)
	calls = calls + 1
	if calls == 1 then return carry0(...) end
	error("boom in the carry-over")
end
local ok, name, err = pcall(ITAM.newVersion, A, { text = new })
ITAM.carryText = carry0
check(ok, "no error escapes: " .. tostring(name))
eq(name, nil, "newVersion returns nil")
check(has(err, "boom"), "and the reason: " .. tostring(err))
eq(snap(A, DRAFT), before, "nothing written: no draft, the page in force byte-identical")
eq(ITAM.sealState(A), "sealed", "still sealed")
eq(ITAM.unfinishedJournal(), nil, "no journal left")
cleanAll()
'

case_ "new version, workflow: no constants (other names, another folder, an action of the space)" "$VER"'
cleanAll()
local c, a = ITAM.cond, ITAM.actions
local function build(actions, label)
	return {
		states = {
			ent = { dot = "🟤" },
			rev = { dot = "🟡", active = true, sealed = true },
			live = { dot = "🟢", active = true, sealed = true, inForce = true },
			gone = { dot = "⚪", sealed = true },
		},
		transitions = {
			{ name = "go", label = "Go", from = "ent", to = "rev",
				when = { c.isOwnerOr("deciders"), c.hasRole("deciders") },
				actions = { a.assignId, a.resolve("deciders"), a.requestVotes("deciders") } },
			{ name = "approve", label = "Approve", from = "rev", to = "rev",
				when = { c.isIn("deciders"), c.notYetVoted }, actions = { a.vote("approve") } },
			{ name = "accept", label = "Accepted", from = "rev", to = "live", auto = true,
				when = { c.quorum("approve") },
				actions = { a.archiveCurrent("Decision/Archive/", "gone"), a.moveTo("Decision/Approved/") } },
			{ name = "rework", label = label, from = "live", to = "ent",
				when = { c.isOwnerOr("deciders"), c.noOpenDraft }, actions = actions },
		},
	}
end
local function sealedLive()
	sealedDoc(A, 2, "live")
	return get(A)
end
-- another name and label, copyToDraft to another folder
local result = ITAM.useWorkflow(build({ a.copyToDraft("Elsewhere/"), a.newVersion }, "Rework it"))
eq(#result.errors, 0, "the workflow is valid: " .. table.concat(result.errors, "|"))
local old = sealedLive()
local new = changed(old)
local p = ITAM.versionPlan(A, old, new)
check(p ~= nil and p.refuse == nil, "a plan: " .. tostring(p and p.refuse))
eq(p.transition, "rework", "the transition of this workflow")
eq(p.label, "Rework it", "its label")
eq(p.draft, "Elsewhere/VerT", "the folder of copyToDraft")
local name, err = ITAM.newVersion(A, { text = new })
eq(name, "Elsewhere/VerT", "newVersion writes there: " .. tostring(err))
eq((fmOf("Elsewhere/VerT") or {}).status, "ent", "the state of this workflow")
eq((fmOf("Elsewhere/VerT") or {}).version, 3, "version 3")
eq(get(A), old, "the page in force is untouched")
wipe("Elsewhere/VerT")
-- an action of the space'"'"'s own makes the draft: no name in the plan, the real page returned
local own = function(ctx)
	local target = "Mine/" .. string.match(ctx.page, "[^/]+$")
	ctx.write(target, ITAM.setFrontmatter(ctx.text, { status = ctx.to }, { "approvals" }))
	ctx.page = target
end
result = ITAM.useWorkflow(build({ own, a.newVersion }, "Rework it"))
eq(#result.errors, 0, "the second workflow is valid: " .. table.concat(result.errors, "|"))
old = sealedLive()
new = changed(old)
p = ITAM.versionPlan(A, old, new)
check(p ~= nil and p.refuse == nil, "a plan with an action of the space: " .. tostring(p and p.refuse))
eq(p.draft, nil, "no draft name")
name, err = ITAM.newVersion(A, { text = new })
eq(name, "Mine/VerT", "newVersion returns the real page: " .. tostring(err))
check(has(get("Mine/VerT"), "New body"), "with the change")
cleanAll()
'

case_ "new version, workflow: a refused workflow refuses, and a page that is not a decision is no step" "$VER"'
cleanAll()
sealedDoc(A, 2, "accepted")
local old = get(A)
local new = changed(old)
local before = snap(A, DRAFT)
ITAM.useWorkflow(function() error("refused for the test") end)
eq(ITAM.workflow(), nil, "none in use")
local p = ITAM.versionPlan(A, old, new)
check(p ~= nil and has(p.refuse, "refused"), "versionPlan refuses: " .. tostring(p and p.refuse))
local name, err = ITAM.newVersion(A, { text = new })
eq(name, nil, "newVersion refuses")
eq(snap(A, DRAFT), before, "nothing written")
ITAM.useWorkflow(ITAM.workflows.default)
local other = string.gsub(old, "tags: dr", "tags: other")
eq(ITAM.versionPlan(A, other, changed(other)), nil, "not tagged dr: nil")
cleanAll()
'

# The pages below the seals page: one per decision, one per run (workflow.lua, "Seals"), and the move of
# what the one page of 0.11.5 and older held.
read -r -d '' SEP <<'LUA'
local ROOT = ITAM.config().dr.seals
local A, B, C = "Decision/Approved/SepA", "Decision/Approved/SepB", "Decision/Approved/SepC"
local function has(text, needle) return text ~= nil and string.find(text, needle, 1, true) ~= nil end
local function pageOf(name) return ROOT .. "/" .. string.sub(crypto.sha256(name), 1, 32) end
local function forget(name) ITAM.io.changeRecord(name, function(r) r.seal, r.acks, r.reissued = nil, {}, {} end) end
local function cleanSep()
	for _, name in ipairs({ A, B, C }) do forget(name) wipe(name) end
	for _, short in ipairs({ "SepA", "SepB" }) do forget("Decision/Drafts/" .. short) clean(short) end
end
-- the seals page as 0.11.5 wrote it
local function oldPage(data)
	space.writePage(ROOT, "# ITAM seals\n\nWritten by ITAM; do not edit.\n\n```yaml\n" .. yaml.stringify(data) .. "```\n")
end
local function seal(sha, at) return { sha256 = sha, version = 1, sealed = at, by = "bob" } end
-- the pages written or deleted while `work` runs
local function touched(work)
	local write0, delete0, names = space.writePage, space.deletePage, {}
	space.writePage = function(name, text) names[name] = true return write0(name, text) end
	space.deletePage = function(name) names[name] = true return delete0(name) end
	local ok, err = pcall(work)
	space.writePage, space.deletePage = write0, delete0
	check(ok, "no error: " .. tostring(err))
	return names
end
LUA

case_ "seal pages: two decisions share no page, also not in a run" "$SEP"'
cleanSep()
local pair = "@" .. ME .. ", @bob"
for _, short in ipairs({ "SepA", "SepB" }) do
	put("Decision/Drafts/" .. short, draftText(pair))
	local ok, why = run("Decision/Drafts/" .. short, "submit")
	check(ok, "submit: " .. tostring(why))
end
local first = touched(function() check(run("Decision/Drafts/SepA", "approve"), "approve A") end)
local second = touched(function() check(run("Decision/Drafts/SepB", "approve"), "approve B") end)
check(first[pageOf("Decision/Drafts/SepA")], "the record of A is written")
check(second[pageOf("Decision/Drafts/SepB")], "the record of B is written")
for name in pairs(first) do check(not second[name], "both write " .. name) end
check(not first[ROOT], "the page they all share is not written")
local text = get(pageOf("Decision/Drafts/SepA"))
check(has(text, "page: Decision/Drafts/SepA") and has(text, "hide: true") and not has(text, "null"), "the record page: " .. tostring(text))
eq(#ITAM.unfinishedJournals(), 0, "no journal is left")
local runs = 0
for name in pairs(first) do
	if has(name, ROOT .. "/Run ") then
		runs = runs + 1
		eq(ITAM.io.read(name), nil, "the page of the run is gone")
	end
end
eq(runs, 1, "the run had a page of its own")
cleanSep()
eq(get(pageOf("Decision/Drafts/SepA")) and "there" or nil, nil, "a record with nothing in it has no page")
eq(ITAM.sealOf("Decision/Drafts/SepA"), nil, "no seal")
'

case_ "seal pages: the run of another browser: its journal stays, a failing run rewinds its own" "$SEP"'
cleanSep()
decisionText = "---\ntags: dr\nstatus: a\nversion: 1\n---\nBody\n"
put(A, "other, half done\n")
space.writePage(ROOT .. "/Run other", "```yaml\n" .. yaml.stringify({ run = "other", at = "2026-01-01T10:00:00", by = "bob",
	entries = { { kind = "page", name = A, existed = true, old = "other, before\n" } } }) .. "```\n")
put(B, decisionText)
ITAM.useWorkflow({ states = { a = {}, b = { sealed = true } }, transitions = { { name = "go", from = "a", to = "b",
	actions = { function(ctx) ctx.write(ctx.page, ctx.text .. "more\n") ctx.seal(ctx.page) error("boom") end } } } })
local ok = ITAM.run(B, "go")
check(not ok, "the run fails")
eq(get(B), decisionText, "its page is rewound")
eq(ITAM.sealOf(B), nil, "and its seal")
eq(get(A), "other, half done\n", "the page of the other run is untouched")
eq(#ITAM.unfinishedJournals(), 1, "the other journal is still there")
eq(ITAM.rewind("nobody"), 0, "an unknown run rewinds nothing")
eq(ITAM.rewind("other"), 1, "rewound by its id")
eq(get(A), "other, before\n", "its page is back")
eq(#ITAM.unfinishedJournals(), 0, "no journal is left")
-- a number another browser took since is not given out again
local before = ITAM.io.readSeals().nextId
ITAM.useWorkflow({ states = { a = {}, b = {} }, transitions = { { name = "go", from = "a", to = "b",
	actions = { ITAM.actions.assignId, function(ctx)
		space.writePage(ROOT, "```yaml\nnextId: 9000\n```\n")
		error("boom")
	end } } } })
ITAM.run(B, "go")
eq(ITAM.io.readSeals().nextId, 9000, "the counter stays where the other browser put it")
space.writePage(ROOT, "```yaml\n" .. yaml.stringify({ nextId = before }) .. "```\n")
cleanSep()
'

case_ "migration: the old page is read as it is, moves with the first write, and nothing is lost" "$SEP"'
cleanSep()
local nextId = ITAM.io.readSeals().nextId or 5
put(A, "a\n")
put(B, "b\n")
local shaA = ITAM.io.sha("a\n")
local again = { page = A, at = "2026-01-02T10:00:00", by = "bob", kind = "manual", was = "x", now = shaA }
local gone_ = { page = C, at = "2026-01-01T10:00:00", by = "bob", kind = "manual", was = "x", now = "y" }
oldPage({ nextId = nextId, pages = { [A] = seal(shaA, "2026-01-01T10:00:00"), [B] = seal("bbb", "2026-01-01T10:00:00") },
	acks = { [A] = { bob = { version = 1, date = "2026-01-01" } } }, reissued = { gone_, again } })
local function whole(when)
	local data = ITAM.io.readSeals()
	eq(ITAM.sealState(A), "sealed", when .. ": A")
	eq(ITAM.sealState(B), "changed", when .. ": B")
	eq(((data.acks[A] or {}).bob or {}).version, 1, when .. ": the acknowledgement")
	local mine = {}
	for _, entry in ipairs(data.reissued) do
		if entry.page == A or entry.page == C then table.insert(mine, entry.page) end
	end
	eq(table.concat(mine, "|"), C .. "|" .. A, when .. ": the records, oldest first")
	eq(data.nextId, nextId, when .. ": the counter")
end
local names = touched(function() whole("before") ITAM.drReport() end)
eq(next(names), nil, "reading writes nothing")
-- the first write, on another decision
names = touched(function() ITAM.io.changeRecord("Decision/Approved/SepC", function() end) end)
check(names[pageOf(A)] and names[pageOf(B)] and names[pageOf(C)] and names[ROOT], "everything is moved")
whole("after")
check(not has(get(ROOT), "sha256") and has(get(ROOT), "nextId: " .. nextId), "the old page holds the counter only")
eq(next(touched(function() eq(ITAM.migrateSeals(), 0, "a second time") end)), nil, "and writes nothing")
cleanSep()
'

case_ "migration: started again after a stop, the old page comes back, an old client seals" "$SEP"'
cleanSep()
local nextId = ITAM.io.readSeals().nextId
local old = { nextId = nextId, pages = { [A] = seal("a1", "2026-01-01T10:00:00"), [B] = seal("b1", "2026-01-01T10:00:00") },
	acks = { [A] = { bob = { version = 1, date = "2026-01-01" }, carol = { version = 3, date = "2026-01-01" } } },
	reissued = { { page = A, at = "2026-01-01T10:00:00", by = "bob", kind = "manual", was = "x", now = "a1" } } }
oldPage(old)
-- it stops at the second write
local write0, count = space.writePage, 0
space.writePage = function(name, text)
	count = count + 1
	if count == 2 then error("no connection") end
	return write0(name, text)
end
local ok = pcall(ITAM.migrateSeals)
space.writePage = write0
check(not ok, "it stopped")
check(has(get(ROOT), "a1") and has(get(ROOT), "b1"), "the old page is whole")
eq((ITAM.sealOf(A) or {}).sha256, "a1", "A counts")
eq((ITAM.sealOf(B) or {}).sha256, "b1", "B counts")
eq(ITAM.migrateSeals(), 2, "started again")
local r = ITAM.io.record(A)
eq(#r.reissued, 1, "a record is not doubled")
-- the old page comes back (a second browser that had it still): what is newer on the page of the decision stays
ITAM.io.changeRecord(A, function(rec)
	rec.seal = seal("a2", "2026-01-05T10:00:00")
	rec.acks.bob = { version = 2, date = "2026-01-05" }
end)
oldPage(old)
eq((ITAM.sealOf(A) or {}).sha256, "a2", "the newer seal counts before the move")
ITAM.migrateSeals()
r = ITAM.io.record(A)
eq((r.seal or {}).sha256, "a2", "and after it")
eq(r.acks.bob and r.acks.bob.version, 2, "the acknowledgement of the higher version")
eq(r.acks.carol and r.acks.carol.version, 3, "of each person")
eq(#r.reissued, 1, "still one record")
-- a client with an older ITAM seals again
oldPage({ pages = { [B] = seal("b9", "2026-01-09T10:00:00") }, nextId = nextId })
ITAM.migrateSeals()
eq((ITAM.sealOf(B) or {}).sha256, "b9", "its newer seal is taken over")
eq((ITAM.sealOf(A) or {}).sha256, "a2", "the others stay")
eq(ITAM.io.readSeals().nextId, nextId, "the counter")
cleanSep()
'

case_ "migration: an unfinished run of the old page, a removed seal, a page that cannot be read" "$SEP"'
cleanSep()
local nextId = ITAM.io.readSeals().nextId
put(A, "half done\n")
oldPage({ nextId = nextId, pages = { [A] = seal("new", "2026-01-02T10:00:00"), [B] = seal("b1", "2026-01-01T10:00:00") }, acks = {},
	journal = { run = "1700000000", entries = { { kind = "seal", name = A, existed = true, old = seal("old", "2026-01-01T10:00:00") },
		{ kind = "page", name = A, existed = true, old = "before\n" } } } })
eq(#ITAM.unfinishedJournals(), 1, "the run is listed before the move")
ITAM.migrateSeals()
eq(#ITAM.unfinishedJournals(), 1, "and after it")
eq(ITAM.rewind("1700000000"), 2, "it can be rewound")
eq(get(A), "before\n", "the page")
eq((ITAM.sealOf(A) or {}).sha256, "old", "the seal")
-- Remove on a space that has not moved yet: the seal does not come back from the old page
oldPage({ nextId = nextId, pages = { [C] = seal("c1", "2026-01-01T10:00:00") } })
wipe(C)
check(ITAM.drRemoveSeal(C), "removed")
eq(ITAM.sealOf(C), nil, "and stays removed")
-- conflict markers in the old page: nothing is overwritten
local broken = "# ITAM seals\n\n```yaml\npages:\n<<<<<<< a\n  x: { sha256: a }\n=======\n  y: { sha256: b }\n>>>>>>> b\n```\n"
space.writePage(ROOT, broken)
local ok, why = pcall(ITAM.seal, A)
check(not ok and has(tostring(why), "cannot be read"), "refused: " .. tostring(why))
eq(get(ROOT), broken, "the page is untouched")
-- its decisions do not pass for free to change, also without a workflow
local text = "---\ntags: dr\nstatus: accepted\nversion: 1\n---\nx\n"
put(B, text)
eq(ITAM.sealState(B), "changed", "it may be sealed in there")
local report = ITAM.drReport({ pages = { B } })
eq(report.unreadable[1], ROOT, "the page to repair is listed")
eq(#report.unsealed, 0, "not offered for Seal all")
eq(report.changed[1] and report.changed[1].page, B, "listed as changed")
ITAM.useWorkflow(nil)
local got = ITAM.newVersion(B)
ITAM.useWorkflow(ITAM.workflows.default)
eq(got, nil, "New Version refuses")
eq(get(B), text, "the decision is untouched")
-- a damaged journal is not silent
space.writePage(ROOT .. "/Run bad", "```yaml\nrun: {\n```\n")
check(has(table.concat(ITAM.io.readSeals().unreadable, "|"), ROOT .. "/Run bad"), "a damaged journal is listed")
space.deletePage(ROOT .. "/Run bad")
space.writePage(ROOT, "```yaml\n" .. yaml.stringify({ nextId = nextId }) .. "```\n")
cleanSep()
'

case_ "seal pages: conflict markers of the sync are merged, an unreadable page is never overwritten" "$SEP"'
cleanSep()
local nextId = ITAM.io.readSeals().nextId or 5
-- the counter, raised by two browsers
space.writePage(ROOT, "```yaml\n<<<<<<< SB sha256:aa\nnextId: 9001\n||||||| SB BASE sha256:cc\nnextId: 9000\n=======\nnextId: 9002\n>>>>>>> SB sha256:bb\n```\n")
eq(ITAM.io.readSeals().nextId, 9002, "the higher number")
put(A, "a\n")
ITAM.seal(A)
eq(ITAM.sealState(A), "sealed", "the space is not blocked")
-- the record, changed by two browsers
put(A, "b\n")
local function side(sha, at, who, version) return "seal:\n  sha256: " .. sha .. "\n  sealed: \"" .. at .. "\"\nacks:\n  " .. who .. ":\n    version: "
	.. version .. "\nreissued:\n  - page: " .. A .. "\n    at: \"" .. at .. "\"\n    kind: manual\n" end
space.writePage(pageOf(A), "```yaml\npage: " .. A .. "\n<<<<<<< SB sha256:aa\n" .. side(ITAM.io.sha("b\n"), "2026-02-02T10:00:00", "bob", 1)
	.. "||||||| SB BASE sha256:cc\nseal:\n  sha256: old\n=======\n" .. side("older", "2026-02-01T10:00:00", "carol", 2) .. ">>>>>>> SB sha256:bb\n```\n")
eq(ITAM.sealState(A), "sealed", "the newer seal counts")
ITAM.io.changeRecord(A, function() end)
local r = ITAM.io.record(A)
check(not has(get(pageOf(A)), "<<<<"), "the next write resolves it")
check(r.acks.bob and r.acks.carol, "both acknowledgements")
eq(#r.reissued, 2, "both records")
eq(ITAM.sealState(A), "sealed", "still the newer seal")
-- a page that is damaged in another way
local text = "---\ntags: dr\nstatus: accepted\nversion: 1\n---\nx\n"
put(B, text)
ITAM.seal(B)
local damaged = "```yaml\npage: " .. B .. "\nseal: {\n```\n"
space.writePage(pageOf(B), damaged)
eq(ITAM.sealState(B), "changed", "not free to change")
for what, work in pairs({ seal = function() ITAM.seal(B) end, change = function() ITAM.io.changeRecord(B, function() end) end,
	move = function() oldPage({ nextId = 5, pages = { [B] = seal("b1", "2026-01-01T10:00:00") } }) ITAM.migrateSeals() end }) do
	local ok, why = pcall(work)
	check(not ok and has(tostring(why), "cannot be read") and has(tostring(why), B), what .. ": refused: " .. tostring(why))
	eq(get(pageOf(B)), damaged, what .. ": the page is untouched")
end
check(has(get(ROOT), "b1"), "the old page keeps its seal")
local report = ITAM.drReport({ pages = { B } })
eq(report.unreadable[1], pageOf(B), "listed")
eq(report.changed[1] and report.changed[1].page, B, "and its decision as changed")
eq(#report.unsealed, 0, "not offered for Seal all")
check(has(ITAM.views.drChanged().html.outerHTML, "Seal pages that cannot be read"), "the section")
space.writePage(ROOT, "```yaml\n" .. yaml.stringify({ nextId = nextId }) .. "```\n")
ITAM.io.write(pageOf(B), "```yaml\npage: " .. B .. "\n```\n")
cleanSep()
'

case_ "a run that died: it is not rewound over later work; Rewind asks, and offers to forget it" "$SEP"'
cleanSep()
local name = "Decision/Drafts/SepA"
local draft = draftText()
put(name, draft .. "half done\n")
local function dead(new)
	put(ROOT .. "/Run dead", "```yaml\n" .. yaml.stringify({ run = "dead", at = "2026-01-01T10:00:00", by = "bob",
		entries = { { kind = "page", name = name, existed = true, old = draft, new = new } } }) .. "```\n")
end
dead(ITAM.io.sha(draft .. "half done\n"))
local confirm0, question, label, answer = ITAM.bar.confirm, nil, nil, false
ITAM.bar.confirm = function(q, l) question, label = q, l return answer end
eq(#ITAM.rewindBlockers("dead"), 0, "as the run left it")
local ok, why = ITAM.drRewindAsking("dead")
check(not ok and why == "cancelled", "Cancel")
check(label == "Rewind" and has(question, name), "the question names the page")
eq(#ITAM.unfinishedJournals(), 1, "Cancel changes nothing")
-- somebody goes on with the page
check(run(name, "submit"), "submit")
local later = get(name)
local count, reason = ITAM.rewind("dead")
eq(count, 0, "refused")
check(has(reason, name), "names the page: " .. tostring(reason))
eq(get(name), later, "the later work stays")
answer = true
ok, why = ITAM.drRewindAsking("dead")
check(ok, "forgotten: " .. tostring(why))
eq(label, "Forget", "asked to forget")
eq(get(name), later, "the page stays")
eq(ITAM.sealState(name), "sealed", "and its seal")
eq(#ITAM.unfinishedJournals(), 0, "the run is gone")
-- as the run left it: rewound
put(name, draft .. "half done\n")
dead(ITAM.io.sha(draft .. "half done\n"))
ok, why = ITAM.drRewindAsking("dead")
check(ok, "rewound: " .. tostring(why))
eq(get(name), draft, "the old text")
-- the copy a sync conflict makes is no run
dead("x")
space.writePage(ROOT .. "/Run dead.conflicted-abcdef12", get(ROOT .. "/Run dead"))
eq(#ITAM.unfinishedJournals(), 1, "the copy is not listed")
space.deletePage(ROOT .. "/Run dead.conflicted-abcdef12")
ITAM.forgetRun("dead")
ITAM.bar.confirm = confirm0
cleanSep()
'

case_ "migration: another browser finishes it meanwhile; an old client in the middle of a run" "$SEP"'
cleanSep()
local nextId = ITAM.io.readSeals().nextId
local old = { nextId = nextId, pages = { [A] = seal("a1", "2026-01-01T10:00:00"), [B] = seal("b1", "2026-01-01T10:00:00") } }
oldPage(old)
-- before the second record is written the other browser has moved everything and removed a seal
local write0, count = space.writePage, 0
space.writePage = function(name, text)
	local result = write0(name, text)
	count = count + 1
	if count == 1 then
		write0(ROOT, "```yaml\nnextId: " .. nextId .. "\n```\n")
	end
	return result
end
local ok, why = pcall(ITAM.migrateSeals)
space.writePage = write0
check(ok, "no error: " .. tostring(why))
check(ITAM.sealOf(A) == nil or ITAM.sealOf(B) == nil, "the removed seal does not come back")
eq(count, 1, "nothing more is written")
cleanSep()
-- an old client writes its journal in two halves, with the move in between
put(A, "a half\n")
put(B, "b half\n")
local function half(name, text)
	oldPage({ nextId = nextId, pages = {}, acks = {}, journal = { run = "1700000001",
		entries = { { kind = "page", name = name, existed = true, old = text } } } })
end
half(A, "a before\n")
ITAM.migrateSeals()
half(B, "b before\n")
eq(#ITAM.unfinishedJournals(), 1, "one run")
eq(#ITAM.unfinishedJournals()[1].entries, 2, "both halves, before the move")
ITAM.migrateSeals()
local journal = ITAM.unfinishedJournals()[1] or {}
eq(#(journal.entries or {}), 2, "and after it")
check(journal.moved and journal.at, "marked, with its time")
check(has(ITAM.views.drChanged().html.outerHTML, "with an older ITAM"), "the detection page says so")
eq(ITAM.rewind("1700000001"), 2, "rewound")
check(get(A) == "a before\n" and get(B) == "b before\n", "both pages are back")
cleanSep()
'

# A rename made in SilverBullet (index.renamePageCommand, what Page: Rename runs) and the seals.
# The pages, a decision D that links P in every form, and what the seals page says about it.
read -r -d '' REN <<'LUA'
local P, Q, R, D = "Ren/P", "Ren/Q", "Ren/R", "Decision/Approved/Ren"
local E = "Decision/Approved/RenE"
local function has(text, needle) return text ~= nil and string.find(text, needle, 1, true) ~= nil end
local function pause(ms) js.window.eval("new Promise(function (r) { setTimeout(r, " .. ms .. "); })") end
local function cleanRen()
	for _, name in ipairs({ P, Q, R, D, E, "Decision/Drafts/Ren" }) do wipe(name) end
	for _, name in ipairs({ D, E, "Decision/Drafts/Ren" }) do
		ITAM.io.changeRecord(name, function(r) r.seal, r.acks = nil, {} end)
	end
	for _, entry in ipairs(ITAM.io.readSeals().reissued) do
		ITAM.io.changeRecord(entry.page, function(r) r.reissued = {} end)
	end
end
-- a decision whose related and body are given
local function decision(name, body, related, status)
	put(name, "---\ntags: dr\nstatus: " .. (status or "accepted") .. "\nversion: 3\nowner: \"@" .. ME .. "\"\ndeciders: \"@" .. ME
		.. ", @bob\"\n# a comment that has to survive\n" .. (related and ("related:\n  - \"[[" .. related .. "]]\"\n  - \"[[index]]\"\n") or "")
		.. "---\n# Title\n\n" .. body .. "\n")
end
local LINKS = "See [[Ren/P]], [[Ren/P|the page]] and [[Ren/P#Part]]."
-- through the command itself; it waits for the index before it plans, and for the listeners after
local function rename(from, to)
	return system.invokeFunction("index.renamePageCommand", { oldPage = from, page = to })
end
local function record() return ITAM.io.readSeals().reissued end
local function open(name)
	editor.navigate(name)
	for _ = 1, 40 do
		if editor.getCurrentPage() == name then break end
		pause(250)
	end
	pause(500)
end
LUA

case_ "rename, fact 1: file:renamed comes with the pair, after the links are rewritten, before the call returns" "$REN"'
cleanRen()
put(P, "# Part\n")
decision(D, LINKS, P)
SEEN = {}
if not RENLISTENER then
	RENLISTENER = true
	event.listen { name = "file:renamed", run = function(e)
		table.insert(SEEN, { from = e.data[1].from, to = e.data[1].to, count = #e.data, text = select(2, pcall(space.readPage, "Decision/Approved/Ren")) })
	end }
end
rename(P, Q)
eq(#SEEN, 1, "one event when the call has returned")
eq(SEEN[1] and SEEN[1].from, "Ren/P.md", "from")
eq(SEEN[1] and SEEN[1].to, "Ren/Q.md", "to")
eq(SEEN[1] and SEEN[1].count, 1, "one pair")
check(SEEN[1] and has(SEEN[1].text, "[[Ren/Q]]") and not has(SEEN[1].text, "Ren/P"), "the linking page already holds the new link")
cleanRen()
'

case_ "rename, fact 2: relinkText gives the text from before the rename back, byte for byte" "$REN"'
cleanRen()
put(P, "# Part\n")
decision(D, LINKS, P)
local before = get(D)
rename(P, Q)
local after = get(D)
check(has(after, "See [[Ren/Q]], [[Ren/Q|the page]] and [[Ren/Q#Part]].") and has(after, "- \"[[Ren/Q]]\""), "rewritten: " .. tostring(after))
eq(ITAM.relinkText(after, Q, P), before, "back")
cleanRen()
'

case_ "rename, fact 3: a sealed decision open in the editor is sealed again, no question, no draft" "$REN"'
cleanRen()
put(P, "# Part\n")
decision(D, LINKS, P)
ITAM.seal(D)
open(D)
ITAM.bar.load(D)
check(ITAM.bar.kept() and ITAM.bar.kept().verified, "the sealed text is kept")
local invoke0, asked = ITAM.bar.invoke, 0
ITAM.bar.invoke = function() asked = asked + 1 return false, "test" end
ITAM.bar.quiet = false
rename(P, Q)
pause(1500)
eq(asked, 0, "no question")
eq(get("Decision/Drafts/Ren"), nil, "no draft")
check(has(get(D), "[[Ren/Q#Part]]") and not has(get(D), "Ren/P"), "the space holds the new links")
eq(editor.getText(), get(D), "and so does the editor")
eq(ITAM.sealState(D), "sealed", "sealed")
eq(ITAM.sealOf(D).sha256, ITAM.io.sha(get(D)), "over the text of the space")
eq(ITAM.bar.kept().text, get(D), "the text kept is the new sealed text")
check(ITAM.bar.kept().verified, "and it matches its seal")
-- the next real change asks as before
local sealed = editor.getText()
editor.replaceRange(#sealed, #sealed, "TYPED")
for _ = 1, 20 do if asked > 0 then break end pause(100) end
ITAM.bar.modified()
eq(asked, 1, "a real change asks once")
eq(editor.getText(), sealed, "and the sealed text is back")
ITAM.bar.invoke = invoke0
pause(1500)
open("index")
cleanRen()
'

case_ "rename: a decision in force is sealed again, with a record; its version stays" "$REN"'
cleanRen()
put(P, "# Part\n")
decision(D, LINKS, P)
ITAM.seal(D)
local was = ITAM.sealOf(D).sha256
rename(P, Q)
eq(ITAM.sealState(D), "sealed", "sealed")
local entry = ITAM.sealOf(D)
eq(entry.sha256, ITAM.io.sha(get(D)), "the hash of the new text")
check(entry.sha256 ~= was, "another hash")
eq(entry.version, 3, "version")
eq(entry.by, ME, "by the person who renamed")
local list = record()
eq(#list, 1, "one record")
local r = list[1] or {}
eq(r.page, D, "page") eq(r.kind, "rename", "kind") eq(r.by, ME, "by") eq(r.was, was, "was") eq(r.now, entry.sha256, "now")
eq(r.at, entry.sealed, "at")
eq(#(r.renames or {}), 1, "one pair")
eq(r.renames and r.renames[1].from, P, "from") eq(r.renames and r.renames[1].to, Q, "to")
eq(ITAM.unfinishedJournal(), nil, "no journal")
check(not ITAM.running, "no run left going")
cleanRen()
'

case_ "rename: changed before, not linked, or a link to the new name before: left as it is, no record" "$REN"'
cleanRen()
put(P, "# Part\n")
-- one word differs before the rename
decision(D, LINKS, P)
ITAM.seal(D)
put(D, string.gsub(get(D), "Title", "Titel"))
-- differs and does not link P
decision(E, "Nothing.", nil)
ITAM.seal(E)
put(E, string.gsub(get(E), "Nothing", "Something"))
local textE = get(E)
local before = yaml.stringify(ITAM.io.readSeals())
rename(P, Q)
check(has(get(D), "[[Ren/Q]]"), "the link was rewritten")
eq(ITAM.sealState(D), "changed", "one word: changed")
eq(ITAM.sealState(E), "changed", "no link: changed")
eq(get(E), textE, "no link: untouched")
eq(yaml.stringify(ITAM.io.readSeals()), before, "the seals page is as before: entries and no record")
-- a link to the new name was there before the rename
cleanRen()
put(P, "# Part\n")
decision(D, LINKS .. " And [[Ren/Q]].", P)
ITAM.seal(D)
before = yaml.stringify(ITAM.io.readSeals())
rename(P, Q)
eq(ITAM.sealState(D), "changed", "a link to the new name before: changed")
eq(yaml.stringify(ITAM.io.readSeals()), before, "the seals page is as before")
cleanRen()
'

case_ "rename: a vote on a decision under vote still counts; two renames one after the other" "$REN"'
cleanRen()
put(P, "# Part\n")
local V = "Decision/Drafts/Ren"
put(V, draftText("@" .. ME .. ", @bob", "related: \"[[Ren/P]]\"\n"))
local ok, why = run(V, "submit")
check(ok, "submit: " .. tostring(why))
ok, why = run(V, "approve")
check(ok, "approve: " .. tostring(why))
rename(P, Q)
eq(ITAM.sealState(V), "sealed", "sealed after the first rename")
check(has(get(V), "[[Ren/Q]]"), "the link is rewritten")
eq(#ITAM.io.validVotes(fmOf(V), get(V)), 1, "the vote counts")
rename(Q, R)
eq(ITAM.sealState(V), "sealed", "sealed after the second rename")
eq(#ITAM.io.validVotes(fmOf(V), get(V)), 1, "the vote still counts")
local list = record()
eq(#list, 2, "two records")
eq(list[2] and list[2].was, list[1] and list[1].now, "the second starts where the first ended")
eq(#ITAM.drReport({ pages = { V } }).votes, 0, "no vote reported as no longer counting")
ok, why = run(V, "approve", BOB)
check(ok, "the second vote: " .. tostring(why))
eq((fmOf("Decision/Approved/Ren") or {}).status, "accepted", "both votes accept it")
clean("Ren")
cleanRen()
'

case_ "rename: a batch in which two linked pages move" "$REN"'
cleanRen()
put(P, "# Part\n")
put(Q, "# Q\n")
decision(D, LINKS .. " [[Ren/Q]]", Q)
ITAM.seal(D)
system.invokeFunction("index.renamePrefixCommand", { oldPrefix = "Ren/", newPrefix = "Ren2/", disableConfirmation = true })
check(has(get(D), "[[Ren2/P]]") and has(get(D), "[[Ren2/Q]]") and not has(get(D), "Ren/"), "both links rewritten")
eq(ITAM.sealState(D), "sealed", "sealed")
eq(#record(), 1, "one record for the page")
eq(#(record()[1].renames or {}), 2, "with both pairs")
wipe("Ren2/P")
wipe("Ren2/Q")
cleanRen()
'

case_ "rename: the sealed decision itself: entry and acknowledgements move; an entry at the new name stays" "$REN"'
cleanRen()
decision(D, "Body")
ITAM.seal(D)
ITAM.io.changeRecord(D, function(r) r.acks = { bob = { version = 3, date = "2026-01-01" } } end)
ITAM.io.changeRecord(E, function(r) r.acks = { carol = { version = 9, date = "2026-01-01" } } end)
local was = ITAM.sealOf(D)
local flash0, said = editor.flashNotification, {}
editor.flashNotification = function(message) if has(message, "ITAM:") then table.insert(said, message) end end
rename(D, E)
editor.flashNotification = flash0
eq(table.concat(said, "|"), "ITAM: the seal moved with the page: " .. E, "the notification")
eq(ITAM.sealState(E), "sealed", "sealed under the new name")
eq(ITAM.sealOf(D), nil, "no entry under the old name")
eq((ITAM.sealOf(E) or {}).sha256, was.sha256, "the same seal")
local data = ITAM.io.readSeals()
check(data.acks[D] == nil and data.acks[E] and data.acks[E].bob ~= nil, "the acknowledgements moved")
check(data.acks[E] and data.acks[E].carol == nil, "those of an earlier page of that name are gone")
local r = record()[1] or {}
eq(#record(), 1, "one record")
eq(r.page, E, "under the new name")
check(r.was == was.sha256 and r.now == was.sha256, "was and now are the same")
eq(r.renames and r.renames[1].from, D, "the pair")
-- a page that links itself: moved, and sealed again over the new link
cleanRen()
decision(D, "See [[" .. D .. "]]")
ITAM.seal(D)
rename(D, E)
check(has(get(E), "[[" .. E .. "]]"), "its own link is rewritten")
eq(ITAM.sealState(E), "sealed", "a page that links itself is sealed")
eq(#record(), 1, "one record")
eq(#(record()[1].renames or {}), 1, "one pair")
-- an entry at the new name: nothing moves
cleanRen()
decision(E, "Other")
ITAM.seal(E)
wipe(E)
decision(D, "Body")
ITAM.seal(D)
local before = yaml.stringify(ITAM.io.readSeals())
rename(D, E)
eq(yaml.stringify(ITAM.io.readSeals()), before, "nothing moves")
eq(ITAM.sealState(E), "changed", "the page shows as changed")
cleanRen()
'

case_ "rename: an error stays in the listener, the rename succeeds, the page stays changed" "$REN"'
cleanRen()
put(P, "# Part\n")
decision(D, LINKS, P)
ITAM.seal(D)
local entry = ITAM.sealOf(D).sha256
local relink0, flash0 = ITAM.relinkText, editor.flashNotification
local said = {}
ITAM.relinkText = function() error("boom") end
editor.flashNotification = function(message) if has(message, "ITAM:") then table.insert(said, message) end end
local called, renamed = pcall(rename, P, Q)
ITAM.relinkText, editor.flashNotification = relink0, flash0
check(called and renamed == true, "the rename succeeds: " .. tostring(renamed))
check(get(Q) ~= nil and get(P) == nil, "the page has moved")
eq(ITAM.sealState(D), "changed", "changed")
eq(ITAM.sealOf(D).sha256, entry, "the entry is untouched")
eq(#record(), 0, "no record")
eq(#said, 1, "one notification")
check(has(said[1], D), "that names the page: " .. tostring(said[1]))
check(not ITAM.running, "no run left going")
cleanRen()
'

case_ "rename: a decision under vote that is open in the editor keeps its vote; space and editor agree" "$REN"'
cleanRen()
put(P, "# Part\n")
local V = "Decision/Drafts/Ren"
put(V, draftText("@" .. ME .. ", @bob", "related: \"[[Ren/P]]\"\n"))
local ok, why = run(V, "submit")
check(ok, "submit: " .. tostring(why))
ok, why = run(V, "approve")
check(ok, "approve: " .. tostring(why))
open(V)
rename(P, Q)
pause(1500)
eq(editor.getText(), get(V), "space and editor")
check(has(get(V), "[[Ren/Q]]"), "the new link")
eq(ITAM.sealState(V), "sealed", "sealed")
eq(#ITAM.io.validVotes(fmOf(V), get(V)), 1, "the vote counts")
open("index")
cleanRen()
'

case_ "rename: a change typed while the listener works is handled after it" "$REN"'
cleanRen()
put(P, "# Part\n")
decision(D, LINKS, P)
ITAM.seal(D)
decision(E, "Nothing.")
ITAM.seal(E)
open(E)
ITAM.bar.load(E)
local sealed = editor.getText()
local relink0, invoke0, asked, change = ITAM.relinkText, ITAM.bar.invoke, 0, nil
ITAM.bar.invoke = function(name, transition, opts) asked = asked + 1 change = opts.change return false, "test" end
local typed = false
ITAM.relinkText = function(...)
	if not typed then typed = true editor.replaceRange(#sealed, #sealed, "TYPED") pause(200) end
	return relink0(...)
end
ITAM.bar.quiet = false
rename(P, Q)
for _ = 1, 20 do if asked > 0 then break end pause(100) end
pause(300)
ITAM.relinkText, ITAM.bar.invoke = relink0, invoke0
check(typed, "typed while it worked")
eq(asked, 1, "asked once")
eq(change, sealed .. "TYPED", "with the change")
eq(editor.getText(), sealed, "the sealed text is back")
eq(ITAM.sealState(D), "sealed", "the other page is sealed again")
pause(1500)
open("index")
cleanRen()
'

case_ "rename: the notification names the pages the rename left changed, and no others" "$REN"'
cleanRen()
put(P, "# Part\n")
local forms = { "[x](/Ren/P)", "[[^Ren/P]]" }
for _, form in ipairs(forms) do
	decision(D, "See " .. form, nil)
	ITAM.seal(D)
	decision(E, "See [[Ren/Q2]]", nil)
	ITAM.seal(E)
	put(E, get(E) .. "More\n")
	local result
	local renamed0 = ITAM.renamed
	ITAM.renamed = function(...) result = renamed0(...) return result end
	rename(P, Q)
	ITAM.renamed = renamed0
	check(has(get(D), "Ren/Q"), form .. " is rewritten: " .. tostring(get(D)))
	eq(result and table.concat(result.left, "|"), D, form .. ": left")
	rename(Q, P)
end
cleanRen()
'

case_ "rename: while a run is going the seals are left alone, and a notification says so" "$REN"'
cleanRen()
put(P, "# Part\n")
decision(D, LINKS, P)
ITAM.seal(D)
local before = yaml.stringify(ITAM.io.readSeals())
local flash0, said = editor.flashNotification, {}
editor.flashNotification = function(message) if has(message, "ITAM:") then table.insert(said, message) end end
ITAM.running = true
rename(P, Q)
local still = ITAM.running
ITAM.running = false
editor.flashNotification = flash0
check(still, "the flag of the other run is not cleared")
eq(yaml.stringify(ITAM.io.readSeals()), before, "the seals page")
eq(#said, 1, "one notification")
check(has(said[1], "another run is going"), "with the reason: " .. tostring(said[1]))
cleanRen()
'

case_ "rename: without a workflow in use the seals page stays byte-identical" "$REN"'
cleanRen()
put(P, "# Part\n")
decision(D, LINKS, P)
ITAM.seal(D)
local page = ITAM.config().dr.seals
local before = get(page)
ITAM.useWorkflow(nil)
rename(P, Q)
rename(D, E)
ITAM.useWorkflow(ITAM.workflows.default)
check(has(get(E), "[[Ren/Q]]"), "both renames happened")
eq(get(page), before, "the seals page")
cleanRen()
'

case_ "Re-issue: a changed page is sealed with a record, votes are not carried over, the refusals" "$REN"'
cleanRen()
decision(D, "Body")
ITAM.seal(D)
local was = ITAM.sealOf(D).sha256
local ok, why = ITAM.drReissue(D)
check(ok == false and has(why, "matches its seal"), "a page that matches: " .. tostring(why))
put(D, string.gsub(get(D), "Body", "Another body"))
eq(ITAM.sealState(D), "changed", "changed")
ITAM.useWorkflow(nil)
ok, why = ITAM.drReissue(D)
ITAM.useWorkflow(ITAM.workflows.default)
check(ok == false and has(why, "no workflow"), "without a workflow: " .. tostring(why))
eq(ITAM.sealOf(D).sha256, was, "the refusals write nothing")
ok, why = ITAM.drReissue(D, { me = BOB })
check(ok == true, "re-issued: " .. tostring(why))
eq(ITAM.sealState(D), "sealed", "sealed")
local r = record()[1] or {}
eq(#record(), 1, "one record")
eq(r.kind, "manual", "kind") eq(r.by, "bob", "by") eq(r.was, was, "was") eq(r.now, ITAM.sealOf(D).sha256, "now")
eq(r.renames, nil, "no pairs")
-- a run that starts while the person is looked up is not disturbed
local own0 = identity.own
put(D, get(D) .. "More\n")
identity.own = function() ITAM.running = true return own0() end
ok, why = ITAM.drReissue(D)
identity.own = own0
check(ok == false and has(why, "another run"), "another run: " .. tostring(why))
check(ITAM.running, "its flag stays")
ITAM.running = false
eq(#record(), 1, "no second record")
ok, why = ITAM.drReissue("Decision/Approved/NoSuchPage")
check(ok == false and has(why, "does not exist"), "no page: " .. tostring(why))
decision(E, "Body")
ok, why = ITAM.drReissue(E)
check(ok == false and has(why, "no seal"), "no entry: " .. tostring(why))
decision(E, "Body", nil, "draft")
ITAM.seal(E)
put(E, get(E) .. "More\n")
ok, why = ITAM.drReissue(E)
check(ok == false and has(why, "not sealed"), "a state that is not sealed: " .. tostring(why))
eq(#record(), 1, "still one record")
-- under vote
local V = "Decision/Drafts/Ren"
put(V, draftText("@" .. ME .. ", @bob"))
ok, why = run(V, "submit")
check(ok, "submit: " .. tostring(why))
ok, why = run(V, "approve")
check(ok, "approve: " .. tostring(why))
put(V, string.gsub(get(V), "\nBody\n", "\nAnother body\n"))
ok, why = ITAM.drReissue(V)
check(ok == true, "re-issued under vote: " .. tostring(why))
eq(ITAM.sealState(V), "sealed", "sealed")
eq(#ITAM.io.validVotes(fmOf(V), get(V)), 0, "the vote does not count")
eq(#ITAM.drReport({ pages = { V } }).votes, 1, "and is reported")
cleanRen()
'

case_ "Re-issue: the question, the record in drReport and on the detection page" "$REN"'
cleanRen()
put(P, "# Part\n")
decision(D, LINKS, P)
ITAM.seal(D)
rename(P, Q)
put(D, get(D) .. "More\n")
local confirm0 = ITAM.bar.confirm
local asked, answer, question = 0, false, nil
local marked
ITAM.bar.confirm = function(q, _, _, destructive) asked = asked + 1 question = q marked = destructive return answer end
local before = yaml.stringify(ITAM.io.readSeals())
local ok, why = ITAM.drReissueAsking(D)
eq(marked, true, "marked as destructive")
check(ok == false and why == "cancelled", "Cancel")
eq(yaml.stringify(ITAM.io.readSeals()), before, "Cancel writes nothing")
check(has(question, D) and has(question, "as it is now") and has(question, "Revision: Page History"), "the question: " .. tostring(question))
answer = true
ok, why = ITAM.drReissueAsking(D)
check(ok == true, "Yes: " .. tostring(why))
eq(asked, 2, "one question each time")
ITAM.bar.confirm = confirm0
eq(ITAM.bar.confirmOptions(question, D, "Re-issue").options[1].name, "Cancel", "Cancel is first")
local report = ITAM.drReport({ pages = { D } })
eq(#report.reissued, 2, "the record in the report")
eq(report.reissued[1] and report.reissued[1].kind, "manual", "newest first")
eq(report.reissued[2] and report.reissued[2].kind, "rename", "oldest last")
-- the page: with a changed decision there is a button
local pages0 = ITAM.pages
ITAM.pages = function() return { { name = D } } end
put(D, get(D) .. "Again\n")
local html = ITAM.views.drChanged().html.outerHTML
check(has(html, "Seals issued again"), "the section")
check(has(html, ">Re-issue</button>"), "the button")
check(has(html, "rename: Ren/P → Ren/Q"), "the pair of the rename")
check(has(html, "manual"), "the manual one")
cleanRen()
html = ITAM.views.drChanged().html.outerHTML
ITAM.pages = pages0
local at = string.find(html, "Seals issued again", 1, true)
check(at and has(string.sub(html, at, at + 250), "none"), "the empty section says none")
'

echo
echo "$passed passed, $failed failed"
[ "$failed" -eq 0 ]
