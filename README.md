# SilverBullet Libraries

A collection of my libraries and plugins for [SilverBullet](https://silverbullet.md).

## Available libraries

| Library | Description | Status |
|---------|-------------|--------|
| [Kanboard](src/kanboard/kanboard.md) | Integration between SilverBullet and Kanboard. | 🚧 In development |
| [ImageGallery](src/imagegallery/imagegallery.md) | Paginated thumbnail galleries for the images in your space. | 🚧 In development |
| [ITAM](src/itam/itam.md) | IT asset management: document hosts, services, networks, storage, policies, jobs and decisions as pages: tag schemas, generated views and diagrams, page templates. | 🚧 In development |
| [Utilities](src/utilities/utilities.md) | Space-wide helpers: a tag cloud, a health table of what needs attention and a remark: a comment with date, time and author. | 🚧 In development |
| [Proposals](https://github.com/finestream/silverbullet-mcp-server/tree/main/library) | Review of the change proposals that agents make through the SilverBullet MCP server. Lives in that repository and is only listed in `REPO.md`, so the Library Manager installs and updates it from there. | 🚧 In development |

Each library is versioned and released on its own; see `make help`.

## Installation

Install the libraries directly from within SilverBullet using the Library Manager.

Repository index:

```
https://raw.githubusercontent.com/finestream/silverbullet-libraries/main/REPO.md
```

## Development

The `test` check parses every Lua fragment, builds the libraries and assembles the test space. To run the same steps locally (needs `make` and `luac5.4`):

```sh
for f in src/*/*.lua; do luac5.4 -p "$f"; done
make build
make testspace
```

## Disclaimer

This code is provided **as-is**, **without any kind of support or warranty**. I do not provide user support, bug-fixing, and/or feature development. 

✅ All types of contributions are welcome, including bug fixes, refactoring, documentation improvements, and optimizations.
