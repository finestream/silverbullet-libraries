
# ITAM

IT asset management: document a set-up as pages: hosts, services, networks, storage, policies, jobs
and the decisions behind them. One page per object, with its facts in the
frontmatter; the library validates the frontmatter against a schema per kind,
and every page ends with one call that shows what is derived from the other
pages: the services and storage of a host, the backup chain of a storage, the
members of a network, the objects a decision governs. Diagrams and index
tables are generated, never drawn by hand.

Nothing is stored: every view is computed from the index when the page is
shown. The library writes nothing but the pages you create from its templates.

## Features

* *One object, one page* each object carries its own tag (`host`, `service`,
  `network`, `storage`, `policy`, `job`, `dr`) next to the tag `component`,
  and a `type` field. Relations are frontmatter links: `partOf`, `on`,
  `network`, `exposedVia`, `authVia`, `dependsOn`, `policies`, `source`,
  `target`, `implements`, `decision`.
* *Schemas* one `tag.define` per kind checks the fields and the allowed
  values, and decorates the page with an icon for its kind (a status dot for
  a decision). A broken page shows a lint warning in the editor.
* *Views* every object page ends with `${ITAM.views.page(_CTX.currentPage.name)}`,
  which looks at the page's tags and shows the view for its kind, so a page
  that changes kind needs no edit.
* *Policies on services* a service lists the policies it must meet in
  `policies`, as storage does, for example an update policy for container
  images; the policy page lists the services under it.
* *Backups as storage, policies and jobs* copy jobs (by default `backup`,
  `snapshot`, `sync`) copy from a `source` storage to a `target` storage and `implements`
  the policy they fulfil. The chain is never written down: the storage view
  follows source → job → target and counts the copies, the original included.
  A copy is offsite when it sits at another site than the original or on a
  host of type `external`, so storage on an `external` host is offsite itself.
* *Index pages and diagrams* `ITAM.views.index(tag)` lists every object of one
  kind, `ITAM.views.copies()` the copies of every protected storage,
  `ITAM.views.architecture()` draws the hosts by site with the networks they are
  on, `ITAM.views.decisions {…}` draws the decisions as a graph.
* *Decision records* the tag `dr` after the ADR pattern: `status` (a
  lifecycle, by default `proposed` → `provisional` → `accepted`, then
  `superseded` or `deprecated`; `rejected` is a dead end), `area` (one value or
  a list), `deciders`, `owner`, `lastReviewed`, `supersedes`, `dependsOn`,
  `related`. Two views list what needs attention:
  `ITAM.views.drDueForReview()` and `ITAM.views.drProvisional()`.
* *Status values are configuration* which `status` values an object of each
  kind may carry, whether it must carry one, and the lifecycle of a decision
  (the values, the dot of each, which count as active or provisional) are set
  in the configuration page; the schemas, the templates and the views read them from there.
* *Page templates* one command per kind (`ITAM: New Host`, `ITAM: New Service`,
  `ITAM: New Storage`, `ITAM: New Network`, `ITAM: New Policy`, `ITAM: New Job`, `ITAM: New Decision`)
  creates a page with the right fields, the allowed values as comments, and
  the view call.

## Suggested workflow

* Put the objects in one folder per kind: `Computer/Host/`,
  `Computer/Service/`, `Computer/Storage/`, `Computer/Network/`,
  `Computer/Policy/`, `Computer/Job/`, `Computer/Decision/`. The page name is
  the object's name; the host is never part of the path, only of `partOf`.
* Next to each folder, an index page with `${ITAM.views.index("host")}` and so on;
  the policy index adds `${ITAM.views.copies()}`; the entry page `Computer` shows
  `${ITAM.views.architecture()}`.
* Create new pages with the templates (`ITAM: New Host`, …), fill in the
  frontmatter, keep the prose for what no field can hold: why, how, caveats.
* Every storage has at least one policy, the layers below the data included;
  a *no backup* policy says that nothing protects it.
* Record decisions with `ITAM: New Decision`, which fills in `id` with the
  highest `id` of the decisions plus one (`ITAM.drNextId()`); set `dr.nextId` to
  keep a number from being reused after its record is deleted. With a decision
  workflow (`dr.workflow`) the suggested name is the workflow's drafts folder
  (`ITAM.drDraftFolder()`: the folder of the `copyToDraft` action of the
  draft-making transition, *Modify* in the shipped workflow); a workflow whose
  draft-making transition has no `copyToDraft` keeps the name `<pagePrefix>Decision/`.
  When a transition of the workflow runs `assignId` (*Submit* in the shipped
  workflow), the new page has no `id` and that transition assigns it; a workflow
  without `assignId` gets the `id` filled in as without a workflow. An action of
  your own that assigns the id is marked with `ITAM.assigningId(fn)` (see the
  decision workflow below). An index page with
  `${ITAM.views.decisions { statuses = { "accepted", "provisional" } }}`,
  `${ITAM.views.drDueForReview()}` and `${ITAM.views.drProvisional()}` shows where they
  stand.

## Configuration

Configuration is optional: without it, the objects are expected under
`Computer/`, any `location` and `area` is accepted, and the default type and
status lists apply. To adapt the library to your space, add the following section
to your configuration page (`Library/Config`; `CONFIG` on SilverBullet 2) in a space-lua block; every key may be left out:

