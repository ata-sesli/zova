# Test results

Each subdirectory describes one verification run, so the numbers quoted in
`README.md`, `REVIEW.md` and `notes/cwal-integration-260.md` can be checked
and reproduced.

## Where the raw logs are

Raw logs live on archive branches, not here. This repository keeps each
run's manifest, summaries and scripts. A branch keeps the raw output at the
same path as its run folder, and the branch is never deleted or rewritten.

| Runs | Raw logs |
|---|---|
| The 24 run folders dated 2026-11-26 to 2026-11-29 | branch `archive/cwal-evidence` at `ded32bb` |

Every `MANIFEST.md` names its archive near the top. A log file name in a
claims table, such as `logs/ckptrace.log`, refers to that file on the
archive branch. To read one:

```sh
git fetch origin archive/cwal-evidence
git show ded32bb:prototypes/cwal/results/<run>/<log>
```

A new run adds its raw output to an archive branch and keeps only the files
below here.

## Layout of `<date>-<purpose>-<commit>/`

| Path | Contents |
|---|---|
| `MANIFEST.md` | Source commit, what ran, the exact commands, and which log backs which claim. |
| `summary.md`, `summary.txt` | Summaries drawn from the logs, where a run has them. |
| `HOST.txt`, `environment.txt` | Kernel, CPU, memory, Zig and Python versions, scratch filesystem. |
| `binaries/SHA256SUMS` | Hashes of the `cwal` binaries that ran. The binaries themselves are not kept. Rebuild them from the commit with `zig build -Doptimize=<mode>`. Hashes identify a build on that host; they are not reproducible-build claims. |
| `source.patch` | Uncommitted changes the run was built with, applied from the repository root. |
| `scripts/`, `*.sh`, `*.py` | The driver scripts as run. Paths in them point at the session's scratch directory. Substitute your own. |
| `logs/`, `*.log`, `*.out`, `*.check` | Raw stdout and stderr of every run: on the archive branch only. |

Logs are not edited after the run. A later correction goes in a new run
directory, or in a note added to `MANIFEST.md`.
