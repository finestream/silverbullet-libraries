
-----------------------------------------------------------------------
-- Decision lifecycle (workflow)
--
-- ITAM runs the lifecycle of a decision record when `itam.dr.workflow`
-- is set; without it nothing here is active: no seals, no transitions,
-- `dr.statuses` as before.
--
-- A workflow is { states = {…}, transitions = {…} }, or a function
-- that returns one: `dr.workflow` in the configuration, which runs
-- before the library, cannot name ITAM.cond or ITAM.actions, so
-- ITAM.useWorkflow calls the function once, when the library loads. An
-- error or a result that is no table refuses the workflow, with the
-- message; the table goes through ITAM.checkWorkflow like any other.
--
--   states       keyed by the value of `status`; properties: `dot`,
--                `active`, `provisional` (as dr.statuses), `sealed`
--                (the page is sealed when it enters the state) and
--                `inForce` (the page of the state is the binding one;
--                see ITAM.cond.noPageInForce). The states replace
--                dr.statuses.
--   transitions  a list, its order matters; each { name, label, from, to,
--                auto, when, actions }. `name` is the id (ITAM.run,
--                ITAM.available); `label` (optional, a non-empty string,
--                default `name`) is the text people see: bar button,
--                command `ITAM: <label>`, pickers, notifications, the
--                diagram. Two names may not share a label.
--                `to = from` is allowed for a
--                manual transition (a vote); `to = nil` leaves the
--                lifecycle. `when` is a list of conditions
--                `function(ctx) -> ok, reason, info`, all must hold (AND;
--                ITAM.cond.all, any and none combine them and nest);
--                `actions` a list of `function(ctx)`, called in order.
--                An automatic transition (`auto = true`) has no button.
--                The reason says what to do. `info` is optional:
--                `{ person = true }` the condition is about the person
--                (who they are, what they did), not the decision;
--                `{ offer = { name = "Open the draft", page = <page> } }`
--                something to do instead. The bar evaluates all
--                conditions of a manual transition: with a failing one
--                that says `person` the button is hidden, otherwise a
--                failing transition is shown blocked: with an `offer` as
--                the offer's button, else muted, and a click opens a
--                picker with the reason (and Cancel). Example:
--                  function(ctx) return false, "Do X first.", { offer = { name = "Open X", page = "X" } } end
--                `confirm` (optional, manual transitions only) asks
--                before the bar or the command runs the transition,
--                after the conditions hold, in a picker whose first
--                option is Cancel (Enter cancels): `true` asks
--                `<name> "<page>"?`, a string is the question, a function
--                `function(ctx) -> string|nil` returns it (nil: no
--                question; it writes nothing); missing or false asks
--                nothing. ITAM.run never asks. Example:
--                  confirm = "Retire this decision? It leaves force and moves to the archive."
--                `destructive = true` (optional, manual transitions only)
--                marks a transition with a large effect: it always asks
--                (the `confirm` text, else the generic question, also
--                when a `confirm` function returns nil), and its option
--                in the picker carries the prefix "⚠ " (SilverBullet's
--                red OK, nothing more). The check refuses a non-boolean,
--                an automatic transition and `confirm = false`.
--                A blocked transition with an `offer` is drawn as the
--                offer's button (the offer's name, the reason as tooltip;
--                a click opens its page); of several offering the same
--                page only the first. Typing on a sealed page runs the
--                first manual transition from its state to a state that
--                is not sealed, as the button does (ITAM.bar.invoke).
--
-- The engine (ITAM.run): a manual transition is checked and run, then
-- the automatic transitions from the state it reached are evaluated in
-- list order and the first whose conditions hold fires, and so on. An
-- automatic transition may not enter a state twice in a run. Every
-- write goes through the `ctx.*` helpers, which record what was there
-- in a journal (a page of the run below the seals page) first; a failing action
-- replays the journal backwards. A page that changed since the run
-- read it makes the run start once more on the new text.
-----------------------------------------------------------------------
ITAM.actions = {}
ITAM.cond = {}
ITAM.workflows = {}

-- The state of the engine: set while a run changes pages, so that the
-- editor can tell an ITAM change from a person's.
ITAM.running = false

local baseNames = ITAM.drStatuses
local baseByName = {}
for _, name in ipairs(baseNames) do baseByName[name] = ITAM.drStatusOf(name) end

local active = nil -- the workflow in use, nil for none or a refused one

-----------------------------------------------------------------------
-- Text helpers
-----------------------------------------------------------------------

-----------------------------------------------------------------------
-- shortOf(name), folderOf(name)
--
-- "A/B/C" -> "C"; "A/B/C" -> "A/B/"
-----------------------------------------------------------------------
local function shortOf(name)
	return string.match(name, "[^/]+$") or name
end

local function folderOf(name)
	return string.match(name, "^(.*/)") or ""
end

-----------------------------------------------------------------------
-- normalise(text)
--
-- The text with CRLF line endings turned into LF; what is hashed
-----------------------------------------------------------------------
local function normalise(text)
	local lf = string.gsub(text, "\r\n", "\n")
	return lf
end

-----------------------------------------------------------------------
-- sha(text)
--
-- The SHA-256 of the normalised text
-----------------------------------------------------------------------
local function sha(text)
	return crypto.sha256(normalise(text))
end

-----------------------------------------------------------------------
-- splitLines(text), joinLines(lines)
--
-- A text as a list of lines and back (a final newline is a final empty
-- line, so that the round trip is exact)
-----------------------------------------------------------------------
local function splitLines(text)
	local lines = {}
	for line in string.gmatch(text .. "\n", "(.-)\n") do table.insert(lines, line) end
	return lines
end

local function joinLines(lines)
	return table.concat(lines, "\n")
end

-----------------------------------------------------------------------
-- frontmatterEnd(lines)
--
-- The index of the line that closes the frontmatter, nil when the page
-- has none
-----------------------------------------------------------------------
local function frontmatterEnd(lines)
	if lines[1] ~= "---" then return nil end
	for i = 2, #lines do
		if lines[i] == "---" then return i end
	end
	return nil
end

-----------------------------------------------------------------------
-- parseFrontmatter(text)
--
-- The frontmatter of a page text as a table ({} when there is none)
-----------------------------------------------------------------------
local function parseFrontmatter(text)
	local lines = splitLines(normalise(text or ""))
	local close = frontmatterEnd(lines)
	if not close or close == 2 then return {} end
	local ok, parsed = pcall(yaml.parse, table.concat(lines, "\n", 2, close - 1))
	if ok and type(parsed) == "table" then return parsed end
	return {}
end

-----------------------------------------------------------------------
-- sortedKeys(t)
--
-- The keys of a table, sorted, so that a change is deterministic
-----------------------------------------------------------------------
local function sortedKeys(t)
	local keys = {}
	for key, _ in pairs(t) do table.insert(keys, key) end
	table.sort(keys)
	return keys
end

