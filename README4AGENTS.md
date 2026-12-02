# org-roam-lbug: integration guide for agents

This file is for an agent asked to "add org-roam-lbug to my setup". Follow the
sections that match what the user wants:

- **A**: gptel tools in their Emacs
- **B**: an MCP server for other agents
- **C**: link curation

Always do section 0 first.

Facts to keep in mind:

- Org files are the source of truth. The `.lbug` file is a derived snapshot,
  and deleting it is always safe.
- The user's `org-roam.db` is never read or written. The extractor keeps a
  private SQLite cache.
- Agents only ever open the graph read-only. Writes happen only in curation
  mode, and only to a staging copy.

## 0. Prerequisites

1. **Emacs ≥ 30.1** with **org-roam ≥ 2.3**, and `org-roam-directory`
   configured.
2. **`lbug` CLI** on `PATH`, tested with 0.23.1. A prebuilt binary needs glibc.
   ```sh
   V=0.23.1; ARCH=$(uname -m)            # x86_64 | aarch64 (macOS: osx-arm64 / osx-x86_64)
   curl -fsSL "https://github.com/LadybugDB/ladybug/releases/download/v$V/lbug_cli-linux-$ARCH.tar.gz" \
     | tar xz -C ~/.local/bin lbug
   lbug --version
   ```
   If `lbug` is not on `PATH`, set `org-roam-lbug-executable` to its full path.
3. **`diff`** (diffutils). Only curation uses it.

## A. gptel integration (inside the user's Emacs)

Put this in the user's init. Adapt it to their package manager. The repo URL
is `https://github.com/SemyonSinchenko/org-roam-ladybug.git` and the feature is
`org-roam-lbug`.

```elisp
(use-package org-roam-lbug
  :vc (:url "https://github.com/SemyonSinchenko/org-roam-ladybug.git")
  :after org-roam
  :custom
  ;; Tags marking hub nodes (Node.is_hub). Ask the user which tag they use.
  (org-roam-lbug-hub-tags '("umbrella"))
  :config
  (org-roam-lbug-autosync-mode 1))   ; rebuild after saves in this Emacs

(with-eval-after-load 'gptel
  (require 'org-roam-lbug-gptel)
  (org-roam-lbug-gptel-register))     ; defines tools + preset `org-roam'
