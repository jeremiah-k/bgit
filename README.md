# bgit

Script for bundling a git repo for offline analysis.

## Usage

```text
git-bundle [OPTIONS]
```

### Options

| Option             | Description                                         |
| ------------------ | --------------------------------------------------- |
| `-r, --repo PATH`  | Path to git repository (default: current directory) |
| `-o, --output DIR` | Output directory (default: current directory)       |
| `-s, --submodules` | Include git submodules                              |
| `-V, --venvs`      | Auto-discover and bundle Python venvs               |
| `--venv-path PATH` | Bundle a specific venv directory (repeatable)       |
| `--no-compress`    | Skip gzip compression                               |
| `-h, --help`       | Show help message                                   |

### Output

```text
{repo-name}_{YYYY-MM-DD_HH-MM-SS}.bundle[.gz]     (without --venvs)
{repo-name}_{YYYY-MM-DD_HH-MM-SS}.tar[.gz]         (with --venvs / --venv-path)
```

The `.tar` package contains the git bundle plus a portable venv snapshot:
`requirements.txt` + downloaded wheels for offline install, along with a
`recreate_venvs.sh` helper to rebuild the venvs on the target machine.

## Offline Venv Restore

After extracting the `.tar` package:

```bash
tar xf {package}.tar.gz
./recreate_venvs.sh              # auto-detects Python version
./recreate_venvs.sh /usr/bin/python3.12  # or specify explicitly
```

## Example

```bash
# Bundle current repo with default settings
./bgit.sh

# Bundle a specific repo to a custom location
./bgit.sh -r /path/to/repo -o ~/bundles

# Include submodules and skip compression
./bgit.sh -s --no-compress

# Auto-discover and bundle all Python venvs into one package
./bgit.sh -V

# Bundle a specific venv into one package
./bgit.sh --venv-path .venv

# Combine: auto-discover + explicit venv in one package
./bgit.sh -V --venv-path /path/to/custom-env
```