```lua
config.set {
  itam = {
    roots = { "Computer/" },           -- page prefixes the views consider
    pagePrefix = "Computer/",          -- where the templates create pages (default: the first root)
    sites = { "Home", "Office" },      -- allowed `location` values; {} allows any text
    providers = "Providers",           -- the group of the hosts of type external in the architecture diagram
    types = {                          -- a list here replaces the default list of that kind; {} allows any text
      host = { "server", "nas", "mac", "pc", "pi", "mobile", "appliance", "external", "unused" },
      job = {                          -- an entry is a name, or a table with a name and properties
        "backup", "snapshot", "sync",
        { name = "mirror", copy = true, policy = "replication" },
        "update", "test", "scrub", "script",
      },
    },
    statuses = {                       -- allowed `status` values per kind; a kind left out keeps its default
      host = { "active", "on-demand", "spare" }, -- a list: `status` is required and one of these
      job = { values = { "active", "retired" }, optional = true }, -- `status` may be left out
      network = false,                 -- no `status` field
      policy = {},                     -- `status` is required, any text
    },
    dr = {
      tagPage = "Computer/Decision",   -- the page the `dr` tag opens
      areas = { "infrastructure", "knowledge" }, -- allowed `area` values, one or a list per decision; {} allows any text
      deciders = "@me",                -- `deciders` of a new decision
      owner = "@me",                   -- `owner` of a new decision
      nextId = 1,                      -- a new decision gets the highest `id` plus one, but at least this; raise it so that a deleted number is not reused
      reviewDays = 180,                -- a decision is due for review this many days after lastReviewed
      archive = "Decision/Archive",    -- where versions of decisions are archived; default: Archive next to the decision
      statuses = {                     -- the lifecycle, in order; an entry is a name, or a table with a name and properties
        { name = "draft", dot = "⚫", active = true },
        "proposed", "provisional", "accepted", "superseded", "deprecated", "rejected",
      },
    },
  }
}
```

The default type lists, in the order the views sort by:

| Kind | Values |
| --- | --- |
| `host` | `server`, `nas`, `mac`, `pc`, `pi`, `mobile`, `appliance`, `external`, `unused` |
| `service` | `container`, `package`, `system`, `app`, `external` |
| `storage` | `hdd`, `ssd`, `sd-card`, `usb-stick`, `raid`, `luks`, `lvm-pv`, `lvm-vg`, `lvm-lv`, `volume`, `share`, `folder`, `repository`, `cloud` |
| `network` | `lan`, `tailnet`, `internet`, `docker-bridge`, `docker-macvlan` |
| `policy` | `backup`, `snapshot`, `retention` |
| `job` | `backup`, `snapshot`, `sync`, `update`, `test`, `scrub`, `script` |
| `auth` (of a service) | `keycloak`, `forward-auth`, `own`, `none`, `n/a` |

### job types and policy types

Each job type is defined once, with what it means; nothing else repeats it.
These are the defaults:

| Job type | `copy` | `inPlace` | `policy` |
| --- | --- | --- | --- |
| `backup` | yes | | `backup` |
| `snapshot` | yes | yes | `snapshot` |
| `sync` | yes | | `backup` |
| `update`, `test`, `scrub`, `script` | | | |

* `copy`: the job counts as a copy from `source` to `target`: the backup chain
  follows it, and it needs a `source`.
* `inPlace`: the copy stays on the source, so it needs no `target`, and any
  `target` it lists is ignored. Without it, a copy job needs a `target`.
* `policy`: the policy type that governs the job. It is always an allowed
  policy type, added after the ones in `types.policy` if they leave it out. The
  library does not check `implements` against it.

An entry named like a default keeps that default's properties, so listing
`"backup"` as a name is enough, and a table changes only the properties it
sets. **A new name given as plain text is not a copy job:** a new copy job needs
`copy = true`.

### status values

Which `status` values a page may carry is configuration, per kind, under
`statuses`; the lifecycle of a decision is `dr.statuses`. These are the
defaults:

| Kind | `status` | Values |
| --- | --- | --- |
| `host`, `service`, `storage`, `network`, `policy`, `job` | required | `planned`, `implementation`, `active`, `on-demand`, `spare`, `retired` |
| `dr` | required | `proposed`, `provisional`, `accepted`, `superseded`, `deprecated`, `rejected` |

Every component shares one lifecycle: `planned` (decided, not yet started),
`implementation` (being set up), `active` (in use), `on-demand` (in service,
started only when needed), `spare` (on hand, not in use), `retired` (gone,
kept for the record).

A kind under `statuses` takes one of three forms; a kind left out keeps its
default:

* a list of values: `status` is required and must be one of them; `{}` makes
  it required but any text;
* a table `{ values = { … }, optional = true }`: as the list, and the field may
  be left out;
* `false`: the kind has no `status`. The schema does not know the field, the
  template leaves an empty line where it would be, and the index table has no
  such column.

A space that documented its set-up with a release before 0.8.0 keeps the
former values with:

```lua
statuses = {
  host = { "active", "on-demand", "parked", "free" },
  service = { "active", "on-demand", "parked" },
  storage = { "active", "spare", "retired" },
  network = false, policy = false, job = false,
},
```

`dr.statuses` is the lifecycle: the values in their order, the first being
what `ITAM: New Decision` sets. An entry is a name, or a table with a name and
properties:

| Property | Meaning |
| --- | --- |
| `dot` | the decoration of the page and the marker in the graph; a value without a dot shows 📐, as an unknown value does |
| `active` | the decision is in force or on its way there: `ITAM.views.drDueForReview()` lists it when its review is due |
| `provisional` | binding but still edited in place: `ITAM.views.drProvisional()` lists it |

By default `proposed`, `provisional` and `accepted` are active and
`provisional` is provisional. An entry named like a default keeps that
default's properties, so listing `"proposed"` as a name is enough, and a table
changes only the properties it sets; a new name given as plain text has no dot
and no property. An empty list allows any text, with no dots and nothing
active.

The templates and the first value: the `status` line of a new page carries the
first configured value of its kind and the allowed values as a comment.

### decision workflow

`dr.workflow` is unset by default: no lifecycle, no seals, nothing above
changes. Set it to `"default"` (or to your own table `{ states, transitions }`,
see `ITAM.workflows.default`) and ITAM runs the lifecycle of a decision: its
`states` replace `dr.statuses`, a transition is run with
`ITAM.run(page, transition)` (`ITAM.available(page)` lists what a page may do),
and every page that enters a state with `sealed` is sealed (see **Where the seals
are** below). The default workflow keeps
a decision in `Decision/Drafts/`, `Decision/Approved/` and `Decision/Archive/`.

**Where the seals are.** Below the page named by `dr.seals` (default
`Library/Finestream/ITAM Seals`), written by ITAM only and hidden from the page
picker:

- one page per decision, named by a hash of the decision's name, with its `page`,
  its `seal`, the `acks` (acknowledgements) and `reissued`, the lasting record of
  the seals issued again: page, time, person, kind, old and new hash, renames;
