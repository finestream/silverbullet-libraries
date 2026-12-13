
-----------------------------------------------------------------------
-- Package ITAM.views
--
-- Views.
--
-- What pages call. Every object page ends with the same call,
-- ${ITAM.views.page(_CTX.currentPage.name)}: it looks at the tags of
-- the page and shows the view for its kind. A view shows what is derived or
-- points to the page; what the page itself states stays in its
-- frontmatter. Every section is always shown; an empty one says
-- *none*. Lists are sorted by `type`, in the order of the type list,
-- then by name.
-----------------------------------------------------------------------
ITAM.views = {}

-----------------------------------------------------------------------
-- ITAM.views.linkedTo(tagName, field, target)
--
-- Pages tagged `tagName` whose `field` (one link or a list of links)
-- points to `target`
-----------------------------------------------------------------------
function ITAM.views.linkedTo(tagName, field, target)
	local wanted, found = ITAM.link(target), {}
	for _, page in ipairs(ITAM.pages(tagName)) do
		for _, value in ipairs(ITAM.list(page[field])) do
			if value == wanted then
				table.insert(found, page)
				break
			end
		end
	end
	return found
end

-----------------------------------------------------------------------
-- sortByType(pages, kind)
--
-- By the position of the (first) type in the type list of `kind`, then
-- by name
-----------------------------------------------------------------------
local function sortByType(pages, kind)
	local rank = {}
	for i, t in ipairs(ITAM.typesOf(kind)) do rank[t] = i end
	table.sort(pages, function(a, b)
		local rankA = rank[ITAM.list(a.type)[1]] or 999
		local rankB = rank[ITAM.list(b.type)[1]] or 999
		if rankA ~= rankB then return rankA < rankB end
		return a.name < b.name
	end)
	return pages
end

-----------------------------------------------------------------------
-- sortByName(pages)
--
-- Sorts the pages by name, in place, and returns them.
-----------------------------------------------------------------------
local function sortByName(pages)
	table.sort(pages, function(a, b) return a.name < b.name end)
	return pages
end

-----------------------------------------------------------------------
-- Building blocks: Markdown tables, diagrams, and one block for both
-----------------------------------------------------------------------

-----------------------------------------------------------------------
-- cell(value)
--
-- One table cell as text: nil is empty, a list is joined with commas,
-- a pipe is escaped so it stays in its cell.
-----------------------------------------------------------------------
local function cell(value)
	if value == nil then return "" end
	if type(value) == "table" then value = table.concat(value, ", ") end
	local escaped = string.gsub(tostring(value), "|", "\\|")
	return escaped
end

-----------------------------------------------------------------------
-- section(title, columns, rows)
--
-- A titled table; "none" when there are no rows
-----------------------------------------------------------------------
local function section(title, columns, rows)
	local out = { "**" .. title .. "**", "" }
	if #rows == 0 then
		table.insert(out, "none")
	else
		local rule = {}
		for i = 1, #columns do rule[i] = "---" end
		table.insert(out, "| " .. table.concat(columns, " | ") .. " |")
		table.insert(out, "| " .. table.concat(rule, " | ") .. " |")
		for _, row in ipairs(rows) do
			local cells = {}
			for i = 1, #columns do cells[i] = cell(row[i]) end
			table.insert(out, "| " .. table.concat(cells, " | ") .. " |")
		end
	end
	table.insert(out, "")
	return table.concat(out, "\n")
end

-----------------------------------------------------------------------
-- pageRows(pages, fields)
--
-- One row per page: a link to the page, then the given fields
-----------------------------------------------------------------------
local function pageRows(pages, fields)
	local rows = {}
	for _, page in ipairs(pages) do
		local row = { ITAM.link(page.name) }
		for i, field in ipairs(fields) do row[i + 1] = page[field] end
		table.insert(rows, row)
	end
	return rows
end

-----------------------------------------------------------------------
-- addDiagram(parts, title, diagram)
--
-- A titled diagram, added to `parts`; "none" when there is nothing to
-- draw
-----------------------------------------------------------------------
local function addDiagram(parts, title, diagram)
	if diagram then
		table.insert(parts, "**" .. title .. "**\n")
		table.insert(parts, diagram)
	else
		table.insert(parts, "**" .. title .. "**\n\nnone\n")
	end
end

