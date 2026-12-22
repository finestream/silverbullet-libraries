#!/bin/bash
# Tests the ITAM library outside the decision lifecycle (src/itam/: itam.lua, backup.lua, views.lua,
# decisions.lua) against a running SilverBullet whose test space was built with `make testspace`
# (`make test-workflow` does that and runs this script before test/workflow.sh):
#
#   test/itam.sh <space URL, e.g. http://localhost:3000/test> <API token>
#
# Same method as test/workflow.sh and test/utilities.sh: every case is a Lua script sent to the Runtime API
# (/.runtime/lua_script) that collects the failures of its checks in the list F and returns them as one
# text; an empty text is a pass. The cases read the made-up set-up in test/space/Computer/ and the `itam`
# settings the Makefile writes (ITAM_ROOT, ITAM_SITES, ITAM_AREAS, ITAM_DECIDERS, ITAM_JOB_STATUSES). Except for the
# new-version cases at the end, which write and delete their own pages, they write no page. The decision lifecycle itself is test/workflow.sh; because that one runs with a workflow,
# the cases here assert nothing about the status values of a decision. Needs bash, curl and jq.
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
-- a list as one text
local function joined(list) return table.concat(list, ",") end
-- the text of a view: a string, or the markdown or html of a widget
local function txt(w)
	if type(w) == "string" then return w end
	if w == nil then return "" end
	if type(w.markdown) == "string" then return w.markdown end
	return tostring(w.html)
end
local function has(text, needle) return string.find(text, needle, 1, true) ~= nil end
-- the row of a chain whose job is `name`
local function stepOf(rows, name)
	for _, row in ipairs(rows) do
		if row.job == name then return row end
	end
	return nil
end
local function nothing(t) return next(t) == nil end
local C = "Computer/"
-- The diagrams need the Mermaid library, which the test space does not install. withMermaid(fn) sets a
-- stand-in global `mermaid` for the duration of fn(calls) and restores the previous value, whatever happens
-- (as the Kanboard tests do with net.proxyFetch). `diagram` returns a widget-like table holding its
-- argument as `spec` and records it in calls.diagrams; `relationGraph` returns its spec and records it in
-- calls.graphs.
local function withMermaid(fn)
	local previous = mermaid
	local calls = { diagrams = {}, graphs = {} }
	mermaid = {
		diagram = function(spec)
			table.insert(calls.diagrams, spec)
			return { html = "<div>diagram</div>", spec = spec }
		end,
		relationGraph = function(spec)
			table.insert(calls.graphs, spec)
			return spec
		end,
	}
	local ok, err = pcall(fn, calls)
	mermaid = previous
	check(ok, "the case failed: " .. tostring(err))
end
-- the elements of a flowchart spec, subgraphs unfolded, as one list
local function flatten(elements, out)
	out = out or {}
	for _, element in ipairs(elements or {}) do
		table.insert(out, element)
		if element.kind == "subgraph" then flatten(element.elements, out) end
	end
	return out
end
-- the ids of the elements of one kind
local function idsOf(elements, kind)
	local ids = {}
	for _, element in ipairs(flatten(elements)) do
		if element.kind == kind then table.insert(ids, element.id) end
	end
	table.sort(ids)
	return ids
