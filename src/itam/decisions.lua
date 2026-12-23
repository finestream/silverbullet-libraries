
-----------------------------------------------------------------------
-- Decision records
--
-- The `dr` tag: a decision record after the ADR pattern, with a status
-- lifecycle, an area, the people who decide and own it, and links to
-- the decisions it rests on, relates to or supersedes. The views draw
-- the decisions as a graph and list those due for review. The
-- lifecycle (ITAM.drStatuses, ITAM.drDots, ITAM.drActive,
-- ITAM.drStatusOf) is configured as `dr.statuses` and built in
-- itam.lua; nothing here names a status value.
-----------------------------------------------------------------------

-----------------------------------------------------------------------
-- statusSchema()
--
-- The `status` property of a decision: an enum of the configured
-- lifecycle, or text when the space allows any value
-----------------------------------------------------------------------
local function statusSchema()
	local spec = { type = "string", description = "Lifecycle state, in order: " .. table.concat(ITAM.drStatuses, ", ") .. " (configured as dr.statuses under the `itam` key of the configuration)." }
	if #ITAM.drStatuses == 0 then
		spec.description = "Lifecycle state: any text (dr.statuses under the `itam` key of the configuration is empty)."
	else
		spec.enum = ITAM.drStatuses
	end
	return spec
end

-----------------------------------------------------------------------
-- ITAM.drNextId()
--
-- The `id` for a new decision: the highest `id` among the pages tagged
-- `dr`, plus one, but never below the configured `dr.nextId`. Without
-- that counter a number is handed out again when the record with the
-- highest id is deleted; a space that must never reuse one sets
-- `dr.nextId` to the next number to hand out and raises it from time to
-- time.
--
-- Returns: a number
-----------------------------------------------------------------------
function ITAM.drNextId()
	local highest = 0
	for _, page in ipairs(ITAM.pages("dr")) do
		local id = tonumber(page.id)
		if id and id > highest then highest = id end
	end
	local floor = tonumber(ITAM.config().dr.nextId) or 1
	if highest + 1 > floor then floor = highest + 1 end
	return floor
end

-----------------------------------------------------------------------
-- ITAM.drDraftFolder()
--
-- The folder where the workflow keeps drafts: the folder of the
-- `copyToDraft` action of the draft-making transition
-- (ITAM.draftMakingFrom, the same one a change to a sealed page runs).
-- Of several states with `inForce`, the one whose draft-making
-- transition comes first in the workflow decides. A draft-making
-- transition without `copyToDraft` names no folder: the result is nil,
-- never the folder of another transition.
--
-- Returns: the folder with its trailing slash, nil without a workflow or
-- when that transition names none
-----------------------------------------------------------------------
function ITAM.drDraftFolder()
	local workflow = ITAM.workflow()
	if not workflow then return nil end
	for _, candidate in ipairs(workflow.transitions) do
		if candidate.from ~= nil and ITAM.draftMakingFrom(candidate.from) == candidate then
			for _, action in ipairs(candidate.actions or {}) do
				local info = ITAM.infoOfAction(action)
				if info and info.kind == "copyToDraft" then return info.folder end
			end
			return nil
		end
	end
	return nil
end

-----------------------------------------------------------------------
-- ITAM.drSuggestedName()
--
-- The name the template New Decision suggests: the drafts folder of the
-- workflow, else `<pagePrefix>Decision/`
-----------------------------------------------------------------------
function ITAM.drSuggestedName()
	return ITAM.drDraftFolder() or (ITAM.pagePrefix() .. "Decision/")
end

-----------------------------------------------------------------------
-- ITAM.drAssignsId()
--
-- Whether the workflow hands out the `id` itself: one of its transitions
-- runs ITAM.actions.assignId (submit, in the default workflow) or an
-- action of the space marked with ITAM.assigningId
-----------------------------------------------------------------------
function ITAM.drAssignsId()
	local workflow = ITAM.workflow()
	if not workflow then return false end
	for _, transition in ipairs(workflow.transitions) do
		for _, action in ipairs(transition.actions or {}) do
			local info = ITAM.infoOfAction(action)
			if info and info.kind == "assignId" then return true end
		end
	end
	return false
end