- `Run <id>`, the journal of a run, while the run goes;
- `dr.seals` itself holds the counter for the next `id`.

So browsers that work on **different** decisions at the same time do not write the
same page. Two of them that change the **same** decision at the same moment still
can. SilverBullet's sync then writes both versions into the page, between conflict
markers: ITAM reads both, and the newer seal counts, with the acknowledgements and
the `reissued` records of both. Where the sync keeps a copy of the page instead (with
`conflicted` in its name), ITAM ignores the copy. The detection page shows a decision
whose seal does not fit then. Two decisions submitted at the same moment may get the
same `id`.

**Update from 0.11.5 or older.** Those versions kept everything in the one page
`dr.seals`. Its content counts as it is and moves to the new pages with the first
change ITAM makes (a transition, a rename, an acknowledgement; or at once with
`ITAM.migrateSeals()`), so there is nothing to do but this: **reload every open
client after the update** (*System: Reload*). A client that still runs the old
version does not see the seals that have moved, and shows these decisions as not
sealed. What it seals itself is taken over with the next change; what it withdraws,
moves or renames leaves a seal behind, which the detection page shows. If the old page
cannot be read (also with conflict markers in the old seals), ITAM refuses to change
anything until its `yaml` block is repaired. To go back to the old version, restore the page
`dr.seals` with *Revision: Page History*.

**Every open client must reload after the workflow is set or changed**
(*System: Reload*, then *Space: Reindex*): a tab that still has the old
configuration does not know the workflow. Such a client does not write into a
sealed decision: the seals are part of the space, so a page with a seal
entry is refused by `ITAM.versionPlan` and `ITAM.newVersion` with a reason that
says to reload, and the review of a change proposal shows that reason.

- Transitions are a list; the first automatic one (`auto = true`) whose
  conditions (`when`, `ITAM.cond.*`) hold fires. An automatic transition may not
  enter a state twice in a run; a manual vote may have `to = from`.
- Actions (`ITAM.actions.*`) and your own functions change pages only through
  `ctx.write`, `ctx.delete`, `ctx.seal`, `ctx.unseal` and `ctx.setFrontmatter`;
  these record what was there in the journal of the run, and a failing
  action replays it backwards. A page that changed since the run read it makes
  the run start once more, then give up.
- An action of your own that assigns the `id` (it calls `ITAM.actions.assignId(ctx)`
  or sets the id itself) is written as `ITAM.assigningId(function(ctx) … end)`,
  inside the function that returns the workflow (see below): like `ITAM.actions`,
  it does not exist yet where `Library/Config` runs.
  The library cannot look into a function: without the mark, `ITAM: New Decision`
  fills in an `id` when the draft is made, which the run then never hands out,
  so two drafts may carry the same number.
