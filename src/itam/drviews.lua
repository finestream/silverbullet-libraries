
-----------------------------------------------------------------------
-- The detection page, the diagram and what waits for a person
--
-- Active only while a workflow is in use (`itam.dr.workflow`); without
-- one the views say so and nothing is read or written.
--
--   ITAM.views.drChanged()    pages in a sealed state that changed or are
--                             not sealed, votes that no longer count, a
--                             status that is no state, seals of pages that
--                             are gone, the seals issued again, an
--                             unfinished run, the check of the
--                             configuration
--   ITAM.views.drLifecycle()  the configured workflow as a Mermaid
--                             stateDiagram-v2
--   ITAM.views.drMine()       the votes to cast and the versions to
--                             acknowledge for identity.own()
--
-- Each view has its data in a function (ITAM.drReport, ITAM.drLifecycleText,
-- ITAM.drMineData) that takes the pages and the person as arguments, so
-- test/workflow.sh can check them without the index and a browser.
-- Nothing here names a state, a transition or a role.
-----------------------------------------------------------------------

-----------------------------------------------------------------------
-- drNames(opts)
--
-- The pages to look at: opts.pages, or every page tagged `dr`, by name
-----------------------------------------------------------------------
local function drNames(opts)
	local names = {}
	if opts and opts.pages then
		for _, name in ipairs(opts.pages) do table.insert(names, name) end
	else
		for _, page in ipairs(ITAM.pages("dr")) do table.insert(names, page.name) end
	end
	table.sort(names)
	return names
end

-----------------------------------------------------------------------
-- votingInfos(transition)
--
-- The descriptions (ITAM.io.info) of the conditions of a transition
-- that count votes
-----------------------------------------------------------------------
local function votingInfos(transition)
	local infos = {}
	for _, info in ipairs(ITAM.infosOf(transition.when)) do
		if info.votes then table.insert(infos, info) end
	end
	return infos
end

-----------------------------------------------------------------------
-- addUnique(roles, role)
--
-- Adds a role to a list unless it is there
-----------------------------------------------------------------------
local function addUnique(roles, role)
	if not ITAM.io.contains(roles, role) then table.insert(roles, role) end
end