-----------------------------------------------------------------------
-- ITAM.drIdLine()
--
-- The `id` line of the template New Decision. A workflow that assigns
-- the id (ITAM.drAssignsId) starts a draft without one, so the line is
-- empty; without a workflow, and with one that has no `assignId`, the
-- line carries the next free number, or the page would never get one.
-----------------------------------------------------------------------
function ITAM.drIdLine()
	if ITAM.drAssignsId() then return "" end
	return "id: " .. tostring(ITAM.drNextId()) .. "  # the next free number"
end

-----------------------------------------------------------------------
-- Tag dr
--
-- The configured lifecycle and areas become enums and the configured
-- tag page is set when the library loads; `validate` checks status and
-- area again when a page is indexed. A decision may belong to several
-- areas: `area` is one value or a list.
-----------------------------------------------------------------------
local drConfig = ITAM.config().dr
local drSpec = {
	name = "dr",
	schema = {
		type = "object",
		properties = {
			status = statusSchema(),
			date = {
				type = "string",
				description = "Date the decision was made (YYYY-MM-DD)."
			},
			id = {
				type = "number",
				description = "Number of the decision, assigned at creation and never reused."
			},
			deciders = {
				anyOf = people.anyOf,
				description = "Who makes the call: identities, one string \"@a @b\" or a list (read by ITAM.identities)."
			},
			owner = {
				type = "string",
				description = "Who maintains this decision: an identity."
			},
			lastReviewed = {
				type = "string",
				description = "Date this decision was last reviewed (YYYY-MM-DD); feeds the review view."
			},
			version = {
				anyOf = { { type = "integer", minimum = 1 }, { type = "null" } },
				description = "Version of the decision, a whole number from 1 (missing counts as 1); raised by the new-version step (ITAM: New Version, ITAM.newVersion) or by the workflow, only for a change of substance.",
			},
			approvals = {
				anyOf = { { type = "array", items = { type = "object" } }, { type = "null" } },
				description = "Votes of the deciders, written by the workflow: { by, vote, date, version, sha256 }.",
			},
			informed = {
				anyOf = people.anyOf,
				description = "Who is informed when the decision comes into force (identities); defaults from dr.informed.",
			},
			area = oneOrMore(ITAM.areaNames()),
			supersedes = {
				anyOf = { schema.array("string"), schema.null() },
				description = "The decision(s) this one supersedes, as page links. The inverse is a backlink."
			},
			dependsOn = {
				anyOf = { schema.array("string"), schema.null() },
				description = "Decisions this one rests on, as page links. The inverse is a backlink."
			},
			related = {
				anyOf = { schema.array("string"), schema.null() },
				description = "Non-directional see-also decisions, as page links."
			},
		},
		required = { "status" },
	},
	validate = function(o)
		if not ITAM.oneOf(o.status, ITAM.drStatuses) then
			return "status must be one of " .. table.concat(ITAM.drStatuses, ", ")
		end
		if o.version ~= nil and (type(o.version) ~= "number" or o.version < 1 or o.version ~= math.floor(o.version)) then
			return "version must be a whole number of 1 or more"
		end
		local areas = ITAM.areaNames()
		if not ITAM.allOf(o.area, areas) then
			return "area must be one of " .. table.concat(areas, ", ")
		end
	end,
	transform = function(o)
		o.pageDecoration = { prefix = (ITAM.drDots[o.status] or "📐") .. " " }
		return o
	end,
}
drSpec.schema.properties.area.description = "Which part(s) of the space the decision belongs to: one value or a list; the allowed values are configured (dr.areas under the `itam` key of the configuration)."
if drConfig.tagPage then drSpec.tagPage = drConfig.tagPage end
tag.define(drSpec)

-----------------------------------------------------------------------
-- inArea(page, area)
--
-- Whether `area` is the area of a decision or one of its list of areas
-----------------------------------------------------------------------
local function inArea(page, area)
	for _, value in ipairs(ITAM.list(page.area)) do
		if value == area then return true end
	end
	return false
end