-----------------------------------------------------------------------
-- compose(parts)
--
-- Sections are Markdown strings, diagrams are widgets. Without a
-- diagram the result is one Markdown block; with one, everything
-- becomes one HTML block, each part in its own div: markdownToHtml
-- renders a paragraph as an inline span, so the parts would otherwise
-- flow into each other and around the diagrams.
-----------------------------------------------------------------------
local function compose(parts)
	local hasDiagram = false
	for _, part in ipairs(parts) do
		if type(part) ~= "string" then hasDiagram = true end
	end
	if not hasDiagram then
		return widget.markdownBlock(table.concat(parts, "\n"))
	end
	local html, events = {}, nil
	for _, part in ipairs(parts) do
		local body
		if type(part) == "string" then
			body = markdown.markdownToHtml(part)
		else
			body = part.html
			events = events or part.events
		end
		table.insert(html, '<div style="margin-bottom: 1em">' .. body .. "</div>")
	end
	return widget.new { html = table.concat(html), display = "block", events = events }
end

-----------------------------------------------------------------------
-- ITAM.views.section
--
-- ITAM.views.section, ITAM.views.pageRows, ITAM.views.sortByName
--
-- Shared with the decision views in decisions.lua.
-----------------------------------------------------------------------
ITAM.views.section = section
ITAM.views.pageRows = pageRows
ITAM.views.sortByName = sortByName

-----------------------------------------------------------------------
-- kinds
--
-- Every kind: its title, and the fields its index page shows after
-- name and type; `status` follows for a kind that has it in this
-- space (ITAM.statusOf)
-----------------------------------------------------------------------
local kinds = {
	host    = { title = "Hosts",     fields = { "role", "location" } },
	service = { title = "Services",  fields = { "partOf", "purpose" } },
	storage = { title = "Storage",   fields = { "partOf", "policies" } },
	network = { title = "Networks",  fields = { "partOf", "cidr", "location" } },
	policy  = { title = "Policies",  fields = { "copies", "offsite", "frequency" } },
	job     = { title = "Jobs",      fields = { "partOf", "tool", "schedule" } },
	dr      = { title = "Decisions", fields = { "id" } },
}

-----------------------------------------------------------------------
-- Diagrams
-----------------------------------------------------------------------

-----------------------------------------------------------------------
-- ITAM.views.network(name)
--
-- A network and everything on it (hosts and services), arrows pointing
-- to the network
-----------------------------------------------------------------------
function ITAM.views.network(name)
	local pages = ITAM.views.linkedTo("component", "network", name)
	local self = ITAM.page(name)
	if self then table.insert(pages, 1, self) end
	return mermaid.diagram(mermaid.relationGraph {
		pages = pages, relations = { "network" }, direction = "LR",
	})
end

-----------------------------------------------------------------------
-- ITAM.views.stack(name)
--
-- The storage layers below `name` (along `on`) and above it; nil when
-- it stands alone
-----------------------------------------------------------------------
function ITAM.views.stack(name)
	local byName = ITAM.byName("storage")
	local below, above = {}, {}
	for upper, page in pairs(byName) do
		below[upper] = {}
		for _, value in ipairs(ITAM.list(page.on)) do
			local lower = ITAM.unlink(value)
			table.insert(below[upper], lower)
			above[lower] = above[lower] or {}
			table.insert(above[lower], upper)
		end
	end
	for _, uppers in pairs(above) do table.sort(uppers) end

	local chart, edges = ITAM.flowchart(), {}
	local function box(n)
		local page = byName[n]
		chart.box(n, ITAM.short(n) .. ((page and page.type) and (" · " .. page.type) or ""), nil, "rounded")
	end
	local function edge(upper, lower)
		local key = upper .. " > " .. lower
		if not edges[key] then
			edges[key] = true
			chart.edge(upper, lower)
		end
	end
	-- Breadth first from `name` along `neighbours`; `down` says which way the arrows point
	local function walk(neighbours, down)
		local queue, seen = { name }, {}
		seen[name] = true
		while #queue > 0 do
			local current = table.remove(queue, 1)
			for _, other in ipairs(neighbours[current] or {}) do
				if down then edge(current, other) else edge(other, current) end
				box(other)
				if not seen[other] then
					seen[other] = true
					table.insert(queue, other)
				end
			end
		end
	end

	box(name)
	walk(below, true)
	walk(above, false)
	if chart.size == 1 then return nil end
	return chart.render("TB")