end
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
# index is built after the start)
echo "Waiting for ITAM and the index..."
live=""
for _ in $(seq 1 90); do
	live=$(lua 'if ITAM == nil or ITAM.views == nil or ITAM.backup == nil then return "false" end
return tostring(#ITAM.pages("job") >= 3 and #ITAM.pages("storage") >= 5 and #ITAM.pages("dr") >= 5)')
	[ "$live" = "true" ] && break
	sleep 2
done
if [ "$live" != "true" ]; then
	echo "ITAM is not live in the space, or the test space is not indexed ($live)"
	exit 1
fi

case_ "configuration: the defaults, and the settings of the test space" '
eq(joined(ITAM.defaults.roots), "Computer/", "default roots")
eq(ITAM.defaults.providers, "Providers", "default providers")
eq(ITAM.defaults.dr.reviewDays, 180, "default reviewDays")
eq(ITAM.defaults.dr.seals, "Library/Finestream/ITAM Seals", "default seals page")
eq(ITAM.defaults.dr.workflow, nil, "no default workflow")
local cfg = ITAM.config()
eq(joined(cfg.roots), "Computer/", "configured roots")
eq(joined(cfg.sites), "Home,Office", "configured sites")
eq(cfg.providers, "Providers", "a key not configured keeps its default")
eq(cfg.dr.reviewDays, 180, "dr.reviewDays not configured")
eq(cfg.dr.deciders, "@me", "configured deciders")
eq(cfg.dr.owner, "@me", "configured owner")
eq(cfg.dr.tagPage, "Computer/Decision", "configured tagPage")
eq(joined(cfg.dr.areas), "infrastructure,knowledge", "configured areas")
eq(joined(ITAM.areaNames()), "infrastructure,knowledge", "areaNames")
check(type(cfg.types) == "table" and nothing(cfg.types), "no types configured")
eq(ITAM.pagePrefix(), "Computer/", "pagePrefix is the first root")
eq(ITAM.drDefault("deciders"), "@me", "drDefault deciders")
eq(ITAM.drDefault("owner"), "@me", "drDefault owner")
eq(ITAM.drDefault("nothing"), "", "drDefault of an unknown field")
'

case_ "statuses: per kind, a configured list replaces the default, and a JS array is a list" '
local cfg = ITAM.config()
-- job comes from the configuration page: a JS array, on which `.values` is the array method
eq(joined(cfg.statuses.job.values), "active,parked", "configured job statuses")
eq(cfg.statuses.job.optional, false, "a configured list is required")
eq(#cfg.statuses.job.values, 2, "length of a configured list")
-- the others keep the default lifecycle of a component
for _, kind in ipairs({ "host", "service", "storage", "network", "policy" }) do
	eq(joined(cfg.statuses[kind].values), "planned,implementation,active,on-demand,spare,retired", "default statuses of " .. kind)
end
eq(joined(ITAM.statusOf("job").values), "active,parked", "statusOf job")
eq(joined(ITAM.statusOf("host").values), "planned,implementation,active,on-demand,spare,retired", "statusOf host")
eq(ITAM.statusOf("host").optional, false, "statusOf host optional")
eq(ITAM.statusOf("auth"), nil, "a kind without a status entry")
local dr = ITAM.statusOf("dr")
eq(dr.values, ITAM.drStatuses, "statusOf dr is the lifecycle of a decision")
eq(dr.optional, false, "dr status is required")
'

case_ "statuses: the table form, false, a single value, and the restored configuration" '
local original = config.get("itam", {})
local ok, err = pcall(function()
	config.set("itam", {
		roots = "Elsewhere/",
		statuses = {
			host = { values = { "a", "b" }, optional = true },
			service = false,
			storage = "only",
			network = { optional = true },
			policy = { "x", "y" },
		},
		types = { host = { "server", "laptop" } },
		dr = { reviewDays = 10, areas = { { name = "ops", approver = "@a" }, "plain" } },
	})
	local cfg = ITAM.config()
	eq(joined(cfg.roots), "Elsewhere/", "a single root as a list")
	eq(joined(cfg.statuses.host.values), "a,b", "values of the table form")
	eq(cfg.statuses.host.optional, true, "optional of the table form")
	eq(cfg.statuses.service, nil, "false: no status")
	eq(joined(cfg.statuses.storage.values), "only", "a single value as a list")
	eq(cfg.statuses.storage.optional, false, "a single value is required")
	eq(#cfg.statuses.network.values, 0, "optional without values: any text")
	eq(cfg.statuses.network.optional, true, "optional without values")
	eq(joined(cfg.statuses.policy.values), "x,y", "a list is not taken for the table form")
	eq(joined(cfg.statuses.job.values), "planned,implementation,active,on-demand,spare,retired", "a kind not set keeps the default")
	eq(cfg.dr.reviewDays, 10, "dr key overridden")
	eq(cfg.dr.owner, "", "dr key not overridden keeps the default")
	eq(joined(cfg.types.host), "server,laptop", "configured types")
	eq(joined(ITAM.areaNames()), "ops,plain", "area names of table and text entries")
	eq(ITAM.pagePrefix(), "Elsewhere/", "pagePrefix follows roots")
	check(ITAM.inScope("Elsewhere/x"), "inScope follows roots")
	check(not ITAM.inScope("Computer/x"), "inScope of a page outside the roots")
end)
config.set("itam", original)
check(ok, "the case failed: " .. tostring(err))
eq(joined(ITAM.config().roots), "Computer/", "the configuration is restored")
'

case_ "types: names, definitions and their properties" '
eq(ITAM.typesOf("host")[1], "server", "first host type")
eq(#ITAM.typesOf("host"), 9, "host types")
eq(joined(ITAM.typesOf("policy")), "backup,snapshot,retention", "policy types")
eq(joined(ITAM.typesOf("job")), "backup,snapshot,sync,update,test,scrub,script", "job types in order")
eq(joined(ITAM.typesOf("auth")), "keycloak,forward-auth,own,none,n/a", "auth values")
check(nothing(ITAM.typesOf("nothing")), "an unknown kind has no types")
local backup = ITAM.definitionOf("job", "backup")
eq(backup.name, "backup", "definition name")
eq(backup.copy, true, "backup copies")
eq(backup.policy, "backup", "backup is governed by a backup policy")
eq(backup.inPlace, nil, "backup is not in place")
local snapshot = ITAM.definitionOf("job", "snapshot")
eq(snapshot.copy, true, "snapshot copies")
eq(snapshot.inPlace, true, "snapshot stays in place")
eq(snapshot.policy, "snapshot", "snapshot policy")
eq(ITAM.definitionOf("job", "sync").policy, "backup", "sync policy")
local update = ITAM.definitionOf("job", "update")
eq(update.name, "update", "a plain name is defined")
eq(update.copy, nil, "update does not copy")
check(nothing(ITAM.definitionOf("job", "nothing")), "an undefined type is empty")
check(nothing(ITAM.definitionOf("nothing", "x")), "an undefined kind is empty")
'

case_ "the page template helpers: statusLine, hint" '
eq(ITAM.statusLine("job"), "status: active  # active, parked", "statusLine of a configured kind")
eq(ITAM.statusLine("host"), "status: planned  # planned, implementation, active, on-demand, spare, retired", "statusLine of a default kind")
eq(ITAM.statusLine("auth"), "", "no status, no line")
eq(ITAM.hint("sites"), "Home, Office", "hint sites")
eq(ITAM.hint("areas"), "infrastructure, knowledge", "hint areas")
eq(ITAM.hint("policy"), "backup, snapshot, retention", "hint of a type list")
eq(ITAM.hint("nothing"), "free text", "hint of an empty list")
check(has(ITAM.hint("host"), "server, nas, mac"), "hint host")
'

case_ "helpers: list, oneOf, allOf, links, identities" '
check(nothing(ITAM.list(nil)), "list nil")
eq(ITAM.list("x")[1], "x", "list of a value")
local l = { "a", "b" }
eq(ITAM.list(l), l, "a list is returned as it is")
check(ITAM.oneOf("x", {}), "an empty list accepts anything")
check(ITAM.oneOf("a", { "a", "b" }), "oneOf member")
check(not ITAM.oneOf("c", { "a", "b" }), "oneOf non-member")
check(ITAM.allOf(nil, { "a" }), "allOf nil")
check(ITAM.allOf({ "a", "b" }, { "a", "b", "c" }), "allOf members")
check(not ITAM.allOf({ "a", "z" }, { "a", "b" }), "allOf with a stranger")
check(ITAM.allOf("a", { "a" }), "allOf a single value")
eq(ITAM.unlink("[[Some/Page]]"), "Some/Page", "unlink")
eq(ITAM.unlink("Some/Page"), "Some/Page", "unlink of plain text")
eq(ITAM.unlink(42), nil, "unlink of a number")
eq(ITAM.link("Some/Page"), "[[Some/Page]]", "link")
eq(ITAM.short("Computer/Storage/volume1"), "volume1", "short")
eq(ITAM.short("plain"), "plain", "short of a bare name")
check(ITAM.hasTag({ tags = { "a", "b" } }, "b"), "hasTag in a list")
check(ITAM.hasTag({ tags = "a" }, "a"), "hasTag of one tag")
check(not ITAM.hasTag({ tags = { "a" } }, "b"), "hasTag missing")
check(not ITAM.hasTag({}, "a"), "hasTag without tags")
check(ITAM.inScope("Computer/Host/nas"), "inScope")
check(not ITAM.inScope("Notes/x"), "outside the roots")
eq(joined(ITAM.identities("@a, @b c")), "a,b,c", "identities of a text")
eq(joined(ITAM.identities({ "@a b", "@C" })), "a,b,C", "identities of a list")
check(nothing(ITAM.identities(nil)), "identities of nil")
check(ITAM.sameIdentity("@Me", "me"), "sameIdentity ignores @ and case")
check(not ITAM.sameIdentity("a", "b"), "different people")
check(not ITAM.sameIdentity(nil, "a"), "nil is nobody")
check(nothing(ITAM.areaRole({ area = "infrastructure" }, "approver")), "an area given as text has no roles")
'

case_ "the index: pages by tag, by name, one page" '
local hosts = ITAM.byName("host")
check(hosts["Computer/Host/nas"] ~= nil, "nas by name")
check(hosts["Computer/Host/laptop"] ~= nil, "laptop by name")
eq(hosts["Computer/Storage/documents"], nil, "a storage is no host")
local page = ITAM.page("Computer/Storage/documents")
eq(page.type, "share", "page type")
eq(page.status, "active", "page status")
eq(ITAM.page("Computer/Nothing"), nil, "an unknown page")
local found = ITAM.views.linkedTo("component", "partOf", "Computer/Host/nas")
local names = {}
for _, p in ipairs(found) do table.insert(names, p.name) end
table.sort(names)
check(has(joined(names), "Computer/Storage/documents"), "documents is part of the nas")
check(has(joined(names), "Computer/Job/snapshots"), "snapshots runs on the nas")
check(not has(joined(names), "Computer/Host/laptop"), "the laptop is not part of the nas")
check(nothing(ITAM.views.linkedTo("component", "partOf", "Computer/Nothing")), "nothing is part of nothing")
'

case_ "ITAM.copies: the copies of a job" '
local function copiesOf(name) return ITAM.copies(ITAM.page(name)) end
local backup = copiesOf(C .. "Job/laptop backup")
eq(#backup, 1, "a backup has one copy")
eq(backup[1].from, C .. "Storage/laptop disk", "backup from")
eq(backup[1].to, C .. "Storage/documents", "backup to")
local snapshot = copiesOf(C .. "Job/snapshots")
eq(#snapshot, 1, "a snapshot has one copy")
eq(snapshot[1].from, C .. "Storage/documents", "snapshot from")
eq(snapshot[1].to, C .. "Storage/documents", "a snapshot stays on its source")
eq(copiesOf(C .. "Job/documents offsite")[1].to, C .. "Storage/offsite bucket", "offsite target")
check(nothing(ITAM.copies({ type = "update", source = "[[x]]", target = "[[y]]" })), "an update copies nothing")
local two = ITAM.copies({ type = "backup", source = { "[[a]]", "[[b]]" }, target = { "[[c]]", "[[d]]" } })
eq(#two, 4, "every source to every target")
local inPlace = ITAM.copies({ type = "snapshot", source = { "[[a]]", "[[b]]" }, target = "[[c]]" })
eq(#inPlace, 2, "a snapshot has one copy per source")
eq(inPlace[2].to, "b", "whatever else is listed as target")
'

case_ "ITAM.backup: chain, summary, diagram" '
local start = C .. "Storage/laptop disk"
local rows = ITAM.backup.chain(start)
eq(#rows, 3, "steps of the chain from the laptop disk")
local first = stepOf(rows, C .. "Job/laptop backup")
check(first ~= nil, "the laptop backup is a step")
if first then
	eq(first.level, 0, "level of the first step")
	eq(first.from, start, "first from")
	eq(first.to, C .. "Storage/documents", "first to")
	eq(first.tool, "rsync", "tool")
	eq(first.schedule, "daily 01:00", "schedule")
end
local offsite = stepOf(rows, C .. "Job/documents offsite")
check(offsite ~= nil, "the offsite job is a step")
if offsite then
	eq(offsite.level, 1, "level of the next step")
	eq(offsite.to, C .. "Storage/offsite bucket", "offsite to")
end
local snap = stepOf(rows, C .. "Job/snapshots")
check(snap ~= nil, "the snapshot is a step")
if snap then eq(snap.to, snap.from, "a snapshot step ends where it starts") end
check(nothing(ITAM.backup.chain(C .. "Storage/disk1")), "nothing copies the disk")
local own = ITAM.backup.chain(C .. "Storage/documents")
eq(#own, 2, "steps from the documents")
local pages = ITAM.byName("component")
local s = ITAM.backup.summary(start, rows, pages)
eq(s.storage, start, "summary storage")
eq(s.copies, 3, "copies: the original, the documents, the bucket")
eq(s.offsite, 1, "offsite copies: the bucket on a provider")
local d = ITAM.backup.summary(C .. "Storage/documents")
eq(d.copies, 2, "copies of the documents, computed without arguments")
eq(d.offsite, 1, "offsite of the documents")
local lone = ITAM.backup.summary(C .. "Storage/disk1")
eq(lone.copies, 1, "an uncopied storage is its own copy")
eq(lone.offsite, 0, "and not offsite")
withMermaid(function(m)
	local widgetOf = ITAM.backup.diagram(start, rows, pages)
	eq(#m.diagrams, 1, "one diagram drawn")
	local spec = widgetOf.spec
	eq(spec.type, "flowchart", "a flowchart")
	eq(spec.direction, "LR", "left to right")
	local nodes = idsOf(spec.elements, "node")
	eq(joined(nodes), C .. "Storage/documents," .. C .. "Storage/laptop disk," .. C .. "Storage/offsite bucket", "the storage boxes")
	eq(joined(idsOf(spec.elements, "click")), joined(nodes), "every box opens its page")
	local edges = 0
	for _, element in ipairs(spec.elements) do
		if element.kind == "edge" then
			edges = edges + 1
			check(element.arrow, "an edge has an arrow")
			check(element.label ~= nil, "a job is the label of its edge")
		end
	end
	eq(edges, 3, "one edge per step")
	check(#idsOf(spec.elements, "subgraph") >= 1, "the storage is grouped by host")
	ITAM.backup.diagram(start)
	eq(#m.diagrams, 2, "a diagram without arguments is drawn too")
	eq(joined(idsOf(m.diagrams[2].elements, "node")), joined(nodes), "the same boxes without arguments")
end)
'

case_ "views: index tables per kind" '
local jobs = txt(ITAM.views.index("job"))
check(has(jobs, "**Jobs**"), "title of the job index")
check(has(jobs, "| name | type | host | tool | schedule | status |"), "columns of the job index: " .. jobs)
check(has(jobs, "[[Computer/Job/laptop backup]] | backup | [[Computer/Host/laptop]] | rsync | daily 01:00 | active"), "a job row")
check(has(jobs, "[[Computer/Job/documents offsite]]"), "every job is listed")
-- sorted by the position of the type: both backups before the snapshot
local a, b = string.find(jobs, "laptop backup", 1, true), string.find(jobs, "snapshots", 1, true)
check(a and b and a < b, "sorted by type")
local hosts = txt(ITAM.views.index("host"))
check(has(hosts, "| name | type | role | location | status |"), "columns of the host index")
check(has(hosts, "[[Computer/Host/nas]] | nas | file server and backup target | Home | active"), "a host row")
local nets = txt(ITAM.views.index("network"))
check(has(nets, "**Networks**") and has(nets, "[[Computer/Network/LAN Home]]"), "network index")
local policies = txt(ITAM.views.index("policy"))
check(has(policies, "| name | type | copies | offsite | frequency | status |"), "policy columns")
check(has(txt(ITAM.views.index("storage")), "[[Computer/Storage/offsite bucket]]"), "storage index")
check(has(txt(ITAM.views.index("service")), "[[Computer/Service/notes]]"), "service index")
local drs = txt(ITAM.views.index("dr"))
check(has(drs, "**Decisions**") and has(drs, "| name | id | status |"), "decision index columns: " .. drs)
check(has(drs, "[[Computer/Decision/001 One copy offsite]]"), "a decision row")
check(not has(drs, "Decisions/Shed"), "a page outside the roots is not listed")
check(has(txt(ITAM.views.index("nothing")), "none"), "an empty index says none")
'

case_ "views: copies, types, and the page views" '
withMermaid(function(m)
local copies = txt(ITAM.views.copies())
check(has(copies, "**Copies of each protected storage**"), "copies title")
check(has(copies, "| [[Computer/Storage/documents]] | 2 | 1 |"), "copies of the documents: " .. copies)
check(has(copies, "| [[Computer/Storage/laptop disk]] | 3 | 1 |"), "copies of the laptop disk")
eq(ITAM.views.types("policy"), "`backup`, `snapshot`, `retention`", "types of a kind")
check(has(ITAM.views.types("nothing"), "Unknown kind `nothing`"), "an unknown kind")
local all = txt(ITAM.views.types())
check(has(all, "**Allowed types**") and has(all, "| Hosts | host |"), "types of every kind: " .. all)
check(has(all, "| Jobs | job | backup, snapshot, sync, update, test, scrub, script |"), "the job row of the types table")
for _, name in ipairs({
	"Host/nas", "Host/cloud", "Host/free-20", "Host/laptop", "Service/notes", "Service/proxy", "Service/example.org",
	"Storage/documents", "Storage/cloud union", "Storage/offsite bucket", "Network/LAN Home", "Network/Internet",
	"Policy/offsite", "Job/laptop backup", "Job/snapshots", "Decision/001 One copy offsite",
}) do
	local w = ITAM.views.page(C .. name)
	check(w ~= nil and txt(w) ~= "", "a view of " .. name)
	check(not has(txt(w), "Not indexed yet") and not has(txt(w), "No view for this kind"), "a real view of " .. name)
end
check(has(txt(ITAM.views.page("Computer/Nothing")), "Not indexed yet"), "an unknown page")
check(has(txt(ITAM.views.page("Computer/Host")), "No view for this kind"), "a page of no kind")
check(ITAM.views.architecture() ~= nil, "the architecture diagram")
local before = #m.graphs
local net = ITAM.views.network("Computer/Network/LAN Home")
check(net ~= nil, "the network diagram")
eq(#m.graphs, before + 1, "the network diagram asks for a relation graph")
local graph = m.graphs[#m.graphs]
eq(joined(graph.relations), "network", "the relation of the network graph")
eq(graph.direction, "LR", "the network graph direction")
eq(graph.pages[1].name, "Computer/Network/LAN Home", "the network is the first page of its graph")
check(net.spec == graph, "the diagram is drawn from the relation graph")
local stack = ITAM.views.stack("Computer/Storage/documents")
check(stack ~= nil, "a stack with layers")
if stack then eq(stack.spec.type, "flowchart", "a stack is a flowchart") end
eq(ITAM.views.stack("Computer/Storage/laptop disk"), nil, "a storage that stands alone has no stack")
end)
'

case_ "schemas: the tags are defined, validate checks the configured lists" '
local function tagOf(name)
	local tags = config.get("tags", {})
	return tags[name]
end
for _, name in ipairs({ "component", "host", "service", "domain", "network", "storage", "policy", "job", "dr" }) do
	check(tagOf(name) ~= nil, "tag " .. name .. " is defined")
end
local host, job = tagOf("host"), tagOf("job")
if host and host.validate then
	local ok = { type = "nas", location = "Home", role = "r", status = "active" }
	eq(host.validate(ok), nil, "a valid host")
	check(has(tostring(host.validate({ type = "toaster", location = "Home", role = "r", status = "active" })), "type must be one of server, nas"), "unknown host type")
	check(has(tostring(host.validate({ type = "nas", location = "Moon", role = "r", status = "active" })), "location must be one of Home, Office"), "unknown location")
	check(has(tostring(host.validate({ type = "nas", role = "r", status = "active" })), "A host needs a location"), "location required")
	check(has(tostring(host.validate({ type = "nas", location = "Home", status = "active" })), "A host needs a role"), "role required")
	check(has(tostring(host.validate({ type = "unused", location = "Home", status = "spare" })), "An unused reservation needs lanIp"), "lanIp required")
	check(has(tostring(host.validate({ type = "nas", location = "Home", role = "r" })), "A host needs a status"), "status required")
	check(has(tostring(host.validate({ type = "nas", location = "Home", role = "r", status = "gone" })), "status must be one of planned"), "unknown status")
	eq(host.validate({ type = "external", role = "r", status = "active" }), nil, "an external host needs no location")
	eq(host.transform({ type = "mobile" }).pageDecoration.icon, "smartphone", "icon of a mobile")
	eq(host.transform({ type = "nas" }).pageDecoration.icon, "server", "icon of a server")
else
	check(false, "the host tag has no validate")
end
if job and job.validate then
	eq(job.validate({ type = "backup", source = { "[[a]]" }, target = { "[[b]]" }, status = "active" }), nil, "a valid backup job")
	check(has(tostring(job.validate({ type = "backup", target = "[[b]]", status = "active" })), "A backup job needs a source"), "source required")
	check(has(tostring(job.validate({ type = "backup", source = "[[a]]", status = "active" })), "A backup job needs a target"), "target required")
	eq(job.validate({ type = "snapshot", source = "[[a]]", status = "active" }), nil, "a snapshot needs no target")
	eq(job.validate({ type = "update", status = "parked" }), nil, "a job that does not copy")
	check(has(tostring(job.validate({ type = "update", status = "planned" })), "status must be one of active, parked"), "the configured job statuses")
else
	check(false, "the job tag has no validate")
end
local storage, service, policy, network = tagOf("storage"), tagOf("service"), tagOf("policy"), tagOf("network")
local dr = tagOf("dr")
if not (storage and service and policy and network and dr and storage.validate and dr.validate) then
	check(false, "a tag has no validate")
	return table.concat(F, "; ")
end
check(has(tostring(storage.validate({ type = "ssd", status = "active" })), "Storage that is part of no host needs a location"), "storage needs a host or a location")
eq(storage.validate({ type = "ssd", status = "active", partOf = "[[h]]" }), nil, "a storage on a host")
check(has(tostring(service.validate({ type = "container", status = "active", auth = "magic" })), "auth must be one of"), "unknown auth")
eq(service.validate({ type = "container", status = "active", auth = "own" }), nil, "a valid service")
eq(policy.validate({ type = "backup", status = "active" }), nil, "a valid policy")
eq(network.validate({ type = "lan", status = "active", location = "Home" }), nil, "a valid network")
eq(dr.tagPage, "Computer/Decision", "the configured tag page")
check(has(tostring(dr.validate({ status = "nothing of this lifecycle" })), "status must be one of"), "unknown decision status")
check(has(tostring(dr.validate({ status = ITAM.drStatuses[1], area = "elsewhere" })), "area must be one of infrastructure, knowledge"), "unknown area")
check(has(tostring(dr.validate({ status = ITAM.drStatuses[1], version = 0 })), "version must be a whole number"), "version below 1")
check(has(tostring(dr.validate({ status = ITAM.drStatuses[1], version = 1.5 })), "version must be a whole number"), "version not whole")
eq(dr.validate({ status = ITAM.drStatuses[1], version = 2, area = { "infrastructure", "knowledge" } }), nil, "a valid decision")
eq(dr.transform({ status = "nothing" }).pageDecoration.prefix, "📐 ", "the decoration of an unknown status")
'

case_ "decisions: drNextId, the review views" '
local highest = 0
for _, page in ipairs(ITAM.pages("dr")) do
	local id = tonumber(page.id)
	if id and id > highest then highest = id end
end
check(highest >= 5, "the test space has decisions up to 5")
eq(ITAM.drNextId(), highest + 1, "the next id follows the highest")
local original = config.get("itam", {})
local ok, err = pcall(function()
	config.set("itam", { dr = { nextId = highest + 20 } })
	eq(ITAM.drNextId(), highest + 20, "a configured floor above the highest")
	config.set("itam", { dr = { nextId = 1 } })
	eq(ITAM.drNextId(), highest + 1, "a floor below the highest")
end)
config.set("itam", original)
check(ok, "the case failed: " .. tostring(err))
eq(ITAM.drNextId(), highest + 1, "the configuration is restored")

local due = txt(ITAM.views.drDueForReview())
check(has(due, "**Due for review (older than 180 days)**"), "title of the review view: " .. due)
check(has(due, "| decision | id | owner | last reviewed |"), "columns of the review view")
check(has(txt(ITAM.views.drDueForReview(1)), "(older than 1 day)"), "singular day")
check(has(txt(ITAM.views.drDueForReview(2)), "(older than 2 days)"), "plural days")
local prov = txt(ITAM.views.drProvisional())
check(has(prov, "**Provisional**"), "title of the provisional view")
withMermaid(function(m)
	local graph = ITAM.views.decisions()
	check(graph ~= nil and graph.spec ~= nil, "the decision graph")
	if graph and graph.spec then
		eq(graph.spec.type, "flowchart", "the decision graph is a flowchart")
		eq(graph.spec.direction, "TD", "top down by default")
		local ids = idsOf(graph.spec.elements, "node")
		check(#ids >= 5, "a box for every decision of the test space")
		check(has(joined(ids), C .. "Decision/001 One copy offsite"), "the first decision is a box")
	end
	check(has(txt(ITAM.views.decisions({ area = "nothing" })), "No decisions"), "no decision in an unknown area")
	check(has(txt(ITAM.views.decisions({ statuses = { "nothing" } })), "No decisions"), "no decision with an unknown status")
	local wide = ITAM.views.decisions({ area = "infrastructure", relations = { "dependsOn", "related", "supersedes" }, direction = "LR" })
	check(wide ~= nil and wide.spec ~= nil, "the graph with every relation")
	if wide and wide.spec then eq(wide.spec.direction, "LR", "the direction asked for") end
end)
'

case_ "schemas: the people of a decision are a string, a list or none" '
local dr = config.get("tags", {})["dr"]
check(dr ~= nil and dr.schema ~= nil, "the dr tag has a schema")
if dr and dr.schema then
	local function problem(extra)
		local o = { status = ITAM.drStatuses[1], id = 7, version = 2, owner = "@me" }
		for k, v in pairs(extra) do o[k] = v end
		return jsonschema.validateObject(dr.schema, o)
	end
	eq(problem({ deciders = "@admin @bob", informed = "@bob" }), nil, "people as resolve writes them")
	eq(problem({ deciders = { "@admin", "@bob" }, informed = { "@bob" } }), nil, "people as lists")
	eq(problem({ deciders = "@admin" }), nil, "a decision without informed")
	eq(problem({ deciders = "@admin", approvals = { { by = "@bob", vote = "approve", version = 2 } } }), nil, "votes")
	check(problem({ informed = 5 }) ~= nil, "a number is no people")
	check(problem({ deciders = { 1 } }) ~= nil, "a list of numbers is no people")
end
'

# ---- new versions of a decision (ITAM.newVersion, ITAM.versionPlan): these cases write pages under
# ITAMVersionTest/, ITAMVersionArchive*/ and ITAMVTop, and delete them again
read -r -d '' NV <<'LUA'
local T, F0 = "ITAMVersionTest/", "ITAMVersionArchive"
local today = os.date("%Y-%m-%d")
local original = config.get("itam", {})
local function setDr(key, value)
	local cfg = {}
	for k, v in pairs(original) do cfg[k] = v end
	local dr = {}
	for k, v in pairs(original.dr or {}) do dr[k] = v end
	dr.workflow = nil -- the test space sets a workflow; these cases are about the step without one
	dr[key] = value
	cfg.dr = dr
	config.set("itam", cfg)
end
local function restore() config.set("itam", original) end
local function clean()
	for _, p in ipairs(space.listPages()) do
		local n = p.name
		if string.sub(n, 1, #T) == T or string.sub(n, 1, #F0) == F0
			or string.sub(n, 1, 8) == "ITAMVTop" or string.sub(n, 1, 15) == "Archive/ITAMVTop" then
			pcall(space.deletePage, n)
		end
	end
end
local function guarded(fn)
	local write0, pick0, wf0 = ITAM.io.write, ITAM.bar.pick, ITAM.workflow()
	clean()
	setDr("workflow", nil)
	local ok, err = pcall(fn)
	ITAM.io.write, ITAM.bar.pick = write0, pick0
	restore()
	ITAM.useWorkflow(wf0)
	clean()
	check(ok, "the case failed: " .. tostring(err))
end
local function doc(version, status, supersedes, tags)
	local fm = "---\ntags: " .. (tags or "dr") .. "\nstatus: " .. (status or "accepted") .. "\n"
	if version then fm = fm .. "version: " .. version .. "\n" end
	return fm .. "owner: \"@me\"  # keep this comment\n" .. (supersedes or "") .. "---\n# D\n\nBody text.\n<!-- a comment -->\n"
end
local LINKS = "supersedes:\n  - \"[[" .. T .. "Other]]\"\n  - \"[[" .. F0 .. "/Other v1]]\"\n"
local function linksOf(text)
	local out = {}
	for _, v in ipairs(ITAM.list(ITAM.io.frontmatter(text).supersedes)) do table.insert(out, ITAM.unlink(v)) end
	return table.concat(out, ",")
end
-- the text without the lines the step sets
local function stripped(text)
	local out = {}
	for line in string.gmatch(text .. "\n", "(.-)\n") do
		if not (string.match(line, "^version:") or string.match(line, "^date:") or string.match(line, "^supersedes:") or string.match(line, "^  %- ")) then
			table.insert(out, line)
		end
	end
	return table.concat(out, "\n")
end
local function read(name)
	local ok, text = pcall(space.readPage, name)
	if ok then return text end
	return nil
end
local function count() return #space.listPages() end
local function pause(ms)
	js.window.eval("new Promise(function (r) { setTimeout(r, " .. ms .. "); })")
end
local function superseded(text)
	local out = string.gsub(text, "status: accepted", "status: superseded")
	return out
end
LUA

case_ "new version: the copy, the page, the links and every other line" "$NV"'
guarded(function()
	setDr("archive", F0)
	local D = T .. "Area/Foo"
	local old = doc(2, "accepted", LINKS)
	space.writePage(D, old)
	local A, err = ITAM.newVersion(D)
	eq(A, F0 .. "/Foo v2", "the archive name (" .. tostring(err) .. ")")
	eq(read(A), superseded(old), "the copy is the old text with status superseded")
	local new = read(D)
	local fm = ITAM.io.frontmatter(new)
	eq(fm.version, 3, "version raised")
	eq(fm.date, today, "date today")
	eq(linksOf(new), T .. "Other," .. F0 .. "/Other v1," .. tostring(A), "both earlier links and the copy")
	eq(stripped(new), stripped(old), "every other line is as it was")
	check(has(new, "# keep this comment") and has(new, "<!-- a comment -->"), "comments stay")
	eq(fm.status, "accepted", "the status of the page stays")
end)
'

case_ "new version: a missing version is 1" "$NV"'
guarded(function()
	setDr("archive", F0)
	local D = T .. "Foo"
	space.writePage(D, doc(nil, "accepted"))
	local A = ITAM.newVersion(D)
	eq(A, F0 .. "/Foo v1", "the copy is named v1")
	eq(ITAM.io.frontmatter(read(D)).version, 2, "the page gets version 2")
end)
'

case_ "new version: a chain keeps the other links and replaces the previous version" "$NV"'
guarded(function()
	setDr("archive", F0)
	local D = T .. "Foo"
	space.writePage(D, doc(1, "accepted", LINKS))
	local A1 = ITAM.newVersion(D)
	local A2 = ITAM.newVersion(D)
	eq(A1, F0 .. "/Foo v1", "first copy")
	eq(A2, F0 .. "/Foo v2", "second copy")
	check(has(linksOf(read(A2)), tostring(A1)), "the second copy names the first")
	eq(linksOf(read(D)), T .. "Other," .. F0 .. "/Other v1," .. tostring(A2), "only the link to the previous version was replaced")
	eq(ITAM.io.frontmatter(read(D)).version, 3, "version 3")
end)
'

case_ "new version: a name taken by another text, or by the same text" "$NV"'
guarded(function()
	setDr("archive", F0)
	local D = T .. "Foo"
	local old = doc(2, "accepted", LINKS)
	local A = F0 .. "/Foo v2"
	space.writePage(D, old)
	space.writePage(A, "something else")
	local got, err = ITAM.newVersion(D)
	eq(got, nil, "refused")
	check(has(tostring(err), A), "the message names the page")
	eq(read(D), old, "the page is as it was")
	eq(read(A), "something else", "the other page is as it was")
	space.writePage(A, superseded(old))
	local before = count()
	got = ITAM.newVersion(D)
	eq(got, A, "the identical copy is reused")
	eq(read(A), superseded(old), "the copy is unchanged")
	eq(count(), before, "no other page")
	eq(ITAM.io.frontmatter(read(D)).version, 3, "the page is updated")
end)
'

case_ "new version: failures after and before the copy" "$NV"'
guarded(function()
	setDr("archive", F0)
	local D = T .. "Foo"
	local old = doc(2, "accepted", LINKS)
	local A = F0 .. "/Foo v2"
	space.writePage(D, old)
	local write0 = ITAM.io.write
	ITAM.io.write = function(name, text)
		if name == D then error("the update fails") end
		return write0(name, text)
	end
	local got = ITAM.newVersion(D)
	eq(got, nil, "the update fails")
	check(read(A) ~= nil, "the copy exists")
	eq(read(D), old, "the page is unchanged")
	ITAM.io.write = write0
	eq(ITAM.newVersion(D), A, "a rerun finishes")
	eq(ITAM.io.frontmatter(read(D)).version, 3, "version raised by the rerun")
	eq(linksOf(read(D)), T .. "Other," .. F0 .. "/Other v1," .. A, "the links of the rerun")
	-- the copy cannot be written
	local D2 = T .. "Bar"
	space.writePage(D2, old)
	ITAM.io.write = function(name, text)
		error("the copy fails")
	end
	got = ITAM.newVersion(D2)
	ITAM.io.write = write0
	eq(got, nil, "the copy fails")
	eq(read(D2), old, "no page changed")
	eq(read(F0 .. "/Bar v2"), nil, "no copy")
end)
'

case_ "new version: a workflow that was removed leaves seals, Remove releases the page" "$NV"'
guarded(function()
	ITAM.useWorkflow(nil)
	setDr("archive", F0)
	local D = T .. "Sealed"
	local old = doc(2, "accepted")
	space.writePage(D, old)
	local saved = ITAM.io.readSeals()
	local data = ITAM.io.readSeals()
	data.pages[D] = { sha256 = "x" }
	ITAM.io.writeSeals(data)
	local ok, err = pcall(function()
		local got, why = ITAM.newVersion(D)
		eq(got, nil, "New Version is refused with a seal entry")
		for _, part in ipairs({ "System: Reload", "Space: Reindex", "removed on purpose", "Remove", "detection page" }) do
			check(has(tostring(why), part), "the reason of New Version names " .. part .. ": " .. tostring(why))
		end
		eq(read(D), old, "the page is as it was")
		-- a change that leaves the version alone is refused as well
		local plan = ITAM.versionPlan(D, old, old .. "More.\n")
		check(plan ~= nil and plan.refuse ~= nil, "versionPlan refuses")
		for _, part in ipairs({ "System: Reload", "Space: Reindex", "removed on purpose", "Remove", "detection page" }) do
			check(plan ~= nil and has(tostring(plan.refuse), part), "the reason of versionPlan names " .. part)
		end
		local left = ITAM.drReport().leftover or {}
		check(#left >= 1 and table.concat(left, "|"):find(D, 1, true) ~= nil, "the detection page lists the entry")
		-- the button asks for a page that exists: Cancel changes nothing, the confirmation removes
		local confirm0 = ITAM.bar.confirm
		local asked, question, answer = 0, nil, false
		ITAM.bar.confirm = function(q) asked = asked + 1 question = q return answer end
		local cok, cwhy = ITAM.drRemoveSealAsking(D)
		ITAM.bar.confirm = confirm0
		eq(asked, 1, "Remove asks for a page that exists")
		check(has(tostring(question), D) and has(tostring(question), "acknowledgements")
			and has(tostring(question), "other clients"), "the question names the page and what is lost")
		check(not cok and cwhy == "cancelled", "Cancel does not remove")
		check(ITAM.sealOf(D) ~= nil, "Cancel leaves the entry")
		answer, asked = true, 0
		ITAM.bar.confirm = function(q) asked = asked + 1 return answer end
		cok, cwhy = ITAM.drRemoveSealAsking(D)
		ITAM.bar.confirm = confirm0
		eq(asked, 1, "asked once more")
		check(cok, "the confirmation removes: " .. tostring(cwhy))
		eq(ITAM.sealOf(D), nil, "the entry is gone after the confirmation")
		-- an entry whose page is gone is removed without a question
		local G = T .. "SealedGone"
		local gdata = ITAM.io.readSeals()
		gdata.pages[G] = { sha256 = "x" }
		ITAM.io.writeSeals(gdata)
		eq(read(G), nil, "the page does not exist")
		asked = 0
		ITAM.bar.confirm = function() asked = asked + 1 return false end
		cok, cwhy = ITAM.drRemoveSealAsking(G)
		ITAM.bar.confirm = confirm0
		eq(asked, 0, "no question for a page that is gone")
		check(cok, "removed: " .. tostring(cwhy))
		eq(ITAM.sealOf(G), nil, "its entry is gone")
		-- put the entry back for the plain function, which never asks
		local back = ITAM.io.readSeals()
		back.pages[D] = { sha256 = "x" }
		ITAM.io.writeSeals(back)
		local removed, rwhy = ITAM.drRemoveSeal(D)
		check(removed, "Remove releases a page that exists: " .. tostring(rwhy))
		eq(ITAM.sealOf(D), nil, "the entry is gone")
		local A = ITAM.newVersion(D)
		eq(A, F0 .. "/Sealed v2", "the page gets its new version")
		eq(ITAM.io.frontmatter(read(D)).version, 3, "version raised")
	end)
	ITAM.io.writeSeals(saved)
	check(ok, "the case failed: " .. tostring(err))
end)
'

case_ "new version: the archive folder, set or not" "$NV"'
guarded(function()
	local old = doc(2, "accepted")
	local D = T .. "Area/Foo"
	space.writePage(D, old)
	eq(ITAM.newVersion(D), T .. "Area/Archive/Foo v2", "next to the decision")
	space.writePage("ITAMVTop", old)
	eq(ITAM.newVersion("ITAMVTop"), "Archive/ITAMVTop v2", "top level")
	for _, set in ipairs({ F0, F0 .. "/" }) do
		setDr("archive", set)
		local page = T .. "Set" .. #set
		space.writePage(page, old)
		eq(ITAM.newVersion(page), F0 .. "/Set" .. #set .. " v2", "set as " .. set)
	end
end)
'

case_ "new version: refused pages" "$NV"'
guarded(function()
	local function refused(page, text, message)
		space.writePage(page, text)
		local before, n = read(page), count()
		local got, err = ITAM.newVersion(page)
		eq(got, nil, message .. ": refused")
		check(err ~= nil, message .. ": a reason")
		eq(read(page), before, message .. ": page unchanged")
		eq(count(), n, message .. ": nothing written")
	end
	refused(T .. "NoDr", doc(2, "accepted", nil, "other"), "not a decision")
	refused(T .. "Archive/Old", doc(2, "accepted"), "in the Archive subfolder")
	refused(T .. "Sup", doc(2, "superseded"), "status superseded")
	setDr("archive", F0)
	refused(F0 .. "/Old", doc(2, "accepted"), "in the configured folder")
	restore()
	-- a workflow that is set and refused: none in use, so the step does not run
	setDr("workflow", { states = {}, transitions = {} })
	ITAM.useWorkflow(function() error("refused for the test") end)
	refused(T .. "Wf", doc(2, "accepted"), "a refused workflow set")
end)
'

case_ "new version: options.text is written once" "$NV"'
guarded(function()
	setDr("archive", F0)
	local D = T .. "Foo"
	local old = doc(2, "accepted", LINKS)
	space.writePage(D, old)
	local writes = 0
	local write0 = ITAM.io.write
	ITAM.io.write = function(name, text)
		if name == D then writes = writes + 1 end
		return write0(name, text)
	end
	local given = string.gsub(doc(3, "accepted", LINKS), "Body text", "New body")
	local A = ITAM.newVersion(D, { text = given })
	ITAM.io.write = write0
	eq(A, F0 .. "/Foo v2", "archive name")
	local new = read(D)
	check(has(new, "New body"), "the given text")
	eq(ITAM.io.frontmatter(new).version, 3, "version")
	eq(ITAM.io.frontmatter(new).date, today, "date")
	eq(linksOf(new), T .. "Other," .. F0 .. "/Other v1," .. tostring(A), "supersedes")
	eq(read(A), superseded(old), "the copy holds the old text")
	eq(writes, 1, "the page is written once")
	local got = ITAM.newVersion(D, { text = doc(7, "accepted") })
	eq(got, nil, "a wrong version in the text is refused")
end)
'

case_ "version plan: one case per row" "$NV"'
guarded(function()
	local P = T .. "Foo"
	local function plan(a, b, page) return ITAM.versionPlan(page or P, a, b) end
	eq(plan(doc(2), doc(2)), nil, "unchanged")
	local p = plan(doc(2), doc(3))
	check(p ~= nil and p.from == 2 and p.to == 3 and p.archive == T .. "Archive/Foo v2", "plus one is a plan with the archive name")
	check(plan(doc(2), doc(4)).refuse ~= nil, "plus two")
	check(plan(doc(3), doc(2)).refuse ~= nil, "lowered")
	check(plan(doc(3), doc(nil)).refuse ~= nil, "removed from 3")
	eq(plan(doc(nil), doc(nil)), nil, "missing to missing")
	p = plan(doc(nil), doc(2))
	check(p ~= nil and p.from == 1 and p.to == 2, "missing to 2")
	eq(plan(doc(2, "accepted", nil, "other"), doc(3, "accepted", nil, "other")), nil, "not a decision")
	check(plan(doc(2), doc(3), T .. "Archive/Foo").refuse ~= nil, "archived by folder")
	check(plan(doc(2, "superseded"), doc(3, "superseded")).refuse ~= nil, "archived by status")
	space.writePage(T .. "Archive/Foo v2", "another text")
	local taken = plan(doc(2), doc(3))
	check(taken.refuse ~= nil and has(taken.refuse, T .. "Archive/Foo v2"), "name taken")
	setDr("workflow", { states = {}, transitions = {} })
	ITAM.useWorkflow(function() error("refused for the test") end)
	local refusedPlan = plan(doc(2), doc(3))
	check(refusedPlan ~= nil and refusedPlan.refuse ~= nil and has(refusedPlan.refuse, "refused"), "a refused workflow set")
end)
'

case_ "new version: the command on an open page" "$NV"'
guarded(function()
	setDr("archive", F0)
	local D = T .. "Foo"
	space.writePage(D, doc(2, "accepted", LINKS))
	editor.navigate(D)
	for _ = 1, 40 do
		if editor.getCurrentPage() == D then break end
		pause(250)
	end
	pause(500)
	local question = nil
	ITAM.bar.pick = function(spec)
		question = spec.help
		return spec.options[2]
	end
	local direct = 0
	local page0 = space.writePage
	space.writePage = function(name, text)
		if name == D then direct = direct + 1 end
		return page0(name, text)
	end
	local ok, err = pcall(editor.invokeCommand, "ITAM: New Version")
	space.writePage = page0
	check(ok, "the command ran: " .. tostring(err))
	pause(500)
	check(question ~= nil and has(question, "Archive version 2 as " .. F0 .. "/Foo v2 and start version 3?"), "the question: " .. tostring(question))
	eq(ITAM.io.frontmatter(editor.getText()).version, 3, "the editor shows version 3")
	eq(direct, 0, "the page was updated through the editor")
	check(read(F0 .. "/Foo v2") ~= nil, "the copy exists")
	local other = ITAM.pages("dr")[1]
	if other then
		editor.navigate(other.name)
		pause(500)
	end
end)
'

case_ "new version: bad versions are refused; the template has version 1" "$NV"'
local dr = config.get("tags", {})["dr"]
check(dr ~= nil and dr.schema ~= nil, "the dr tag has a schema")
if dr and dr.schema then
	local function problem(extra)
		local o = { status = ITAM.drStatuses[1], id = 7 }
		for k, v in pairs(extra) do o[k] = v end
		return jsonschema.validateObject(dr.schema, o)
	end
	for _, v in ipairs({ 0, -1, 1.5, "2" }) do
		check(problem({ version = v }) ~= nil, "the schema refuses version " .. tostring(v))
		if type(dr.validate) == "function" then
			local message = dr.validate({ status = ITAM.drStatuses[1], version = v })
			eq(message, "version must be a whole number of 1 or more", "the message for " .. tostring(v))
		end
	end
	eq(problem({}), nil, "a missing version passes")
	eq(problem({ version = 2 }), nil, "version 2 passes")
	check(has(dr.schema.properties.version.description, "only for a change of substance"), "the description")
end
local ok, text = pcall(space.readPage, "Library/Finestream/ITAM/Templates/Decision")
check(ok and has(text, "\n  version: 1\n"), "the Decision template has version: 1")
'

case_ "new version: no constants, two archive folders and two decisions" "$NV"'
guarded(function()
	local old = doc(2, "accepted")
	space.writePage(T .. "A", old)
	setDr("archive", F0 .. "2")
	eq(ITAM.newVersion(T .. "A"), F0 .. "2/A v2", "first folder")
	space.writePage(T .. "B", old)
	setDr("archive", F0 .. "3/")
	eq(ITAM.newVersion(T .. "B"), F0 .. "3/B v2", "second folder")
	setDr("archive", nil)
	space.writePage(T .. "X/One", old)
	space.writePage(T .. "Y/Two", old)
	eq(ITAM.newVersion(T .. "X/One"), T .. "X/Archive/One v2", "own folder of the first")
	eq(ITAM.newVersion(T .. "Y/Two"), T .. "Y/Archive/Two v2", "own folder of the second")
end)
'

echo
echo "$passed passed, $failed failed"
[ "$failed" -eq 0 ]