-----------------------------------------------------------------------
-- ITAM.drReport(opts)
--
-- What the detection page shows, as data. opts.pages (a list of page
-- names) replaces the pages tagged `dr`.
--
-- Returns: { changed, unsealed, votes, status, orphans, journals, unreadable,
--   errors, info, leftover, reissued }: `changed` and `unsealed` are lists of { page, state }
--   (a sealed state whose text differs from its seal, or without one),
--   `votes` of { page, by, vote, version } (votes that do not count for
--   the version and text of the page), `status` of { page, status }
--   (not a state of the workflow), `orphans` of page names (seals whose
--   page is gone), `journals` { run, at, by, moved, entries } of the
--   unfinished runs (`entries` their number), `unreadable` the seal pages
--   that cannot be read, `errors` and `info` the check of the configuration, `reissued`
--   the record of the seals issued again, newest first. Without a
--   workflow in use only errors, info and reissued are filled, and
--   `leftover` (a list of page names: every page with a seal,
--   pages that exist included).
-----------------------------------------------------------------------
function ITAM.drReport(opts)
	local report = { changed = {}, unsealed = {}, votes = {}, status = {}, orphans = {}, journals = {}, unreadable = {},
		errors = {}, info = {}, reissued = {} }
	local seals = ITAM.io.readSeals()
	report.unreadable = seals.unreadable
	for _, entry in ipairs(seals.reissued) do table.insert(report.reissued, 1, entry) end
	local check = ITAM.workflowCheck or {}
	for _, line in ipairs(check.errors or {}) do table.insert(report.errors, line) end
	for _, line in ipairs(check.info or {}) do table.insert(report.info, line) end
	local workflow = ITAM.workflow()
	if not workflow then
		-- seals left behind by a workflow that is not in use: Remove releases them
		report.leftover = ITAM.io.sortedKeys(seals.pages)
		return report
	end
	for _, name in ipairs(drNames(opts)) do
		local text = ITAM.io.read(name)
		if text then
			local fm = ITAM.io.frontmatter(text)
			local state = fm.status
			if state == nil or workflow.states[state] == nil then
				table.insert(report.status, { page = name, status = tostring(state) })
			elseif workflow.states[state].sealed then
				-- (an unreadable record is not in the list; ITAM.sealOf says so)
				local entry = seals.pages[name] or ITAM.sealOf(name)
				if not entry then
					table.insert(report.unsealed, { page = name, state = state })
				elseif ITAM.io.sha(text) ~= entry.sha256 then
					table.insert(report.changed, { page = name, state = state })
				end
			end
			-- votes count only where a transition counts them: a page in force or archived has changed since
			local voting = false
			for _, t in ipairs(workflow.transitions) do
				if t.from == state and #votingInfos(t) > 0 then voting = true end
			end
			local version, hash = ITAM.io.version(fm), ITAM.io.contentHash(text)
			for _, vote in ipairs(voting and ITAM.list(fm.approvals) or {}) do
				if type(vote) == "table" and not (vote.version == version and vote.sha256 == hash) then
					table.insert(report.votes, { page = name, by = tostring(vote.by), vote = tostring(vote.vote),
						version = vote.version })
				end
			end
		end
	end
	for _, name in ipairs(ITAM.io.sortedKeys(seals.pages)) do
		if ITAM.io.read(name) == nil then table.insert(report.orphans, name) end
	end
	for _, journal in ipairs(ITAM.unfinishedJournals()) do
		table.insert(report.journals, { run = journal.run, at = journal.at, by = journal.by, moved = journal.moved, entries = #journal.entries })
	end
	return report
end

-----------------------------------------------------------------------
-- ITAM.drSealAll(names)
--
-- Seals the pages of the list (those the detection page lists as not
-- sealed); one that cannot be sealed does not stop the others
--
-- Returns: the number sealed and the list of failures as text
-----------------------------------------------------------------------
function ITAM.drSealAll(names)
	local done, failures = 0, {}
	for _, name in ipairs(names) do
		local ok, err = pcall(ITAM.seal, name)
		if ok then done = done + 1 else table.insert(failures, name .. ": " .. tostring(err)) end
	end
	return done, failures
end

-----------------------------------------------------------------------
-- ITAM.drRemoveSeal(name)
--
-- Removes the seal (and the acknowledgements) of a page that does not
-- exist any more; with a workflow in use a page that exists keeps its
-- seal. Without a workflow (removed on purpose) the seals are left over
-- and this releases a page that exists too
--
-- Returns: true, or false and the reason
-----------------------------------------------------------------------
function ITAM.drRemoveSeal(name)
	if ITAM.io.read(name) ~= nil and ITAM.workflow() then return false, name .. " exists" end
	if ITAM.sealOf(name) == nil then return false, name .. " has no seal" end
	ITAM.io.changeRecord(name, function(record) record.seal, record.acks = nil, {} end)
	return true
end

-----------------------------------------------------------------------
-- ITAM.drRemoveSealAsking(name)
--
-- What the button Remove of *Seals left without a workflow* calls: for a
-- page that exists it asks first (ITAM.bar.confirm, a picker whose Enter
-- cancels), naming the page and what is lost; Cancel changes nothing. An
-- entry whose page is gone is removed without a question. ITAM.drRemoveSeal
-- itself never asks.
--
-- Returns: true, or false and the reason ("cancelled" when not confirmed)
-----------------------------------------------------------------------
function ITAM.drRemoveSealAsking(name)
	if ITAM.io.read(name) ~= nil then
		local question = "Remove the seal and the acknowledgements of " .. name .. "? The page is no longer "
			.. "protected: if other clients use a workflow, it stops being protected for them too."
		local asked, yes = pcall(ITAM.bar.confirm, question, "Remove seal", name, true)
		if not asked or not yes then return false, "cancelled" end
	end
	return ITAM.drRemoveSeal(name)
end

-----------------------------------------------------------------------
-- ITAM.drReissueAsking(name)
--
-- What the button Re-issue of *Changed since sealed* calls: asks once
-- (ITAM.bar.confirm, a picker whose Enter cancels), naming the page and
-- what is sealed, and marked as destructive, because any change is
-- accepted; Cancel changes nothing. ITAM.drReissue (workflow.lua)
-- itself never asks.
--
-- Returns: true, or false and the reason ("cancelled" when not confirmed)
-----------------------------------------------------------------------
function ITAM.drReissueAsking(name)
	local question = "Issue the seal of " .. name .. " again? It is taken over the page as it is now, whatever "
		.. "changed. Look at the change first: Revision: Page History."
	local asked, yes = pcall(ITAM.bar.confirm, question, "Re-issue", name, true)
	if not asked or yes ~= true then return false, "cancelled" end
	return ITAM.drReissue(name)
end

-----------------------------------------------------------------------
-- ITAM.drRewindAsking(id)
--
-- What the button Rewind of *Unfinished run* calls: asks once
-- (ITAM.bar.confirm, marked as destructive), naming the pages that get
-- their old text back. A run whose pages were changed since cannot be
-- rewound: it asks whether to forget the run, which leaves the pages as
-- they are. ITAM.rewind and ITAM.forgetRun never ask.
--
-- Returns: true and what was done, or false and the reason ("cancelled"
-- when not confirmed)
-----------------------------------------------------------------------
function ITAM.drRewindAsking(id)
	local journal = nil
	for _, entry in ipairs(ITAM.unfinishedJournals()) do
		if entry.run == id then journal = entry end
	end
	if not journal then return false, "the run is not there any more" end
	local blockers = ITAM.rewindBlockers(id)
	local question = "Forget the run? It cannot be rewound, because these pages changed since: "
		.. table.concat(blockers, ", ") .. ". They stay as they are."
	if #blockers == 0 then
		local names, seen = {}, {}
		for _, entry in ipairs(journal.entries) do
			if not seen[entry.name] and entry.name then
				seen[entry.name] = true
				table.insert(names, entry.name)
			end
		end
		question = "Rewind the run? These pages go back to what they were before it: "
			.. (#names > 0 and table.concat(names, ", ") or "none, only the counter for the next id")
			.. ". Do not do it while the run is still going in another browser"
			.. (journal.moved and ", or if a page was changed since (a run of an older ITAM cannot tell)." or ".")
	end
	local asked, yes = pcall(ITAM.bar.confirm, question, #blockers > 0 and "Forget" or "Rewind", id, true)
	if not asked or yes ~= true then return false, "cancelled" end
	if #blockers > 0 then
		ITAM.forgetRun(id)
		return true, "the run is forgotten"
	end
	local count, why = ITAM.rewind(id)
	if count == 0 then return false, why end
	return true, "rewound " .. count .. " write(s)"
end

-----------------------------------------------------------------------
-- ITAM.drMineData(opts)
--
-- What waits for a person (opts.me, default identity.own(); opts.pages
-- as for drReport):
--
-- votes: the pages in a state with an automatic transition whose
--   condition counts the votes of a role (quorum, majority, allVoted)
--   where the person is in that role and has no vote on this version and
--   text
-- acks: the pages in the state an `inform` action leads to (accepted)
--   where the person is in the role of that action (the page, else
--   `dr.<role>`) and has not acknowledged this version
--
-- Returns: { votes = list of { page, role, version }, acks = list of
--   { page, role, version } }
-----------------------------------------------------------------------
function ITAM.drMineData(opts)
	opts = opts or {}
	local out = { votes = {}, acks = {} }
	local workflow = ITAM.workflow()
	if not workflow then return out end
	local me = ITAM.io.nameOf(opts.me or identity.own())
	if not me then return out end
	local config = ITAM.config()
	for _, name in ipairs(drNames(opts)) do
		local text = ITAM.io.read(name)
		local fm = text and ITAM.io.frontmatter(text)
		local state = fm and fm.status
		if state ~= nil and workflow.states[state] ~= nil then
			local version = ITAM.io.version(fm)
			local roles = {}
			for _, t in ipairs(workflow.transitions) do
				if t.auto and t.from == state then
					for _, info in ipairs(votingInfos(t)) do addUnique(roles, info.role) end
				end
			end
			for _, role in ipairs(roles) do
				if ITAM.io.contains(ITAM.identities(fm[role]), me)
					and not ITAM.io.votedBy(ITAM.io.validVotes(fm, text), me) then
					table.insert(out.votes, { page = name, role = role, version = version })
				end
			end
			local informed = {}
			for _, t in ipairs(workflow.transitions) do
				if t.to == state and t.from ~= state then
					for _, action in ipairs(t.actions or {}) do
						local info = ITAM.infoOfAction(action)
						if info and info.kind == "inform" then addUnique(informed, info.role) end
					end
				end
			end
			for _, role in ipairs(informed) do
				local people = ITAM.identities(fm[role])
				if #people == 0 then people = ITAM.identities(config.dr[role]) end
				if ITAM.io.contains(people, me) then
					local acked = ITAM.io.record(name).acks[string.lower(me)]
					if not (acked and tonumber(acked.version) and tonumber(acked.version) >= version) then
						table.insert(out.acks, { page = name, role = role, version = version })
					end
				end
			end
		end
	end
	return out
end

-----------------------------------------------------------------------
-- ITAM.drAcknowledge(page, opts)
--
-- Records in the record of the page (workflow.lua) that the person (opts.me, default
-- identity.own()) has read the version of the page that is in force:
-- acks[<name>] = { version, date }. Only what drMineData
-- lists for the person can be acknowledged.
--
-- Returns: true, or false and the reason
-----------------------------------------------------------------------
function ITAM.drAcknowledge(page, opts)
	opts = opts or {}
	local me = ITAM.io.nameOf(opts.me or identity.own())
	if not me then return false, "no identity" end
	local mine = ITAM.drMineData({ me = opts.me, pages = { page } })
	if #mine.acks == 0 then return false, "there is nothing to acknowledge on " .. page end
	ITAM.io.changeRecord(page, function(record)
		record.acks[string.lower(me)] = { version = mine.acks[1].version, date = os.date("%Y-%m-%d") }
	end)
	return true
end

-----------------------------------------------------------------------
-- The diagram
-----------------------------------------------------------------------

-- A state name as a Mermaid id
local function idOf(name)
	local id = string.gsub(tostring(name), "[^%w_]", "_")
	return id
end

-- Text for a label or a note: nothing that ends a line or starts a comment
local function inert(text)
	local clean = string.gsub(tostring(text), "[:;#\n\r]", " ")
	return clean
end

-----------------------------------------------------------------------
-- ITAM.drLifecycleText(wf)
--
-- The Mermaid `stateDiagram-v2` of a workflow (default: the one in use):
-- the first state is entered from the start, every transition is an edge
-- "name [conditions]", an automatic one "(auto N) name [conditions]"
-- with N its place among the automatic transitions of that state, a
-- transition that ends the lifecycle goes to the end. A state that only
-- an action reaches (archiveCurrent(..., "superseded")) gets a note, and
-- a state nothing reaches is marked as a problem.
--
-- Returns: the text, or nil and the check when the workflow has errors
-----------------------------------------------------------------------
function ITAM.drLifecycleText(wf)
	wf = wf or ITAM.workflow()
	if not wf then return nil, { errors = { "No workflow is in use" }, info = {} } end
	local check = ITAM.checkWorkflow(wf)
	if #check.errors > 0 then return nil, check end
	local names = ITAM.io.orderStates(wf)
	local lines = { "stateDiagram-v2" }
	local mentioned = {}
	for _, name in ipairs(names) do
		if idOf(name) ~= name then table.insert(lines, '    state "' .. inert(name) .. '" as ' .. idOf(name)) end
	end
	table.insert(lines, "    [*] --> " .. idOf(names[1]))
	mentioned[names[1]] = true
	local count = {}
	for _, t in ipairs(wf.transitions) do
		local label = inert(t.label or t.name)
		if t.auto then
			count[t.from] = (count[t.from] or 0) + 1
			label = "(auto " .. count[t.from] .. ") " .. label
		end
		local conditions = {}
		for _, condition in ipairs(t.when or {}) do table.insert(conditions, inert(ITAM.conditionLabel(condition))) end
		if #conditions > 0 then label = label .. " [" .. table.concat(conditions, ", ") .. "]" end
		local target = "[*]"
		if t.to ~= nil then
			target = idOf(t.to)
			mentioned[t.to] = true
		end
		mentioned[t.from] = true
		table.insert(lines, "    " .. idOf(t.from) .. " --> " .. target .. " : " .. label)
	end
	for _, name in ipairs(names) do
		if not mentioned[name] then table.insert(lines, "    " .. idOf(name) .. " : " .. inert(name)) end
	end
	for _, t in ipairs(wf.transitions) do
		for _, action in ipairs(t.actions or {}) do
			local info = ITAM.infoOfAction(action)
			if info and info.reaches and wf.states[info.reaches] then
				table.insert(lines, "    note right of " .. idOf(info.reaches) .. " : reached by "
					.. inert(info.label) .. " in " .. inert(t.name))
			end
		end
	end
	if #check.unreachable > 0 then
		local ids = {}
		for _, name in ipairs(check.unreachable) do table.insert(ids, idOf(name)) end
		table.insert(lines, "    classDef problem fill:#fdd,stroke:#c00,color:#600")
		table.insert(lines, "    class " .. table.concat(ids, ",") .. " problem")
	end
	return table.concat(lines, "\n"), check
end

-----------------------------------------------------------------------
-- code(text)
--
-- A text as a code span, so that markdown and ${...} in it stay text
-----------------------------------------------------------------------
local function code(text)
	local plain = string.gsub(tostring(text), "`", "'")
	return "`" .. plain .. "`"
end

-----------------------------------------------------------------------
-- ITAM.views.drLifecycle(wf)
--
-- The diagram of the configured workflow as a fenced `mermaid` block,
-- followed by the problems the check found. It renders where a Mermaid
-- library is installed and reads as source where it is not.
-----------------------------------------------------------------------
function ITAM.views.drLifecycle(wf)
	wf = wf or ITAM.workflow()
	if not wf and #((ITAM.workflowCheck or {}).errors or {}) > 0 then
		local refused = { "**The workflow is refused**\n" }
		for _, line in ipairs(ITAM.workflowCheck.errors) do table.insert(refused, "- " .. code(line)) end
		return widget.markdownBlock(table.concat(refused, "\n"))
	end
	wf = wf or ITAM.config().dr.workflow
	if not wf then
		return widget.markdownBlock("*No workflow is configured (`dr.workflow` under the `itam` key).*")
	end
	local text, check = ITAM.drLifecycleText(wf)
	-- with a Mermaid library installed (a global `mermaid` with `diagram`) the diagram is drawn: it renders
	-- blocks written in a page, not one inside the markdown of a widget. The check is on the detection page.
	if text and type(mermaid) == "table" and type(mermaid.diagram) == "function" then
		local drawn, widgetOrErr = pcall(mermaid.diagram, text)
		if drawn and widgetOrErr then return widgetOrErr end
	end
	local out = {}
	if not text then
		table.insert(out, "**The workflow is refused**\n")
		for _, line in ipairs(check.errors) do table.insert(out, "- " .. code(line)) end
		return widget.markdownBlock(table.concat(out, "\n"))
	end
	table.insert(out, "```mermaid\n" .. text .. "\n```")
	if #check.info > 0 then
		table.insert(out, "\n**Check**\n")
		for _, line in ipairs(check.info) do table.insert(out, "- " .. code(line)) end
	end
	return widget.markdownBlock(table.concat(out, "\n"))
end

-----------------------------------------------------------------------
-- The views with buttons
-----------------------------------------------------------------------

local node = ITAM.node

-- Tells the person what happened and reloads the page so that the view shows the new state
local function done(message)
	pcall(editor.flashNotification, message, "info")
	pcall(editor.reloadPage)
end

-- done(message) when `ok`, else the reason as an error notification
local function doneOr(ok, message, why)
	if ok then done(message) else pcall(editor.flashNotification, tostring(why), "error") end
end

-- A page name that opens the page; the name goes in as text
local function pageLink(name)
	return node("a", {
		style = "cursor:pointer;text-decoration:underline;",
		onclick = function() pcall(editor.navigate, name) end,
	}, name)
end

-- A row: the page (when given), the text and a button (when given: { label, run })
local function row(page, text, button)
	local line = node("div", { style = "display:flex;gap:0.6em;align-items:center;margin-left:1em;" })
	if page then line.appendChild(pageLink(page)) end
	if text and text ~= "" then line.appendChild(node("span", {}, text)) end
	if button then line.appendChild(node("button", { onclick = button.run }, button.label)) end
	return line
end

-- A titled list of rows; "none" when it has none
local function block(title, rows, button)
	local box = node("div", { style = "margin-bottom:1em;" })
	local head = node("div", { style = "display:flex;gap:0.6em;align-items:center;" })
	head.appendChild(node("strong", {}, title))
	if button and #rows > 0 then head.appendChild(node("button", { onclick = button.run }, button.label)) end
	box.appendChild(head)
	if #rows == 0 then
		box.appendChild(row(nil, "none"))
	else
		for _, line in ipairs(rows) do box.appendChild(line) end
	end
	return box
end

-----------------------------------------------------------------------
-- ITAM.views.drChanged()
--
-- The detection page: every section is always shown, an empty one says
-- *none*. Re-issue (one changed page, after a question,
-- ITAM.drReissueAsking), Seal all (after one confirmation naming the
-- pages), Remove
-- (the seal of a page that is gone) and Rewind (an unfinished run) are
-- the buttons, and without a workflow in use Remove in *Seals left
-- without a workflow* (ITAM.drRemoveSealAsking: it asks first for a page
-- that exists, through ITAM.bar.confirm, and not for one that is gone);
-- undoing an accidental change is SilverBullet's
-- Revision: Page History.
-----------------------------------------------------------------------
function ITAM.views.drChanged()
	local report = ITAM.drReport()
	local root = node("div", { class = "itam-changed" })
	if not ITAM.workflow() then
		root.appendChild(row(nil, "No workflow is in use (dr.workflow under the itam key)."))
		local left = {}
		for _, name in ipairs(report.leftover or {}) do
			table.insert(left, row(name, nil, { label = "Remove", run = function()
				local ok, why = ITAM.drRemoveSealAsking(name)
				if why == "cancelled" then return end
				doneOr(ok, "ITAM: seal of " .. name .. " removed", why)
			end }))
		end
		root.appendChild(block("Seals left without a workflow (a client without one does not change these pages)", left))
	end

	local changed = {}
	for _, entry in ipairs(report.changed) do
		table.insert(changed, row(entry.page, entry.state .. ": the text is not the sealed text",
			{ label = "Re-issue", run = function()
				local ok, why = ITAM.drReissueAsking(entry.page)
				if why == "cancelled" then return end
				doneOr(ok, "ITAM: seal of " .. entry.page .. " issued again", why)
			end }))
	end
	root.appendChild(block("Changed since sealed", changed))

	local unsealed, names = {}, {}
	for _, entry in ipairs(report.unsealed) do
		table.insert(unsealed, row(entry.page, entry.state .. ": not sealed"))
		table.insert(names, entry.page)
	end
	root.appendChild(block("In a sealed state and not sealed", unsealed, { label = "Seal all", run = function()
		local ok, confirmed = pcall(editor.confirm, "Seal these pages as they are now?\n\n" .. table.concat(names, "\n"))
		if not ok or not confirmed then return end
		local count, failures = ITAM.drSealAll(names)
		done("ITAM: sealed " .. count .. " page(s)" .. (#failures > 0 and ("; " .. table.concat(failures, "; ")) or ""))
	end }))

	local votes = {}
	for _, entry in ipairs(report.votes) do
		table.insert(votes, row(entry.page, entry.by .. " voted " .. entry.vote .. " on version "
			.. tostring(entry.version) .. ": the page is not what was voted on"))
	end
	root.appendChild(block("Votes that no longer count", votes))

	local status = {}
	for _, entry in ipairs(report.status) do
		table.insert(status, row(entry.page, "status " .. entry.status .. " is not a state of the workflow"))
	end
	root.appendChild(block("Status that is not a state", status))

	local orphans = {}
	for _, name in ipairs(report.orphans) do
		table.insert(orphans, row(nil, name, { label = "Remove", run = function()
			local ok, why = ITAM.drRemoveSeal(name)
			doneOr(ok, "ITAM: seal of " .. name .. " removed", why)
		end }))
	end
	root.appendChild(block("Seals of pages that no longer exist", orphans))

	local reissued = {}
	for _, entry in ipairs(report.reissued) do
		local text = tostring(entry.at) .. ", " .. tostring(entry.by) .. ", " .. tostring(entry.kind)
		local names = {}
		for _, pair in ipairs(entry.renames or {}) do
			table.insert(names, tostring(pair.from) .. " → " .. tostring(pair.to))
		end
		if #names > 0 then text = text .. ": " .. table.concat(names, ", ") end
		table.insert(reissued, row(entry.page, text))
	end
	root.appendChild(block("Seals issued again", reissued))

	local unreadable = {}
	for _, name in ipairs(report.unreadable) do
		table.insert(unreadable, row(name, "repair its yaml block; until then ITAM does not change what it is about"))
	end
	root.appendChild(block("Seal pages that cannot be read", unreadable))

	local journal = {}
	for _, entry in ipairs(report.journals) do
		local text = "a run did not finish (" .. entry.entries .. " write(s) recorded)"
		if entry.at then text = text .. ", started " .. tostring(entry.at) end
		if entry.by then text = text .. " by " .. tostring(entry.by) end
		if entry.moved then text = text .. ", with an older ITAM (it may have finished)" end
		table.insert(journal, row(nil, text, { label = "Rewind", run = function()
			local ok, what = ITAM.drRewindAsking(entry.run)
			if what == "cancelled" then return end
			doneOr(ok, "ITAM: " .. tostring(what), what)
		end }))
	end
	root.appendChild(block("Unfinished run", journal))

	local config = {}
	for _, line in ipairs(report.errors) do table.insert(config, row(nil, "refused: " .. line)) end
	for _, line in ipairs(report.info) do table.insert(config, row(nil, line)) end
	root.appendChild(block("Configuration check", config))

	return widget.new { html = root, display = "block" }
end

-----------------------------------------------------------------------
-- ITAM.views.drMine()
--
-- What waits for identity.own(): the votes to cast, and the versions to
-- acknowledge (the button records it with the seal).
-----------------------------------------------------------------------
function ITAM.views.drMine()
	local mine = ITAM.drMineData()
	local root = node("div", { class = "itam-mine" })
	if not ITAM.workflow() then
		root.appendChild(row(nil, "No workflow is in use (dr.workflow under the itam key)."))
	end
	local votes = {}
	for _, entry in ipairs(mine.votes) do
		table.insert(votes, row(entry.page, "version " .. entry.version .. ": your vote as " .. entry.role))
	end
	root.appendChild(block("Votes to cast", votes))
	local acks = {}
	for _, entry in ipairs(mine.acks) do
		table.insert(acks, row(entry.page, "version " .. entry.version .. ": to acknowledge as " .. entry.role,
			{ label = "Acknowledge", run = function()
				local ok, why = ITAM.drAcknowledge(entry.page)
				doneOr(ok, "ITAM: acknowledged " .. entry.page, why)
			end }))
	end
	root.appendChild(block("To acknowledge", acks))
	return widget.new { html = root, display = "block" }
end