-----------------------------------------------------------------------
-- renderKey(key, value)
--
-- A frontmatter key as lines of YAML
-----------------------------------------------------------------------
local function renderKey(key, value)
	local rendered = yaml.stringify({ [key] = value })
	local lines = splitLines(rendered)
	if lines[#lines] == "" then table.remove(lines) end
	return lines
end

-----------------------------------------------------------------------
-- ITAM.setFrontmatter(text, changes)
--
-- The page text with the keys of `changes` set in the frontmatter (a
-- nil value removes the key; `changes` is a table, so remove a key
-- with ITAM.setFrontmatter(text, {}, { "key" })). Line by line: only
-- the lines of a changed key are replaced, every other line and
-- comment stays; a trailing comment of a one-line key stays when it
-- is replaced by a one-line value. Line endings are kept.
--
-- Returns: the new text
-----------------------------------------------------------------------
function ITAM.setFrontmatter(text, changes, removed)
	local crlf = string.find(text, "\r\n", 1, true) ~= nil
	local lines = splitLines(normalise(text))
	local close = frontmatterEnd(lines)
	if not close then
		table.insert(lines, 1, "---")
		table.insert(lines, 2, "---")
		close = 2
	end
	local keys = sortedKeys(changes)
	for _, key in ipairs(removed or {}) do table.insert(keys, key) end
	for _, key in ipairs(keys) do
		local value = changes[key]
		local first = nil
		for i = 2, close - 1 do
			if first == nil and string.sub(lines[i], 1, #key + 1) == key .. ":" then first = i end
		end
		local last = first
		if first then
			while last + 1 < close do
				local next = lines[last + 1]
				if string.match(next, "^%s") or string.match(next, "^%-%s") or next == "-" then
					last = last + 1
				else
					break
				end
			end
		end
		local rendered = {}
		if value ~= nil then rendered = renderKey(key, value) end
		if first and #rendered == 1 and first == last then
			local from = string.find(lines[first], "%s+#", #key + 2)
			if from then rendered[1] = rendered[1] .. string.sub(lines[first], from) end
		end
		if first then
			for _ = first, last do table.remove(lines, first) end
			close = close - (last - first + 1)
			for i, line in ipairs(rendered) do table.insert(lines, first + i - 1, line) end
			close = close + #rendered
		else
			for i, line in ipairs(rendered) do table.insert(lines, close + i - 1, line) end
			close = close + #rendered
		end
	end
	local out = joinLines(lines)
	if crlf then out = string.gsub(out, "\n", "\r\n") end
	return out
end

-----------------------------------------------------------------------
-- splitText(text)
--
-- A text (line endings normalised) as its frontmatter, with both fences
-- and the line break after the closing one, and the body
-----------------------------------------------------------------------
local function splitText(text)
	local lf = normalise(text)
	if string.sub(lf, 1, 4) ~= "---\n" then return "", lf end
	local _, close = string.find(lf, "\n%-%-%-\n", 3)
	if close then return string.sub(lf, 1, close), string.sub(lf, close + 1) end
	return lf, ""
end

-----------------------------------------------------------------------
-- ITAM.carryText(draft, base, changed)
--
-- Applies the change from `base` to `changed` to the text of a new
-- draft: the body of the draft becomes the changed body (the actions
-- only touch the frontmatter), and every frontmatter key that differs is
-- set or removed, except status, version and approvals, which the
-- lifecycle owns. Comments inside a changed frontmatter do not carry
-- over. Shared by the bar (typing on a sealed page) and ITAM.newVersion.
--
-- Returns: the text of the draft with the change
-----------------------------------------------------------------------
function ITAM.carryText(draft, base, changed)
	local draftFm = splitText(draft)
	local _, changedBody = splitText(changed)
	local text = draftFm .. changedBody
	local baseFm, changedFm = parseFrontmatter(base), parseFrontmatter(changed)
	local set, removed = {}, {}
	local function same(a, b) return yaml.stringify({ v = a }) == yaml.stringify({ v = b }) end
	for key, value in pairs(changedFm) do
		if key ~= "status" and key ~= "version" and key ~= "approvals" and not same(value, baseFm[key]) then
			set[key] = value
		end
	end
	for key, _ in pairs(baseFm) do
		if key ~= "status" and key ~= "version" and key ~= "approvals" and changedFm[key] == nil then
			table.insert(removed, key)
		end
	end
	if next(set) ~= nil or #removed > 0 then text = ITAM.setFrontmatter(text, set, removed) end
	return text
end

-----------------------------------------------------------------------
-- contentHash(text)
--
-- The hash a vote is cast on: the normalised page text without its
-- `approvals`, so that writing a vote does not consume it
-----------------------------------------------------------------------
local function contentHash(text)
	return sha(ITAM.setFrontmatter(text, {}, { "approvals" }))
end

-----------------------------------------------------------------------
-- Pages: reading and writing
--
-- A page that is open in the editor is read from and written to the
-- editor (the text on disk may be behind), with a targeted edit; every
-- other page goes through the space.
-----------------------------------------------------------------------

-----------------------------------------------------------------------
-- openPage()
--
-- The name of the page open in the editor, nil when there is none
-----------------------------------------------------------------------
local function openPage()
	local ok, name = pcall(editor.getCurrentPage)
	if ok and type(name) == "string" then return name end
	return nil
end

-----------------------------------------------------------------------
-- readText(name)
--
-- The text of a page, nil when it does not exist
-----------------------------------------------------------------------
-- A delete made in the browser reaches the server with a delay, and until
-- then the page can still be read. removePage waits for the delete to be
-- synchronized; this memory is the net for a client where that cannot be
-- done (no sync) or did not help.
local GONE_SECONDS = 20
local gone = {}

-- the text the space has, also of the open page
local function spaceText(name)
	-- a page this library has just deleted is gone, even when the space still returns it for a moment
	-- not space.pageExists: it lags behind a delete followed by a write
	local ok, text = pcall(space.readPage, name)
	if not (ok and type(text) == "string") then return nil end
	local g = gone[name]
	if g then
		-- only the text the page had when it was deleted is a leftover: a page written since (by anyone) is real
		if text == g.text and os.time() - g.time <= GONE_SECONDS then return nil end
		gone[name] = nil
	end
	return text
end

local function readText(name)
	if name == nil then return nil end
	if openPage() == name then return editor.getText() end
	return spaceText(name)
end

-----------------------------------------------------------------------
-- writeText(name, text)
--
-- Writes a page: a targeted edit of the open page (the text between
-- the common beginning and the common end of the old and the new text),
-- space.writePage for the others
-----------------------------------------------------------------------
local function writeText(name, text)
	gone[name] = nil
	if openPage() == name then
		local old = editor.getText()
		local p = 0
		local limit = math.min(#old, #text)
		while p < limit and string.sub(old, p + 1, p + 1) == string.sub(text, p + 1, p + 1) do p = p + 1 end
		local s = 0
		limit = limit - p
		while s < limit and string.sub(old, #old - s, #old - s) == string.sub(text, #text - s, #text - s) do s = s + 1 end
		if p + s < #old or p + s < #text then
			editor.replaceRange(p, #old - s, string.sub(text, p + 1, #text - s))
		end
		return
	end
	space.writePage(name, text)
end

-----------------------------------------------------------------------
-- removePage(name)
--
-- Deletes a page that exists. A delete that fails is an error naming the
-- page. The delete is then synchronized (sync.performFileSync waits until
-- the server has it): without that the space goes on returning the page
-- for up to a minute. The name is also remembered as gone for a few
-- seconds (readText), for a client without sync.
-----------------------------------------------------------------------
local function removePage(name)
	local text = readText(name)
	if text == nil then return end
	local ok, err = pcall(space.deletePage, name)
	if not ok then error("cannot delete " .. name .. ": " .. tostring(err)) end
	if sync and sync.performFileSync then pcall(sync.performFileSync, name .. ".md") end
	gone[name] = { time = os.time(), text = text }
end

-----------------------------------------------------------------------
-- Seals
--
-- What ITAM remembers is spread over pages, so that two browsers that
-- work on different decisions do not write the same page (a page write
-- replaces the whole page, and SilverBullet has no lock):
--
-- <dr.seals>/<hash>    one per decision, its record: `page` (the name),
--                      `seal` (sha256, version, sealed, by), `acks`
--                      (acknowledgements) and `reissued` (addReissued)
-- <dr.seals>/Run <id>  the journal of one run, gone when the run ends
-- <dr.seals>           the counter `nextId`
--
-- Each holds one `yaml` block, and not `data`, so nothing is indexed and
-- nothing runs. Up to 0.11.5 everything was in the one page `dr.seals`;
-- see migrateSeals.
-----------------------------------------------------------------------

-----------------------------------------------------------------------
-- without(tbl, key)
--
-- A copy of a table without one key. Assigning nil to a key of a table
-- that was parsed would leave `key: null` in the page.
-----------------------------------------------------------------------
local function without(tbl, key)
	local out = {}
	for k, v in pairs(tbl or {}) do
		if k ~= key then out[k] = v end
	end
	return out
end

-----------------------------------------------------------------------
-- entriesOf(value), tablesOf(value)
--
-- A parsed list as a fresh Lua list, and the entries of a parsed map
-- that are tables. An empty list is written as a YAML map and read back
-- as an object, which has no length and no ipairs, and a key set to nil
-- once may have stayed as null.
-----------------------------------------------------------------------
local function entriesOf(value)
	local list = {}
	if type(value) == "table" then
		for _, entry in ipairs(value) do table.insert(list, entry) end
	end
	return list
end

local function tablesOf(value)
	local out = {}
	if type(value) == "table" then
		for key, entry in pairs(value) do
			if type(entry) == "table" then out[key] = entry end
		end
	end
	return out
end

-----------------------------------------------------------------------
-- sidesOf(text)
--
-- The versions a text with conflict markers holds, else the text alone.
-- The sync of SilverBullet merges a page that two browsers changed, and
-- where both changed the same lines it writes both, between "<<<<<<<",
-- "|||||||" (what it was before; left out here), "=======" and ">>>>>>>".
-- In a page of ITAM no other line starts like that.
-----------------------------------------------------------------------
local function sidesOf(text)
	if not string.find("\n" .. text, "\n<<<<<<< ", 1, true) then return { text } end
	local first, second, part = {}, {}, "both"
	for _, line in ipairs(splitLines(text)) do
		local mark = string.sub(line, 1, 7)
		if mark == "<<<<<<<" then part = "first"
		elseif mark == "|||||||" and part ~= "both" then part = "before"
		elseif mark == "=======" and part ~= "both" then part = "second"
		elseif mark == ">>>>>>>" then part = "both"
		else
			if part == "both" or part == "first" then table.insert(first, line) end
			if part == "both" or part == "second" then table.insert(second, line) end
		end
	end
	return { table.concat(first, "\n"), table.concat(second, "\n") }
end

-----------------------------------------------------------------------
-- readBlocks(name)
--
-- The content of the `yaml` block of a page: a list of one table ({}
-- without a page or a block), of two for a page with conflict markers
-- (sidesOf), or nil when it cannot be read
-----------------------------------------------------------------------
local function readBlocks(name)
	local text = spaceText(name)
	if not text then return { {} } end
	local blocks = {}
	for _, side in ipairs(sidesOf(normalise(text))) do
		local parsed = {}
		if string.find(side, "```yaml", 1, true) then
			local block = string.match(side, "```yaml\n(.-)\n```")
			if not block then return nil end
			local ok, result = pcall(yaml.parse, block)
			if not ok then return nil end
			if result ~= nil then parsed = result end
			if type(parsed) ~= "table" then return nil end
		end
		table.insert(blocks, parsed)
	end
	return blocks
end

-----------------------------------------------------------------------
-- writeBlock(name, note, data)
--
-- Writes a page with one `yaml` block. `pageDecoration.hide` keeps it
-- out of the page picker and the completion of links.
-----------------------------------------------------------------------
local function writeBlock(name, note, data)
	gone[name] = nil
	space.writePage(name, "---\npageDecoration:\n  hide: true\n---\n# ITAM seals\n\nWritten by ITAM; do not edit. "
		.. note .. "\n\n```yaml\n" .. yaml.stringify(data) .. "```\n")
end

-----------------------------------------------------------------------
-- dropBlock(name, note, data)
--
-- Deletes a page that holds nothing any more. Where that fails the page
-- is written with `data`, which has nothing in it either: a run that is
-- done must not fail, nor be offered for a rewind, because of it.
-----------------------------------------------------------------------
local function dropBlock(name, note, data)
	if not pcall(removePage, name) then writeBlock(name, note, data) end
end

-----------------------------------------------------------------------
-- sealsFolder(), recordPage(name), runPage(id)
--
-- The folder below the seals page, the page of the record of a decision
-- and the page of the journal of a run. The record page is named by a
-- hash: SilverBullet finds a page by the end of its path, so a page
-- .../Decision/Approved/X would compete with the decision itself.
-----------------------------------------------------------------------
local function sealsFolder()
	return ITAM.config().dr.seals .. "/"
end

local function recordPage(name)
	return sealsFolder() .. string.sub(crypto.sha256(name), 1, 32)
end

local function runPage(id)
	return sealsFolder() .. "Run " .. id
end

-----------------------------------------------------------------------
-- readRoot()
--
-- The page `dr.seals`: { nextId, pages, acks, reissued, journal }. All
-- but `nextId` are there only until migrateSeals has moved them; `old`
-- says that there is something to move, `broken` that the page cannot be
-- read. Of a counter that two browsers raised at once (conflict markers)
-- the higher one counts.
-----------------------------------------------------------------------
local function readRoot()
	local blocks = readBlocks(ITAM.config().dr.seals)
	local root = { broken = blocks == nil, pages = {}, acks = {}, reissued = {}, old = false }
	for _, data in ipairs(blocks or {}) do
		local nextId = tonumber(data.nextId)
		if nextId and nextId > (root.nextId or 0) then root.nextId = nextId end
		root.pages, root.acks, root.reissued = tablesOf(data.pages), tablesOf(data.acks), entriesOf(data.reissued)
		local entries = type(data.journal) == "table" and entriesOf(data.journal.entries) or {}
		if #entries > 0 then
			-- the id of a run was the time it started
			local at = tonumber(data.journal.run)
			root.journal = { run = tostring(data.journal.run), moved = true, entries = entries,
				at = at and os.date("%Y-%m-%dT%H:%M:%S", at) or nil }
		end
		if next(root.pages) ~= nil or next(root.acks) ~= nil or #root.reissued > 0 or root.journal then root.old = true end
	end
	-- two versions of the counter: the higher one; two versions of old seals are for a person
	if blocks and #blocks > 1 and root.old then root.broken = true end
	return root
end

local function writeRoot(nextId)
	writeBlock(ITAM.config().dr.seals, "Each decision has a page of its own below this one.", { nextId = nextId })
end

-----------------------------------------------------------------------
-- byTime(list)
--
-- A list of `reissued` records, oldest first; those of the same second
-- stay in their order
-----------------------------------------------------------------------
local function byTime(list)
	local keyed = {}
	for i, entry in ipairs(list) do table.insert(keyed, { at = tostring(entry.at), i = i, entry = entry }) end
	table.sort(keyed, function(a, b)
		if a.at ~= b.at then return a.at < b.at end
		return a.i < b.i
	end)
	local out = {}
	for _, item in ipairs(keyed) do table.insert(out, item.entry) end
	return out
end

-----------------------------------------------------------------------
-- mergeInto(record, seal, acks, reissued)
--
-- Adds another version of a record: the newer seal counts, the
-- acknowledgement of the higher version, every `reissued` record once
-----------------------------------------------------------------------
local function mergeInto(record, seal, acks, reissued)
	if type(seal) == "table"
		and (not record.seal or tostring(seal.sealed or "") > tostring(record.seal.sealed or "")) then
		record.seal = seal
	end
	for who, ack in pairs(tablesOf(acks)) do
		local known = record.acks[who]
		if not known or (tonumber(ack.version) or 0) > (tonumber(known.version) or 0) then record.acks[who] = ack end
	end
	local list = {}
	for _, entry in ipairs(entriesOf(reissued)) do
		local known = false
		for _, other in ipairs(record.reissued) do
			local same = true
			for _, key in ipairs({ "page", "at", "kind", "was", "now" }) do
				if tostring(other[key]) ~= tostring(entry[key]) then same = false end
			end
			if same then known = true end
		end
		if not known then table.insert(list, entry) end
	end
	for _, entry in ipairs(record.reissued) do table.insert(list, entry) end
	record.reissued = byTime(list)
end

-----------------------------------------------------------------------
-- readRecord(name, root)
--
-- The record of a decision: { page, seal, acks, reissued }, `seal` nil
-- when it is not sealed. Two versions left by a sync conflict are merged
-- (mergeInto), and so is what the page `dr.seals` still holds about the
-- decision from before migrateSeals. `broken` names the page that cannot
-- be read, its own or `dr.seals` (which may hold a seal of it): such a
-- record must not be written (writeRecord refuses).
-- `root` is readRoot() for a caller that reads many.
-----------------------------------------------------------------------
local function readRecord(name, root)
	root = root or readRoot()
	local record = { page = name, acks = {}, reissued = {} }
	local blocks = readBlocks(recordPage(name))
	if root.broken then record.broken = ITAM.config().dr.seals end
	if not blocks then record.broken = recordPage(name) end
	for _, data in ipairs(blocks or {}) do
		if data.page == name then mergeInto(record, data.seal, data.acks, data.reissued) end
	end
	if root.old then
		local reissued = {}
		for _, entry in ipairs(root.reissued) do
			if entry.page == name then table.insert(reissued, entry) end
		end
		mergeInto(record, root.pages[name], root.acks[name], reissued)
	end
	return record
end

-----------------------------------------------------------------------
-- writeRecord(record)
--
-- Writes the page of a record, or deletes it when nothing is left in it.
-- One that could not be read is an error: writing would lose its seal.
-----------------------------------------------------------------------
local function writeRecord(record)
	if record.broken then
		error("the page " .. record.broken .. " (the seal of " .. record.page .. ") cannot be read; repair its yaml block first")
	end
	local data = { page = record.page, seal = record.seal }
	if next(record.acks) ~= nil then data.acks = record.acks end
	if #record.reissued > 0 then data.reissued = record.reissued end
	local name = recordPage(record.page)
	if data.seal == nil and data.acks == nil and data.reissued == nil then
		dropBlock(name, "The seal of one decision.", data)
	else
		writeBlock(name, "The seal of one decision.", data)
	end
end

-----------------------------------------------------------------------
-- readRun(id)
--
-- The journal of a run, { run, at, by, moved, entries }, nil when there
-- is none. A page whose name does not fit its content (the copy a sync
-- conflict may make) is none. `moved`: it comes from the old page.
-----------------------------------------------------------------------
local function readRun(id)
	local data = (readBlocks(runPage(id)) or { {} })[1]
	local entries = entriesOf(data.entries)
	if #entries == 0 or tostring(data.run) ~= tostring(id) then return nil end
	return { run = tostring(id), at = data.at, by = data.by, moved = data.moved, entries = entries }
end

-----------------------------------------------------------------------
-- withMoved(journal)
--
-- The journal of the old page behind the part of it that was moved
-- before: a client with an older ITAM may be in the middle of its run
-- when another moves the page, and goes on with an empty journal
-----------------------------------------------------------------------
local function withMoved(journal)
	local moved = readRun(journal.run)
	if not moved then return journal end
	local seen = {}
	for _, entry in ipairs(moved.entries) do seen[yaml.stringify(entry)] = true end
	for _, entry in ipairs(journal.entries) do
		if not seen[yaml.stringify(entry)] then table.insert(moved.entries, entry) end
	end
	return moved
end

-----------------------------------------------------------------------
-- migrateSeals()
--
-- Moves what the page `dr.seals` held up to 0.11.5 to the pages of the
-- decisions and of the run. Called before every write, so a space
-- migrates with its first change; until then readRecord counts the old
-- content in, and a client that only reads writes nothing.
--
-- It may stop anywhere and be started again: the old content goes last,
-- and what is on a decision's page already is merged, not replaced. For
-- two browsers that do it at once the old page is synchronized first and
-- looked at again before every write; what is left is a browser that was
-- offline meanwhile: its old page may bring back a seal that was removed
-- since, which the detection page then shows. A client with an older ITAM
-- that writes the old page again only makes this run again.
--
-- Returns: the number of decisions moved. A page that cannot be read is
-- an error: writing it would lose the seals in it.
-----------------------------------------------------------------------
local function migrateSeals()
	local page = ITAM.config().dr.seals
	local root = readRoot()
	local count = 0
	if root.old and sync and sync.performFileSync then pcall(sync.performFileSync, page .. ".md") end
	for _ = 1, 3 do
		local before = spaceText(page)
		root = readRoot()
		if root.broken then error("the page " .. page .. " cannot be read; repair its yaml block first") end
		if not root.old then return count end
		-- false when another client wrote the old page meanwhile: then once more
		local function same() return spaceText(page) == before end
		local names = {}
		for name in pairs(root.pages) do names[name] = true end
		for name in pairs(root.acks) do names[name] = true end
		for _, entry in ipairs(root.reissued) do
			if type(entry.page) == "string" then names[entry.page] = true end
		end
		count = 0
		local current = true
		for _, name in ipairs(sortedKeys(names)) do
			current = current and same()
			if current then
				writeRecord(readRecord(name, root))
				count = count + 1
			end
		end
		if current and root.journal and same() then
			writeBlock(runPage(root.journal.run), "The journal of a run.", withMoved(root.journal))
		end
		if current and same() then
			writeRoot(root.nextId)
			return count
		end
	end
	error("the page " .. page .. " keeps changing; try again")
end
ITAM.migrateSeals = migrateSeals

-----------------------------------------------------------------------
-- changeRecord(name, change)
--
-- The read-modify-write of the record of one decision
-----------------------------------------------------------------------
local function changeRecord(name, change)
	migrateSeals()
	local record = readRecord(name)
	change(record)
	writeRecord(record)
end

-----------------------------------------------------------------------
-- readSeals()
--
-- Everything in one table, for the detection page: { pages (the seals by
-- page name), acks (by page name), reissued (oldest first), nextId,
-- unreadable (the pages of ITAM that cannot be read) }.
-- It reads every record page: for one decision use readRecord. A page
-- whose name does not fit its content (a copy made by a sync conflict)
-- is left out.
-----------------------------------------------------------------------
local function readSeals()
	local root = readRoot()
	local names, folder, unreadable = {}, sealsFolder(), {}
	if root.broken then table.insert(unreadable, ITAM.config().dr.seals) end
	for name in pairs(root.pages) do names[name] = true end
	for name in pairs(root.acks) do names[name] = true end
	for _, entry in ipairs(root.reissued) do
		if type(entry.page) == "string" then names[entry.page] = true end
	end
	for _, page in ipairs(space.listPages()) do
		if string.sub(page.name, 1, #folder) == folder then
			local blocks = readBlocks(page.name)
			for _, data in ipairs(blocks or {}) do
				if type(data.page) == "string" and recordPage(data.page) == page.name then names[data.page] = true end
			end
			local short = string.sub(page.name, #folder + 1)
			local ours = #short == 32 and string.match(short, "^%x+$") or string.match(short, "^Run [%w%-]+$")
			if not blocks and ours then table.insert(unreadable, page.name) end
		end
	end
	local out = { pages = {}, acks = {}, reissued = {}, nextId = root.nextId, unreadable = unreadable }
	for _, name in ipairs(sortedKeys(names)) do
		local record = readRecord(name, root)
		if record.seal then out.pages[name] = record.seal end
		if next(record.acks) ~= nil then out.acks[name] = record.acks end
		for _, entry in ipairs(record.reissued) do table.insert(out.reissued, entry) end
	end
	out.reissued = byTime(out.reissued)
	return out
end

-----------------------------------------------------------------------
-- versionOf(fm)
--
-- The version of a decision: a whole number, 1 when missing
-----------------------------------------------------------------------
local function versionOf(fm)
	return tonumber(fm.version) or 1
end

-----------------------------------------------------------------------
-- ITAM.sealOf(name)
--
-- The seal entry of a page, nil when it is not sealed. A record that
-- cannot be read gives an entry no text fits: the page counts as changed
-- and not as free to change.
-----------------------------------------------------------------------
function ITAM.sealOf(name)
	if name == nil then return nil end
	local record = readRecord(name)
	if record.broken and (record.broken == recordPage(name) or not record.seal) then return { sha256 = "unreadable" } end
	return record.seal
end

-----------------------------------------------------------------------
-- ITAM.sealState(name)
--
-- "sealed" (the text matches the seal), "changed" (it does not) or
-- "unsealed" (no seal)
-----------------------------------------------------------------------
function ITAM.sealState(name)
	local entry = ITAM.sealOf(name)
	if not entry then return "unsealed" end
	local text = readText(name)
	if text and sha(text) == entry.sha256 then return "sealed" end
	return "changed"
end

-----------------------------------------------------------------------
-- journaled(run, entry)
--
-- Adds to the journal of a run what the next write is about to
-- overwrite. The journal is written before that write, so a run that
-- dies in between can be rewound. Only its own run writes it.
-----------------------------------------------------------------------
local function journaled(run, entry)
	if not run.journal then
		run.journal = { run = run.id, at = os.date("%Y-%m-%dT%H:%M:%S"), by = run.me and run.me.name, entries = {} }
	end
	table.insert(run.journal.entries, entry)
	writeBlock(runPage(run.id), "The journal of a run.", run.journal)
end

-----------------------------------------------------------------------
-- addReissued(record, entry)
--
-- Appends { page, at, by, kind, was, now, renames } to `reissued`:
-- `kind` is "rename" (the library, after a rename) or "manual" (a
-- person, ITAM.drReissue), `was` and `now` the old and the new sha256,
-- `renames` the { from, to } page names that explain a "rename". The
-- list is no journal: it is kept for good, and no run clears or rewinds
-- it.
-----------------------------------------------------------------------
local function addReissued(record, entry)
	table.insert(record.reissued, entry)
end

-----------------------------------------------------------------------
-- setSeal(run, name, entry, again)
--
-- Sets (or, with nil, removes) the seal of a page; when a run is going
-- the previous one is journaled first. `again` (optional) goes into
-- `reissued`, in the same write.
-----------------------------------------------------------------------
local function setSeal(run, name, entry, again)
	if run then
		local record = readRecord(name)
		if record.broken then writeRecord(record) end -- the error, before anything is journaled
		local old = record.seal
		journaled(run, { kind = "seal", name = name, existed = old ~= nil, old = old })
	end
	changeRecord(name, function(record)
		record.seal = entry
		if again then addReissued(record, again) end
	end)
end

-----------------------------------------------------------------------
-- doSeal(run, name, me, again)
--
-- Seals a page: the hash of its text with its version, the time and
-- the person; the entry is read back, a mismatch is an error.
--
-- `again` = { text, kind, was, renames } issues a seal again: only over
-- `text` (a page that holds another one by now is an error, and nothing
-- is written), with a record in `reissued` (addReissued).
-----------------------------------------------------------------------
local function doSeal(run, name, me, again)
	local text = readText(name)
	if not text then error("cannot seal " .. name .. ": the page does not exist") end
	if again and sha(text) ~= sha(again.text) then error("cannot seal " .. name .. ": the page changed meanwhile") end
	local fm = parseFrontmatter(text)
	local by = nil
	if me then by = me.name end
	local at = os.date("%Y-%m-%dT%H:%M:%S")
	local record = nil
	if again then
		record = { page = name, at = at, by = by, kind = again.kind, was = again.was, now = sha(text), renames = again.renames }
	end
	setSeal(run, name, { sha256 = sha(text), version = versionOf(fm), sealed = at, by = by }, record)
	local entry = ITAM.sealOf(name)
	local back = readText(name)
	if not entry or not back or entry.sha256 ~= sha(back) then
		error("the seal of " .. name .. " does not match what was read back")
	end
end

-----------------------------------------------------------------------
-- ITAM.seal(name)
--
-- Seals a page outside a run (e.g. "Seal all")
-----------------------------------------------------------------------
function ITAM.seal(name)
	doSeal(nil, name, identity.own())
end

-----------------------------------------------------------------------
-- ITAM.unfinishedJournals(), ITAM.unfinishedJournal()
--
-- The journals of the runs that did not finish, oldest first (a run that
-- is going right now, here or in another browser, is among them), and
-- the first of them, nil when there is none
-----------------------------------------------------------------------
function ITAM.unfinishedJournals()
	local list, prefix = {}, runPage("")
	local old = readRoot().journal
	if old then table.insert(list, withMoved(old)) end
	for _, page in ipairs(space.listPages()) do
		if string.sub(page.name, 1, #prefix) == prefix then
			local journal = readRun(string.sub(page.name, #prefix + 1))
			if journal and not (old and old.run == journal.run) then table.insert(list, journal) end
		end
	end
	table.sort(list, function(a, b) return a.run < b.run end)
	return list
end

function ITAM.unfinishedJournal()
	return ITAM.unfinishedJournals()[1]
end

-----------------------------------------------------------------------
-- ITAM.rewindBlockers(id)
--
-- The pages that hold neither what the run wrote nor what they held
-- before it: somebody changed them since, and a rewind would lose that.
-- The journal of an older ITAM does not say what the run wrote (`new`);
-- its pages are never listed.
-----------------------------------------------------------------------
function ITAM.rewindBlockers(id)
	local journal = readRun(id)
	local known, unsure = {}, {}
	for _, entry in ipairs(journal and journal.entries or {}) do
		if entry.kind == "page" then
			known[entry.name] = known[entry.name] or {}
			known[entry.name][entry.existed and sha(entry.old) or "deleted"] = true
			if entry.new then known[entry.name][entry.new] = true else unsure[entry.name] = true end
		end
	end
	local list = {}
	for _, name in ipairs(sortedKeys(known)) do
		local text = readText(name)
		if not unsure[name] and not known[name][text and sha(text) or "deleted"] then table.insert(list, name) end
	end
	return list
end

-----------------------------------------------------------------------
-- ITAM.forgetRun(id)
--
-- Drops the journal of a run and leaves the pages as they are: for a run
-- that cannot be rewound any more
-----------------------------------------------------------------------
function ITAM.forgetRun(id)
	migrateSeals()
	dropBlock(runPage(id), "The journal of a run.", { run = id })
end

-----------------------------------------------------------------------
-- ITAM.rewind(id, force)
--
-- Replays the journal of a run backwards: every page gets back the text
-- it had (or is deleted when it did not exist), every seal its old
-- entry; then the journal goes. Nothing is done when a page changed
-- since (ITAM.rewindBlockers), unless with `force`: what a failing run
-- does with its own journal. Without `id` all unfinished runs, the newest
-- first. The counter goes back only if nobody has taken a number since.
--
-- Returns: the number of entries replayed, and why nothing was
-----------------------------------------------------------------------
function ITAM.rewind(id, force)
	migrateSeals()
	if id == nil then
		local journals, count = ITAM.unfinishedJournals(), 0
		for i = #journals, 1, -1 do
			local replayed = ITAM.rewind(journals[i].run, force)
			count = count + replayed
		end
		return count
	end
	local journal = readRun(id)
	if not journal then return 0, "there is no such run" end
	local blockers = force and {} or ITAM.rewindBlockers(id)
	if #blockers > 0 then return 0, "changed since: " .. table.concat(blockers, ", ") end
	local entries = journal.entries
	for i = #entries, 1, -1 do
		local entry = entries[i]
		if entry.kind == "page" then
			if entry.existed then writeText(entry.name, entry.old) else pcall(removePage, entry.name) end
		end
	end
	for i = #entries, 1, -1 do
		local entry = entries[i]
		if entry.kind == "nextId" then
			if entry.new == nil or readRoot().nextId == tonumber(entry.new) then
				writeRoot(entry.existed and entry.old or nil)
			end
		elseif entry.kind == "seal" then
			changeRecord(entry.name, function(record) record.seal = entry.existed and entry.old or nil end)
		end
	end
	dropBlock(runPage(id), "The journal of a run.", { run = id })
	return #entries
end

-----------------------------------------------------------------------
-- Identities
-----------------------------------------------------------------------

-----------------------------------------------------------------------
-- identities(value)
--
-- A frontmatter value of people (one identity, several separated by
-- commas or spaces, or a list) as a list of names without the "@"
-----------------------------------------------------------------------
local identities = ITAM.identities

local function nameOf(me)
	if me and me.name then
		local bare = string.gsub(tostring(me.name), "^@", "")
		return bare
	end
	return nil
end

-- Whether `value` is in the list; the "@" and the case do not count
local function contains(list, value)
	for _, entry in ipairs(list) do
		if ITAM.sameIdentity(entry, value) then return true end
	end
	return false
end

-----------------------------------------------------------------------
-- Workflow: the configuration
-----------------------------------------------------------------------

-----------------------------------------------------------------------
-- orderStates(wf)
--
-- The state names in their order: `wf.order` when given, else by first
-- appearance in the transitions, then the rest by name
-----------------------------------------------------------------------
local function orderStates(wf)
	local names, seen = {}, {}
	local function add(name)
		if name ~= nil and wf.states[name] and not seen[name] then
			seen[name] = true
			table.insert(names, name)
		end
	end
	for _, name in ipairs(ITAM.list(wf.order)) do add(name) end
	for _, t in ipairs(ITAM.list(wf.transitions)) do
		add(t.from)
		add(t.to)
	end
	for _, name in ipairs(sortedKeys(wf.states)) do add(name) end
	return names
end

-----------------------------------------------------------------------
-- ITAM.checkWorkflow(wf)
--
-- The check of a workflow: { errors, info }, lists of text. An error
-- refuses the workflow: an unknown state in a transition, an action or
-- a condition that is not a function, an automatic transition without
-- `when` or with `to = from`, a missing name. Information: states that
-- cannot be reached from the first one, transitions nobody can run,
-- two automatic transitions from the same state (with their order).
-----------------------------------------------------------------------
function ITAM.checkWorkflow(wf)
	local errors, info = {}, {}
	if type(wf) ~= "table" or type(wf.states) ~= "table" or next(wf.states) == nil then
		table.insert(errors, "The workflow has no states")
		return { errors = errors, info = info }
	end
	if type(wf.transitions) ~= "table" then
		table.insert(errors, "The workflow has no transitions")
		return { errors = errors, info = info }
	end
	local transitions = wf.transitions
	for i, t in ipairs(transitions) do
		local label = "Transition " .. tostring(t.name or ("#" .. i))
		if not t.name then table.insert(errors, label .. " has no name") end
		if t.from == nil or not wf.states[t.from] then
			table.insert(errors, label .. ": unknown state in from: " .. tostring(t.from))
		end
		if t.to ~= nil and not wf.states[t.to] then
			table.insert(errors, label .. ": unknown state in to: " .. tostring(t.to))
		end
		for _, key in ipairs({ "when", "actions" }) do
			if t[key] ~= nil and type(t[key]) ~= "table" then
				table.insert(errors, label .. ": " .. key .. " is not a list")
			else
				for n, entry in ipairs(t[key] or {}) do
					if type(entry) ~= "function" then
						table.insert(errors, label .. ": " .. key .. " #" .. n .. " is not a function")
					end
				end
			end
		end
		if t.label ~= nil and (type(t.label) ~= "string" or t.label == "") then
			table.insert(errors, label .. ": label is not a non-empty string")
		end
		local confirm = t.confirm
		if confirm ~= nil and confirm ~= true and confirm ~= false
			and type(confirm) ~= "string" and type(confirm) ~= "function" then
			table.insert(errors, label .. ": confirm is not true, false, a string or a function")
		end
		if t.destructive ~= nil and type(t.destructive) ~= "boolean" then
			table.insert(errors, label .. ": destructive is not true or false")
		elseif t.destructive == true and t.auto then
			table.insert(errors, label .. " is automatic and has nobody to ask (destructive)")
		elseif t.destructive == true and confirm == false then
			table.insert(errors, label .. ": destructive always asks, so confirm = false contradicts it")
		end
		if t.auto then
			if confirm ~= nil and confirm ~= false then
				table.insert(errors, label .. " is automatic and has nobody to ask (confirm)")
			end
			if t.when == nil or #t.when == 0 then
				table.insert(errors, label .. " is automatic and has no conditions (when)")
			end
			if t.to == t.from then
				table.insert(errors, label .. " is automatic and does not change the state")
			end
		end
	end
	-- one label, one command: two names may not share a text
	local byLabel = {}
	for _, t in ipairs(transitions) do
		if t.name ~= nil and (t.label == nil or (type(t.label) == "string" and t.label ~= "")) then
			local shown = t.label or t.name
			if byLabel[shown] ~= nil and byLabel[shown] ~= t.name then
				table.insert(errors, "Transitions " .. tostring(byLabel[shown]) .. " and " .. tostring(t.name)
					.. " have the same label: " .. tostring(shown))
			end
			byLabel[shown] = byLabel[shown] or t.name
		end
	end
	if #errors > 0 then return { errors = errors, info = info } end

	local names = orderStates(wf)
	local unreachable = {}
	local reached = { [names[1]] = true }
	local changed = true
	while changed do
		changed = false
		for _, t in ipairs(transitions) do
			if reached[t.from] and t.to ~= nil and not reached[t.to] then
				reached[t.to] = true
				changed = true
			end
			-- a state an action puts a page in (archiveCurrent(..., "superseded")) is reached too
			if reached[t.from] then
				for _, action in ipairs(t.actions or {}) do
					local info = ITAM.infoOfAction(action)
					if info and info.reaches and wf.states[info.reaches] and not reached[info.reaches] then
						reached[info.reaches] = true
						changed = true
					end
				end
			end
		end
	end
	for _, name in ipairs(names) do
		if not reached[name] then
			table.insert(info, "State " .. name .. " cannot be reached from " .. names[1])
			table.insert(unreachable, name)
		end
	end
	local anyInForce = false
	for _, name in ipairs(names) do
		if wf.states[name].inForce then anyInForce = true end
	end
	if not anyInForce then
		table.insert(info, "No state has inForce: no transition makes a draft from a page, so a sealed page cannot be changed")
	end
	local autos = {}
	for i, t in ipairs(transitions) do
		if not reached[t.from] then
			table.insert(info, "Transition " .. t.name .. " cannot run: " .. t.from .. " cannot be reached")
		end
		if t.auto then
			autos[t.from] = autos[t.from] or {}
			table.insert(autos[t.from], t.name)
		end
	end
	for _, from in ipairs(sortedKeys(autos)) do
		if #autos[from] > 1 then
			table.insert(info, "Automatic transitions from " .. from .. ", in this order, the first that holds fires: "
				.. table.concat(autos[from], ", "))
		end
	end
	return { errors = errors, info = info, unreachable = unreachable }
end

ITAM.copyingMessage = 'dr.workflow was set with config.set, which hands copies to its functions: '
	.. 'set it with config.setLuaValue("itam.dr.workflow", …)'

-----------------------------------------------------------------------
-- ITAM.isCopyingFunction(f)
--
-- True for a function that config.set turned into a JS wrapper: its
-- calls convert tables to JS and back, so they work on copies. Only
-- that one text is recognised; if SilverBullet changes it, the guard
-- is off and a correct workflow is never refused.
-----------------------------------------------------------------------
function ITAM.isCopyingFunction(f)
	return type(f) == "function" and string.find(tostring(f), "[native code]", 1, true) ~= nil
end

-----------------------------------------------------------------------
-- ITAM.hasCopyingFunction(wf)
--
-- True when a condition, action or confirm of a transition is such a
-- wrapper (a plain table set with config.set).
-----------------------------------------------------------------------
function ITAM.hasCopyingFunction(wf)
	for _, t in ipairs(wf.transitions or {}) do
		if ITAM.isCopyingFunction(t.confirm) then return true end
		for _, key in ipairs({ "when", "actions" }) do
			for _, entry in ipairs(t[key] or {}) do
				if ITAM.isCopyingFunction(entry) then return true end
			end
		end
	end
	return false
end

-----------------------------------------------------------------------
-- ITAM.useWorkflow(wf)
--
-- Makes `wf` the workflow in use (nil: none) and replaces the lifecycle
-- of a decision by its states. Called with the configured workflow when
-- the library loads, before the schema of `dr` is built from the
-- lifecycle. A function is called once, here, and must return the
-- workflow table; one that raises an error or returns something else is
-- refused with that message. A workflow with errors is refused: none is in use, and the
-- check says why.
--
-- Returns: the check, { errors, info }
-----------------------------------------------------------------------
function ITAM.useWorkflow(wf)
	active = nil
	if type(wf) == "function" and ITAM.isCopyingFunction(wf) then
		ITAM.applyDrStates(baseNames, baseByName)
		ITAM.workflowCheck = { errors = { ITAM.copyingMessage }, info = {} }
		return ITAM.workflowCheck
	end
	if type(wf) == "function" then
		local called, result = pcall(wf)
		local problem = nil
		if not called then
			problem = "The workflow function failed: " .. tostring(result)
		elseif type(result) ~= "table" then
			problem = "The workflow function did not return a table"
		end
		if problem then
			ITAM.applyDrStates(baseNames, baseByName)
			ITAM.workflowCheck = { errors = { problem }, info = {} }
			return ITAM.workflowCheck
		end
		wf = result
	end
	if wf == nil then
		ITAM.applyDrStates(baseNames, baseByName)
		ITAM.workflowCheck = { errors = {}, info = {} }
		return ITAM.workflowCheck
	end
	local check = ITAM.checkWorkflow(wf)
	if #check.errors == 0 and ITAM.hasCopyingFunction(wf) then
		check = { errors = { ITAM.copyingMessage }, info = {} }
	end
	ITAM.workflowCheck = check
	if #check.errors > 0 then
		ITAM.applyDrStates(baseNames, baseByName)
		return check
	end
	local names, byName = {}, {}
	for _, name in ipairs(orderStates(wf)) do
		local definition = { name = name }
		for key, value in pairs(wf.states[name]) do definition[key] = value end
		table.insert(names, name)
		byName[name] = definition
	end
	ITAM.applyDrStates(names, byName)
	active = wf
	return check
end

-----------------------------------------------------------------------
-- ITAM.workflow()
--
-- The workflow in use, nil when none is configured or it was refused
-----------------------------------------------------------------------
function ITAM.workflow()
	return active
end

local function stateOf(name)
	if active and active.states[name] then return active.states[name] end
	return {}
end

-----------------------------------------------------------------------
-- ITAM.draftMakingFrom(state)
--
-- The draft-making transition of a state: the first manual transition
-- from `state`, in the order of the workflow, whose target state is not
-- sealed (modify, in the default workflow), and only when `state` has
-- `inForce`. The first one decides: a later transition from the same
-- state is never the draft-making one.
--
-- Returns: the transition, or nil
-----------------------------------------------------------------------
function ITAM.draftMakingFrom(state)
	if not active or state == nil or not stateOf(state).inForce then return nil end
	for _, transition in ipairs(active.transitions) do
		if not transition.auto and transition.from == state and transition.to ~= nil
			and not stateOf(transition.to).sealed then
			return transition
		end
	end
	return nil
end

-----------------------------------------------------------------------
-- Votes
-----------------------------------------------------------------------

-----------------------------------------------------------------------
-- validVotes(fm, text)
--
-- The votes that count: cast on the version and the text of the page
-- as it is now. A vote on another version or text is consumed.
-----------------------------------------------------------------------
local function validVotes(fm, text)
	local out = {}
	local version, hash = versionOf(fm), contentHash(text)
	for _, vote in ipairs(ITAM.list(fm.approvals)) do
		if type(vote) == "table" and vote.version == version and vote.sha256 == hash then
			table.insert(out, vote)
		end
	end
	return out
end

local function votedBy(votes, name)
	for _, vote in ipairs(votes) do
		if ITAM.sameIdentity(vote.by, name) then return vote end
	end
	return nil
end

-----------------------------------------------------------------------
-- votersOf(ctx, role)
--
-- What the voting conditions (allVoted, quorum, majority) read first:
-- the votes that count and the people in `role` ("deciders" when not
-- given).
--
-- Returns: votes, people; or nil and the reason when nobody is in the
-- role
-----------------------------------------------------------------------
local function votersOf(ctx, role)
	role = role or "deciders"
	local people = identities(ctx.fm[role])
	if #people == 0 then return nil, "the decision has no " .. role end
	return validVotes(ctx.fm, ctx.text), people
end

-----------------------------------------------------------------------
-- atNames(list)
--
-- A list of identities as "@name" entries (the form of `recipients`)
-----------------------------------------------------------------------
local function atNames(list)
	local names = {}
	for _, name in ipairs(list) do table.insert(names, "@" .. name) end
	return names
end

-----------------------------------------------------------------------
-- siblings(ctx)
--
-- The other pages that carry the name of the decision (the last part
-- of the page name) in another folder: the draft of a decision in
-- force and the other way round. Archive copies have a version in
-- their name and so are not siblings. Read from the space, not from
-- the index, which lags behind a write.
--
-- Returns: a list of { name, state }
-----------------------------------------------------------------------
local function siblings(ctx)
	local out = {}
	local short = shortOf(ctx.original)
	for _, page in ipairs(space.listPages()) do
		if shortOf(page.name) == short and page.name ~= ctx.page then
			local fm = parseFrontmatter(readText(page.name) or "")
			if fm.status and (active == nil or active.states[fm.status]) then
				table.insert(out, { name = page.name, state = fm.status })
			end
		end
	end
	return out
end

-----------------------------------------------------------------------
-- inForcePage(ctx)
--
-- The sibling in a state with `inForce`, nil when there is none
-----------------------------------------------------------------------
local function inForcePage(ctx)
	for _, sibling in ipairs(siblings(ctx)) do
		if stateOf(sibling.state).inForce then return sibling.name end
	end
	return nil
end

-----------------------------------------------------------------------
-- Conditions: ITAM.cond.*
--
-- `function(ctx) -> ok, reason, info`. Plain ones are used as they are
-- (`notYetVoted`), those with arguments are factories (`quorum("approve")`).
-- The reason says what to do, not only what is wrong. `info` is optional:
-- { person = true } the condition is about the person (who they are, what
-- they did), so the bar hides the transition for them; { offer = { name,
-- page } } something to do instead (the bar opens `page`).
-----------------------------------------------------------------------

-- the condition failed because of the person
local PERSON = { person = true }

function ITAM.cond.isOwner(ctx)
	if contains(identities(ctx.fm.owner), nameOf(ctx.me)) then return true end
	return false, "Only the owner can do this: ask the owner.", PERSON
end

-----------------------------------------------------------------------
-- A role is the name of a frontmatter field with people (`deciders`,
-- `informed`, `security`, ...); the areas of a decision use the same names.
-----------------------------------------------------------------------

-- ITAM.cond.isIn(role): the person is in the field `role` of the page
function ITAM.cond.isIn(role)
	return function(ctx)
		if contains(identities(ctx.fm[role]), nameOf(ctx.me)) then return true end
		return false, "Only people in " .. role .. " can do this: ask one of them.", PERSON
	end
end

-- ITAM.cond.isOwnerOr(role): the owner, or a person in the field `role`
function ITAM.cond.isOwnerOr(role)
	return function(ctx)
		local me = nameOf(ctx.me)
		if contains(identities(ctx.fm.owner), me) or contains(identities(ctx.fm[role]), me) then return true end
		return false, "Only the owner or people in " .. role .. " can do this: ask one of them.", PERSON
	end
end

-----------------------------------------------------------------------
-- Combinators: ITAM.cond.all, any, none
--
-- `when` is a list and means AND. A combinator takes conditions and
-- returns one, so they nest. All conditions are evaluated (no
-- short-circuit; order never matters). An optional `reason` (string)
-- and `info` (table) after the conditions replace the defaults:
--
--   all(...)   holds when every condition holds; reason: the first
--              failing one; hidden when any failing one says `person`;
--              offer: the first failing one that has one
--   any(...)   holds when at least one holds; reason: the failing
--              reasons joined with " Or: "; hidden when every failing
--              one says `person`; offer: the first that has one
--   none(...)  holds when none holds; `reason` is required (a condition
--              that holds has no text), leaving it out is an error;
--              `info` is what it returns (`person`, `offer`)
-----------------------------------------------------------------------
-----------------------------------------------------------------------
-- splitCombinator(name, ...)
--
-- Splits the arguments into conditions, then an optional reason
-- (string), then an optional info (table), in that order. Errors when
-- an argument is not a condition or there is none. Returns conditions,
-- reason, info.
-----------------------------------------------------------------------
local function splitCombinator(name, ...)
	local args = { ... }
	local n = select("#", ...)
	local conditions = {}
	local info, reason
	if n > 0 and type(args[n]) == "table" then info = args[n]; n = n - 1 end
	if n > 0 and type(args[n]) == "string" then reason = args[n]; n = n - 1 end
	for i = 1, n do
		if type(args[i]) ~= "function" then error("cond." .. name .. ": argument #" .. i .. " is not a condition") end
		table.insert(conditions, args[i])
	end
	if #conditions == 0 then error("cond." .. name .. " needs at least one condition") end
	return conditions, reason, info
end

-----------------------------------------------------------------------
-- runAll(ctx, conditions): evaluates every condition without stopping.
-- Returns a list of { ok, reason, info }.
-----------------------------------------------------------------------
local function runAll(ctx, conditions)
	local results = {}
	for _, condition in ipairs(conditions) do
		ctx.refresh()
		local ok, reason, info = condition(ctx)
		table.insert(results, { ok = ok and true or false, reason = reason, info = type(info) == "table" and info or nil })
	end
	return results
end

-----------------------------------------------------------------------
-- firstOffer(results): the offer of the first failing result that has
-- one, or nil.
-----------------------------------------------------------------------
local function firstOffer(results)
	for _, r in ipairs(results) do
		if not r.ok and r.info and type(r.info.offer) == "table" then return r.info.offer end
	end
	return nil
end

-----------------------------------------------------------------------
-- ITAM.cond.all(conditions..., [reason], [info])
--
-- Holds when every condition holds; see the block above. Returns
-- function(ctx) -> ok, reason, info.
-----------------------------------------------------------------------
function ITAM.cond.all(...)
	local conditions, reason, info = splitCombinator("all", ...)
	return function(ctx)
		local results = runAll(ctx, conditions)
		local failed, person, first = false, false, nil
		for _, r in ipairs(results) do
			if not r.ok then
				failed = true
				first = first or (r.reason or "a condition does not hold")
				if r.info and r.info.person then person = true end
			end
		end
		if not failed then return true end
		if info then return false, reason or first, info end
		return false, reason or first, { person = person or nil, offer = firstOffer(results) }
	end
end

-----------------------------------------------------------------------
-- ITAM.cond.any(conditions..., [reason], [info])
--
-- Holds when at least one condition holds; see the block above.
-- Returns function(ctx) -> ok, reason, info.
-----------------------------------------------------------------------
function ITAM.cond.any(...)
	local conditions, reason, info = splitCombinator("any", ...)
	return function(ctx)
		local results = runAll(ctx, conditions)
		local reasons, everyPerson = {}, true
		for _, r in ipairs(results) do
			if r.ok then return true end
			table.insert(reasons, r.reason or "a condition does not hold")
			if not (r.info and r.info.person) then everyPerson = false end
		end
		if info then return false, reason or table.concat(reasons, " Or: "), info end
		return false, reason or table.concat(reasons, " Or: "), { person = everyPerson or nil, offer = firstOffer(results) }
	end
end

-----------------------------------------------------------------------
-- ITAM.cond.none(conditions..., reason, [info])
--
-- Holds when no condition holds; the reason is required. Returns
-- function(ctx) -> ok, reason, info.
-----------------------------------------------------------------------
function ITAM.cond.none(...)
	local conditions, reason, info = splitCombinator("none", ...)
	if reason == nil then error("cond.none needs a reason: a condition that holds has no text of its own") end
	return function(ctx)
		for _, r in ipairs(runAll(ctx, conditions)) do
			if r.ok then return false, reason, info end
		end
		return true
	end
end

-----------------------------------------------------------------------
-- ITAM.cond.hasRole(role)
--
-- There is somebody in `role`: on the page or, before `resolve` has
-- written it, in the areas of the decision
-----------------------------------------------------------------------
function ITAM.cond.hasRole(role)
	return function(ctx)
		if #identities(ctx.fm[role]) > 0 or #ITAM.areaRole(ctx.fm, role) > 0 then return true end
		return false, "The decision has no " .. role .. ": add them in `" .. role .. "`, or give its area default " .. role .. "."
	end
end

function ITAM.cond.hasDeciders(ctx)
	return ITAM.cond.hasRole("deciders")(ctx)
end

function ITAM.cond.notYetVoted(ctx)
	if votedBy(validVotes(ctx.fm, ctx.text), nameOf(ctx.me)) then
		return false, "You have voted on this version: your vote counts until the decision changes.", PERSON
	end
	return true
end

function ITAM.cond.anyVote(kind)
	return function(ctx)
		for _, vote in ipairs(validVotes(ctx.fm, ctx.text)) do
			if vote.vote == kind then return true end
		end
		return false, "nobody voted " .. kind
	end
end

-----------------------------------------------------------------------
-- ITAM.cond.allVoted(role)
--
-- Everybody in `role` ("deciders" when not given) has voted, whatever
-- the vote. With nobody in the role it never holds.
-----------------------------------------------------------------------
function ITAM.cond.allVoted(role)
	return function(ctx)
		local votes, people = votersOf(ctx, role)
		if not votes then return false, people end
		for _, person in ipairs(people) do
			if not votedBy(votes, person) then return false, person .. " has not voted" end
		end
		return true
	end
end

-----------------------------------------------------------------------
-- ITAM.cond.quorum(kind, role)
--
-- Everybody in `role` ("deciders" when not given) has voted `kind`, on
-- this version and text. With nobody in the role it never holds.
-----------------------------------------------------------------------
function ITAM.cond.quorum(kind, role)
	return function(ctx)
		local votes, deciders = votersOf(ctx, role)
		if not votes then return false, deciders end
		for _, decider in ipairs(deciders) do
			local vote = votedBy(votes, decider)
			if not vote or vote.vote ~= kind then return false, decider .. " has not voted " .. kind end
		end
		return true
	end
end

-----------------------------------------------------------------------
-- ITAM.cond.majority(kind, role)
--
-- More than half of `role` ("deciders" when not given) have voted `kind`
-----------------------------------------------------------------------
function ITAM.cond.majority(kind, role)
	return function(ctx)
		local votes, deciders = votersOf(ctx, role)
		if not votes then return false, deciders end
		local count = 0
		for _, vote in ipairs(votes) do
			if vote.vote == kind and contains(deciders, vote.by) then count = count + 1 end
		end
		if count * 2 > #deciders then return true end
		return false, count .. " of " .. #deciders .. " voted " .. kind
	end
end

function ITAM.cond.noPageInForce(ctx)
	local current = inForcePage(ctx)
	if current then
		return false, current .. " is in force: change that page, or retire it first.",
			{ offer = { name = "Open the page in force", page = current } }
	end
	return true
end

function ITAM.cond.noOpenDraft(ctx)
	for _, sibling in ipairs(siblings(ctx)) do
		if not stateOf(sibling.state).inForce then
			local version = parseFrontmatter(readText(sibling.name) or "").version
			local label = version ~= nil and ("Version " .. tostring(version) .. " is") or "A new version is"
			local offer = version ~= nil and ("Continue working on version " .. tostring(version)) or "Continue working on the next version"
			return false, label .. " open as a draft (" .. sibling.name .. "): make the change there, or delete the draft first.",
				{ offer = { name = offer, page = sibling.name } }
		end
	end
	return true
end

-----------------------------------------------------------------------
-- Actions: ITAM.actions.*
--
-- `function(ctx)`. Plain ones are used as they are (`assignId`), those
-- with arguments are factories (`moveTo("Decision/Approved/")`). They
-- write through the ctx helpers only, which is what rewinds them.
-----------------------------------------------------------------------

-----------------------------------------------------------------------
-- putArchive(ctx, name, text)
--
-- Writes an archive copy. A copy that is already there with exactly
-- this text is reused (an interrupted run can finish); another page of
-- that name is an error naming it.
-----------------------------------------------------------------------
local function putArchive(ctx, name, text)
	local existing = readText(name)
	if existing then
		if normalise(existing) == normalise(text) then return end
		error("the archive name is taken by another page: " .. name)
	end
	ctx.write(name, text)
end

function ITAM.actions.assignId(ctx)
	if ctx.fm.id == nil then
		ctx.setFrontmatter(ctx.page, { id = ctx.nextId and ctx.nextId() or ITAM.drNextId() })
	end
end

-----------------------------------------------------------------------
-- ITAM.actions.requestVotes(role)
--
-- Copies `role` ("deciders" when not given) into `recipients`, so that
-- the people find the draft in their Mention Inbox
-----------------------------------------------------------------------
function ITAM.actions.requestVotes(role)
	role = role or "deciders"
	return function(ctx)
		ctx.setFrontmatter(ctx.page, { recipients = atNames(identities(ctx.fm[role])) })
	end
end

-----------------------------------------------------------------------
-- ITAM.actions.resolve(role)
--
-- Writes the list of `role` into the page: the page's own people and
-- those of every area of the decision (`dr.areas` entries that are
-- tables), without duplicates, as one quoted string "@a @b". A role
-- nobody is in is left alone. The page then shows who is meant, and a
-- later change of the configuration does not change it.
-----------------------------------------------------------------------
function ITAM.actions.resolve(role)
	return function(ctx)
		local names = {}
		local function add(list)
			for _, name in ipairs(list) do
				if not contains(names, name) then table.insert(names, name) end
			end
		end
		add(identities(ctx.fm[role]))
		add(ITAM.areaRole(ctx.fm, role))
		if #names == 0 then return end
		local joined = table.concat(atNames(names), " ")
		if ctx.fm[role] ~= joined then ctx.setFrontmatter(ctx.page, { [role] = joined }) end
	end
end

-----------------------------------------------------------------------
-- ITAM.actions.vote(kind)
--
-- Records the vote of the person: { by, vote, date, version, sha256 },
-- replacing an earlier valid vote of the same person; votes that no
-- longer count are dropped. The page is re-sealed by the engine.
-----------------------------------------------------------------------
function ITAM.actions.vote(kind)
	return function(ctx)
		local me = nameOf(ctx.me)
		local votes = {}
		for _, vote in ipairs(validVotes(ctx.fm, ctx.text)) do
			if not ITAM.sameIdentity(vote.by, me) then table.insert(votes, vote) end
		end
		table.insert(votes, {
			by = "@" .. tostring(me), vote = kind, date = os.date("%Y-%m-%d"),
			version = versionOf(ctx.fm), sha256 = contentHash(ctx.text),
		})
		ctx.setFrontmatter(ctx.page, { approvals = votes })
	end
end

-----------------------------------------------------------------------
-- ITAM.actions.clearVotes
--
-- Removes `approvals` from the page (a decision withdrawn from the
-- vote); version and id stay as they are
-----------------------------------------------------------------------
function ITAM.actions.clearVotes(ctx)
	ctx.setFrontmatter(ctx.page, {}, { "approvals" })
end

-----------------------------------------------------------------------
-- ITAM.actions.deleteDraft(opts)
--
-- Deletes the page (and its seal). With opts.rounds = true the archive
-- copies of earlier versions go with it; false (the default) keeps them.
-----------------------------------------------------------------------
function ITAM.actions.deleteDraft(opts)
	opts = opts or {}
	return function(ctx)
		if opts.rounds then
			local prefix = shortOf(ctx.original) .. " v"
			for _, page in ipairs(space.listPages()) do
				if string.sub(shortOf(page.name), 1, #prefix) == prefix
					and string.match(string.sub(shortOf(page.name), #prefix + 1), "^%d+$") then
					ctx.delete(page.name)
				end
			end
		end
		ctx.delete(ctx.page)
		ctx.page = nil
	end
end

-----------------------------------------------------------------------
-- ITAM.actions.archiveSelf(folder, status)
--
-- Moves the page to `folder` as "<name> v<version>" with `status` (the
-- state the transition goes to when not given). It is sealed when that
-- state is sealed. The page is then gone from where it was: a later
-- action (newVersion) can create the next draft there.
-----------------------------------------------------------------------
function ITAM.actions.archiveSelf(folder, status)
	return function(ctx)
		local state = status or ctx.to
		local name = folder .. shortOf(ctx.original) .. " v" .. versionOf(ctx.fm)
		putArchive(ctx, name, ITAM.setFrontmatter(ctx.text, { status = state }))
		ctx.leaveTo = name
		ctx.delete(ctx.page)
		ctx.page = nil
		ctx.archived = name
		if stateOf(state).sealed then ctx.seal(name) end
	end
end

-----------------------------------------------------------------------
-- ITAM.actions.archiveCurrent(folder, status)
--
-- Archives the page in force (a sibling in a state with `inForce`), if
-- there is one, as "<name> v<version>" with `status`; the page of the
-- run gets a link to the copy in `supersedes`, replacing the link to
-- an earlier copy in `folder`.
-----------------------------------------------------------------------
function ITAM.actions.archiveCurrent(folder, status)
	return function(ctx)
		local current = inForcePage(ctx)
		if not current then return end
		local text = readText(current)
		local name = folder .. shortOf(current) .. " v" .. versionOf(parseFrontmatter(text))
		putArchive(ctx, name, ITAM.setFrontmatter(text, { status = status }))
		ctx.leaveTo = ctx.page
		ctx.delete(current)
		if stateOf(status).sealed then ctx.seal(name) end
		if ctx.page then
			local links = {}
			for _, link in ipairs(ITAM.list(ctx.fm.supersedes)) do
				local target = ITAM.unlink(link)
				if not (type(target) == "string" and string.sub(target, 1, #folder) == folder) then
					table.insert(links, link)
				end
			end
			table.insert(links, "[[" .. name .. "]]")
			ctx.setFrontmatter(ctx.page, { supersedes = links })
		end
	end
end

-----------------------------------------------------------------------
-- ITAM.actions.moveTo(folder)
--
-- Moves the page to `folder`, keeping the last part of its name; with
-- `versioned` as "<name> v<version>", the name of an archive copy. A
-- page of that name with another text is an error.
-----------------------------------------------------------------------
function ITAM.actions.moveTo(folder, versioned)
	return function(ctx)
		local target = folder .. shortOf(ctx.page)
		if versioned then target = target .. " v" .. versionOf(ctx.fm) end
		if target == ctx.page then return end
		local text = ctx.read(ctx.page)
		local existing = readText(target)
		if existing and normalise(existing) ~= normalise(text) then
			error("cannot move to " .. target .. ": a page of that name exists")
		end
		if not existing then ctx.write(target, text) end
		ctx.leaveTo = target
		ctx.delete(ctx.page)
		ctx.moved = { from = ctx.page, to = target }
		ctx.page = target
	end
end

-----------------------------------------------------------------------
-- ITAM.actions.copyToDraft(folder)
--
-- Copies the page to `folder` (the page in force stays), without
-- votes; the copy is the page of the run from now on
-----------------------------------------------------------------------
function ITAM.actions.copyToDraft(folder)
	return function(ctx)
		local target = folder .. shortOf(ctx.page)
		if readText(target) then error("there is a page " .. target .. " already") end
		ctx.write(target, ITAM.setFrontmatter(ctx.text, { status = ctx.to }, { "approvals" }))
		ctx.page = target
	end
end

-----------------------------------------------------------------------
-- ITAM.actions.newVersion
--
-- Raises the version by one and clears the votes. When the page of the
-- run is gone (archiveSelf) the new draft is created where it was, with
-- the text the run started from and the state the transition goes to.
-----------------------------------------------------------------------
function ITAM.actions.newVersion(ctx)
	if ctx.page then
		ctx.setFrontmatter(ctx.page, { version = versionOf(ctx.fm) + 1 }, { "approvals" })
	else
		local fm = parseFrontmatter(ctx.startText)
		ctx.write(ctx.original, ITAM.setFrontmatter(ctx.startText,
			{ status = ctx.to, version = versionOf(fm) + 1 }, { "approvals" }))
		ctx.page = ctx.original
	end
end

-----------------------------------------------------------------------
-- ITAM.actions.inform(role)
--
-- Replaces `recipients` by the people to inform: `role` ("informed"
-- when not given) of the page, else the same key of `dr` in the
-- configuration; none removes `recipients`
-----------------------------------------------------------------------
function ITAM.actions.inform(role)
	role = role or "informed"
	return function(ctx)
		local list = identities(ctx.fm[role])
		if #list == 0 then list = identities(ctx.config.dr[role]) end
		local names = atNames(list)
		if #names == 0 then names = nil end
		ctx.setFrontmatter(ctx.page, { recipients = names }, { "recipients" })
	end
end

-----------------------------------------------------------------------
-- carryVotes(before, after)
--
-- For a page whose text a run changed from `before` to `after` by
-- rewriting links only (a page it links was moved): the votes that were
-- cast on `before` now stand on `after`. A vote holds the hash of the
-- text it was cast on, so without this the rename of another page would
-- consume the votes of a decision under vote, with no word to anyone.
-- A vote that did not count before does not count after. The state of
-- the page is not looked at: the votes kept on a page that is no longer
-- under vote follow its text in the same way.
--
-- Returns: `after`, with the hash of those votes set to its own
-----------------------------------------------------------------------
local function carryVotes(before, after)
	local was, now = contentHash(before), contentHash(after)
	if was == now then return after end
	local votes, carried = {}, false
	for _, vote in ipairs(ITAM.list(parseFrontmatter(after).approvals)) do
		if type(vote) == "table" and vote.sha256 == was then
			vote.sha256 = now
			carried = true
		end
		table.insert(votes, vote)
	end
	if not carried then return after end
	return ITAM.setFrontmatter(after, { approvals = votes })
end

-----------------------------------------------------------------------
-- ITAM.actions.relink
--
-- After a move: links to the old name in the dependsOn, related and
-- supersedes of the other decisions now point to the new one; a sealed
-- page that is changed this way is sealed again, and the votes cast on
-- it are carried over (carryVotes)
-----------------------------------------------------------------------
function ITAM.actions.relink(ctx)
	if not ctx.moved then return end
	local from, to = ctx.moved.from, ctx.moved.to
	for _, page in ipairs(ITAM.pages("dr")) do
		local changes = {}
		for _, field in ipairs({ "dependsOn", "related", "supersedes" }) do
			local list, hit = {}, false
			for _, link in ipairs(ITAM.list(page[field])) do
				if ITAM.unlink(link) == from then
					hit = true
					table.insert(list, "[[" .. to .. "]]")
				else
					table.insert(list, link)
				end
			end
			if hit then changes[field] = list end
		end
		if next(changes) ~= nil and page.name ~= from then
			local before = readText(page.name)
			if not before then error("cannot change " .. page.name .. ": the page does not exist") end
			ctx.write(page.name, carryVotes(before, ITAM.setFrontmatter(before, changes)))
			if page.name == ctx.page then ctx.refresh() end
			if ITAM.sealOf(page.name) then ctx.seal(page.name) end
		end
	end
end

-----------------------------------------------------------------------
-- relinkPlain(text, from, to)
--
-- Rewrites the wiki links to `from` in a text that holds no code
--
-- Returns: the new text, and whether anything changed
-----------------------------------------------------------------------
local function relinkPlain(text, from, to)
	local hit = false
	local out = string.gsub(text, "%[%[([^%]]-)%]%]", function(inner)
		local target, rest = string.match(inner, "^([^|#@]*)(.*)$")
		if target ~= from then return nil end
		hit = true
		return "[[" .. to .. rest .. "]]"
	end)
	return out, hit
end

-----------------------------------------------------------------------
-- relinkSpans(text, from, to)
--
-- Like relinkPlain for a paragraph (some lines with no empty line among
-- them), leaving its code spans as they are: a run of backticks up to
-- the next run of the same length, in the same line or a later one of
-- the paragraph. A run that is not closed in the paragraph is text, and
-- so is a backtick after a backslash. The text is read from left to
-- right and what starts first wins, as in SilverBullet: a link whose
-- alias holds a code span is a link, and is rewritten. A link does not
-- run over a line end.
-----------------------------------------------------------------------
local function relinkSpans(text, from, to)
	local out, pos, hit = {}, 1, false
	while pos <= #text do
		local link = string.find(text, "[[", pos, true)
		local tick, tickEnd = string.find(text, "`+", pos)
		if not link and not tick then break end
		if link and (not tick or link < tick) then
			table.insert(out, string.sub(text, pos, link - 1))
			local close = string.find(text, "]]", link + 2, true)
			local inner = close and string.sub(text, link + 2, close - 1)
			if inner and not string.find(inner, "]", 1, true) and not string.find(inner, "\n", 1, true) then
				local target, rest = string.match(inner, "^([^|#@]*)(.*)$")
				if target == from then
					hit = true
					inner = to .. rest
				end
				table.insert(out, "[[" .. inner .. "]]")
				pos = close + 2
			else
				table.insert(out, "[[")
				pos = link + 2
			end
		else
			table.insert(out, string.sub(text, pos, tick - 1))
			if tick > 1 and string.sub(text, tick - 1, tick - 1) == "\\" then
				-- an escaped backtick opens nothing: it is text, and the search goes on after it
				table.insert(out, "`")
				pos = tick + 1
			else
				local closeEnd, search = nil, tickEnd + 1
				while true do
					local a, b = string.find(text, "`+", search)
					if not a then break end
					if b - a == tickEnd - tick then
						closeEnd = b
						break
					end
					search = b + 1
				end
				local last = closeEnd or tickEnd
				table.insert(out, string.sub(text, tick, last))
				pos = last + 1
			end
		end
	end
	table.insert(out, string.sub(text, pos))
	return table.concat(out), hit
end

-----------------------------------------------------------------------
-- ITAM.relinkText(text, from, to)
--
-- Rewrites the wiki links to the page `from` in `text` so that they
-- point to `to`; an alias, a header (#) or a position (@) after the name
-- is kept. A link inside code is left as it is, as SilverBullet does not
-- take it for a link either: a fenced block (``` or ~~~ at the start
-- of a line, indented or not, also inside a quote, up to a fence of the
-- same kind and at least that length, or the end of the quote) and a
-- code span, which may run over the lines of a paragraph but not into a
-- list item, a heading, a row of a table or another line of the
-- frontmatter. Where it is not clear whether a link is in code, it is
-- rewritten: a link left behind points to a page that is gone.
--
-- Returns: the new text, and whether anything changed
-----------------------------------------------------------------------
function ITAM.relinkText(text, from, to)
	if not string.find(text, "`", 1, true) and not string.find(text, "~~~", 1, true) then
		return relinkPlain(text, from, to)
	end
	local out, hit, pos = {}, false, 1
	local paragraph, depthBefore = {}, 0
	local fence, fenceDepth = nil, 0
	local first, frontmatter = true, false
	-- the lines gathered so far are one paragraph: its code spans end with it
	local function flush()
		if #paragraph == 0 then return end
		local changed, found = relinkSpans(table.concat(paragraph), from, to)
		if found then hit = true end
		table.insert(out, changed)
		paragraph = {}
	end
	while pos <= #text do
		local stop = string.find(text, "\n", pos, true)
		local line = string.sub(text, pos, stop or #text)
		pos = (stop or #text) + 1
		-- the line without the markers of a quote (> ), and how many there were
		local bare, depth = line, 0
		while string.match(bare, "^[ \t]*>") do
			bare = string.sub(bare, #string.match(bare, "^[ \t]*>") + 1)
			depth = depth + 1
		end
		-- a fence opened inside a quote ends with the quote
		if fence and depth < fenceDepth then fence = nil end
		-- any indentation: a fenced block inside a list item is indented with it
		local marker = string.match(bare, "^[ \t]*(```+)[^`]*$") or string.match(bare, "^[ \t]*(~~~+)")
		local rule = string.match(bare, "^%-%-%-+%s*$") ~= nil
		if fence then
			if marker and string.sub(marker, 1, 1) == string.sub(fence, 1, 1) and #marker >= #fence
				and string.match(bare, "^[ \t]*[`~]+%s*$") then
				fence = nil
			end
			table.insert(out, line)
		elseif first and rule and (string.find(text, "\n%-%-%-+[ \t]*\r?\n", pos - 1)
			or string.find(text, "\n%-%-%-+[ \t]*$", pos - 1)) then
			-- frontmatter only when it is closed, by a line the pattern of `rule` takes; a first line
			-- --- with nothing closing it is a rule
			frontmatter = true
			table.insert(out, line)
		elseif frontmatter then
			-- every line of the frontmatter on its own: a value does not go on in the next key
			if rule then frontmatter = false end
			local changed, found = relinkSpans(line, from, to)
			if found then hit = true end
			table.insert(out, changed)
		elseif marker then
			flush()
			fence, fenceDepth = marker, depth
			table.insert(out, line)
		elseif string.match(bare, "^%s*$") then
			flush()
			table.insert(out, line)
		else
			-- a paragraph ends where another block starts: a list item, a heading, a row of a table, a
			-- rule, a quote that starts or ends. Only a line that goes on with the paragraph may close a
			-- code span opened above it.
			-- (one to six # and a space: a line that starts with a #tag is no heading)
			local alone = string.match(bare, "^%s*##?#?#?#?#?%s") or string.match(bare, "^%s*|")
				or string.match(bare, "^%s*[-*_][-*_ \t]*%s*$")
			if alone or depth ~= depthBefore or string.match(bare, "^%s*[-*+]%s")
				or string.match(bare, "^%s*%d+[.)]%s") then
				flush()
			end
			table.insert(paragraph, line)
			-- a heading, a row of a table and a rule are one line: nothing goes on after them
			if alone then flush() end
		end
		depthBefore = depth
		first = false
	end
	flush()
	return table.concat(out), hit
end

-----------------------------------------------------------------------
-- ITAM.actions.relinkDraft
--
-- After a move (accept): every page that links the old name, in its
-- text or its frontmatter, now links the new one, the moved page itself
-- included; the other decisions' sealed pages that are changed this way
-- are sealed again, and the votes cast on a decision under vote are
-- carried over (carryVotes). Every page of the space is read, and from
-- the space, not from the index. The index cannot say which pages need
-- no reading: it lags behind a write, is empty while it is rebuilt, and
-- may hold a page with its time of change and without its links (a page
-- with conflict markers, a page whose indexing failed). A link it does
-- not hold would keep the name of a page that is gone, with no word to
-- anyone. Links to the page in force are not touched: it keeps its name.
-----------------------------------------------------------------------
function ITAM.actions.relinkDraft(ctx)
	if not ctx.moved then return end
	local from, to = ctx.moved.from, ctx.moved.to
	local sealsPage, folder = ITAM.config().dr.seals, sealsFolder()
	for _, page in ipairs(space.listPages()) do
		local name = page.name
		if name ~= from and name ~= sealsPage and string.sub(name, 1, #folder) ~= folder then
			local text = readText(name)
			if text and string.find(text, from, 1, true) then
				local changed, hit = ITAM.relinkText(text, from, to)
				if hit then
					ctx.write(name, carryVotes(text, changed))
					if name == ctx.page then ctx.refresh() end
					if name ~= ctx.page and ITAM.sealOf(name) then ctx.seal(name) end
				end
			end
		end
	end
end

-----------------------------------------------------------------------
-- Seals issued again
--
-- A rename made by a person rewrites the links in the linking pages, so
-- the text of a sealed decision changes with nothing about the decision
-- changed. ITAM.renamed (the listener of file:renamed, defined in
-- bar.lua) seals such a page again when it can prove that the rename is
-- the only change; ITAM.drReissue is for a person and any other change.
-- Both leave a record in `reissued` of the record of the page.
-----------------------------------------------------------------------

-----------------------------------------------------------------------
-- exclusively(work, patient)
--
-- Runs `work` as a run does: ITAM.running is set, so that no transition
-- starts meanwhile and the first-change handler does nothing. While
-- another run is going nothing happens; with `patient` it is waited for,
-- ten seconds at most. The flag is tested and set with no call in
-- between: a call may let other code go on. Afterwards the bar draws
-- itself again and looks at the open page (ITAM.bar.resume).
--
-- Returns: what pcall(work) returns, or false and the reason
-----------------------------------------------------------------------
local function exclusively(work, patient)
	local tries = patient and 40 or 0
	while ITAM.running do
		local waited = tries > 0 and pcall(function()
			js.window.eval("new Promise(function (r) { setTimeout(r, 250); })")
		end)
		if not waited then return false, "another run is going" end
		tries = tries - 1
	end
	ITAM.running = true
	local ok, result = pcall(work)
	ITAM.running = false
	pcall(event.dispatch, "itam:refresh", {})
	if ITAM.bar and ITAM.bar.resume then pcall(ITAM.bar.resume) end
	return ok, result
end

-----------------------------------------------------------------------
-- pagePairs(files)
--
-- The data of file:renamed, a list of { from, to } file paths, as the
-- list of { from, to } page names; other documents are left out
-----------------------------------------------------------------------
local function pagePairs(files)
	local pairsOfPages = {}
	for _, file in ipairs(files or {}) do
		local from = string.match(tostring(file.from), "^(.+)%.md$")
		local to = string.match(tostring(file.to), "^(.+)%.md$")
		if from and to then table.insert(pairsOfPages, { from = from, to = to }) end
	end
	return pairsOfPages
end

-----------------------------------------------------------------------
-- diskText(name)
--
-- The text of a page as the space has it, also for the open page: a
-- rename writes the linking pages in the space, and SilverBullet does
-- not reload the open one, so the editor still holds the text from
-- before.
-----------------------------------------------------------------------
local function diskText(name)
	if openPage() ~= name then return readText(name) end
	local ok, text = pcall(space.readPage, name)
	if ok and type(text) == "string" then return text end
	return nil
end

-----------------------------------------------------------------------
-- undoRenames(text, renames)
--
-- Puts the old names of a batch of renames back into the links of a text
--
-- Returns: the text, and the list of the renames it holds a link of
-----------------------------------------------------------------------
local function undoRenames(text, renames)
	local copy, used = text, {}
	for _, pair in ipairs(renames) do
		local changed, hit = ITAM.relinkText(copy, pair.to, pair.from)
		if hit then
			copy = changed
			table.insert(used, { from = pair.from, to = pair.to })
		end
	end
	return copy, used
end

-----------------------------------------------------------------------
-- moveSeals(renames, me)
--
-- The sealed pages that were themselves renamed: the seal, the
-- acknowledgements and the `reissued` records of the old name go to the
-- new one, unless the new name has a seal (then nothing moves). A page
-- whose text did not change gets its own record of that here, in the
-- same write.
--
-- Returns: the renames that moved an entry, by new name, and the list of
-- the pages that got their record
-----------------------------------------------------------------------
local function moveSeals(renames, me)
	local moved, intact = {}, {}
	for _, pair in ipairs(renames) do
		local old = readRecord(pair.from)
		if old.seal and not old.broken and not ITAM.sealOf(pair.to) then
			local text = diskText(pair.to)
			local same = text ~= nil and sha(text) == old.seal.sha256
			-- the new record first: a failure in between leaves a seal too many, never one too few
			changeRecord(pair.to, function(record)
				record.seal = old.seal
				-- what is left of an earlier page of the new name does not count for this one
				record.acks = old.acks
				for _, entry in ipairs(old.reissued) do table.insert(record.reissued, entry) end
				record.reissued = byTime(record.reissued)
				if same then
					addReissued(record, { page = pair.to, at = os.date("%Y-%m-%dT%H:%M:%S"), by = me and me.name, kind = "rename",
						was = old.seal.sha256, now = old.seal.sha256, renames = { { from = pair.from, to = pair.to } } })
				end
			end)
			changeRecord(pair.from, function(record) record.seal, record.acks, record.reissued = nil, {}, {} end)
			moved[pair.to] = pair
			if same then table.insert(intact, pair.to) end
		end
	end
	return moved, intact
end

-----------------------------------------------------------------------
-- mentions(text, name)
--
-- Whether a text links a page in a form relinkText does not rewrite, for
-- the notification only: a Markdown link, [[^page]], [[page$anchor]], a
-- link in a data block, or a link by the last part of the name
-----------------------------------------------------------------------
local function mentions(text, name)
	for _, form in ipairs({ { name, "[%[%^%(/]" }, { shortOf(name), "[%[%^%(]" } }) do
		local encoded = string.gsub(form[1], " ", "%%20")
		for _, needle in ipairs({ form[1], encoded }) do
			local from = 1
			while true do
				local first, last = string.find(text, needle, from, true)
				if not first then break end
				if first > 1 and string.match(string.sub(text, first - 1, first - 1), form[2])
					and string.match(string.sub(text, last + 1, last + 1), "[%]|#@%$%)%.]") then
					return true
				end
				from = last + 1
			end
		end
	end
	return false
end

-----------------------------------------------------------------------
-- sealRenamed(name, entry, renames, moved, me)
--
-- One page with a seal entry after a batch of renames. When its text does
-- not match the seal, the old names are put back into a copy; only a copy
-- that has the hash of the seal proves that the renames are the only
-- change. Then the votes cast on the copy are carried over (carryVotes),
-- the page is written, and after that sealed, with a record. A page that
-- is open in the editor and still shows the sealed text takes over the
-- new one first (editor.reloadPage, which is no change made by a person);
-- one with a change of its own that is not saved yet is not proven.
--
-- Returns: "sealed" (issued again), "left" (does not match, and the
-- renames concern it) or nil (nothing to do with the renames)
-----------------------------------------------------------------------
local function sealRenamed(name, entry, renames, moved, me)
	local text = diskText(name)
	if not text or sha(text) == entry.sha256 then return nil end
	local copy, used = undoRenames(text, renames)
	local isOpen = openPage() == name
	local shown = isOpen and sha(editor.getText())
	if sha(copy) ~= entry.sha256 or (isOpen and shown ~= entry.sha256 and shown ~= sha(text)) then
		if moved or #used > 0 then return "left" end
		for _, pair in ipairs(renames) do
			if mentions(text, pair.to) then return "left" end
		end
		return nil
	end
	if moved then
		local known = false
		for _, pair in ipairs(used) do
			if pair.from == moved.from then known = true end
		end
		if not known then table.insert(used, { from = moved.from, to = moved.to }) end
	end
	local after = carryVotes(copy, text)
	if after ~= text then space.writePage(name, after) end
	if isOpen then editor.reloadPage() end
	doSeal(nil, name, me, { text = after, kind = "rename", was = entry.sha256, renames = used })
	return "sealed"
end

-----------------------------------------------------------------------
-- ITAM.renamed(files, opts)
--
-- After a rename made in SilverBullet (`files`: the data of file:renamed)
-- moves the seals of renamed pages (moveSeals) and seals every page again
-- whose only change is the rewritten link (sealRenamed). Without a
-- workflow in use it does nothing. opts.me overrides identity.own().
-- It never raises an error: a page that fails stays *changed*. One
-- notification names the pages sealed again, those whose seal only moved
-- with them, and those left changed.
--
-- Returns: { sealed, moved, left }, lists of page names, and the error if the
-- work as a whole failed
-----------------------------------------------------------------------
function ITAM.renamed(files, opts)
	local result = { sealed = {}, moved = {}, left = {} }
	if not active then return result end
	local ok, err = pcall(function()
		local renames = pagePairs(files)
		if #renames == 0 or next(readSeals().pages) == nil then return end
		local me = opts and opts.me or identity.own()
		local worked, why = exclusively(function()
			local moved, intact = moveSeals(renames, me)
			result.moved = intact
			local pages = readSeals().pages
			for _, name in ipairs(sortedKeys(pages)) do
				local done, outcome = pcall(sealRenamed, name, pages[name], renames, moved[name], me)
				if not done then
					print("ITAM: " .. name .. " was not sealed again: " .. tostring(outcome))
					outcome = "left"
				end
				if outcome then table.insert(result[outcome], name) end
			end
		end, true)
		if not worked then error(why) end
	end)
	local message = {}
	if #result.sealed > 0 then table.insert(message, "sealed again after the rename: " .. table.concat(result.sealed, ", ")) end
	if #result.moved > 0 then table.insert(message, "the seal moved with the page: " .. table.concat(result.moved, ", ")) end
	if #result.left > 0 then table.insert(message, "changed since sealed: " .. table.concat(result.left, ", ")) end
	if not ok then
		table.insert(message, "the seals were not all looked at after the rename (" .. tostring(err)
			.. "); the detection page lists what changed")
	end
	if #message > 0 then
		pcall(editor.flashNotification, "ITAM: " .. table.concat(message, "; "),
			(#result.left > 0 or not ok) and "error" or "info")
	end
	if not ok then return result, tostring(err) end
	return result
end

-----------------------------------------------------------------------
-- ITAM.drReissue(name, opts)
--
-- Issues the seal of one page again, over its text as it is now: for a
-- person who has looked at the change. The votes are not carried over:
-- nobody proved what changed. Adds a record of the kind "manual".
-- opts.me overrides identity.own(). It does not ask
-- (ITAM.drReissueAsking does).
--
-- Returns: true, or false and the reason
-----------------------------------------------------------------------
function ITAM.drReissue(name, opts)
	if not active then return false, "no workflow is in use" end
	local me = opts and opts.me or identity.own()
	-- the checks are made inside, so that what they saw is what is sealed
	local ok, refused = exclusively(function()
		local text = readText(name)
		if not text then return "the page " .. tostring(name) .. " does not exist" end
		local entry = ITAM.sealOf(name)
		if not entry then return name .. " has no seal" end
		local state = parseFrontmatter(text).status
		if not stateOf(state).sealed then return name .. " is in state " .. tostring(state) .. ", which is not sealed" end
		if sha(text) == entry.sha256 then return name .. " matches its seal" end
		doSeal(nil, name, me, { text = text, kind = "manual", was = entry.sha256 })
		return nil
	end)
	if not ok or refused then return false, tostring(refused) end
	return true
end

-----------------------------------------------------------------------
-- The engine
-----------------------------------------------------------------------

local CHANGED = "ITAM: the page changed while the run started"

-----------------------------------------------------------------------
-- beforeWrite(run, name)
--
-- Called before every write of a run. The first one re-reads the page
-- the run started from and compares it with the hash it started from:
-- a page that changed since stops the attempt (CHANGED). Seals of an
-- older ITAM are moved first (migrateSeals).
-----------------------------------------------------------------------
local function beforeWrite(run)
	if run.wrote then return end
	if run.opts.beforeFirstWrite and not run.hooked then
		run.hooked = true
		run.opts.beforeFirstWrite()
	end
	migrateSeals()
	local now = readText(run.page0)
	if now == nil or sha(now) ~= run.startHash then error(CHANGED) end
	run.wrote = true
end

-----------------------------------------------------------------------
-- journalPage(run, name, text)
--
-- Records what a page holds now (its text, or that it does not exist)
-- and the hash of what the run is about to write (nil: it deletes it)
-----------------------------------------------------------------------
local function journalPage(run, name, text)
	local old = readText(name)
	journaled(run, { kind = "page", name = name, existed = old ~= nil, old = old, new = text and sha(text) or "deleted" })
end

-----------------------------------------------------------------------
-- makeCtx(run, transition)
--
-- The context of a transition: page, text, fm, from, to, transition,
-- me, config, the helpers read, write, delete, seal, unseal,
-- setFrontmatter, and refresh (re-reads page, text and fm)
-----------------------------------------------------------------------
local function makeCtx(run, transition)
	local ctx = {
		original = run.page0, page = run.page, startText = run.startText,
		from = transition.from, to = transition.to, transition = transition,
		me = run.me, config = ITAM.config(),
	}
	function ctx.read(name)
		return readText(name or ctx.page)
	end
	function ctx.refresh()
		ctx.text = ctx.page and readText(ctx.page) or ""
		ctx.fm = parseFrontmatter(ctx.text)
	end
	function ctx.write(name, text)
		beforeWrite(run)
		journalPage(run, name, text)
		writeText(name, text)
	end
	function ctx.delete(name)
		beforeWrite(run)
		journalPage(run, name)
		-- the editor must not hold the page when it goes: its autosave would write it back
		if openPage() == name and ITAM.leave then pcall(ITAM.leave, name, ctx.leaveTo) end
		removePage(name)
		if ITAM.sealOf(name) then setSeal(run, name, nil) end
	end
	function ctx.seal(name)
		beforeWrite(run)
		doSeal(run, name, ctx.me)
	end
	-- the next id: counted in the page `dr.seals` (journaled), because the index lags behind a run
	function ctx.nextId()
		beforeWrite(run)
		local id = ITAM.drNextId()
		local counted = readRoot().nextId
		if counted and counted > id then id = counted end
		journaled(run, { kind = "nextId", existed = counted ~= nil, old = counted, new = id + 1 })
		writeRoot(id + 1)
		return id
	end
	function ctx.unseal(name)
		beforeWrite(run)
		if ITAM.sealOf(name) then setSeal(run, name, nil) end
	end
	function ctx.setFrontmatter(name, changes, removed)
		local text = readText(name)
		if not text then error("cannot change " .. name .. ": the page does not exist") end
		ctx.write(name, ITAM.setFrontmatter(text, changes, removed))
		if name == ctx.page then ctx.refresh() end
	end
	ctx.refresh()
	return ctx
end

-----------------------------------------------------------------------
-- holds(ctx, conditions)
--
-- Whether every condition holds; the reason of the first that does not
-----------------------------------------------------------------------
local function holds(ctx, conditions)
	for _, condition in ipairs(conditions or {}) do
		ctx.refresh()
		local ok, reason = condition(ctx)
		if not ok then return false, reason or "a condition does not hold" end
	end
	return true
end

-----------------------------------------------------------------------
-- evaluate(ctx, conditions)
--
-- Every condition, without stopping at the first that fails (for the bar).
--
-- Returns: { ok, reason (of the first that fails), hidden (a failing
-- condition says `person`), offer (of the first failing one that has one) }
-----------------------------------------------------------------------
local function evaluate(ctx, conditions)
	local result = { ok = true, hidden = false }
	for _, condition in ipairs(conditions or {}) do
		ctx.refresh()
		local ok, reason, info = condition(ctx)
		if not ok then
			result.ok = false
			if result.reason == nil then result.reason = reason or "a condition does not hold" end
			if type(info) == "table" then
				if info.person then result.hidden = true end
				if result.offer == nil and type(info.offer) == "table" then result.offer = info.offer end
			end
		end
	end
	return result
end

-----------------------------------------------------------------------
-- perform(run, transition)
--
-- Runs the actions of a transition, then sets the status to its target
-- (unless an action did) and seals or unseals the page as the target
-- state says. Errors propagate.
-----------------------------------------------------------------------
local function perform(run, transition)
	local ctx = makeCtx(run, transition)
	for _, action in ipairs(transition.actions or {}) do
		ctx.refresh()
		action(ctx)
	end
	if transition.to ~= nil and ctx.page then
		if transition.to ~= transition.from and readText(ctx.page) ~= nil then
			local fm = parseFrontmatter(readText(ctx.page))
			if fm.status ~= transition.to then ctx.setFrontmatter(ctx.page, { status = transition.to }) end
		end
		if stateOf(transition.to).sealed then ctx.seal(ctx.page) else ctx.unseal(ctx.page) end
	end
	run.page = ctx.page
	run.state = transition.to
	run.steps = run.steps or {}
	table.insert(run.steps, transition.name)
end

-----------------------------------------------------------------------
-- attempt(run, transition)
--
-- One attempt of a run: the manual transition, then the automatic ones.
--
-- Returns: "ok", "refused" with the reason, "changed", or "failed" with
-- the error; a failure rewinds the journal first
-----------------------------------------------------------------------
local function attempt(run, transition)
	local ctx = makeCtx(run, transition)
	local ok, reason = holds(ctx, transition.when)
	if not ok then return "refused", reason end
	local ran, err = pcall(function()
		perform(run, transition)
		while run.state ~= nil and run.page ~= nil do
			local fired = nil
			for _, candidate in ipairs(active.transitions) do
				if fired == nil and candidate.auto and candidate.from == run.state then
					local autoCtx = makeCtx(run, candidate)
					if holds(autoCtx, candidate.when) then fired = candidate end
				end
			end
			if not fired then break end
			if fired.to ~= nil and run.entered[fired.to] then
				error("the automatic transition " .. fired.name .. " would enter " .. fired.to .. " a second time")
			end
			if fired.to ~= nil then run.entered[fired.to] = true end
			perform(run, fired)
		end
		-- opts.carry: the change goes into the page the run ends on, inside the run, so that a
		-- failure here rewinds everything
		if run.opts.carry and run.page ~= nil then
			local carryCtx = makeCtx(run, transition)
			local draft = readText(run.page)
			if draft == nil then error("cannot carry the change over: " .. run.page .. " does not exist") end
			carryCtx.write(run.page, ITAM.carryText(draft, run.opts.carry.base, run.opts.carry.changed))
			if stateOf(run.state).sealed then carryCtx.seal(run.page) end
		end
	end)
	if ran then
		if run.journal then dropBlock(runPage(run.id), "The journal of a run.", { run = run.id }) end
		return "ok"
	end
	local message = tostring(err)
	if run.journal then ITAM.rewind(run.id, true) end
	if string.find(message, CHANGED, 1, true) then return "changed" end
	return "failed", message
end

-----------------------------------------------------------------------
-- ITAM.labelOf(transitionName)
--
-- The text people see for a transition of the workflow in use: its
-- `label`, else its name (the id). A name that is not there is its own
-- text.
-----------------------------------------------------------------------
function ITAM.labelOf(transitionName)
	if active then
		for _, t in ipairs(active.transitions) do
			if t.name == transitionName then return t.label or t.name end
		end
	end
	return transitionName
end

-----------------------------------------------------------------------
-- ITAM.genericQuestion(transitionName, page)
--
-- The question of a transition that has none of its own:
-- `<label> "<page>"?` (also the label of the confirmation picker); a
-- transition without a `label` is shown by its name
-----------------------------------------------------------------------
function ITAM.genericQuestion(transitionName, page)
	return ITAM.labelOf(transitionName) .." \"" .. shortOf(page) .. "\"?"
end

-----------------------------------------------------------------------
-- questionOf(ctx, transition)
--
-- What the person is asked before a manual transition whose conditions
-- hold (`confirm`): true is the generic question, a string the question,
-- a function its result (one that fails asks the generic question). A
-- destructive transition always asks: without a question of its own (no
-- `confirm`, a function returning nil) it is the generic one.
--
-- Returns: the question, or nil for no question
-----------------------------------------------------------------------
local function questionOf(ctx, transition)
	local destructive = transition.destructive == true
	local confirm = transition.confirm
	local generic = ITAM.genericQuestion(transition.name, ctx.page)
	if not confirm then return destructive and generic or nil end
	if confirm == true then return generic end
	if type(confirm) == "string" then return confirm end
	ctx.refresh()
	local called, question = pcall(confirm, ctx)
	if not called then return generic end
	if type(question) == "string" and question ~= "" then return question end
	return destructive and generic or nil
end

-----------------------------------------------------------------------
-- ITAM.available(name)
--
-- The manual transitions from the state of a page, for the bar and the
-- commands: a list of { name, label, to, ok, reason, hidden, offer, asOffer,
-- destructive, question }; `asOffer`: a blocked entry that is the button
-- of its offer (the first of those offering the same page); `ok` false with the reason of the first condition that does
-- not hold. All conditions are evaluated: `hidden` when a failing one is
-- about the person (see ITAM.cond), `offer` { name, page } what a failing
-- one offers instead. An `ok` entry carries `question`, what is asked
-- before it runs (nil for none; see questionOf), so the conditions are
-- evaluated once per click. Nothing is written.
-----------------------------------------------------------------------
function ITAM.available(name, opts)
	opts = opts or {}
	local list = {}
	if not active then return list end
	local text = readText(name)
	if not text then return list end
	local state = parseFrontmatter(text).status
	local run = { page0 = name, page = name, startText = text, me = opts.me or identity.own(), opts = {}, entered = {} }
	for _, t in ipairs(active.transitions) do
		if not t.auto and t.from == state then
			local ctx = makeCtx(run, t)
			local result = evaluate(ctx, t.when)
			table.insert(list, { name = t.name, label = t.label or t.name, to = t.to, ok = result.ok, reason = result.reason,
				hidden = result.hidden, offer = result.offer, destructive = t.destructive == true,
				question = result.ok and questionOf(ctx, t) or nil })
		end
	end
	-- a blocked transition with an offer is drawn as the offer's button (its click opens the
	-- offer's page); of several offering the same page only the first is
	local seen = {}
	for _, entry in ipairs(list) do
		if not entry.ok and not entry.hidden and entry.offer and not seen[entry.offer.page] then
			seen[entry.offer.page] = true
			entry.asOffer = true
		end
	end
	return list
end

-----------------------------------------------------------------------
-- ITAM.leave(name, to)
--
-- Called before a run deletes the page open in the editor: the editor
-- goes to `to` (the page the run moves it to), else the decisions index
-- page, else the index, so that its autosave does not write the page
-- back. Replaceable (test/workflow.sh).
-----------------------------------------------------------------------
function ITAM.leave(name, to)
	local target = to or ITAM.config().dr.tagPage or "index"
	if target == name then target = "index" end
	editor.navigate(target)
end

-----------------------------------------------------------------------
-- ITAM.run(name, transitionName, opts)
--
-- Runs a manual transition of the workflow on a page and the automatic
-- ones that follow. opts.me overrides identity.own() and
-- opts.beforeFirstWrite is called once before the first write (both for
-- the tests). opts.carry = { base, changed } carries a change into the
-- page the run ends on (ITAM.carryText), inside the run, so that a
-- failure rewinds it with everything else (ITAM.newVersion).
--
-- A condition that does not hold refuses the run before anything is
-- written; a failing action rewinds everything the run wrote; a page
-- that changed between the read and the first write makes the run
-- start once more on the new text, then give up.
--
-- Returns: true, the names of the transitions that ran and the name of
-- the page the run ended on (nil when the page left the lifecycle), or
-- false and the reason
-----------------------------------------------------------------------
function ITAM.run(name, transitionName, opts)
	if not active then return false, "no workflow is in use" end
	opts = opts or {}
	if ITAM.running then return false, "another run is going" end
	ITAM.running = true
	local result, detail, finalPage
	for round = 1, 2 do
		local text = readText(name)
		if not text then
			result, detail = "refused", "the page " .. name .. " does not exist"
			break
		end
		local state = parseFrontmatter(text).status
		local transition = nil
		for _, t in ipairs(active.transitions) do
			if transition == nil and not t.auto and t.name == transitionName and t.from == state then transition = t end
		end
		if not transition then
			result, detail = "refused", transitionName .. " is not available in state " .. tostring(state)
			break
		end
		local run = {
			id = os.time() .. "-" .. math.random(100000, 999999), page0 = name, page = name, startText = text, startHash = sha(text),
			me = opts.me or identity.own(), opts = opts, wrote = false, state = state, entered = { [state] = true },
		}
		local ok, pcalled, reason = pcall(attempt, run, transition)
		if not ok then
			result, detail = "failed", tostring(pcalled)
			break
		end
		result, detail = pcalled, reason
		if result == "ok" then detail, finalPage = run.steps, run.page end
		if result ~= "changed" then break end
	end
	ITAM.running = false
	-- the bar draws itself again
	pcall(event.dispatch, "itam:refresh", {})
	if result == "ok" then
		-- the editor keeps the text of the open page it compares changes with (bar.lua)
		if ITAM.onRun then pcall(ITAM.onRun, name, finalPage) end
		return true, detail, finalPage
	end
	if result == "changed" then return false, "the page changed while the transition ran; try again" end
	return false, detail
end

-----------------------------------------------------------------------
-- What the editor (bar.lua) needs to know about the conditions
--
-- The factories of the conditions that name a role remember it, so that
-- the bar can show the people of a role and how many of them have voted
-- without naming a role itself. A list of { function, info }, searched
-- with ==.
-----------------------------------------------------------------------
ITAM.condInfo = {}

local function infoOf(fn)
	for _, entry in ipairs(ITAM.condInfo) do
		if entry[1] == fn then return entry[2] end
	end
	return nil
end

-- "name(a, b)": the label of a condition or action in the diagram and on the detection page
local function labelOf(name, ...)
	local parts = {}
	for i = 1, select("#", ...) do
		local value = select(i, ...)
		if value ~= nil and type(value) ~= "table" then table.insert(parts, tostring(value)) end
	end
	if #parts == 0 then return name end
	return name .. "(" .. table.concat(parts, ", ") .. ")"
end

local function describe(name, makeInfo)
	local make = ITAM.cond[name]
	ITAM.cond[name] = function(...)
		local fn = make(...)
		local info = makeInfo(...)
		info.label = info.label or labelOf(name, ...)
		table.insert(ITAM.condInfo, { fn, info })
		return fn
	end
end
describe("isIn", function(role) return { role = role } end)
describe("isOwnerOr", function(role) return { role = role } end)
describe("hasRole", function(role) return { role = role } end)
describe("anyVote", function(kind) return { vote = kind } end)
describe("allVoted", function(role) return { role = role or "deciders", votes = true, label = labelOf("allVoted", role or "deciders") } end)
describe("quorum", function(kind, role) return { role = role or "deciders", votes = true, vote = kind, label = labelOf("quorum", kind, role or "deciders") } end)
describe("majority", function(kind, role) return { role = role or "deciders", votes = true, vote = kind, label = labelOf("majority", kind, role or "deciders") } end)

-- all, any and none: the conditions they combine are their children, so that
-- the roles and votes inside them are found (ITAM.infosOf) and the label names them
-----------------------------------------------------------------------
-- combinatorInfo(name)
--
-- The describer of a combinator: its conditions are the children and
-- its label names them.
-----------------------------------------------------------------------
local function combinatorInfo(name)
	return function(...)
		local children, labels = {}, {}
		for i = 1, select("#", ...) do
			local arg = select(i, ...)
			if type(arg) == "function" then
				table.insert(children, arg)
				table.insert(labels, ITAM.conditionLabel(arg))
			end
		end
		return { children = children, label = name .. "(" .. table.concat(labels, ", ") .. ")" }
	end
end
describe("all", combinatorInfo("all"))
describe("any", combinatorInfo("any"))
describe("none", combinatorInfo("none"))

-----------------------------------------------------------------------
-- ITAM.infosOf(conditions)
--
-- The descriptions of the conditions that have one, those inside all,
-- any and none included (the combinator itself is not listed)
-----------------------------------------------------------------------
function ITAM.infosOf(conditions)
	local infos = {}
	local function walk(list)
		for _, condition in ipairs(list or {}) do
			local info = infoOf(condition)
			if info and info.children then
				walk(info.children)
			elseif info then
				table.insert(infos, info)
			end
		end
	end
	walk(conditions)
	return infos
end

-----------------------------------------------------------------------
-- ITAM.actionInfo
--
-- Like condInfo, for the actions with arguments: { function, info } with
-- the label, the role they name (requestVotes, resolve, inform) and the
-- state they put a page in besides the one the transition goes to
-- (`reaches`: archiveSelf, archiveCurrent)
-----------------------------------------------------------------------
ITAM.actionInfo = {}

local function describeAction(name, makeInfo)
	local make = ITAM.actions[name]
	ITAM.actions[name] = function(...)
		local fn = make(...)
		local info = makeInfo(...)
		info.kind = name
		info.label = info.label or labelOf(name, ...)
		table.insert(ITAM.actionInfo, { fn, info })
		return fn
	end
end
describeAction("requestVotes", function(role) return { role = role or "deciders", label = labelOf("requestVotes", role or "deciders") } end)
describeAction("resolve", function(role) return { role = role } end)
describeAction("vote", function(kind) return { vote = kind } end)
describeAction("deleteDraft", function(opts)
	return { label = (opts and opts.rounds) and "deleteDraft(rounds)" or "deleteDraft" }
end)
describeAction("archiveSelf", function(folder, status) return { folder = folder, reaches = status } end)
describeAction("archiveCurrent", function(folder, status) return { folder = folder, reaches = status } end)
describeAction("moveTo", function(folder) return { folder = folder, label = labelOf("moveTo", folder) } end)
describeAction("copyToDraft", function(folder) return { folder = folder } end)
table.insert(ITAM.actionInfo, { ITAM.actions.clearVotes, { kind = "clearVotes", label = "clearVotes" } })
describeAction("inform", function(role) return { role = role or "informed", label = labelOf("inform", role or "informed") } end)
table.insert(ITAM.actionInfo, { ITAM.actions.assignId, { kind = "assignId", label = "assignId", assignsId = true } })

-----------------------------------------------------------------------
-- ITAM.assigningId(fn)
--
-- Marks an action of the space as one that assigns the `id` (it calls
-- ITAM.actions.assignId, or sets the id itself), so that a workflow
-- using it starts its drafts without one (ITAM.drAssignsId). A function
-- cannot be looked into: without the mark the template New Decision
-- would fill in a number that the run never handed out.
--
-- Marking a function twice adds nothing; a function that already has an
-- entry (an action made by a factory, such as moveTo) keeps it and its
-- kind, and gets `assignsId`. Anything but a function is an error.
--
-- Returns: fn
-----------------------------------------------------------------------
function ITAM.assigningId(fn)
	if type(fn) ~= "function" then error("ITAM.assigningId: a function is expected, got " .. type(fn)) end
	local info = ITAM.infoOfAction(fn)
	if info then
		info.assignsId = true
	else
		table.insert(ITAM.actionInfo, { fn, { kind = "assignId", assignsId = true } })
	end
	return fn
end

-----------------------------------------------------------------------
-- ITAM.conditionLabel(fn), ITAM.actionLabel(fn), ITAM.infoOfAction(fn)
--
-- The name of a condition or action as written in a configuration:
-- "quorum(approve, deciders)", "notYetVoted"; a function that is none of
-- the built-ins is "custom"
-----------------------------------------------------------------------
function ITAM.conditionLabel(fn)
	local info = infoOf(fn)
	if info and info.label then return info.label end
	for key, value in pairs(ITAM.cond) do
		if value == fn then return key end
	end
	return "custom"
end

function ITAM.infoOfAction(fn)
	for _, entry in ipairs(ITAM.actionInfo) do
		if entry[1] == fn then return entry[2] end
	end
	return nil
end

function ITAM.actionLabel(fn)
	local info = ITAM.infoOfAction(fn)
	if info and info.label then return info.label end
	for key, value in pairs(ITAM.actions) do
		if value == fn then return key end
	end
	return "custom"
end

-----------------------------------------------------------------------
-- ITAM.rolesOf()
--
-- The roles the conditions of the workflow name, in order of first use
-----------------------------------------------------------------------
function ITAM.rolesOf()
	local roles = {}
	if not active then return roles end
	for _, t in ipairs(active.transitions) do
		for _, info in ipairs(ITAM.infosOf(t.when)) do
			if info.role and not contains(roles, info.role) then table.insert(roles, info.role) end
		end
	end
	return roles
end

-----------------------------------------------------------------------
-- ITAM.progress(name)
--
-- The votes so far on a page: the first automatic transition from its
-- state with a condition that counts votes (quorum, majority, allVoted)
-- says the role; the people of that role who have a vote on this
-- version and text are counted.
--
-- Returns: { role, vote, done, of, text = "2 of 3" }, or nil
-----------------------------------------------------------------------
function ITAM.progress(name)
	if not active then return nil end
	local text = readText(name)
	if not text then return nil end
	local fm = parseFrontmatter(text)
	for _, t in ipairs(active.transitions) do
		if t.auto and t.from == fm.status then
			for _, info in ipairs(ITAM.infosOf(t.when)) do
				if info.votes then
					local people, votes, done = identities(fm[info.role]), validVotes(fm, text), 0
					for _, person in ipairs(people) do
						if votedBy(votes, person) then done = done + 1 end
					end
					return { role = info.role, vote = info.vote, done = done, of = #people, text = done .. " of " .. #people }
				end
			end
		end
	end
	return nil
end

-----------------------------------------------------------------------
-- New versions of a decision, without a workflow
--
-- ITAM.newVersion(page, options) archives the version in force as a copy
-- and raises `version` of the page, whose name never changes.
-- ITAM.versionPlan(page, oldText, newText) says what such a step would
-- do (the Proposals library asks before it applies a proposal). The
-- archive folder is `dr.archive` (every version of every decision), or
-- else the subfolder `Archive` of the folder of the decision.
-----------------------------------------------------------------------

-----------------------------------------------------------------------
-- ITAM.archiveFolder(page)
--
-- The folder the versions of a decision are archived in, with a
-- trailing "/": the configured `dr.archive`, or else `Archive/` in the
-- folder of the page (`Archive/` at the top level)
-----------------------------------------------------------------------
function ITAM.archiveFolder(page)
	local set = ITAM.config().dr.archive
	if type(set) == "string" and set ~= "" then
		if string.sub(set, -1) ~= "/" then set = set .. "/" end
		return set
	end
	return folderOf(page) .. "Archive/"
end

-----------------------------------------------------------------------
-- ITAM.isArchived(page, fm)
--
-- Whether a page counts as an archived version: `status: superseded`,
-- or it lies in its archive folder (with `dr.archive` inside that
-- folder; without, its own folder is an `Archive` subfolder)
-----------------------------------------------------------------------
function ITAM.isArchived(page, fm)
	if fm and fm.status == "superseded" then return true end
	local set = ITAM.config().dr.archive
	if type(set) == "string" and set ~= "" then
		local folder = ITAM.archiveFolder(page)
		return string.sub(page, 1, #folder) == folder
	end
	local folder = folderOf(page)
	return folder == "Archive/" or string.sub(folder, -9) == "/Archive/"
end

-----------------------------------------------------------------------
-- archiveName(page, n)
--
-- "<archive folder>/<last part of the name> v<n>"
-----------------------------------------------------------------------
local function archiveName(page, n)
	return ITAM.archiveFolder(page) .. shortOf(page) .. " v" .. tostring(n)
end

-----------------------------------------------------------------------
-- isEarlierVersion(page, link)
--
-- Whether a `supersedes` link points to an earlier version of the same
-- decision: "<archive folder>/<last part of the name> v<k>"
-----------------------------------------------------------------------
local function isEarlierVersion(page, link)
	local target = ITAM.unlink(link)
	if type(target) ~= "string" then return false end
	local prefix = ITAM.archiveFolder(page) .. shortOf(page) .. " v"
	return string.sub(target, 1, #prefix) == prefix and string.match(string.sub(target, #prefix + 1), "^%d+$") ~= nil
end

-----------------------------------------------------------------------
-- ITAM.unloadedRefusal(page)
--
-- Called when this client has no workflow configured: the reason when
-- the page has a seal below the seals page (which every client reads,
-- whatever its configuration). Two causes cannot be told apart: another
-- client has put a workflow in use that this one has not loaded, or the
-- workflow was removed on purpose. The reason names both and a way out
-- for each; nil when the page has no entry
--
-- Returns: reason or nil
-----------------------------------------------------------------------
function ITAM.unloadedRefusal(page)
	if ITAM.sealOf(page) == nil then return nil end
	return page .. " is sealed, but this client has no decision workflow in use (dr.workflow). "
		.. "If other clients use a workflow that this one has not loaded: run System: Reload and Space: Reindex, then try again. "
		.. "If the workflow was removed on purpose: remove the entry of " .. page
		.. " with Remove on the detection page (ITAM.views.drChanged), then try again"
end

-----------------------------------------------------------------------
-- versionRefusal(page, text)
--
-- Why a page gets no new version, nil when it may: not a decision, an
-- archived version, or a workflow in use (it makes the versions)
-----------------------------------------------------------------------
local function versionRefusal(page, fm)
	if not ITAM.hasTag(fm, "dr") then return page .. " is not a decision (tag dr)" end
	if ITAM.isArchived(page, fm) then return page .. " is an archived version: archived versions are not edited" end
	if ITAM.config().dr.workflow ~= nil then return "versions are made by the workflow (dr.workflow is set)" end
	return ITAM.unloadedRefusal(page)
end

-----------------------------------------------------------------------
-- copyOf(text)
--
-- The archive copy of a page text: the text with `status: superseded`
-----------------------------------------------------------------------
local function copyOf(text)
	return ITAM.setFrontmatter(text, { status = "superseded" })
end

-----------------------------------------------------------------------
-- takenBy(name, copy)
--
-- The message when the page `name` exists with another text than `copy`
-----------------------------------------------------------------------
local function takenBy(name, copy)
	local existing = readText(name)
	if existing ~= nil and normalise(existing) ~= normalise(copy) then
		return "the archive name " .. name .. " is taken by another page"
	end
	return nil
end

-----------------------------------------------------------------------
-- sameValue(a, b)
--
-- Whether two frontmatter values are the same
-----------------------------------------------------------------------
local function sameValue(a, b)
	return yaml.stringify({ v = a }) == yaml.stringify({ v = b })
end

local LIFECYCLE_OWNS = "the workflow sets status, version and approvals"

-----------------------------------------------------------------------
-- workflowPlan(page, oldText, newText, opts)
--
-- ITAM.versionPlan with a workflow in use: see there.
-----------------------------------------------------------------------
local function workflowPlan(page, oldText, newText, opts)
	local oldFm, newFm = parseFrontmatter(oldText), parseFrontmatter(newText)
	local state = oldFm.status
	if state == nil or active.states[state] == nil then
		return { refuse = page .. " has status " .. tostring(state) .. ", which is not a state of the workflow" }
	end
	local from = versionOf(oldFm)
	if not stateOf(state).sealed then
		-- a draft is edited in place: the lifecycle fields are the workflow's
		if not sameValue(oldFm.status, newFm.status) or not sameValue(oldFm.version, newFm.version)
			or not sameValue(oldFm.approvals, newFm.approvals) then
			return { refuse = LIFECYCLE_OWNS }
		end
		return nil
	end
	if ITAM.sealState(page) ~= "sealed" then
		return { refuse = page .. " is " .. state .. " but its seal does not match its text: there is no verified text to start a draft from (see the detection page)" }
	end
	local transition = ITAM.bar.draftMaking(oldText)
	if not transition then
		return { refuse = page .. " is " .. state .. ": the workflow makes no draft from it" }
	end
	local entry = nil
	for _, candidate in ipairs(ITAM.available(page, { me = opts.me })) do
		if candidate.name == transition.name then entry = candidate end
	end
	if not entry then return { refuse = transition.name .. " is not available in state " .. state } end
	if not entry.ok then return { refuse = entry.reason } end
	-- what the text may change: not the state, not the approvals, a version that is n or n+1
	local to = newFm.version
	local versionOk = to == nil and from == 1 and oldFm.version == nil
	if to ~= nil then
		to = tonumber(to)
		versionOk = to == from or to == from + 1
	end
	if not versionOk or not sameValue(oldFm.status, newFm.status) or not sameValue(oldFm.approvals, newFm.approvals) then
		return { refuse = LIFECYCLE_OWNS }
	end
	local draft = nil
	for _, action in ipairs(transition.actions or {}) do
		local info = ITAM.infoOfAction(action)
		if info and info.kind == "copyToDraft" and draft == nil then draft = info.folder .. shortOf(page) end
	end
	local base = ITAM.setFrontmatter(oldText, { status = transition.to }, { "approvals" })
	base = ITAM.setFrontmatter(base, { version = from + 1 })
	return {
		transition = transition.name, label = transition.label or transition.name, from = from, to = from + 1,
		draft = draft, question = entry.question, text = ITAM.carryText(base, oldText, newText),
	}
end

-----------------------------------------------------------------------
-- ITAM.versionPlan(page, oldText, newText, opts)
--
-- What a new version would do, decided on the page as it is (`oldText`)
-- and the text that would be written (`newText`). opts.me overrides
-- identity.own() (for the conditions of the workflow).
--
-- Without a workflow: nil (no step), { from, to, archive } or
-- { refuse = reason }.
--
-- With a workflow in use (nothing is written):
--   * not a decision (tag dr): nil
--   * dr.workflow set but refused: { refuse }
--   * a state that is not sealed (a draft): nil (written in place), or
--     { refuse } when the texts differ in status, version or approvals
--   * a sealed state whose seal does not hold, with no draft-making
--     transition (ITAM.bar.draftMaking), or whose transition has a
--     failing condition: { refuse = reason }
--   * otherwise { transition, label, from, to, draft, question, text }:
--     the draft-making transition, the versions, the name of the draft
--     (nil when an action of the space's own makes it), the question of
--     the transition and the text the draft gets (the change carried
--     over by ITAM.carryText on top of what the run sets); a `newText`
--     that changes status or approvals, or a version other than n or
--     n+1, is refused
-----------------------------------------------------------------------
function ITAM.versionPlan(page, oldText, newText, opts)
	opts = opts or {}
	local oldFm, newFm = parseFrontmatter(oldText), parseFrontmatter(newText)
	if not ITAM.hasTag(oldFm, "dr") then return nil end
	if ITAM.config().dr.workflow ~= nil then
		if not active then
			return { refuse = "the decision workflow is refused: see the detection page" }
		end
		return workflowPlan(page, oldText, newText, opts)
	end
	if ITAM.isArchived(page, oldFm) then
		return { refuse = page .. " is an archived version: archived versions are not edited" }
	end
	local unloaded = ITAM.unloadedRefusal(page)
	if unloaded then return { refuse = unloaded } end
	local from = versionOf(oldFm)
	local to = newFm.version
	if to == nil then
		if from > 1 then return { refuse = "version of " .. page .. " is removed: it is " .. from } end
		return nil
	end
	to = tonumber(to)
	if to == nil then return { refuse = "version of " .. page .. " is not a number" } end
	if to == from then return nil end
	if to < from then return { refuse = "version of " .. page .. " is lowered from " .. from .. " to " .. to } end
	if to > from + 1 then return { refuse = "version of " .. page .. " is raised by more than one: raise it by one" } end
	local archive = archiveName(page, from)
	local taken = takenBy(archive, copyOf(oldText))
	if taken then return { refuse = taken } end
	return { from = from, to = to, archive = archive }
end

-----------------------------------------------------------------------
-- ITAM.newVersion(page, options)
--
-- Archives the page as "<archive folder>/<name> v<n>" (the text with
-- `status: superseded`, written first) and raises the page to version
-- n+1: `date` today and `supersedes` without the links to earlier
-- versions of this decision, plus a link to the copy. With
-- options.text the page gets that text (its `version` must be n+1)
-- instead of its current one, in one write. A copy that exists with
-- the same text is reused; with another text the step refuses. When the
-- update of the page fails, the copy stays and a rerun finishes.
--
-- With a workflow in use (dr.workflow set) it decides again with
-- ITAM.versionPlan on the page as it is: no plan (a draft) is
-- `nil, "no new version: write the page"`, a refusal is `nil, reason`,
-- and a plan runs its transition through ITAM.run (opts.me is
-- options.me; its `confirm` is not asked), the change going into the
-- draft inside the same run. Nothing is written when anything fails.
--
-- Returns: the name of the archive page (the page the run ends on with
-- a workflow), or nil and the reason
-----------------------------------------------------------------------
function ITAM.newVersion(page, options)
	options = options or {}
	local text = ITAM.io.read(page)
	if text == nil then return nil, page .. " does not exist" end
	local fm = parseFrontmatter(text)
	if ITAM.config().dr.workflow ~= nil and ITAM.hasTag(fm, "dr") then
		-- with a workflow: the draft-making transition runs, the change goes into the draft in the same run
		local changed = options.text or text
		local plan = ITAM.versionPlan(page, text, changed, options)
		if plan == nil then return nil, "no new version: write the page" end
		if plan.refuse then return nil, plan.refuse end
		local ok, detail, final = ITAM.run(page, plan.transition, {
			me = options.me, carry = { base = text, changed = changed },
		})
		if not ok then return nil, detail end
		return final or page
	end
	local refusal = versionRefusal(page, fm)
	if refusal then return nil, refusal end
	local n = versionOf(fm)
	local archive = archiveName(page, n)
	local copy = copyOf(text)
	local taken = takenBy(archive, copy)
	if taken then return nil, taken end
	local base = text
	if options.text ~= nil then
		base = options.text
		if versionOf(parseFrontmatter(base)) ~= n + 1 or parseFrontmatter(base).version == nil then
			return nil, "the text given for " .. page .. " must have version " .. (n + 1)
		end
	end
	local links = {}
	for _, link in ipairs(ITAM.list(parseFrontmatter(base).supersedes)) do
		if not isEarlierVersion(page, link) then table.insert(links, link) end
	end
	table.insert(links, "[[" .. archive .. "]]")
	local updated = ITAM.setFrontmatter(base, { version = n + 1, date = os.date("%Y-%m-%d"), supersedes = links })
	if readText(archive) == nil then
		local ok, err = pcall(ITAM.io.write, archive, copy)
		if not ok then return nil, "the copy " .. archive .. " was not written: " .. tostring(err) end
	end
	local ok, err = pcall(ITAM.io.write, page, updated)
	if not ok then
		return nil, "the copy " .. archive .. " was written, but " .. page .. " was not updated (run the step again): " .. tostring(err)
	end
	return archive
end

-----------------------------------------------------------------------
-- ITAM.versionConfirm(question)
--
-- Asks whether to go on, as a picker with Cancel first (Enter cancels);
-- replaceable like ITAM.bar.pick, which it calls.
--
-- Returns: true for yes
-----------------------------------------------------------------------
function ITAM.versionConfirm(question)
	local picked = ITAM.bar.pick({
		label = "New version",
		help = ITAM.bar.escape(question),
		options = {
			{ name = "Cancel", description = "Do nothing", orderId = 0 },
			{ name = "New version", description = "Archive this version and start the next", orderId = 1, newVersion = true },
		},
	})
	return picked ~= nil and picked.newVersion == true
end

-----------------------------------------------------------------------
-- Command "ITAM: New Version"
--
-- Saves the editor, asks "Archive version n as A and start version n+1?"
-- and runs the step on the current page. Meant to be run before editing
-- the decision.
-----------------------------------------------------------------------
command.define {
	name = "ITAM: New Version",
	run = function()
		local page = openPage()
		if not page then return end
		pcall(editor.save)
		local text = readText(page)
		if text == nil then return end
		local fm = parseFrontmatter(text)
		local refusal = versionRefusal(page, fm)
		if refusal then
			pcall(editor.flashNotification, "ITAM: " .. refusal, "error")
			return
		end
		local n = versionOf(fm)
		if not ITAM.versionConfirm("Archive version " .. n .. " as " .. archiveName(page, n) .. " and start version " .. (n + 1) .. "?") then
			return
		end
		local archive, err = ITAM.newVersion(page)
		if archive then
			pcall(editor.flashNotification, "ITAM: version " .. n .. " is archived as " .. archive, "info")
		else
			pcall(editor.flashNotification, "ITAM: " .. tostring(err), "error")
		end
	end,
}

-----------------------------------------------------------------------
-- ITAM.io
--
-- The page helpers of the engine, for bar.lua: read (the open page from
-- the editor), write (a targeted edit of the open page), the open page,
-- the hash a seal holds, the frontmatter of a text and the properties
-- of a state
-----------------------------------------------------------------------
ITAM.io = {
	read = readText, write = writeText, open = openPage, sha = sha, normalise = normalise,
	frontmatter = parseFrontmatter, state = stateOf,
	readSeals = readSeals, record = readRecord, changeRecord = changeRecord, orderStates = orderStates, validVotes = validVotes,
	votedBy = votedBy, contentHash = contentHash, nameOf = nameOf, version = versionOf, info = infoOf,
	contains = contains, sortedKeys = sortedKeys, without = without,
}

-----------------------------------------------------------------------
-- ITAM.workflows.default
--
-- The lifecycle of a decision: draft -> proposed (approval by the
-- deciders, one vote each) -> accepted; a request for changes sends it
-- back to a new version of the draft, a rejection archives it.
-- Enable it with `workflow = "default"` under `itam.dr` (or, where the
-- configuration is evaluated after the library, ITAM.workflows.default).
-----------------------------------------------------------------------
local cond, act = ITAM.cond, ITAM.actions
ITAM.workflows.default = {
	states = {
		draft      = { dot = "🟤" },
		proposed   = { dot = "🟡", active = true, sealed = true },
		accepted   = { dot = "🟢", active = true, sealed = true, inForce = true },
		superseded = { dot = "⚪", sealed = true },
		rejected   = { dot = "🔴", sealed = true },
		deprecated = { dot = "🟠", sealed = true },
	},
	transitions = {
		{ name = "submit", label = "Submit", from = "draft", to = "proposed",
			when = { cond.isOwnerOr("deciders"), cond.hasRole("deciders") },
			actions = { act.assignId, act.resolve("deciders"), act.requestVotes("deciders") } },
		{ name = "approve", label = "Approve", from = "proposed", to = "proposed",
			when = { cond.isIn("deciders"), cond.notYetVoted }, actions = { act.vote("approve") } },
		{ name = "requestChanges", label = "Request changes", from = "proposed", to = "proposed",
			when = { cond.isIn("deciders"), cond.notYetVoted }, actions = { act.vote("changes") } },
		{ name = "reject", label = "Reject", from = "proposed", to = "proposed",
			when = { cond.isIn("deciders"), cond.notYetVoted }, actions = { act.vote("reject") } },
		{ name = "rejectedFirst", label = "Rejected, first version", from = "proposed", to = nil, auto = true,
			when = { cond.anyVote("reject"), cond.noPageInForce }, actions = { act.deleteDraft { rounds = false } } },
		{ name = "rejected", label = "Rejected", from = "proposed", to = "rejected", auto = true,
			when = { cond.anyVote("reject") }, actions = { act.archiveSelf("Decision/Archive/") } },
		{ name = "toDraft", label = "Changes requested", from = "proposed", to = "draft", auto = true,
			when = { cond.anyVote("changes") }, actions = { act.archiveSelf("Decision/Archive/", "rejected"), act.newVersion } },
		{ name = "accept", label = "Accepted", from = "proposed", to = "accepted", auto = true,
			when = { cond.quorum("approve") },
			actions = { act.archiveCurrent("Decision/Archive/", "superseded"), act.moveTo("Decision/Approved/"),
				act.relinkDraft, act.resolve("informed"), act.inform("informed") } },
		{ name = "withdraw", label = "Withdraw", from = "proposed", to = "draft",
			when = { cond.isOwnerOr("deciders") },
			confirm = "Withdraw this decision from the vote? It goes back to draft; the votes so far are cleared.",
			actions = { act.clearVotes } },
		{ name = "modify", label = "Modify", from = "accepted", to = "draft",
			when = { cond.isOwnerOr("deciders"), cond.noOpenDraft },
			confirm = function(ctx)
				local version = tonumber(parseFrontmatter(readText(ctx.page) or "").version) or 1
				return "Start version " .. tostring(version + 1) .. " as a draft? This version stays in force."
			end,
			actions = { act.copyToDraft("Decision/Drafts/"), act.newVersion } },
		{ name = "retire", label = "Retire", from = "accepted", to = "deprecated",
			when = { cond.isOwnerOr("deciders"), cond.noOpenDraft },
			destructive = true,
			confirm = "Retire this decision? It leaves force and moves to the archive.",
			actions = { act.moveTo("Decision/Archive/", true), act.relink } },
	},
}

-- The configured workflow takes over before decisions.lua builds the schema
ITAM.useWorkflow(ITAM.config().dr.workflow)
if #ITAM.workflowCheck.errors > 0 then
	print("ITAM: the workflow is refused: " .. table.concat(ITAM.workflowCheck.errors, "; "))
end
