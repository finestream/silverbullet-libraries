-----------------------------------------------------------------------
-- The decision bar, the first change to a sealed page and the commands
--
-- Active only while a workflow is in use (`itam.dr.workflow`); without
-- one nothing is defined and no event is listened to.
--
--   bar        a view on top of every decision page: state, version,
--              seal, the people of the roles the workflow names, the
--              votes so far, and one button per manual transition
--              (hidden when a failing condition is about the person;
--              a blocked one with an offer is the offer's button, any
--              other blocked one is muted with the reason as its
--              tooltip and a click opens a picker with the reason)
--   typing     the first change to a page in a sealed state is the same
--              action as the button of its draft-making transition (the
--              first manual transition from the state to a state that
--              is not sealed) and runs the same code, ITAM.bar.invoke,
--              with the change; the sealed page keeps its text
--   commands   `ITAM: <transition label>` (the name without a label) for every manual transition,
--              doing what the button does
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
--   buttons = { { name, label, to, ok, reason, hidden, offer } } } (the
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
-- ITAM.bar.go(page), ITAM.bar.pick(spec),
-- ITAM.bar.confirm(question, transitionName, page, destructive),
-- ITAM.bar.quiet
--
-- The things that need a person, as replaceable functions so that
-- test/workflow.sh can drive them without a browser: go opens a page,
-- pick shows { label, help, options } (the confirmation and the
-- blocked-transition question) with editor.filterBox and returns the
-- option picked or nil, confirm asks the question of a transition.
-- `quiet` set stops the pageModified handler (the test calls it itself).
-----------------------------------------------------------------------
function ITAM.bar.go(page)
	pcall(editor.navigate, page)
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
-- question `<transition> "<page>"?`, the help text the question
-- (escaped), the options Cancel (orderId 0) and then the transition
-- (orderId 1; the prefix "⚠ " when destructive, the name stays the
-- transition's). With
-- nothing typed the picker orders by orderId, so Cancel is highlighted
-- and Enter cancels (editor.confirm cannot do that: its OK button takes
-- Enter).
--
-- Returns: { label, help, options }
-----------------------------------------------------------------------
function ITAM.bar.confirmOptions(question, page, transitionName, destructive)
	local label = ITAM.genericQuestion(transitionName, page)
	local shown = ITAM.labelOf(transitionName)
	-- `name` is the text shown; `transition` the id, which confirm compares
	local option = { name = shown, transition = transitionName, description = "Run " .. shown, orderId = 1 }
	if destructive then option.prefix = "⚠ " end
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
	return picked ~= nil and picked.transition == transitionName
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
	return { label = (entry.label or entry.name) .. " is not possible yet", help = ITAM.bar.escape(entry.reason), options = options }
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
-- ITAM.bar.invoke(name, transitionName, opts)
--
-- Runs a manual transition on a page and tells the person what
-- happened; the button, the command and the first change to a sealed
-- page (typing) all call it. A transition hidden for the person is
-- refused with its reason (a notification); a blocked one always opens
-- the picker of ITAM.bar.blocked, whoever starts it (the offer button
-- does not call invoke: it opens the offer's page itself); an allowed
-- one with a question asks first
-- (ITAM.bar.confirm): Cancel means nothing runs and nothing is written.
-- When the run ends on another page (a new draft, a page moved to
-- another folder) and `name` is the open page, the editor goes there.
--
-- opts.change and opts.base (typing): the text the person made and the
-- sealed text the page has again. The change goes into the page the run
-- ends on (carryOver) and the editor opens it; when nothing runs the
-- change is not kept (the page is back to its sealed text before any
-- picker is shown); when the run is refused the change is put back.
--
-- Returns: true, or false and the reason; a third value `true` only when
-- the run was refused and opts.change was put back on purpose (the
-- typing handler keeps that text and restores the sealed text otherwise).
-----------------------------------------------------------------------
function ITAM.bar.invoke(name, transitionName, opts)
	opts = opts or {}
	-- what the notifications call the transition
	local shown = ITAM.labelOf(transitionName)
	local entry = nil
	for _, candidate in ipairs(ITAM.available(name)) do
		if candidate.name == transitionName then entry = candidate end
	end
	if not entry then
		local text = ITAM.io.read(name)
		local reason = "the page " .. tostring(name) .. " does not exist"
		if text then
			reason = shown .. " is not available in state " .. tostring(ITAM.io.frontmatter(text).status)
		end
		notify("ITAM: " .. shown .. " refused: " .. reason, "error")
		return false, reason
	end
	if entry.hidden then
		notify("ITAM: " .. shown .. " refused: " .. tostring(entry.reason), "error")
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
		local kept = false
		if opts.change then
			ITAM.io.write(name, opts.change)
			kept = true
		end
		notify("ITAM: " .. shown .. " refused: " .. tostring(why), "error")
		if kept then return false, why, true end
		return false, why
	end
	notify("ITAM: " .. shown .. " done", "info")
	local carried = opts.change ~= nil and opts.base ~= nil and page ~= nil and page ~= name
	if carried then carryOver(page, opts.base, opts.change) end
	-- the run may have sent the editor away from a page it deleted (workflow.lua, ITAM.leave)
	if page and (carried or (wasOpen and ITAM.io.open() ~= page)) then ITAM.bar.go(page) end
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
		-- a blocked button takes the click, so it is muted, not disabled; one with an offer is the
		-- offer's button: normal, labelled with the offer, the reason as its tooltip
		local attributes = {
			title = button.reason or button.label or button.name,
			onclick = function() ITAM.bar.invoke(name, button.name) end,
		}
		local label = button.label or button.name
		if button.asOffer then
			-- the offer itself, not the transition: straight to the page, nothing written
			label = button.offer.name
			attributes.onclick = function() ITAM.bar.go(button.offer.page) end
		elseif not button.ok then
			attributes.style = "opacity:0.5;"
		end
		bar.appendChild(node("button", attributes, label))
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
-- ITAM.bar.draftMaking(text)
--
-- The draft-making transition of a page: the first manual transition
-- from the state of `text`, in the order of the workflow, whose target
-- state is not sealed (modify, in the default workflow).
--
-- Returns: the transition, or nil
-----------------------------------------------------------------------
function ITAM.bar.draftMaking(text)
	local workflow = ITAM.workflow()
	if not workflow then return nil end
	local state = ITAM.io.frontmatter(text).status
	for _, transition in ipairs(workflow.transitions) do
		if not transition.auto and transition.from == state and transition.to ~= nil
			and not ITAM.io.state(transition.to).sealed then
			return transition
		end
	end
	return nil
end

-----------------------------------------------------------------------
-- ITAM.bar.modified()
--
-- The handler of editor:pageModified: the first change to the open page
-- in a sealed state (the kept text matches its seal) is the same action
-- as the button of the draft-making transition. The page gets the
-- verified text from memory back first (a targeted edit, never from
-- disk), then ITAM.bar.invoke(name, transition, { change, base }) does
-- the rest: the confirmation, the run and the carrying over of the
-- change, or the refusal, the offer's page, the blocked picker; the
-- sealed text stays back in every case except a refused run. A page
-- with no draft-making transition gets its text back and a
-- notification. Skipped while a run changes pages and while it works.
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
	local base, changed = guard.text, text
	local sealBefore = entry and entry.sha256
	busy = true
	ITAM.io.write(name, base)
	local transition = ITAM.bar.draftMaking(base)
	local keptChange = false
	if transition then
		-- pcall: ok, then invoke's results (ok, reason, kept)
		local _, _, _, put = pcall(ITAM.bar.invoke, name, transition.name, { change = changed, base = base })
		keptChange = put == true
	else
		notify("ITAM: this page is sealed in state " .. tostring(ITAM.io.frontmatter(base).status) .. "; the change is not kept", "error")
	end
	-- a change made while the question was open is not kept: a page that is still sealed, with the
	-- seal it had, gets its sealed text back (also when the editor has gone on to the draft)
	-- (a refused run puts `changed` back on purpose: invoke signals it with a third return value)
	pcall(function()
		local after = ITAM.sealOf(name)
		if sealBefore and after and after.sha256 == sealBefore then
			local now = ITAM.io.read(name)
			if now and now ~= base and not keptChange then ITAM.io.write(name, base) end
		end
	end)
	busy = false
	ITAM.bar.load(ITAM.io.open())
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
			local id = transition.name
			command.define {
				name = "ITAM: " .. (transition.label or id),
				run = function()
					local page = ITAM.io.open()
					if not page then return end
					ITAM.bar.invoke(page, id)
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
