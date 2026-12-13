-----------------------------------------------------------------------
-- The decision bar, the first-change question and the commands
--
-- Active only while a workflow is in use (`itam.dr.workflow`); without
-- one nothing is defined and no event is listened to.
--
--   bar        a view on top of every decision page: state, version,
--              seal, the people of the roles the workflow names, the
--              votes so far, and one button per manual transition
--              (hidden when a failing condition is about the person;
--              muted with the reason as its tooltip when blocked, a
--              click offers what to do instead)
--   question   the first change to a page in a sealed state asks what
--              to do: start a new draft with the change (a manual
--              transition to a state that is not sealed), open the
--              draft that is there already, or discard the change
--   commands   `ITAM: <transition name>` for every manual transition
--
-- Nothing here names a state, a transition or a role: all of it comes
-- from the workflow in use.
-----------------------------------------------------------------------
ITAM.bar = ITAM.bar or {}

-- The text kept in memory for the open page of a sealed state:
-- { page, text, verified }; verified when the text matched its seal
local guard = nil
-- true while the question is open or answered, so that a second change does not ask again
local busy = false

-----------------------------------------------------------------------
-- notify(message, level)
-----------------------------------------------------------------------
local function notify(message, level)
	pcall(editor.flashNotification, message, level or "info")
end

-----------------------------------------------------------------------
-- isDecision(fm)
--
-- A page of the `dr` tag whose status is a state of the workflow
-----------------------------------------------------------------------
local function isDecision(fm)
	local workflow = ITAM.workflow()
	if not workflow or not fm then return false end
	return ITAM.hasTag(fm, "dr") and fm.status ~= nil and workflow.states[fm.status] ~= nil
end

-----------------------------------------------------------------------
-- splitText(text)
--
-- A text (line endings normalised) as its frontmatter, with both fences
-- and the line break after the closing one, and the body
-----------------------------------------------------------------------
local function splitText(text)
	local lf = ITAM.io.normalise(text)
	if string.sub(lf, 1, 4) ~= "---\n" then return "", lf end
	local _, close = string.find(lf, "\n%-%-%-\n", 3)
	if close then return string.sub(lf, 1, close), string.sub(lf, close + 1) end
	return lf, ""
end

-----------------------------------------------------------------------
-- ITAM.bar.model(name)
--
-- What the bar shows for a page
--
-- Returns: nil when the page is not a decision of the workflow, else
-- { page, state, dot, version, seal ("sealed", "changed", "unsealed"),
--   roles = { { role, people } }, progress = { text, role, ... } or nil,
--   buttons = { { name, to, ok, reason, hidden, offer } } } (the
--   transitions hidden for this person are left out; a button that is
--   not `ok` is blocked)
-----------------------------------------------------------------------
function ITAM.bar.model(name)
	local text = name and ITAM.io.read(name)
	if not text then return nil end
	local fm = ITAM.io.frontmatter(text)
	if not isDecision(fm) then return nil end
	local roles = {}
	for _, role in ipairs(ITAM.rolesOf()) do
		local people = {}
		for _, person in ipairs(ITAM.identities(fm[role])) do table.insert(people, "@" .. person) end
		table.insert(roles, { role = role, people = people })
	end
	local buttons = {}
	for _, entry in ipairs(ITAM.available(name)) do
		if not entry.hidden then table.insert(buttons, entry) end
	end
	return {
		page = name, state = fm.status, dot = ITAM.drDots[fm.status] or "",
		version = tonumber(fm.version) or 1, seal = ITAM.sealState(name),
		roles = roles, progress = ITAM.progress(name), buttons = buttons,
	}
end

-----------------------------------------------------------------------
-- ITAM.bar.go(page), ITAM.bar.ask(options), ITAM.bar.pick(spec),
-- ITAM.bar.confirm(question, transitionName, page), ITAM.bar.quiet
--
-- The things that need a person, as replaceable functions so that
-- test/workflow.sh can drive them without a browser: go opens a page,
-- ask shows the options of the first-change question (editor.filterBox)
-- and returns the option picked or nil, pick shows { label, help,
-- options } (the confirmation and the blocked-transition question) the
-- same way, confirm asks the question of a transition with `confirm`.
-- `quiet` set stops the pageModified handler (the test calls it itself).
-----------------------------------------------------------------------
function ITAM.bar.go(page)
	pcall(editor.navigate, page)