end

-----------------------------------------------------------------------
-- ITAM.views.architecture()
--
-- Hosts grouped by site (free reservations left out), each with an
-- arrow to the networks it is on: LANs, VPNs, internet. A LAN is drawn
-- inside its site; the hosts of type external in the configured
-- providers group.
-----------------------------------------------------------------------
function ITAM.views.architecture()
	local cfg = ITAM.config()
	local nets = {}
	for _, page in ipairs(ITAM.pages("network")) do
		if page.type == "lan" or page.type == "tailnet" or page.type == "internet" then
			nets[page.name] = page
		end
	end
	local hosts = {}
	for _, page in ipairs(ITAM.pages("host")) do
		if page.type ~= "unused" and ITAM.inScope(page.name) then table.insert(hosts, page) end
	end

	local chart, used = ITAM.flowchart(), {}
	for _, host in ipairs(sortByType(hosts, "host")) do
		chart.box(host.name, nil, host.location or cfg.providers, "rounded")
		for _, value in ipairs(ITAM.list(host.network)) do
			local net = ITAM.unlink(value)
			if nets[net] then
				used[net] = true
				chart.edge(host.name, net)
			end
		end
	end
	local netNames = {}
	for name in pairs(used) do table.insert(netNames, name) end
	table.sort(netNames)
	for _, name in ipairs(netNames) do
		local page = nets[name]
		local inSite = page.type == "lan" and page.location and chart.groups[page.location]
		chart.box(name, nil, inSite and page.location or nil)
	end

	local order = {}
	for _, site in ipairs(cfg.sites) do table.insert(order, site) end
	table.insert(order, cfg.providers)
	return chart.render("LR", order)
end

-----------------------------------------------------------------------
-- Tables beyond one page
-----------------------------------------------------------------------

-----------------------------------------------------------------------
-- ITAM.views.index(tagName)
--
-- Every object of one kind under the configured roots, sorted by type;
-- the `status` column only for a kind with `status` in this space
-----------------------------------------------------------------------
function ITAM.views.index(tagName)
	local kind = kinds[tagName] or { title = tagName, fields = {} }
	local pages = {}
	for _, page in ipairs(ITAM.pages(tagName)) do
		if ITAM.inScope(page.name) then table.insert(pages, page) end
	end
	local fields = {}
	if ITAM.types[tagName] then
		sortByType(pages, tagName)
		table.insert(fields, "type")
	else
		sortByName(pages)
	end
	for _, field in ipairs(kind.fields) do table.insert(fields, field) end
	if ITAM.statusOf(tagName) then table.insert(fields, "status") end

	local columns = { "name" }
	for _, field in ipairs(fields) do
		table.insert(columns, (field == "partOf") and "host" or field)
	end
	return widget.markdownBlock(section(kind.title, columns, pageRows(pages, fields)))
end

-----------------------------------------------------------------------
-- copyRows(storagePages, withType)
--
-- Copies and offsite copies of each storage in `storagePages`, as
-- table rows
-----------------------------------------------------------------------
local function copyRows(storagePages, withType)
	local pages, jobs, rows = ITAM.byName("component"), ITAM.pages("job"), {}
	for _, page in ipairs(storagePages) do
		local summary = ITAM.backup.summary(page.name, ITAM.backup.chain(page.name, jobs), pages)
		if withType then
			table.insert(rows, { ITAM.link(page.name), page.type, summary.copies, summary.offsite })
		else
			table.insert(rows, { ITAM.link(page.name), summary.copies, summary.offsite })
		end
	end
	return rows
end

-----------------------------------------------------------------------
-- ITAM.views.copies()
--
-- Every storage that has a policy, with its copies and offsite copies
-----------------------------------------------------------------------
function ITAM.views.copies()
	local protected = {}
	for _, page in ipairs(ITAM.pages("storage")) do
		if page.policies and ITAM.inScope(page.name) then table.insert(protected, page) end
	end
	return widget.markdownBlock(section("Copies of each protected storage",
		{ "storage", "copies", "offsite" }, copyRows(sortByName(protected), false)))
end