- A manual transition may have `confirm`, next to `when` and `actions`: `true`
  asks `retire "Offsite backups"?`, a string is the question, a function
  `function(ctx) -> string|nil` returns it (nil: no question; it gets the `ctx`
  of the conditions and writes nothing), missing or `false` asks nothing. The bar
  and the `ITAM: <transition>` commands ask after the conditions hold (a
  transition that is not possible is never asked about); the question is a
  picker (`editor.filterBox`), not SilverBullet's confirm dialog, whose OK button
  takes Enter: the label is `retire "Offsite backups"?`, the help text the
  question, and the options are **Cancel** (highlighted, so Enter cancels) and
  the transition's name. Escape cancels; Cancel runs nothing and writes nothing.
  `ITAM.run` itself never asks. The default workflow asks before **retire**
  (`confirm = "Retire this decision? It leaves force and moves to the archive."`)
  and before **modify** (`Start version 3 as a draft? This version stays in force.`,
  from the page's `version`). A `confirm` that is not `true`, `false`, a string
  or a function, or that is on an automatic transition, refuses the workflow.
- A manual transition may be `destructive = true` (the name follows
  SilverBullet's `editor.confirm(message, { destructive = true })`, and means
  no more than its red OK: the transition's option). It **always** asks: with
  its `confirm` text when one is set, otherwise with the generic
  `retire "Offsite backups"?`, also when a `confirm` function returns nil. In the
  picker the options are **Cancel** (first, highlighted) and the transition; the
  option of a destructive one is shown as `⚠ retire` (the `prefix` of the option,
  its name stays `retire`). The help text of the picker is HTML, so ITAM escapes
  `&`, `<` and `>` in it. The default workflow marks **retire**. A
  `destructive` that is not a boolean, that is on an automatic transition, or
  that comes with `confirm = false` refuses the workflow.
- A condition is `function(ctx) -> ok, reason, info`. The reason says what to
  do, not only what is wrong. `info` is optional: `{ person = true }` means the
  condition is about the person (who they are, what they already did), not about
  the decision (`isOwner`, `isIn`, `isOwnerOr` and `notYetVoted` say so);
  `{ offer = { name = "Open X", page = "Decision/Drafts/X" } }` is something the
  person can do instead (`noOpenDraft` offers *Continue working on version 2*,
  or *Continue working on the next version* when the draft has no version;
  `noPageInForce` the page in force). The bar evaluates **all** conditions of a
  manual transition: if a failing one says `person`, the transition is
  **hidden**, whatever the order (someone who is neither owner nor decider sees
  no modify or retire, and no vote buttons once they have voted; the progress
  stays); otherwise it is shown **blocked**. A blocked transition with an offer
  is drawn as a normal button labelled with the offer's name, the reason as its
  tooltip, and a click opens the offer's page directly (the offer itself, not the
  transition) and writes nothing; if several
  blocked transitions offer the same page only the first is that button. Any
  other blocked one is muted (reason as tooltip), and a click opens a picker
  titled `<label> is not possible yet` with the reason as help text and the
  offer (highlighted) and **Cancel** as options. On a decision in force with an
  open draft v2 the bar shows **Continue working on version 2** and a muted
  **retire**. A blocked transition always asks with that picker, whoever starts
  it: typing, the command or a muted button. The command `ITAM: <transition>`
  does what the transition does (on blocked modify it shows the picker; the offer
  button is the offer); one hidden for the person refuses with its reason in a notification.
  `ITAM.available(page)` returns `name`, `label`, `to`, `ok`, `reason`, `hidden`,
  `offer`, `asOffer`, `destructive` and, for an `ok` transition, `question` (what
  is asked before it runs, or nil), so the conditions are evaluated once per
  click.
- A vote counts only for the `version` and the text (without `approvals`) it was
  cast on. `version` is a whole number of 1 or more, missing counts as 1.
- A state has the properties `dot`, `active`, `provisional`, `sealed` and
  `inForce` (the page of the state is the binding one).
- A workflow with an unknown state, a non-function action or condition, or an
  automatic transition without `when` or with `to = from` is refused: none is
  in use. `ITAM.checkWorkflow(workflow)` lists errors and information.
- `when` is a list and means **AND**: every condition must hold.

#### label: the text people see

`name` is the id of a transition (`ITAM.run(page, "modify")`, `ITAM.available`).
A transition may also have a `label`, a non-empty string that defaults to `name`.
The label is what people see: the bar button, the command `ITAM: <label>`, the
title `<label> "<page>"?` of the confirmation and its option (with `⚠ ` when
destructive), the title `<label> is not possible yet`, the notifications and the
arrows of `drLifecycle`. An empty or non-string label, or two names with the same
label, refuses the workflow. The default workflow's labels: submit *Submit*,
approve *Approve*, requestChanges *Request changes*, reject *Reject*, withdraw
*Withdraw*, modify *Modify*, retire *Retire*, rejectedFirst *Rejected, first version*, rejected
*Rejected*, toDraft *Changes requested*, accept *Accepted*. Texts written in the
code (**Cancel**, `Run <transition>`, `✓ sealed`, the reasons of the built-in
conditions) are not configurable.

#### combining conditions: cond.all, cond.any, cond.none

Each returns a condition, so they nest:
`when = { cond.any(cond.isOwner, cond.isIn("security")), cond.notYetVoted }`.
All their conditions are evaluated (no short-circuit), so the order never matters.
After the conditions they take an optional `reason` (string) and `info` (table),
which replace the defaults below. (`none`, because `not` is a Lua keyword.)

| | holds when | reason when it fails | hidden for the person when | offer |
|---|---|---|---|---|
| `cond.all(...)` | every condition holds | the first failing reason | any failing condition says `person` | the first failing one that has one |
| `cond.any(...)` | at least one holds | the failing reasons joined with ` Or: ` | every failing condition says `person` | the first failing one that has one |
| `cond.none(...)` | none holds | the given reason (**required**: building it without one raises an error and refuses the workflow) | the given `info` says `person` | the given `info`'s offer |

Four eyes:
`cond.none(cond.isOwner, "You own this decision: someone else has to approve it.", { person = true })`.
`cond.isOwnerOr(role)` stays: a shortcut for `cond.any(cond.isOwner, cond.isIn(role))`
with its own reason.

#### your own workflow: a function

`Library/Config` runs before the library, so `ITAM.cond` and `ITAM.actions` do not
exist there. Set `dr.workflow` to a **function** that returns the table: ITAM
calls it once, while it loads, after the building blocks exist and before
anything is built from the workflow. The result is checked like a table. A
function that raises an error or returns no table refuses the workflow; the
message is printed and shown on the detection page. `"default"` and a plain table
keep working. An action of your own that assigns the id is marked there too:
`actions = { ITAM.assigningId(function(ctx) ITAM.actions.assignId(ctx) end) }`.
This is the default workflow, to copy and change.

**Set it with `config.setLuaValue`, not inside `config.set`.** `config.set` converts
its value to JS, and a function in it comes back as a JS wrapper whose calls copy
every table they receive or return: an action that changes `ctx` (the page after a
move) would change a copy. `config.setLuaValue` keeps the value as Lua. The same
holds for a plain table that contains functions (conditions, actions, `confirm`).
ITAM refuses a workflow set the other way, with the message
`dr.workflow was set with config.set, which hands copies to its functions: set it with config.setLuaValue("itam.dr.workflow", …)`.
Put the call after the `config.set { itam = … }` block.

```lua
config.setLuaValue("itam.dr.workflow", function()
        local cond, act = ITAM.cond, ITAM.actions
        return {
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
              when = { cond.anyVote("reject"), cond.noPageInForce },
              actions = { act.deleteDraft { rounds = false } } },
            { name = "rejected", label = "Rejected", from = "proposed", to = "rejected", auto = true,
              when = { cond.anyVote("reject") }, actions = { act.archiveSelf("Decision/Archive/") } },
            { name = "toDraft", label = "Changes requested", from = "proposed", to = "draft", auto = true,
              when = { cond.anyVote("changes") },
              actions = { act.archiveSelf("Decision/Archive/", "rejected"), act.newVersion } },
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
                local version = tonumber(ctx.fm.version) or 1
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
end)
```

#### roles and area defaults

A **role** is the name of a frontmatter field that holds people: `deciders`,
`informed`, or any you invent (`security`). People are written as one string of
space-separated `@name`s, on the page (`deciders: "@anna @ben"`) and in the
configuration (`dr.deciders = "@me"`). ITAM writes them quoted, because YAML
cannot start a plain value with `@`. A comparison with `identity.own()` ignores
the `@` and the case; a list of strings is read too.

An entry of `dr.areas` is a name or a table with the name and the lists of the
roles. Both forms may be mixed, and `ITAM.hint("areas")`, the schema and
`validate` use the names only:

```lua
areas = {
  "knowledge",
  { name = "infrastructure", deciders = "@anna @ben", informed = "@ops" },
  { name = "security",       deciders = "@carla",     informed = "@ops @audit" },
}
```

A decision with `area: [infrastructure, security]` gets the union, without
duplicates, of the list on the page and of every area: `deciders` `@anna @ben
@carla`, `informed` `@ops @audit`. The action `ITAM.actions.resolve(role)` does
this and writes the result into the page; the default workflow runs
`resolve("deciders")` at **submit**, so the sealed page shows exactly who must
approve and a later change of the configuration does not touch an approval
under way, and `resolve("informed")` on entering **accepted**. `dr.deciders` is
only the pre-fill of the template. A role nobody is in is left alone.

Conditions and actions take the role as an argument:
`ITAM.cond.isIn(role)`, `isOwnerOr(role)`, `hasRole(role)` (the page or, before
`resolve`, its areas), `quorum(vote, role)`, `majority(vote, role)`,
`allVoted(role)` and `ITAM.actions.requestVotes(role)`, `inform(role)`; where
the role is left out it is `deciders` (`informed` for `inform`). A new role
needs no code: `security = "@carla"` on an area, `resolve("security")` at
submit and `quorum("approve", "security")` on accept (plus a transition for
`isIn("security")` to vote).

Read once when the library loads (`System: Reload`).

#### the bar, the commands and the first change to a sealed page

With a workflow in use, every `dr` page shows a bar on top (a view with
`dock = "page-top"`): the state, the version, the seal (✓ sealed, ⚠ changed
since sealed, ✎ not sealed), the votes so far ("2 of 3 voted", counted for the
role of the quorum/majority/allVoted condition of the state), the people of every
role the workflow names (so after `resolve` the exact deciders), and one button
per manual transition. A transition that is about the person (see the
conditions above) is not drawn for someone it does not concern; a blocked one
with an offer is the offer's button (*Continue working on version 2*), any
other blocked one is drawn muted with the reason as its tooltip and a click
opens a picker. Every manual transition is also a command,
`ITAM: <transition name>`, which does what the button does. When a transition
ends on another page (a new draft, a page moved to another folder) the editor
goes there.

**Typing on a sealed page is the same action as the modify button** and runs the
same code (`ITAM.bar.invoke`). When the page is loaded ITAM keeps its text in
memory if it matches its seal (otherwise the bar shows ⚠ and nothing happens, as
there is no verified text to put back). On the first change, whether typed, from
a checkbox or from the frontmatter form, the page gets that text back and ITAM
invokes the page's *draft-making transition*, the first manual transition from
its state, in the order of the workflow, whose target state is not sealed (in the
default workflow **modify**), with the change. What follows is what the button
does:

- allowed: its confirmation (modify asks *Start version 3 as a draft? This
  version stays in force.*; **Cancel** is first, so Enter cancels). When the
  transition is picked it runs, the change goes into the new draft (the new body
  plus every frontmatter key that differs except `status`, `version` and
  `approvals`; comments inside a changed frontmatter do not carry over) and the
  editor opens the draft; the sealed page keeps its text. Cancel or Escape: the
  sealed text stays back. A refused run puts the change back;
- blocked (for example an open draft): the sealed text is put back first, then
  the blocked picker (`modify is not possible yet`, the reason, the offer
  highlighted so that Enter opens the draft, and **Cancel**); the change is not
  kept, Escape and Cancel stay on the page;
- hidden for the person: refused with the reason in a notification, the sealed
  text stays back;
- no such transition (a page in `proposed` or in an archive state): the sealed
  text is put back with a notification that the page is sealed in that state. A
  change during approval goes through **requestChanges**.

A change made while a question is open (a second letter typed before the picker
has the focus) is not kept: when the question closes, a page that is still sealed
with the seal it had gets its sealed text back, also when the editor has gone on
to the draft. A run that re-sealed or moved the page is left alone.

After a run that changes or re-seals the open page (a vote) the text kept in
memory becomes the new sealed text. Nothing happens while ITAM changes pages, and
none when SilverBullet reloads a page whose new text is its seal (changed by a run
elsewhere). The pickers and the page-top view depend on SilverBullet 3.0.1's
`editor.filterBox`, `event.listen` and `view.define`.

#### the detection page

`${ITAM.views.drChanged()}` (put it on a page of its own) shows, every section
always, an empty one saying *none*:

- **Changed since sealed**: pages in a sealed state whose text differs from
  their seal (the hash is `crypto.sha256` of the page with line endings
  normalised to LF, so CRLF against LF is no change), each with **Re-issue**:
  after a question (Cancel first) the seal is taken over the page as it is now
  (`ITAM.drReissue(page)`). Look at the change first, with *Revision: Page
  History*. Votes cast on the old text are not carried over; they show under
  *Votes that no longer count*. There is no button for all of them;
- **In a sealed state and not sealed**, with **Seal all**: after one
  confirmation that names the pages, ITAM seals them as they are now. Pages that
  changed are not sealed this way: look at them first, and undo an accidental
  change with SilverBullet's *Revision: Page History*;
- **Votes that no longer count**: a vote whose `version` or `sha256` is not the
  page's now (a vote counts only for the version and text it was cast on);
- **Status that is not a state** of the workflow;
- **Seals of pages that no longer exist**, with **Remove** (the seal and the
  acknowledgements of that page); without a workflow in use the section is
  **Seals left without a workflow**, which lists every entry, pages that exist
  included;
- **Seals issued again**: the record, newest first, with the page, the time, the
  person and the kind: `rename` (by ITAM after a rename, with the old and the new
  name; see **Links** below) or `manual` (**Re-issue**). It is kept for good;
- **Seal pages that cannot be read**: somebody edited or damaged one. The decision
  shows as changed and cannot be sealed until the `yaml` block is repaired, for
  example with *Revision: Page History*. For the page `dr.seals` itself that holds
  for every decision; for a page `Run <id>` its run cannot be rewound;
- **Unfinished run**, each with **Rewind**: a run died after its first write. After a
  question that names the pages, its journal is replayed backwards. When a page was
  changed since, the run cannot be rewound, and the question is whether to forget it,
  which leaves the pages as they are. A run that is going in another browser right now
  shows here for a moment too: look at the time and the person first. A run of an older
  ITAM that was moved (see **Update from 0.11.5 or older**) says so: it may have
  finished, and ITAM cannot tell whether its pages changed since;
- **Configuration check**: what `ITAM.checkWorkflow` found. A refused workflow is
  not in use (no bar, no seals); information is unreachable states, transitions
  nobody can run, and automatic transitions from the same state with their order.

The data behind it is `ITAM.drReport()`. Without a workflow in use the page says
so and shows the check and the seals left behind (below).

**Removing a workflow.** The seals outlive the workflow: every decision
that was once sealed keeps its entry. A client without a workflow in use
(`dr.workflow` removed on purpose, or refused) does not change a page that has
an entry, whatever the change, because it cannot tell that case from another
client having put a workflow in use that this one has not loaded yet. *ITAM: New
Version* and the Proposals library refuse with a message that names both causes:
for the second one run *System: Reload* and *Space: Reindex*; for a workflow that
was removed on purpose, the page is released with **Remove** in the section
*Seals left without a workflow* of the detection page (`ITAM.drRemoveSeal(name)`),
which deletes the entry and the acknowledgements of that page. For a page that
exists, **Remove** asks first (a picker whose Enter cancels; Cancel changes
nothing): the seal and the acknowledgements are lost, and if other clients use a
workflow the page stops being protected for them too. An entry whose page is gone
is removed without a question. After that the
page gets its new versions like any decision without a workflow.

#### the diagram

`${ITAM.views.drLifecycle()}` draws the configured workflow as a fenced
`mermaid` `stateDiagram-v2`: an edge per transition (`name [conditions]`, an
automatic one `(auto N) name [conditions]` with N its place among the automatic
transitions from that state), conditions by their name with their role
(`quorum(approve, deciders)`, `isIn(security)`), the end for a transition with
`to = nil`, a note on a state that only an action reaches (`superseded` through
`archiveCurrent`), and a state nothing reaches highlighted as a problem. It
renders where a Mermaid library is installed (a global `mermaid` with a
`diagram` function: the view then returns `mermaid.diagram(text)`, and the
configuration check is left to the detection page) and reads as source where it
is not; ITAM depends on neither. The text is `ITAM.drLifecycleText(workflow)`.

#### what waits for you

`${ITAM.views.drMine()}` lists for `identity.own()`:

- **Votes to cast**: pages in a state whose automatic transitions count the votes
  of a role (`quorum`, `majority`, `allVoted`, any role) where you are in that
  role and have not voted on this version and text;
- **To acknowledge**: pages in the state an `inform` action leads to (by default
  `accepted`) where you are in the role of that action (the page's own list,
  else the same key of `dr` in the configuration) and have not acknowledged this
  version. **Acknowledge** records `acks[name] = { version, date }` with the seal
  of the page; a new version has to be acknowledged again.

`identity.own()` is self-declared in SilverBullet 3.0.1: votes and
acknowledgements are a record, not protection. The trustworthy record is the
server-side commit attribution of Revisions.

#### for people and agents: the lifecycle of a decision

The whole lifecycle in one paragraph: a decision starts as a **draft** (`draft`,
version 1, no `id`) in `Decision/Drafts/`. **Submit** resolves the role lists
(`deciders`) from the page and its areas, assigns the `id` and copies the
deciders into `recipients` so they find it in their Mention Inbox; the page is
`proposed` and sealed. Each decider votes (**approve**, **requestChanges**,
**reject**); a vote re-seals the page. Automatic transitions then decide, in
list order and the first that holds fires: a rejection archives the draft (or
deletes it when no decision is in force), a request for changes archives this
version and starts the next draft (`version` + 1), and when every decider has
approved the page in force is archived as `superseded`, the page moves to
`Decision/Approved/` as `accepted` and `recipients` become the `informed`
people, who **Acknowledge**. A proposed decision nobody can vote on (a typo in
`deciders`, a decider who left) is freed by **withdraw**, which the owner or a
decider may use: it goes back to `draft` with the votes cleared (`version` and
`id` stay); correct the page and submit again. A decision in force is never edited: **modify**
copies it to a new draft, **retire** moves it to `Decision/Archive/` as `<name> v<version>` (`moveTo(folder, true)`, the
naming of every archive copy). The first
change to a sealed page asks what to do (see the bar above); the detection page
shows what changed anyway.

**Links.** Two transitions rewrite links when a page moves. **accept** (`relinkDraft`)
rewrites every link to the draft's name, in any page's text or frontmatter
(`[[Decision/Drafts/X]]`; an alias, header or position is kept), so that it
points to `Decision/Approved/X`, in the accepted page itself too; links to the
page in force already point to that name and stay. A link inside code (a code
span, a fenced block, also one indented in a list or inside a quote) is not a
link and is left as it is; a link whose alias holds a code span is a link.
Where it is not clear whether a link is in code, it is rewritten: a link left
behind would point to a page that is gone. Accept reads every page of the
space for this, and not the index: the index lags behind a write, and it may
hold a page without its links (a page with conflict markers), so a link to the
draft would be left behind. **retire** (`relink`) rewrites the `dependsOn`,
`related` and `supersedes` of the other decisions to the archive copy, and
nothing else. A sealed page changed this way is sealed again, and the votes
already cast on a decision under vote are carried over to the rewritten text:
the rename of another page does not make anyone vote again. **toDraft** and **rejected** rewrite
nothing: the archive copy of the page under vote has its own versioned name, and
the old name is taken by the next draft (toDraft, so the links follow the
decision) or is free (rejected). No other transition moves a page.

**A rename by a person** (*Page: Rename*, a prefix or folder rename, a move in
the space tree) makes SilverBullet rewrite the links in the linking pages, sealed
decisions among them. With a workflow in use ITAM listens to `file:renamed` and
puts this right, with nothing to click:

- for a page that no longer matches its seal, the old names are put back into the
  links of a copy; if the copy is exactly the sealed text, the rename is the only
  change, and the page is sealed again by the person who renamed. Votes already
  cast on a decision under vote are carried over;
- a sealed decision that is itself renamed takes its seal and its
  acknowledgements along, unless the new name has a seal already (its record has
  the same old and new hash when its text did not change);
- each seal issued again is recorded with the seal and listed on the detection
  page under *Seals issued again*; a notification names the pages sealed again,
  those whose seal only moved with them, and the linking pages that stay changed.

Everything else stays *changed since sealed*, for a person to look at and
**Re-issue** on the detection page: a page that differed from its seal before the
rename, one that already had a link to the new name, a link to the renamed page in
another form (a Markdown link `[text](Page)`, `[[^Page]]`, `[[Page$anchor]]`, a
link inside a data block), a link that SilverBullet writes in a short form or with
other quotes in the frontmatter, a relative Markdown link of a decision moved to
another folder, and every rename made outside SilverBullet (it announces none).

Copy this onto the decisions index page (`dr.tagPage`), so that people and agents
read it:

> **Where a decision is decides what it means.**
>
> - `Decision/Drafts/`: drafts and drafts in approval. Not binding; read them.
> - `Decision/Approved/`: decisions in force. Binding.
> - `Decision/Archive/`: superseded, rejected and retired copies. Not binding;
>   there is no need to read them.
>
> Agents create and edit drafts in `Decision/Drafts/` only. They never change
> `status`, `version`, `id`, `approvals`, `supersedes` or the role lists
> (`deciders`, `informed`, and any other role). Everything else happens through
> the bar on the decision page: submit, vote, modify, retire.

### when the configuration is read

The library reads `types`, `statuses` and `dr.statuses`, builds the schemas
and sets the `dr` tag page when it loads; `validate` checks `status` against
the same values. It carries `-- priority: -10`
([load order](https://silverbullet.md/Space%20Lua)), so it loads after every
script without a priority, whatever page your `config.set` is on. A
`config.set` with a priority below -10 comes too late. After a change to
the configuration run `System: Reload`, then `Space: Reindex`.

## Usage

### what pages call

| Call | Where |
| --- | --- |
| `${ITAM.views.page(_CTX.currentPage.name)}` | the last line of every object page: the view for its kind |
| `${ITAM.views.index("host")}` | the index page next to each kind's folder (`host`, `service`, `storage`, `network`, `policy`, `job`, `dr`) |
| `${ITAM.views.copies()}` | the policy index: copies and offsite copies of every protected storage |
| `${ITAM.views.architecture()}` | the entry page: hosts by site, with their networks |
| `${ITAM.views.types()}` | any page: the allowed `type` values of every kind in this space, as a table, so a page need not copy them |
| `${ITAM.views.types("host")}` | any page: the allowed `type` values of one kind (`host`, `service`, `network`, `storage`, `policy`, `job`) as an inline list, in the configured order |
| `${ITAM.views.decisions { area = "…", statuses = { "…" }, relations = { "dependsOn", "related", "supersedes" } }}` | a decision index: the decisions as a graph; every option is optional; `area` keeps the decisions of that area, also those that list it among several |
| `${ITAM.views.drDueForReview(180)}` | a decision index: active decisions not reviewed for that many days (default: `reviewDays`) |
| `${ITAM.views.drProvisional()}` | a decision index: the provisional decisions, longest unchanged first |
| `${ITAM.views.drChanged()}` | the detection page (with a workflow): changes to sealed pages, votes that no longer count, unknown statuses, orphaned seals, the seals issued again, an unfinished run, the check of the configuration; buttons **Re-issue**, **Seal all**, **Remove**, **Rewind** |
| `${ITAM.views.drLifecycle()}` | the configured workflow as a Mermaid `stateDiagram-v2` (readable as source without a Mermaid library) |
| `${ITAM.views.drMine()}` | what waits for you: the votes to cast and the versions to acknowledge; button **Acknowledge** |

A page calls `ITAM.views.*` only. The rest of the `ITAM` namespace
(configuration, lists, helpers, schemas) and `ITAM.backup` (the chain) are the
library's own; a space that restricts what pages may call (an allowlist) needs
`ITAM.views.*` and nothing else.

### the views

| Kind | Sections |
| --- | --- |
| host | Services, Storage, Jobs, Networks: what it offers, holds, runs, connects to |
| service | License (its `license`, only when set), Policies (its `policies`, with their type), Exposes (services whose `exposedVia` is this page), Logs in (`authVia`), Used by (`dependsOn`) |
| storage | Stack (the layers below and above, along `on`), Backup chain (with copies and offsite count), Backup diagram |
| network | Diagram, Members (hosts first); on a LAN also Addresses (every `lanIp` on it, macvlan containers of its hosts included) |
| policy | Storage under the policy (with copies and offsite count), Services under the policy (with their host), Jobs implementing it |
| job | Copies (source to target) |
| decision (`dr`) | Governs (objects whose `decision` is this page) |

Every section is always shown (except the service License line, which only appears when set); an empty one says *none*. Lists are sorted by
`type`, in the order of the type list, then by name. Tables are built as
Markdown; a view with a diagram converts its tables to HTML and joins
everything into one block, each section and diagram in its own `div`.

### the rules the schemas enforce

* A host needs a `location` unless its type is `external`; an `unused`
  reservation needs `lanIp`; every other host needs a `role`.
* Storage that is part of no host needs a `location`.
* A job type with `copy` needs a `source`, and a `target` too unless it has
  `inPlace`. An `inPlace` job keeps its copy on the same storage, whatever else
  is listed as target.
* A `location` must be one of `sites`, and an `area`, or each value of a list
  of areas, one of `dr.areas`, when those lists are configured.
* `type` and `auth` must be in the list of their kind. A service's `type` may
  be a list when it runs differently per host.
* A service may have a `license`, a string with an SPDX licence expression
  (`MIT`, `Apache-2.0`, `AGPL-3.0-only`). For software offered under several
  licences it holds the one the installation uses it under. It is optional and
  not checked against the SPDX list.
* `status` must be one of the values configured for the kind (`statuses`,
  `dr.statuses`), and is required unless the kind's entry says `optional`. A
  kind without `status` does not check the field.
* A `domain` is an extra tag on a service of type `external`: `registered`
  and `renewal` are dates (`YYYY-MM-DD`), `mail` says who handles mail for it.

### building blocks

Usable on their own in Space Lua: `ITAM.views.linkedTo(tag, field, page)` (pages
whose `field` points to `page`), `ITAM.views.network(name)` (a network and
everything on it), `ITAM.views.stack(name)` (the storage layers around a storage;
`nil` when it stands alone), `ITAM.backup.chain(name)`, `ITAM.backup.summary(name)`,
`ITAM.backup.diagram(name)`, and the helpers in `ITAM` (`ITAM.list`, `ITAM.link`,
`ITAM.unlink`, `ITAM.short`, `ITAM.pages(tag)`, `ITAM.page(name)`,
`ITAM.byName(tag)`, `ITAM.copies(job)`, `ITAM.typesOf(kind)`,
`ITAM.definitionOf(kind, name)`, `ITAM.statusOf(kind)` (the `status` field of a
kind as `{ values, optional }`, `nil` for a kind without one; `"dr"` answers with
the lifecycle), `ITAM.drStatuses`, `ITAM.drDots`, `ITAM.drActive`,
`ITAM.drStatusOf(name)` (one value of the lifecycle with its properties),
`ITAM.flowchart()`).

### commands

Each page template adds one command that creates a page of its kind:

* `ITAM: New Host`
* `ITAM: New Service`
* `ITAM: New Storage`
* `ITAM: New Network`
* `ITAM: New Policy`
* `ITAM: New Job`
* `ITAM: New Decision`
* `ITAM: New Version`: on the current decision, saves the editor, asks
  "Archive version n as A and start version n+1?" and runs the step below.
  Run it before editing the decision.

### new versions of a decision

`ITAM.newVersion(page, options)` makes a new version of a decision (a page tagged
`dr`); the Proposals library calls it when a person applies a proposal, and holds
no decision rule of its own. There are two paths, by whether a workflow is in
use.

#### with a workflow

With `dr.workflow` set and in use, applying a text to a decision does what typing
on the sealed page does: it runs the page's draft-making transition (the first
manual transition from its state whose target state is not sealed, and only from
a state with `inForce`; *Modify* in the default workflow, and none for a
`proposed` page, so a decision in the vote is never withdrawn by a proposal; a
workflow without any `inForce` state has no such transition, which
`ITAM.checkWorkflow` reports as information) and carries the change into the new draft. Nothing here
names a state, a transition, a folder or a role: all of it comes from the
workflow and the configuration.

`ITAM.versionPlan(page, oldText, newText, opts)` answers (`opts.me` overrides
`identity.own()`; nothing is written):

* `nil` for a page that is not a decision, or for a decision in a state that is
  not sealed (a draft): the text is written in place. A text that changes
  `status`, `version` or `approvals` of a draft is refused (the workflow sets
  them).
* `{ refuse = reason }` when the workflow is set but refused (see the detection
  page); when the status is not a state of the workflow; when the state is
  sealed and the seal does not hold (changed since sealed, or not sealed: there is
  no verified text to start a draft from); when the state has no draft-making
  transition (a decision under review or archived is refused, not edited); when a
  condition of the transition fails for the person (its reason, for instance the
  open draft); when `newText` changes `status` or `approvals`, or sets `version`
  to anything but the current n or n+1.
* otherwise `{ transition, label, from, to, draft, question, text }`: the
  transition, the versions n and n+1, the name of the draft (`nil` when an action
  of the space's own makes it; `copyToDraft(folder)` gives
  `<folder><last part of the name>`), the question of the transition (its
  `confirm`) and the text the draft gets: the body of `newText` and every
  frontmatter key that differs, except `status`, `version` and `approvals`, on top
  of what the run sets.

`ITAM.newVersion(page, { text, me })` decides again on the page as it is. A draft
gives `nil, "no new version: write the page"` (the caller writes), a refusal gives
`nil, reason`, and a plan runs the transition through `ITAM.run`, with the change
carried into the draft inside the same run: a failure at any point rewinds
everything (no draft, the page in force byte-identical and sealed, no journal).
The `confirm` of the transition is not asked: the caller's review is the
confirmation. It returns the name of the draft page. Submit, the votes and the
acceptance are the workflow's own; acceptance archives the old version.

#### without a workflow

This is a step that makes the versions itself; it is used when a proposal raises
`version`. The page name never changes and the page always holds the version in
force.

* The archive folder is `dr.archive` (with or without a trailing `/`): every
  version of every decision goes there. Without it, it is the subfolder
  `Archive` of the decision's own folder: version 2 of `Decisions/Area/Foo` goes
  to `Decisions/Area/Archive/Foo v2`, a decision at the top level to
  `Archive/Foo v2`.
* The step writes the copy first: the page text unchanged except
  `status: superseded` (a single-line edit, so comments and every other line
  stay), under `<archive folder>/<last part of the name> v<n>`, where n is the
  `version` of the page (1 when missing). A copy that exists with the same text
  is reused; with another text the step refuses and writes nothing. Then the
  page gets `version: n+1`, `date` today and `supersedes` without the links to
  earlier versions of this decision (other links stay) plus a link to the copy,
  so the copies form a chain. An open page is changed through the editor.
  With `options.text` the page gets that text instead (its `version` must be
  n+1), in one write.
* If the update of the page fails after the copy was written, nothing is undone;
  a rerun reuses the copy and finishes.
* The step refuses a page that is not a decision and a page that counts as
  archived. (`ITAM: New Version` also refuses with `dr.workflow` set: the
  bar and the transitions make the versions there.) A page counts as archived with `status: superseded`, or when it
  lies in its archive folder (`dr.archive`, or an `Archive` subfolder).
* `ITAM.versionPlan(page, oldText, newText)` answers, for the Proposals library,
  `nil` (no step), `{ from, to, archive }` or `{ refuse = reason }`.

Only a change of substance raises `version`; wording edits do not, also on
`provisional` decisions. Archived versions are not edited: the step and the
Proposals library refuse, but a person's own edit is not blocked outside the
seals of the workflow.

### page templates

The templates are installed next to this page, under `ITAM/Templates/`, and read
`pagePrefix`, `sites`, `dr.areas`, `dr.deciders`, `dr.owner`, the type lists
and the status values from the configuration, so a new page proposes the right
folder and lists the allowed values as comments. The `status` line carries the
first configured value of the kind; for a kind without `status` it is empty.

### notes

* The diagrams use `mermaid.diagram` and `mermaid.relationGraph` of the
  Mermaid library: install `Mermaid` from the SilverBulletMD repository.
  Without it the views with a diagram fail.
* `relationGraph` shows at most 60 nodes by default; the backup, stack,
  architecture and decision diagrams build their own flowcharts and have no
  such cap.
* A replica (one storage kept in sync on several hosts) lists its hosts in
  `partOf` and the layer under each copy in `on`; the summary counts one copy
  per host. The same software on several hosts is one service.
* Not tested with Silverbullet+

## Code