end

function ITAM.bar.ask(options)
	return editor.filterBox("This page is sealed", options, "The text has been changed. What now?")
end

function ITAM.bar.pick(spec)
	return editor.filterBox(spec.label, spec.options, spec.help)
end

-----------------------------------------------------------------------
-- ITAM.bar.escape(text)
--
-- The help text of the picker is inserted as HTML: `&`, `<` and `>` of
-- the text (a reason names pages) are escaped. The label and the option
-- fields are rendered as text and need nothing.
--
-- Returns: the escaped string
-----------------------------------------------------------------------
function ITAM.bar.escape(text)
	local escaped = tostring(text or "")
	escaped = string.gsub(escaped, "&", "&amp;")
	escaped = string.gsub(escaped, "<", "&lt;")
	escaped = string.gsub(escaped, ">", "&gt;")
	return escaped
end

-----------------------------------------------------------------------
-- ITAM.bar.confirmOptions(question, page, transitionName, destructive)
--
-- The picker of a confirmation as data: the label is the generic
-- question `<transition> "<page>"?` (with a warning sign in front for a
-- destructive transition, whose option also gets the chip `destructive`
-- and the class `sb-in-danger`), the help text the question (escaped), the
-- options Cancel (orderId 0) and then the transition (orderId 1). With
-- nothing typed the picker orders by orderId, so Cancel is highlighted
-- and Enter cancels (editor.confirm cannot do that: its OK button takes
-- Enter).
--
-- Returns: { label, help, options }
-----------------------------------------------------------------------
function ITAM.bar.confirmOptions(question, page, transitionName, destructive)
	local label = ITAM.genericQuestion(transitionName, page)
	local option = { name = transitionName, description = "Run " .. transitionName, orderId = 1 }
	if destructive then
		label = "⚠ " .. label
		option.hint = "destructive"
		option.cssClass = "sb-in-danger"
	end
	return {
		label = label,
		help = ITAM.bar.escape(question),
		options = {
			{ name = "Cancel", description = "Do nothing", orderId = 0 },
			option,
		},
	}
end

-----------------------------------------------------------------------
-- ITAM.bar.confirm(question, transitionName, page, destructive)
--
-- Shows the question of a transition with `confirm` as a picker;
-- replaceable like ask and go.
--
-- Returns: true when the transition's own option is picked, false for
-- Cancel and Escape
-----------------------------------------------------------------------
function ITAM.bar.confirm(question, transitionName, page, destructive)
	local picked = ITAM.bar.pick(ITAM.bar.confirmOptions(question, page, transitionName, destructive))
	return picked ~= nil and picked.name == transitionName
end

-----------------------------------------------------------------------
-- ITAM.bar.blockedOptions(entry)
--
-- The picker of a click on a blocked transition (an entry of
-- ITAM.available): the label says it is not possible yet, the help text
-- is the reason, the options are the offer (highlighted: opening a page
-- is harmless) and Cancel.
--
-- Returns: { label, help, options }
-----------------------------------------------------------------------
function ITAM.bar.blockedOptions(entry)
	local options = {}
	if entry.offer then
		table.insert(options, { name = entry.offer.name, description = entry.offer.page, orderId = 0 })
	end
	table.insert(options, { name = "Cancel", description = "Do nothing", orderId = 1 })
	return { label = entry.name .. " is not possible yet", help = ITAM.bar.escape(entry.reason), options = options }
end

-----------------------------------------------------------------------
-- ITAM.bar.blocked(entry)
--
-- A click on a blocked transition: shows ITAM.bar.blockedOptions and
-- opens the page of the offer through ITAM.bar.go when it is picked.
-- Writes nothing.
-----------------------------------------------------------------------
function ITAM.bar.blocked(entry)
	local shown, picked = pcall(ITAM.bar.pick, ITAM.bar.blockedOptions(entry))
	if shown and picked and entry.offer and picked.name == entry.offer.name then
		ITAM.bar.go(entry.offer.page)
	end
end