-----------------------------------------------------------------------
-- ITAM.views.types(kind)
--
-- The allowed `type` values in their configured order. With a kind:
-- that kind's values as inline text, each
-- as code; a short message for an unknown kind. Without: a table of
-- every kind.
-----------------------------------------------------------------------
function ITAM.views.types(kind)
	local typeKinds = { "host", "service", "network", "storage", "policy", "job" }
	if kind ~= nil then
		if not ITAM.oneOf(kind, typeKinds) then
			return "*Unknown kind `" .. tostring(kind) .. "`: use one of " .. table.concat(typeKinds, ", ") .. ".*"
		end
		local values = {}
		for _, value in ipairs(ITAM.typesOf(kind)) do
			table.insert(values, "`" .. value .. "`")
		end
		return table.concat(values, ", ")
	end
	local rows = {}
	for _, tagName in ipairs(typeKinds) do
		table.insert(rows, { kinds[tagName].title, tagName, ITAM.hint(tagName) })
	end
	return widget.markdownBlock(section("Allowed types", { "kind", "tag", "types" }, rows))
end

-----------------------------------------------------------------------
-- One view per kind
-----------------------------------------------------------------------

-----------------------------------------------------------------------
-- hostView(name)
--
-- Host: what is partOf it, in the order: what it offers, holds, runs,
-- connects to
-----------------------------------------------------------------------
local function hostView(name)
	local members, parts = ITAM.views.linkedTo("component", "partOf", name), {}
	for _, tagName in ipairs({ "service", "storage", "job", "network" }) do
		local pages = {}
		for _, page in ipairs(members) do
			if ITAM.hasTag(page, tagName) then table.insert(pages, page) end
		end
		table.insert(parts, section(kinds[tagName].title, { "name", "type" },
			pageRows(sortByType(pages, tagName), { "type" })))
	end
	return parts
end