-----------------------------------------------------------------------
-- ITAM.views.decisions(opts)
--
-- Decision records as a graph: nodes carry the status dot and the id.
-- opts.area (optional) keeps the decisions of one area, those that list
-- it among several included; opts.statuses (optional list)
-- keeps those statuses; opts.relations (default { "dependsOn" }) says
-- which frontmatter links become edges; `related` is drawn without
-- arrow label, `supersedes` labelled. Links to decisions outside the
-- selection are not drawn. opts.direction (default "TD") is the
-- Mermaid direction.
-----------------------------------------------------------------------
function ITAM.views.decisions(opts)
	opts = opts or {}
	local relations = opts.relations or { "dependsOn" }
	local keep = nil
	if opts.statuses then
		keep = {}
		for _, s in ipairs(opts.statuses) do keep[s] = true end
	end
	local pages, selected = {}, {}
	for _, page in ipairs(ITAM.pages("dr")) do
		if (not opts.area or inArea(page, opts.area)) and (not keep or keep[page.status]) then
			table.insert(pages, page)
			selected[page.name] = true
		end
	end
	table.sort(pages, function(a, b) return (a.id or 0) < (b.id or 0) end)

	local chart = ITAM.flowchart()
	for _, page in ipairs(pages) do
		local dot = ITAM.drDots[page.status] or "📐"
		local label = dot .. " " .. ITAM.short(page.name)
		if page.id then label = label .. " (" .. page.id .. ")" end
		chart.box(page.name, label, nil, "rounded")
	end
	for _, page in ipairs(pages) do
		for _, rel in ipairs(relations) do
			for _, value in ipairs(ITAM.list(page[rel])) do
				local target = ITAM.unlink(value)
				if selected[target] then
					chart.edge(page.name, target, (rel ~= "dependsOn") and rel or nil)
				end
			end
		end
	end
	if chart.size == 0 then return widget.markdownBlock("*No decisions.*") end
	return chart.render(opts.direction or "TD")
end

-----------------------------------------------------------------------
-- dayTime(text)
--
-- "2026-01-31" or "2026-01-31T10:00:00" -> the time at noon of that
-- day; nil otherwise
-----------------------------------------------------------------------
local function dayTime(text)
	if type(text) ~= "string" then return nil end
	local year, month, day = string.match(text, "^(%d%d%d%d)-(%d%d)-(%d%d)")
	if not year then return nil end
	return os.time { year = tonumber(year), month = tonumber(month), day = tonumber(day), hour = 12 }
end

-----------------------------------------------------------------------
-- ITAM.views.drDueForReview(days)
--
-- The active decisions (the statuses with `active`, by default
-- proposed, provisional and accepted) whose `lastReviewed` is missing
-- or older than `days` (default: the configured reviewDays), oldest
-- first
-----------------------------------------------------------------------
function ITAM.views.drDueForReview(days)
	days = days or ITAM.config().dr.reviewDays
	local limit = os.time() - days * 86400
	local due = {}
	for _, page in ipairs(ITAM.pages("dr")) do
		local reviewed = dayTime(page.lastReviewed)
		if ITAM.drActive[page.status] and (reviewed == nil or reviewed < limit) then
			table.insert(due, page)
		end
	end
	table.sort(due, function(a, b)
		local ra, rb = a.lastReviewed or "", b.lastReviewed or ""
		if ra ~= rb then return ra < rb end
		return (a.id or 0) < (b.id or 0)
	end)
	return widget.markdownBlock(ITAM.views.section("Due for review (older than " .. days .. ((days == 1) and " day)" or " days)"),
		{ "decision", "id", "owner", "last reviewed" },
		ITAM.views.pageRows(due, { "id", "owner", "lastReviewed" })))
end

-----------------------------------------------------------------------
-- ITAM.views.drProvisional()
--
-- The provisional decisions (the statuses with `provisional`) with the
-- days since their last change, longest unchanged first
-----------------------------------------------------------------------
function ITAM.views.drProvisional()
	local rows, pages = {}, {}
	for _, page in ipairs(ITAM.pages("dr")) do
		if ITAM.drStatusOf(page.status).provisional then table.insert(pages, page) end
	end
	table.sort(pages, function(a, b) return (a.lastModified or "") < (b.lastModified or "") end)
	local now = os.time()
	for _, page in ipairs(pages) do
		local changed = dayTime(page.lastModified)
		local days = changed and math.floor((now - changed) / 86400) or ""
		table.insert(rows, { page.id, ITAM.link(page.name), days, page.lastReviewed })
	end
	return widget.markdownBlock(ITAM.views.section("Provisional",
		{ "id", "decision", "days since last change", "last reviewed" }, rows))
end