```

Then run `M-x org-roam-lbug-sync-db` once. It is async; the message
`org-roam-lbug: built N nodes, M links` means it worked.

To use it from gptel:

- start a prompt with `@org-roam` (preset: tools plus a system message), or
- enable the tool category `org-roam` in `gptel-menu`.

Tools:

| tool | purpose |
|---|---|
| `roam_search(query, limit?)` | keyword search over titles, aliases, tags and text |
| `roam_node(id_or_title)` | a note's full text, links and backlinks |
| `roam_query(cypher)` | one read-only Cypher query. The schema and dialect notes are in the tool description. |
| `roam_sync()` | rebuild the graph. Only present if `org-roam-lbug-tools-allow-sync` is set. |

Freshness:

- Saves in this Emacs trigger a debounced rebuild through
  `org-roam-lbug-autosync-mode`.
- External changes (git pull, sync tools) are detected on every tool call.
- By default the tool result then ends with
  `WARNING: knowledge graph is out of sync on N file(s) …`.
- With `(setq org-roam-lbug-tools-sync-on-call t)` the graph is rebuilt before
  answering instead.

### Options

| variable | default | meaning |
|---|---|---|
| `org-roam-lbug-db-file` | `~/.emacs.d/org-roam-lbug/org-roam.lbug` | snapshot path |
| `org-roam-lbug-cache-db-file` | `~/.emacs.d/org-roam-lbug/cache.db` | private org-roam cache |
| `org-roam-lbug-executable` | `"lbug"` | CLI path |
| `org-roam-lbug-hub-tags` | `("umbrella")` | tags that set `is_hub` |
| `org-roam-lbug-autosync-idle-delay` | `3` | debounce, seconds |
| `org-roam-lbug-tools-sync-on-call` | `nil` | rebuild a stale graph before answering |
| `org-roam-lbug-tools-allow-sync` | `nil` | expose `roam_sync` |
| `org-roam-lbug-tools-max-rows` / `-max-cell-chars` / `-max-body-chars` | 100 / 1500 / 6000 | output limits |
| `org-roam-lbug-gptel-system-prompt` | built-in | system message of the preset |
| `org-roam-lbug-batch-variables` | org-roam excludes, todo keywords, … | variables forwarded to the batch extractor |
| `org-roam-lbug-batch-init-file` | `nil` | elisp loaded by the extractor (custom link types, etc.) |
| `org-roam-lbug-export-keep-blocks` | `("org")` | export block/snippet types kept in bodies |
| `org-roam-lbug-export-backend` | `org` | backend whose export options apply |

After changing `org-roam-lbug-tools-allow-sync`, call
`(org-roam-lbug-gptel-register)` again.

**Config parity.** The extractor runs `emacs -Q --batch`. If the user's org
parsing depends on settings that are not in `org-roam-lbug-batch-variables`
(custom link types, `org-roam-db-node-include-function` defined in their
init), put them in a file and point `org-roam-lbug-batch-init-file` at it.

## B. MCP server

The server is plain Elisp in `emacs --batch`, speaking stdio JSON-RPC. It owns
its own snapshot and cache, so it does not need the user's running Emacs.

```sh
bin/org-roam-lbug-mcp --roam-dir ~/org/roam --db ~/.cache/org-roam-lbug/org-roam.lbug
```

Options:

| flag | meaning |
|---|---|
| `--mode read\|curate` | default `read` |
| `--allow-sync` | expose `roam_sync` |
| `--sync-on-call` | rebuild a stale graph before answering |
| `--allow-apply` | curation: allow writing to org files |
| `--cache-db FILE` | private org-roam cache |
| `--lbug PATH` | `lbug` binary |
| `--hub-tags a,b` | hub tags |

Environment:

- `ORG_ROAM_LBUG_ELPA`: the package dir holding org-roam (for example
  `~/.emacs.d/elpa`).
- `EMACS`: the Emacs binary.

The graph is built on first start (seconds).

Client config, for example a project `.mcp.json` or Claude Code:

```json
{
  "mcpServers": {
    "org-roam": {
      "command": "/path/to/org-roam-ladybug/bin/org-roam-lbug-mcp",
      "args": ["--roam-dir", "/home/USER/org/roam",
               "--db", "/home/USER/.cache/org-roam-lbug/org-roam.lbug", "--allow-sync"],
      "env": { "ORG_ROAM_LBUG_ELPA": "/home/USER/.emacs.d/elpa" }
    }
  }
}
```

When installed via `:vc`, the checkout is under `package-user-dir`, for example
`~/.emacs.d/elpa/org-roam-lbug/bin/org-roam-lbug-mcp`.

### Container (recommended for untrusted agents)

```sh
podman build -t org-roam-lbug -f container/Containerfile .
podman run -i --rm --network=none \
  -v ~/org/roam:/notes:ro -v org-roam-lbug-data:/data org-roam-lbug [extra flags]