-----------------------------------------------------------------------
-- serviceView(name)
--
-- Service: its license (SPDX, when set), its policies with their type,
-- and what points to it (its other links are in its frontmatter)
-----------------------------------------------------------------------
local function serviceView(name, page)
	local policies = {}
	for _, value in ipairs(ITAM.list(page.policies)) do
		table.insert(policies, ITAM.page(ITAM.unlink(value)) or { name = ITAM.unlink(value) })
	end
	local parts = {}
	if page.license ~= nil and page.license ~= "" then
		local runs, longest = tostring(page.license), 0
		for run in string.gmatch(runs, "`+") do longest = math.max(longest, #run) end
		local fence = string.rep("`", longest + 1)
		local shown = string.gsub(runs, "[\r\n]", " ")
		table.insert(parts, "**License:** " .. fence .. " " .. shown .. " " .. fence .. "\n")
	end
	table.insert(parts, section("Policies", { "policy", "type" },
		pageRows(sortByType(policies, "policy"), { "type" })))
	table.insert(parts, section("Exposes", { "service", "hostname", "auth" },
		pageRows(sortByName(ITAM.views.linkedTo("service", "exposedVia", name)), { "hostname", "auth" })))
	table.insert(parts, section("Logs in", { "service", "hostname" },
		pageRows(sortByName(ITAM.views.linkedTo("service", "authVia", name)), { "hostname" })))
	table.insert(parts, section("Used by", { "name", "type" },
		pageRows(sortByName(ITAM.views.linkedTo("component", "dependsOn", name)), { "type" })))
	return parts
end

-----------------------------------------------------------------------
-- storageView(name)
--
-- Storage: its stack, and where its data is copied to
-----------------------------------------------------------------------
local function storageView(name)
	local pages = ITAM.byName("component")
	local chain = ITAM.backup.chain(name)
	local summary = ITAM.backup.summary(name, chain, pages)
	local rows = {}
	for _, step in ipairs(chain) do
		table.insert(rows, { step.level, ITAM.link(step.from), ITAM.link(step.job),
			step.tool, step.schedule, ITAM.link(step.to) })
	end
	local parts = {}
	addDiagram(parts, "Stack", ITAM.views.stack(name))
	table.insert(parts, section(
		"Backup chain: " .. summary.copies .. ((summary.copies == 1) and " copy, " or " copies, ") .. summary.offsite .. " offsite",
		{ "level", "from", "job", "tool", "schedule", "to" }, rows))
	addDiagram(parts, "Backup diagram", (#chain > 0) and ITAM.backup.diagram(name, chain, pages) or nil)
	return parts
end

-----------------------------------------------------------------------
-- lastNumber(ip)
--
-- "192.168.1.12-20" -> 12
-----------------------------------------------------------------------
local function lastNumber(ip)
	return tonumber(string.match(ip, "(%d+)[^%.]*$") or "") or 999
end

-----------------------------------------------------------------------
-- networkView(name, page)
--
-- Network: a diagram, the members (hosts first) and, on a LAN, every
-- address on it, including those of services on its hosts (macvlan
-- containers)
-----------------------------------------------------------------------
local function networkView(name, page)
	local parts, members, onNetwork = {}, ITAM.views.linkedTo("component", "network", name), {}
	addDiagram(parts, "Diagram", ITAM.views.network(name))
	local rows = {}
	for _, kind in ipairs({ "host", "service" }) do
		local pages = {}
		for _, member in ipairs(members) do
			onNetwork[member.name] = true
			if ITAM.hasTag(member, kind) then table.insert(pages, member) end
		end
		for _, member in ipairs(sortByType(pages, kind)) do
			table.insert(rows, { ITAM.link(member.name), kind, member.type })
		end
	end
	table.insert(parts, section("Members", { "name", "kind", "type" }, rows))

	if page.type == "lan" then
		local addresses = {}
		for _, other in ipairs(ITAM.pages("component")) do
			local onIt = onNetwork[other.name]
			for _, host in ipairs(ITAM.list(other.partOf)) do
				if onNetwork[ITAM.unlink(host)] then onIt = true end
			end
			if other.lanIp and onIt then
				for _, ip in ipairs(ITAM.list(other.lanIp)) do
					table.insert(addresses, { ip, ITAM.link(other.name), other.type, other.status })
				end
			end
		end
		table.sort(addresses, function(a, b) return lastNumber(a[1]) < lastNumber(b[1]) end)
		table.insert(parts, section("Addresses", { "address", "name", "type", "status" }, addresses))
	end
	return parts
end

-----------------------------------------------------------------------
-- policyView(name)
--
-- Policy: the storage and the services that must meet it, and the jobs
-- that implement it
-----------------------------------------------------------------------
local function policyView(name)
	return {
		section("Storage under this policy", { "storage", "type", "copies", "offsite" },
			copyRows(sortByType(ITAM.views.linkedTo("storage", "policies", name), "storage"), true)),
		section("Services under this policy", { "service", "type", "host" },
			pageRows(sortByType(ITAM.views.linkedTo("service", "policies", name), "service"), { "type", "partOf" })),
		section("Jobs implementing it", { "job", "type", "schedule" },
			pageRows(sortByType(ITAM.views.linkedTo("job", "implements", name), "job"), { "type", "schedule" })),
	}
end

-----------------------------------------------------------------------
-- jobView(name, page)
--
-- Job: what it copies where
-----------------------------------------------------------------------
local function jobView(name, page)
	local rows = {}
	for _, copy in ipairs(ITAM.copies(page)) do
		table.insert(rows, { ITAM.link(copy.from), ITAM.link(copy.to) })
	end
	return { section("Copies", { "from", "to" }, rows) }
end

-----------------------------------------------------------------------
-- decisionView(name)
--
-- Decision: the objects it governs
-----------------------------------------------------------------------
local function decisionView(name)
	return {
		section("Governs", { "name", "type" },
			pageRows(sortByName(ITAM.views.linkedTo("component", "decision", name)), { "type" })),
	}
end

-----------------------------------------------------------------------
-- viewsByTag
--
-- The first tag that matches decides the view
-----------------------------------------------------------------------
local viewsByTag = {
	{ tag = "host",    view = hostView },
	{ tag = "service", view = serviceView },
	{ tag = "storage", view = storageView },
	{ tag = "network", view = networkView },
	{ tag = "policy",  view = policyView },
	{ tag = "job",     view = jobView },
	{ tag = "dr",      view = decisionView },
}

-----------------------------------------------------------------------
-- ITAM.views.page(name)
--
-- The view of any object page; the same call on every page
-----------------------------------------------------------------------
function ITAM.views.page(name)
	local page = ITAM.page(name)
	if not page then return widget.markdownBlock("*Not indexed yet.*") end
	for _, entry in ipairs(viewsByTag) do
		if ITAM.hasTag(page, entry.tag) then return compose(entry.view(name, page)) end
	end
	return widget.markdownBlock("*No view for this kind of page.*")
end
