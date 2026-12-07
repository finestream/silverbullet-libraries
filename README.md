# SilverBullet Libraries

A collection of my libraries and plugins for [SilverBullet](https://silverbullet.md).

## Available libraries

| Library | Description | Status |
|---------|-------------|--------|
| [Kanboard](src/kanboard/kanboard.md) | Integration between SilverBullet and Kanboard. | 🚧 In development |
| [ImageGallery](src/imagegallery/imagegallery.md) | Paginated thumbnail galleries for the images in your space. | 🚧 In development |
| [ITAM](src/itam/itam.md) | IT asset management: document hosts, services, networks, storage, policies, jobs and decisions as pages: tag schemas, generated views and diagrams, page templates. | 🚧 In development |
| [Utilities](src/utilities/utilities.md) | Space-wide helpers: a health table of what needs attention and a remark: a comment with date, time and author. | 🚧 In development |
| [Proposals](https://github.com/finestream/silverbullet-mcp-server/tree/main/library) | Review of the change proposals that agents make through the SilverBullet MCP server. Lives in that repository and is only listed in `REPO.md`, so the Library Manager installs and updates it from there. | 🚧 In development |

Each library is versioned and released on its own; see `make help`.

## Installation

Install the libraries directly from within SilverBullet using the Library Manager.

Repository index:

```
https://raw.githubusercontent.com/finestream/silverbullet-libraries/main/REPO.md
```

## Releases: `edge` and `latest`

Each library is released on its own and has two moving labels, git tags that a library URI can point to:

| Tag | Moves |
|---|---|
| `<lib>-vX.Y.Z` | never: the commit that holds that release |
| `<lib>-edge` | automatically with every release of the library (workflow [`release.yml`](.github/workflows/release.yml)) |
| `<lib>-latest` | only by hand, with the workflow [`promote-latest.yml`](.github/workflows/promote-latest.yml) |

`<lib>` is `kanboard`, `imagegallery`, `itam` or `utilities`. `REPO.md` points every library at `<lib>-latest`, so the Library Manager installs and updates the promoted release. To follow the newest release instead, install from the `edge` URI, e.g.:

```
https://github.com/finestream/silverbullet-libraries/blob/kanboard-edge/releases/Kanboard.md
```

A release is `make bump-…-<lib>` and `make release-<lib>` in a pull request; once it is merged, `release.yml` tags the commit that holds the release files `<lib>-vX.Y.Z` and moves `<lib>-edge` to it. A release never moves `<lib>-latest`. To point it at a released version (newer or older), run the workflow once with the library and the version; it moves `<lib>-latest` and nothing else, and refuses a version that was never released:

```sh
gh workflow run promote-latest.yml -R finestream/silverbullet-libraries -f library=kanboard -f version=X.Y.Z
```

## Development

The `test` check parses every Lua fragment, builds the libraries, assembles the test space and tests the release labels against a throw-away repository. To run the same steps locally (needs `make`, `luac5.4` and `git`):

```sh
for f in src/*/*.lua; do luac5.4 -p "$f"; done
make build
make testspace
test/release-refs.sh
```

## Disclaimer

This code is provided **as-is**, **without any kind of support or warranty**. I do not provide user support, bug-fixing, and/or feature development. 

✅ All types of contributions are welcome, including bug fixes, refactoring, documentation improvements, and optimizations.