-----------------------------------------------------------------------
-- ITAM.bar.invoke(name, transitionName)
--
-- Runs a manual transition on a page and tells the person what
-- happened. A transition hidden for the person is refused with its
-- reason (a notification); a blocked one opens the picker of
-- ITAM.bar.blocked and runs nothing; an allowed one with `confirm` asks
-- first (ITAM.bar.confirm): Cancel means nothing runs and nothing is
-- written. When the run ends on another page (a new draft, a page
-- moved to another folder) and `name` is the open page, the editor
-- goes there. A run from the bar does not ask the first-change question.
--
-- Returns: true, or false and the reason
-----------------------------------------------------------------------
function ITAM.bar.invoke(name, transitionName)
	local entry = nil
	for _, candidate in ipairs(ITAM.available(name)) do
		if candidate.name == transitionName then entry = candidate end
	end
	if not entry then
		local text = ITAM.io.read(name)
		local reason = "the page " .. tostring(name) .. " does not exist"
		if text then
			reason = transitionName .. " is not available in state " .. tostring(ITAM.io.frontmatter(text).status)
		end
		notify("ITAM: " .. transitionName .. " refused: " .. reason, "error")
		return false, reason
	end
	if entry.hidden then
		notify("ITAM: " .. transitionName .. " refused: " .. tostring(entry.reason), "error")
		return false, entry.reason
	end
	if not entry.ok then
		ITAM.bar.blocked(entry)
		return false, entry.reason
	end
	if entry.question then
		local asked, yes = pcall(ITAM.bar.confirm, entry.question, transitionName, name, entry.destructive)
		if not asked or yes ~= true then return false, "cancelled" end
	end
	local was = busy
	busy = true
	local wasOpen = ITAM.io.open() == name
	local ok, why, page = ITAM.run(name, transitionName)
	busy = was
	if not ok then
		notify("ITAM: " .. transitionName .. " refused: " .. tostring(why), "error")
		return false, why
	end
	notify("ITAM: " .. transitionName .. " done", "info")
	-- the run may have sent the editor away from a page it deleted (workflow.lua, ITAM.leave)
	if page and wasOpen and ITAM.io.open() ~= page then ITAM.bar.go(page) end
	return true
end

-----------------------------------------------------------------------
-- The bar as DOM
-----------------------------------------------------------------------
local node = ITAM.node

local SEALS = { sealed = "✓ sealed", changed = "⚠ changed since sealed", unsealed = "✎ not sealed" }

-----------------------------------------------------------------------
-- ITAM.bar.render(name)
--
-- The bar of a page as a DOM node: an empty one for a page that is not
-- a decision of the workflow. Every value from the space goes in as a
-- text node.
-----------------------------------------------------------------------
function ITAM.bar.render(name)
	local bar = node("div", { class = "itam-bar", style = "display:flex;flex-wrap:wrap;gap:0.6em;align-items:center;padding:0.3em 0.6em;border-bottom:1px solid var(--subtle-color, #8888);" })
	local model = ITAM.bar.model(name)
	if not model then return bar end
	bar.appendChild(node("strong", {}, model.dot .. " " .. model.state))
	bar.appendChild(node("span", {}, "v" .. model.version))
	bar.appendChild(node("span", {}, SEALS[model.seal] or model.seal))
	if model.progress then
		bar.appendChild(node("span", { title = model.progress.role }, model.progress.text .. " voted"))
	end
	for _, entry in ipairs(model.roles) do
		if #entry.people > 0 then
			bar.appendChild(node("span", {}, entry.role .. ": " .. table.concat(entry.people, " ")))
		end
	end
	for _, button in ipairs(model.buttons) do
		-- a blocked button takes the click (it opens the picker), so it is muted, not disabled
		local attributes = {
			title = button.reason or button.name,
			onclick = function() ITAM.bar.invoke(name, button.name) end,
		}
		local style = ""
		if button.destructive then style = "color:var(--danger-color, #b4232f);border-color:var(--danger-color, #b4232f);" end
		if not button.ok then style = style .. "opacity:0.5;" end
		if style ~= "" then attributes.style = style end
		bar.appendChild(node("button", attributes, button.name))
	end
	return bar
end

-----------------------------------------------------------------------
-- The first change to a sealed page
-----------------------------------------------------------------------

