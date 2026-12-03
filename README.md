# bgit

Script for bundling one or more git repos for offline analysis — for uploading a
set of related repositories into a sandboxed environment where an agent can read
history and produce patches without network access.

## Usage

```text
git-bundle [OPTIONS]
```

### Options

| Option             | Description                                                     |
| ------------------ | --------------------------------------------------------------- |
| `-r, --repo PATH`  | Path to git repository (repeatable)                             |
| `--set FILE`       | Manifest listing repo paths (one per line, globs allowed)       |
| `--name NAME`      | Base name for a set archive (default: manifest name or `repos`) |
| `-o, --output DIR` | Output directory (default: current directory)                   |
| `-s, --submodules` | Include git submodules                                          |
| `--no-compress`    | Skip gzip compression                                           |
| `-h, --help`       | Show help message                                               |

### Output

A single repo produces a plain bundle:

```text
{repo-name}_{YYYY-MM-DD_HH-MM-SS}.bundle[.gz]
```

Multiple repos (`--set`, or more than one `-r`) produce one set archive:

```text
{set-name}_{YYYY-MM-DD_HH-MM-SS}.tar.gz
├── bundles/
│   ├── medre.bundle
│   └── medre-adapter-lxmf.bundle
├── manifest.tsv     # repo, bundle, sha, branch
└── restore.sh       # clones every repo from its bundle
```

## Bundling a set

List the repos in a manifest file — one path per line, `#` comments and blank
lines ignored, `~` expansion and globs supported:

```text
# medre.set
~/dev/medre
~/dev/medre-adapter-*
```

```bash
./bgit.sh --set medre.set -o ~/tmp/dev
```

`--set` combines with `-r`, so you can add one-off repos to a standing set:

```bash
./bgit.sh --set medre.set -r ~/dev/meshtastic -o ~/tmp/dev
```

Set files that describe your local machine are kept in `local-sets/`, which is
gitignored — put them there and they stay out of the repo while remaining
available to `--set`.

A set is one upload and one artifact. Repos that share no git objects (for
example a project and its extracted adapters) do not deduplicate, but they are
combined into a single archive, and every repo is restored in one step.

## Restoring in the sandbox

```bash
tar xzf medre-stack_2026-10-14_07-11-32.tar.gz
./restore.sh ./repos
```

`restore.sh` clones each repo from its bundle, checks out the exact recorded SHA
on a branch of the same name, and skips any repo whose directory already exists.
It needs no network. Pass a destination directory as the first argument;
it defaults to the current directory.

## Examples

```bash
# Bundle current repo with default settings
./bgit.sh

# Bundle a specific repo to a custom location
./bgit.sh -r /path/to/repo -o ~/tmp/dev

# Bundle several repos listed on the command line
./bgit.sh -r ~/dev/medre -r ~/dev/meshtastic -o ~/tmp/dev

# Include submodules and skip compression
./bgit.sh -s --no-compress
```

## Notes

- Bundles capture committed history only. Repos with uncommitted changes are
  reported with a note at bundle time; those changes are not included.
- `gzip` saves roughly 1% on a bundle set, because git bundles are already
  packed and compressed. `--no-compress` only matters when you want the archive
  to stay uncompressed for transfer.
- Repo names come from `remote.origin.url`, falling back to the directory name.
  Two repos in one set that resolve to the same name are rejected.