```

The image is Debian-based (`silex/emacs:30.2-debian`), so the glibc `lbug`
binary works. It needs network only at build time. As an MCP client command,
use `podman` with the `run …` arguments above. Mount the notes read-write
(without `:ro`) only for `--mode curate --allow-apply`.

## C. Link curation

Purpose: an agent improves link connectivity, for example by adding missing
note→hub links. The agent never writes Org text.

1. Start the server with `--mode curate`. It copies the snapshot to
   `<db>.staging.lbug`.
2. The agent uses the read tools, plus:
   - `roam_write(cypher)`: one statement on the staging copy;
   - `roam_curation_diff`: show pending edits;
   - `roam_curation_reset`: discard them.

   Add a link:
   `MATCH (a:Node {id:'…'}), (b:Node {id:'…'}) CREATE (a)-[:LINKS {count:1, context:'reason'}]->(b)`.
   Remove one: `MATCH (:Node {id:'…'})-[l:LINKS]->(:Node {id:'…'}) DELETE l`.
3. Apply the edits, either:
   - with `--allow-apply`, through the `roam_curation_apply` tool; or
   - from the user's Emacs, with `M-x org-roam-lbug-curate-apply-staging`.
     It shows the patch and asks first. This needs
     `(require 'org-roam-lbug-curate)` and the same `org-roam-lbug-db-file`.

How edits are written:

- **Only `LINKS` edges are written back.** New nodes, property changes and
  similar are reported as ignored.
- **Skipped files:** a file is skipped if it changed since the snapshot (hash
  check) or has unsaved changes in Emacs.
- **Add:** link the first plain-text mention of the target's title or alias
  (plurals OK; never inside links, code, headlines or keywords). Otherwise
  append an item to an existing heading matching
  `org-roam-lbug-curate-related-regexp` (`Related…`). Otherwise create
  `* Related`.
- **Remove:** unlink `[[id:X][desc]]` to `desc`; drop list items holding only
  the link.
- **Verify:** check the node's id links, ID and title afterwards, and restore
  the file on mismatch. Then save. In a live Emacs this also updates
  org-roam's DB. Finally the graph is rebuilt.

Prompt template: `dev/curation-task.txt`.

## What goes into the graph: Org export rules

Text that Org export would drop is left out of node bodies, and links
inside it do not become `LINKS` edges. Curation never inserts a link there
either. The rules are Org's own:

- **Subtrees:** `:noexport:` (or `org-export-exclude-tags`) and `COMMENT`
  subtrees; with `:export:` select tags, everything else.
- **Comments:** `# …` lines and `#+begin_comment` blocks.
- **Drawers, archived trees, tasks, planning, clocks:** as configured by
  `#+OPTIONS`, `#+EXCLUDE_TAGS`/`#+SELECT_TAGS` and the
  `org-export-with-*` variables.
- **Backend-specific blocks:** `#+begin_export latex|html|…` and
  `@@latex:…@@`. Only types listed in `org-roam-lbug-export-keep-blocks`
  (default `("org")`) are kept.
- **Babel `:exports`:** `none` drops the block and its `#+RESULTS`;
  `results` drops the code and keeps the results. Header arguments are read
  without evaluating anything. Set `org-export-use-babel` to nil to ignore
  `:exports`.

Export variables set in the user's init are forwarded to the batch extractor
(see `org-roam-lbug-batch-variables`) when `ox` is loaded in their Emacs.

Nodes themselves are never dropped. A headline node inside a `:noexport:`
subtree still exists, with an empty body. `_Meta.links_not_exported` counts
the org-roam links that were skipped.

## Graph schema

```
(:Node {id, title, file, level, pos, olp[], todo, priority, scheduled, deadline,
        tags[], aliases[], refs[], is_hub, created, modified, body})
(:Node)-[:LINKS {count, context}]->(:Node)   one edge per linked pair
(:Node)-[:CHILD_OF]->(:Node)                 headline node -> enclosing node
(:File {path, hash, mtime})  (:_Meta {key, value})
```

- `created` comes from a `CREATED` property or the org-roam filename timestamp.
- `file` is relative to the roam dir.
- Query results reach the model as CSV-derived JSON: values are strings, and
  lists look like `[a,b]`.

## Security

`lbug -r` does not stop `COPY … TO` (writes files), `LOAD FROM` (reads files)
or `INSTALL`/`LOAD EXTENSION` (network, native code).

Agent Cypher is therefore rejected unless it is a single statement without:

- `COPY`, `LOAD`, `INSTALL`, `ATTACH`, `DETACH`, `USE`, `EXPORT`, `IMPORT`,
  `CHECKPOINT`, `BEGIN`, `COMMIT`, `ROLLBACK`;
- mutations (allowed only on curation staging, which also rejects schema
  changes).

For untrusted agents, use the container with `--network=none` and `:ro` notes.

## Troubleshooting

- **`No graph at …`**: run `org-roam-lbug-sync-db`. The MCP server builds on
  start.
- **Sync fails**: check the buffer ` *org-roam-lbug-sync*` (leading space).
  Common causes: `lbug` not found, or org-roam missing from the batch
  `load-path`.
- **`Unexpected WAL file`, or a stale `*.tmp-PID`**: delete the snapshot files.
  They are derived and safe to remove.
- **Bumping the schema**: snapshots from an older `org-roam-lbug-indexer-version`
  are reported as outdated. Rebuild them.
- **Known upstream issue** (`lbug` 0.23.1): JSON output modes drop repeated
  values. The package uses CSV and passes `--no_agent` (otherwise `AI_AGENT`
  changes the output format).

## Development

```sh
eask install-deps --dev && eask run script test   # integration tests need lbug
# LLM evals (DEEPSEEK_API_KEY): dev/gptel-eval.el (gptel tools), dev/mcp-agent.py (MCP + curation)
```