-----------------------------------------------------------------------
-- ITAM.bar.load(name)
--
-- Called when a page is loaded or after a run changed the open page:
-- keeps the text of a page in a sealed state in memory when it matches
-- its seal, forgets everything for any other page
-----------------------------------------------------------------------
function ITAM.bar.load(name)
	guard = nil
	if not name or not ITAM.workflow() then return end
	local text = ITAM.io.read(name)
	if not text then return end
	local fm = ITAM.io.frontmatter(text)
	if not isDecision(fm) or not ITAM.io.state(fm.status).sealed then return end
	local entry = ITAM.sealOf(name)
	guard = { page = name, text = text, verified = entry ~= nil and ITAM.io.sha(text) == entry.sha256 }
end

-----------------------------------------------------------------------
-- ITAM.bar.kept()
--
-- The text kept in memory: { page, text, verified } or nil
-----------------------------------------------------------------------
function ITAM.bar.kept()
	return guard
end

-----------------------------------------------------------------------
-- ITAM.bar.needsQuestion(name, text)
--
-- Whether `text` of the open page is a change that asks: there is a
-- verified text in memory for the page, `text` differs from it and is
-- not the text of the page's seal (a page that SilverBullet reloaded
-- because ITAM or another client sealed a new text is not a change)
-----------------------------------------------------------------------
function ITAM.bar.needsQuestion(name, text)
	if not guard or not guard.verified or guard.page ~= name or text == nil then return false end
	if ITAM.io.sha(text) == ITAM.io.sha(guard.text) then return false end
	local entry = ITAM.sealOf(name)
	if entry and ITAM.io.sha(text) == entry.sha256 then return false end
	return true
end

-----------------------------------------------------------------------
-- ITAM.bar.choices(name)
--
-- What the question offers for the page: each manual transition
-- available to this person whose target state is not sealed (kind
-- "transition"); when there is none, what the failing conditions of the
-- others offer instead (kind "offer", with the `page` to open, each page
-- once; the default workflow offers "Open the draft"); and always
-- "Discard" (kind "discard"). A page in a state without such a
-- transition (in approval, or archived) gets Discard only.
--
-- Returns: a list of { kind, name, description, transition, page }
-----------------------------------------------------------------------
function ITAM.bar.choices(name)
	local list, offers = {}, {}
	for _, entry in ipairs(ITAM.available(name)) do
		if entry.to ~= nil and not ITAM.io.state(entry.to).sealed then
			if entry.ok then
				table.insert(list, { kind = "transition", name = entry.name, transition = entry.name,
					description = "Move the change to a new draft (" .. entry.name .. "); this page keeps its sealed text" })
			elseif entry.offer then
				table.insert(offers, entry.offer)
			end
		end
	end
	if #list == 0 then
		local seen = {}
		for _, offer in ipairs(offers) do
			if not seen[offer.page] then
				seen[offer.page] = true
				table.insert(list, { kind = "offer", name = offer.name, page = offer.page,
					description = "Make the change in " .. offer.page })
			end
		end
	end
	table.insert(list, { kind = "discard", name = "Discard", description = "Put the sealed text back" })
	return list
end

-----------------------------------------------------------------------
-- carryOver(page, base, changed)
--
-- Applies the change from `base` to `changed` to a new draft: the body
-- of the draft becomes the changed body (the actions only touch the
-- frontmatter), and every frontmatter key that differs is set or
-- removed, except status, version and approvals, which the lifecycle
-- owns. Comments inside a changed frontmatter do not carry over.
-----------------------------------------------------------------------
local function carryOver(page, base, changed)
	local draft = ITAM.io.read(page)
	if not draft then return end
	local draftFm = splitText(draft)
	local _, changedBody = splitText(changed)
	local text = draftFm .. changedBody
	local baseFm, changedFm = ITAM.io.frontmatter(base), ITAM.io.frontmatter(changed)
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
	ITAM.io.write(page, text)
end

-----------------------------------------------------------------------
-- ITAM.bar.choose(name, choice)
--
-- Carries out an answer of the question from the verified text in
-- memory, never from disk: the page gets that text back first (a
-- targeted edit). For a transition, the run then starts from the sealed
-- text and the change is applied to the draft it made, which the editor
-- opens; when the run is refused the change is put back and nothing is
-- lost. Discard stops there; an offer opens its page (Open the draft), the change
-- is not kept.
--
-- Returns: true, or false and the reason
-----------------------------------------------------------------------
function ITAM.bar.choose(name, choice)
	if not guard or guard.page ~= name or not guard.verified then return false, "nothing is kept for " .. tostring(name) end
	local base = guard.text
	local changed = ITAM.io.read(name)
	local was = busy
	busy = true
	ITAM.io.write(name, base)
	local ok, why = true, nil
	if choice and choice.kind == "transition" then
		local ran, reason, page = ITAM.run(name, choice.transition)
		if ran and page and page ~= name then
			carryOver(page, base, changed)
			ITAM.bar.go(page)
		elseif not ran then
			ITAM.io.write(name, changed)
			ok, why = false, reason
			notify("ITAM: " .. choice.transition .. " refused: " .. tostring(reason), "error")
		end
	elseif choice and choice.kind == "offer" then
		notify("ITAM: the change is not kept; make it in the draft", "info")
		ITAM.bar.go(choice.page)
	end
	busy = was
	if ok then ITAM.bar.load(ITAM.io.open()) end
	return ok, why
end

-----------------------------------------------------------------------
-- ITAM.bar.modified()
--
-- The handler of editor:pageModified: asks the first-change question
-- (editor.filterBox) when the open page holds a change. Escape means
-- Discard. Skipped while a run changes pages and while a question is
-- open.
-----------------------------------------------------------------------
function ITAM.bar.modified()
	if busy or ITAM.running or not guard then return end
	local name = ITAM.io.open()
	if name ~= guard.page then return end
	local text = ITAM.io.read(name)
	local entry = ITAM.sealOf(name)
	if text and entry and ITAM.io.sha(text) == entry.sha256 then
		guard.text = text -- a sealed text that SilverBullet reloaded: the new reference
		return
	end
	if not ITAM.bar.needsQuestion(name, text) then return end
	busy = true
	local options = ITAM.bar.choices(name)
	local shown = {}
	for _, option in ipairs(options) do table.insert(shown, { name = option.name, description = option.description }) end
	local ok, picked = pcall(ITAM.bar.ask, shown)
	busy = false
	local choice = options[#options]
	if ok and picked then
		for _, option in ipairs(options) do
			if option.name == picked.name then choice = option end
		end
	end
	ITAM.bar.choose(name, choice)
end

-- After a run that changed or re-sealed the open page, the text kept in memory is the new sealed text
function ITAM.onRun(name, page)
	ITAM.bar.load(ITAM.io.open())
end

-----------------------------------------------------------------------
-- Definitions: only with a workflow in use
-----------------------------------------------------------------------
if ITAM.workflow() then
	event.listen {
		name = "editor:pageLoaded",
		run = function() ITAM.bar.load(ITAM.io.open()) end,
	}
	event.listen {
		name = "editor:pageModified",
		run = function() if not ITAM.bar.quiet then ITAM.bar.modified() end end,
	}

	local seen = {}
	for _, transition in ipairs(ITAM.workflow().transitions) do
		if not transition.auto and not seen[transition.name] then
			seen[transition.name] = true
			local label = transition.name
			command.define {
				name = "ITAM: " .. label,
				run = function()
					local page = ITAM.io.open()
					if not page then return end
					ITAM.bar.invoke(page, label)
				end,
			}
		end
	end

	-- The spec of a view is not documented for 3.0.1 in this repository: a failure to define it is
	-- reported, the commands and the question keep working.
	local defined, err = pcall(function()
		view.define {
			name = "itam.decisionBar", title = "Decision",
			dock = "page-top", supportedDocks = { "page-top" },
			defaultOpen = true, refreshOnOpen = true,
			refreshOn = { "navigate", "itam:refresh" },
			content = function()
				local page = editor.getCurrentPage()
				if not page or not ITAM.bar.model(page) then return "" end
				return widget.new { html = ITAM.bar.render(page), display = "block" }
			end,
		}
	end)
	if not defined then print("ITAM: the decision bar is not defined: " .. tostring(err)) end
end
